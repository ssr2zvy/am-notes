/* enc_tokenizer.c — see enc_tokenizer.h.
 *
 * Encoding follows the Hugging Face `tokenizers` pipeline step by step:
 *   1. added tokens marked "normalized": false are cut out of the raw text;
 *   2. each remaining piece is NFC-normalised, then added tokens marked
 *      "normalized": true are cut out of it;
 *   3. what is left is split into words by the byte-level rule (the GPT-2
 *      pattern, see next_word_end);
 *   4. each word's bytes are merged by BPE, lowest merge rank first.
 */
#include "enc_tokenizer.h"
#include "enc_unicode.h"

#include <stdlib.h>
#include <string.h>

#define TOK_MAX_IDS (1u << 22)
#define TOK_MAX_ADDED 4096u
#define TOK_MAX_DEPTH 64
#define TOK_NAME_MAX 64
#define TOK_SPECIALS_MAX 16
/* Number of characters in the byte-level alphabet beyond U+00FF (see byte_alphabet_inverse). */
#define TOK_ALPHABET_END 0x144u

#define TOKEN_UNKNOWN 0
#define TOKEN_BYTES 1 /* stands for raw bytes; BPE can produce it */
#define TOKEN_TEXT 2  /* known only by its text (added tokens, non byte-level vocabulary entries) */

typedef struct token {
    uint32_t off, len; /* into am_enc_tokenizer.bytes */
    uint8_t kind;
} token;

typedef struct merge_slot {
    uint32_t a, b;
    uint32_t rank_plus1; /* 0 marks an empty slot */
    uint32_t new_id;
} merge_slot;

typedef struct added_token {
    uint32_t off, len; /* its text, in am_enc_tokenizer.bytes */
    int32_t id;
    uint8_t lstrip, rstrip, normalized;
} added_token;

struct am_enc_tokenizer {
    token *tok; /* indexed by id */
    uint32_t n_tok, cap_tok;
    uint8_t *bytes;
    size_t n_bytes, cap_bytes;
    int32_t byte_id[256]; /* id of the one-byte token, or -1 */
    uint32_t *vocab_slots; /* id + 1, hashed by token bytes; 0 is empty */
    uint32_t vocab_mask;
    merge_slot *merge_slots;
    uint32_t merge_mask;
    added_token *added;
    uint32_t n_added, cap_added;
    uint8_t added_first[2][256]; /* [normalized][byte]: some added token starts with this byte */
    int32_t cls_id, sep_id;
    uint32_t max_length; /* the file's own length limit, 0 when it has none */
};

/* ---- small buffers ---- */

typedef struct byte_buffer {
    uint8_t *b;
    size_t n, cap;
} byte_buffer;

static int bb_reserve(byte_buffer *s, size_t extra) {
    size_t cap;
    uint8_t *b;
    if (s->n + extra <= s->cap) return 0;
    cap = s->cap ? s->cap : 64;
    while (cap < s->n + extra) cap *= 2;
    b = (uint8_t *)realloc(s->b, cap);
    if (!b) return AM_ENC_TOK_E_OOM;
    s->b = b;
    s->cap = cap;
    return 0;
}

static int bb_push(byte_buffer *s, uint8_t c) {
    if (bb_reserve(s, 1) != 0) return AM_ENC_TOK_E_OOM;
    s->b[s->n++] = c;
    return 0;
}

static int bb_equals(const byte_buffer *s, const char *text) {
    size_t n = strlen(text);
    return s->n == n && memcmp(s->b, text, n) == 0;
}

static int ids_push(am_enc_ids *ids, int32_t id) {
    if (ids->n == ids->cap) {
        size_t cap = ids->cap ? ids->cap * 2 : 256;
        int32_t *v = (int32_t *)realloc(ids->v, cap * sizeof(int32_t));
        if (!v) return AM_ENC_TOK_E_OOM;
        ids->v = v;
        ids->cap = cap;
    }
    ids->v[ids->n++] = id;
    return 0;
}

void am_enc_ids_free(am_enc_ids *ids) {
    if (!ids) return;
    free(ids->v);
    ids->v = NULL;
    ids->n = ids->cap = 0;
}

/* ---- JSON reader (pull style: tokenizer.json is too large for the token-table parser) ---- */

typedef struct reader {
    const char *p, *end;
} reader;

static int rd_peek(reader *r) {
    while (r->p < r->end && (*r->p == ' ' || *r->p == '\t' || *r->p == '\n' || *r->p == '\r')) r->p++;
    return r->p < r->end ? (unsigned char)*r->p : -1;
}

static int rd_take(reader *r, char c) {
    if (rd_peek(r) != (unsigned char)c) return AM_ENC_TOK_E_MALFORMED;
    r->p++;
    return 0;
}

/* After the opening bracket: 1 when another member follows, 0 when the
 * container closed, negative on error. */
static int rd_next(reader *r, char close, int *first) {
    int c = rd_peek(r);
    if (c == (unsigned char)close) {
        r->p++;
        return 0;
    }
    if (!*first) {
        if (c != ',') return AM_ENC_TOK_E_MALFORMED;
        r->p++;
        if (rd_peek(r) == (unsigned char)close) return AM_ENC_TOK_E_MALFORMED; /* trailing comma */
    }
    *first = 0;
    return 1;
}

static int hex4(const char *p, unsigned *out) {
    unsigned v = 0;
    int k;
    for (k = 0; k < 4; k++) {
        char h = p[k];
        unsigned d;
        if (h >= '0' && h <= '9') d = (unsigned)(h - '0');
        else if (h >= 'a' && h <= 'f') d = (unsigned)(h - 'a' + 10);
        else if (h >= 'A' && h <= 'F') d = (unsigned)(h - 'A' + 10);
        else return -1;
        v = (v << 4) | d;
    }
    *out = v;
    return 0;
}

/* Read a string value into s (replacing its contents), unescaped. */
static int rd_string(reader *r, byte_buffer *s) {
    if (rd_take(r, '"') != 0) return AM_ENC_TOK_E_MALFORMED;
    s->n = 0;
    while (r->p < r->end) {
        unsigned char c = (unsigned char)*r->p++;
        unsigned char plain;
        if (c == '"') return 0;
        if (c < 0x20) return AM_ENC_TOK_E_MALFORMED;
        if (c != '\\') {
            if (bb_push(s, c) != 0) return AM_ENC_TOK_E_OOM;
            continue;
        }
        if (r->p >= r->end) return AM_ENC_TOK_E_MALFORMED;
        c = (unsigned char)*r->p++;
        switch (c) {
        case '"': case '\\': case '/': plain = c; break;
        case 'b': plain = '\b'; break;
        case 'f': plain = '\f'; break;
        case 'n': plain = '\n'; break;
        case 'r': plain = '\r'; break;
        case 't': plain = '\t'; break;
        case 'u': {
            unsigned unit = 0, cp;
            uint8_t utf8[4];
            size_t k, n;
            if (r->end - r->p < 4 || hex4(r->p, &unit) != 0) return AM_ENC_TOK_E_MALFORMED;
            r->p += 4;
            if (unit >= 0xD800 && unit <= 0xDBFF) {
                unsigned low = 0;
                if (r->end - r->p < 6 || r->p[0] != '\\' || r->p[1] != 'u' || hex4(r->p + 2, &low) != 0)
                    return AM_ENC_TOK_E_MALFORMED;
                if (low < 0xDC00 || low > 0xDFFF) return AM_ENC_TOK_E_MALFORMED;
                r->p += 6;
                cp = 0x10000 + (((unit - 0xD800) << 10) | (low - 0xDC00));
            } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
                return AM_ENC_TOK_E_MALFORMED; /* lone low surrogate */
            } else {
                cp = unit;
            }
            n = am_utf8_encode(cp, utf8);
            for (k = 0; k < n; k++) {
                if (bb_push(s, utf8[k]) != 0) return AM_ENC_TOK_E_OOM;
            }
            continue;
        }
        default:
            return AM_ENC_TOK_E_MALFORMED;
        }
        if (bb_push(s, plain) != 0) return AM_ENC_TOK_E_OOM;
    }
    return AM_ENC_TOK_E_MALFORMED;
}

static int rd_literal(reader *r, const char *text) {
    size_t n = strlen(text);
    rd_peek(r);
    if ((size_t)(r->end - r->p) < n || memcmp(r->p, text, n) != 0) return AM_ENC_TOK_E_MALFORMED;
    r->p += n;
    return 0;
}

/* An integer; a fraction or exponent is refused. */
static int rd_long(reader *r, long *out) {
    long v = 0;
    int neg = 0, digits = 0;
    if (rd_peek(r) == '-') {
        neg = 1;
        r->p++;
    }
    while (r->p < r->end && *r->p >= '0' && *r->p <= '9') {
        if (digits == 18) return AM_ENC_TOK_E_MALFORMED;
        v = v * 10 + (*r->p - '0');
        r->p++;
        digits++;
    }
    if (digits == 0) return AM_ENC_TOK_E_MALFORMED;
    if (r->p < r->end && (*r->p == '.' || *r->p == 'e' || *r->p == 'E')) return AM_ENC_TOK_E_MALFORMED;
    *out = neg ? -v : v;
    return 0;
}

static int rd_bool(reader *r, int *out) {
    int c = rd_peek(r);
    if (c == 't') {
        *out = 1;
        return rd_literal(r, "true");
    }
    if (c == 'f') {
        *out = 0;
        return rd_literal(r, "false");
    }
    return AM_ENC_TOK_E_MALFORMED;
}

/* The value must be exactly this boolean; any other value means an option this reader lacks. */
static int rd_require_bool(reader *r, int want) {
    int got = 0;
    if (rd_bool(r, &got) != 0) return AM_ENC_TOK_E_UNSUPPORTED;
    return got == want ? 0 : AM_ENC_TOK_E_UNSUPPORTED;
}

static int rd_require_null(reader *r) {
    return rd_literal(r, "null") == 0 ? 0 : AM_ENC_TOK_E_UNSUPPORTED;
}

static int rd_require_string(reader *r, byte_buffer *scratch, const char *want) {
    int rc = rd_string(r, scratch);
    if (rc != 0) return rc == AM_ENC_TOK_E_OOM ? rc : AM_ENC_TOK_E_UNSUPPORTED;
    return bb_equals(scratch, want) ? 0 : AM_ENC_TOK_E_UNSUPPORTED;
}

static int rd_skip_string(reader *r) {
    if (rd_take(r, '"') != 0) return AM_ENC_TOK_E_MALFORMED;
    while (r->p < r->end) {
        unsigned char c = (unsigned char)*r->p++;
        if (c == '"') return 0;
        if (c < 0x20) return AM_ENC_TOK_E_MALFORMED;
        if (c == '\\') {
            if (r->p >= r->end) return AM_ENC_TOK_E_MALFORMED;
            r->p++;
        }
    }
    return AM_ENC_TOK_E_MALFORMED;
}

/* Skip one value of any type. */
static int rd_skip(reader *r, int depth) {
    int c = rd_peek(r), first = 1, k;
    if (depth > TOK_MAX_DEPTH) return AM_ENC_TOK_E_MALFORMED;
    if (c == '{') {
        r->p++;
        while ((k = rd_next(r, '}', &first)) == 1) {
            if (rd_skip_string(r) != 0 || rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
            if (rd_skip(r, depth + 1) != 0) return AM_ENC_TOK_E_MALFORMED;
        }
        return k;
    }
    if (c == '[') {
        r->p++;
        while ((k = rd_next(r, ']', &first)) == 1) {
            if (rd_skip(r, depth + 1) != 0) return AM_ENC_TOK_E_MALFORMED;
        }
        return k;
    }
    if (c == '"') return rd_skip_string(r);
    if (c == 't') return rd_literal(r, "true");
    if (c == 'f') return rd_literal(r, "false");
    if (c == 'n') return rd_literal(r, "null");
    if (c == '-' || (c >= '0' && c <= '9')) {
        r->p++;
        while (r->p < r->end && ((*r->p >= '0' && *r->p <= '9') || *r->p == '.' || *r->p == 'e' ||
                                 *r->p == 'E' || *r->p == '+' || *r->p == '-'))
            r->p++;
        return 0;
    }
    return AM_ENC_TOK_E_MALFORMED;
}

/* ---- byte-level alphabet ---- */

/* The byte-level scheme writes each byte as one character: printable bytes
 * (0x21-0x7E, 0xA1-0xAC, 0xAE-0xFF) as the character with the same number,
 * every other byte, in increasing order, as U+0100, U+0101, ... This fills
 * the reverse map: character -> byte, or -1. */
static void byte_alphabet_inverse(int16_t inverse[TOK_ALPHABET_END]) {
    unsigned b, next = 0x100;
    for (b = 0; b < TOK_ALPHABET_END; b++) inverse[b] = -1;
    for (b = 0; b < 256; b++) {
        int printable = (b >= 0x21 && b <= 0x7E) || (b >= 0xA1 && b <= 0xAC) || (b >= 0xAE && b <= 0xFF);
        if (printable) inverse[b] = (int16_t)b;
        else inverse[next++] = (int16_t)b;
    }
}

/* Turn a vocabulary entry written in the byte-level alphabet back into the
 * bytes it stands for. Returns 1 on success, 0 when the entry is not written
 * in that alphabet (or is empty), negative when out of memory. */
static int decode_byte_level(const int16_t inverse[TOK_ALPHABET_END], const byte_buffer *text,
                             byte_buffer *raw) {
    size_t i = 0;
    raw->n = 0;
    if (text->n == 0 || !am_utf8_valid(text->b, text->n)) return 0;
    while (i < text->n) {
        uint32_t cp;
        i += am_utf8_decode(text->b, text->n, i, &cp);
        if (cp >= TOK_ALPHABET_END || inverse[cp] < 0) return 0;
        if (bb_push(raw, (uint8_t)inverse[cp]) != 0) return AM_ENC_TOK_E_OOM;
    }
    return 1;
}

/* ---- token table ---- */

static int tok_reserve_id(am_enc_tokenizer *t, long id) {
    if (id < 0 || (unsigned long)id >= TOK_MAX_IDS) return AM_ENC_TOK_E_MALFORMED;
    if ((uint32_t)id >= t->cap_tok) {
        uint32_t cap = t->cap_tok ? t->cap_tok : 1024;
        token *tok;
        while (cap <= (uint32_t)id) cap *= 2;
        tok = (token *)realloc(t->tok, (size_t)cap * sizeof(token));
        if (!tok) return AM_ENC_TOK_E_OOM;
        memset(tok + t->cap_tok, 0, (size_t)(cap - t->cap_tok) * sizeof(token));
        t->tok = tok;
        t->cap_tok = cap;
    }
    if ((uint32_t)id >= t->n_tok) t->n_tok = (uint32_t)id + 1;
    return 0;
}

static int store_bytes(am_enc_tokenizer *t, const uint8_t *p, size_t n, uint32_t *off) {
    if (t->n_bytes + n > t->cap_bytes) {
        size_t cap = t->cap_bytes ? t->cap_bytes : 4096;
        uint8_t *b;
        while (cap < t->n_bytes + n) cap *= 2;
        b = (uint8_t *)realloc(t->bytes, cap);
        if (!b) return AM_ENC_TOK_E_OOM;
        t->bytes = b;
        t->cap_bytes = cap;
    }
    if (n) memcpy(t->bytes + t->n_bytes, p, n);
    *off = (uint32_t)t->n_bytes;
    t->n_bytes += n;
    return 0;
}

static uint32_t hash_bytes(const uint8_t *p, size_t n) {
    uint32_t h = 2166136261u;
    size_t i;
    for (i = 0; i < n; i++) h = (h ^ p[i]) * 16777619u;
    return h;
}

static int32_t vocab_find(const am_enc_tokenizer *t, const uint8_t *p, size_t n) {
    uint32_t i;
    if (!t->vocab_slots) return -1;
    i = hash_bytes(p, n) & t->vocab_mask;
    for (;;) {
        uint32_t slot = t->vocab_slots[i];
        const token *tok;
        if (!slot) return -1;
        tok = &t->tok[slot - 1];
        if (tok->len == n && memcmp(t->bytes + tok->off, p, n) == 0) return (int32_t)(slot - 1);
        i = (i + 1) & t->vocab_mask;
    }
}

/* Index every byte-level token by its bytes, and note the one-byte tokens. */
static int vocab_build(am_enc_tokenizer *t) {
    uint32_t id, count = 0, size = 1024, b;
    for (id = 0; id < t->n_tok; id++) {
        if (t->tok[id].kind == TOKEN_BYTES) count++;
    }
    while (size < count * 2) size *= 2;
    t->vocab_slots = (uint32_t *)calloc(size, sizeof(uint32_t));
    if (!t->vocab_slots) return AM_ENC_TOK_E_OOM;
    t->vocab_mask = size - 1;
    for (id = 0; id < t->n_tok; id++) {
        const token *tok = &t->tok[id];
        uint32_t i;
        if (tok->kind != TOKEN_BYTES) continue;
        if (vocab_find(t, t->bytes + tok->off, tok->len) >= 0) return AM_ENC_TOK_E_MALFORMED; /* same bytes twice */
        i = hash_bytes(t->bytes + tok->off, tok->len) & t->vocab_mask;
        while (t->vocab_slots[i]) i = (i + 1) & t->vocab_mask;
        t->vocab_slots[i] = id + 1;
    }
    for (b = 0; b < 256; b++) {
        uint8_t one = (uint8_t)b;
        t->byte_id[b] = vocab_find(t, &one, 1);
    }
    return 0;
}

static uint32_t hash_pair(uint32_t a, uint32_t b) {
    uint64_t k = ((uint64_t)a << 32) | b;
    k *= 0x9E3779B97F4A7C15ull;
    return (uint32_t)(k >> 32);
}

static const merge_slot *merge_find(const am_enc_tokenizer *t, uint32_t a, uint32_t b) {
    uint32_t i;
    if (!t->merge_slots) return NULL;
    i = hash_pair(a, b) & t->merge_mask;
    for (;;) {
        const merge_slot *s = &t->merge_slots[i];
        if (!s->rank_plus1) return NULL;
        if (s->a == a && s->b == b) return s;
        i = (i + 1) & t->merge_mask;
    }
}

/* ---- loading ---- */

typedef struct special_entry {
    char name[TOK_NAME_MAX];
    long id;
} special_entry;

typedef struct load_state {
    am_enc_tokenizer *t;
    byte_buffer key, text, raw, joined;
    int16_t inverse[TOK_ALPHABET_END];
    uint32_t *merges; /* a, b, new_id per merge, in rank order */
    size_t n_merges, cap_merges;
    char cls_name[TOK_NAME_MAX], sep_name[TOK_NAME_MAX];
    special_entry specials[TOK_SPECIALS_MAX];
    int n_specials;
    int seen_added, seen_normalizer, seen_pre_tokenizer, seen_post_processor, seen_model;
    int seen_vocab, seen_merges, seen_single, seen_pair;
} load_state;

static int copy_name(char dst[TOK_NAME_MAX], const byte_buffer *s) {
    if (s->n == 0 || s->n >= TOK_NAME_MAX) return AM_ENC_TOK_E_UNSUPPORTED;
    memcpy(dst, s->b, s->n);
    dst[s->n] = 0;
    return 0;
}

static int parse_added_token(load_state *ls, reader *r) {
    am_enc_tokenizer *t = ls->t;
    added_token a;
    long id = -1;
    int first = 1, k, rc, flag = 0, single_word = 0, have_id = 0, have_content = 0;
    memset(&a, 0, sizeof a);
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (bb_equals(&ls->key, "id")) {
            if (rd_long(r, &id) != 0) return AM_ENC_TOK_E_MALFORMED;
            have_id = 1;
        } else if (bb_equals(&ls->key, "content")) {
            if ((rc = rd_string(r, &ls->text)) != 0) return rc;
            if (ls->text.n == 0 || !am_utf8_valid(ls->text.b, ls->text.n)) return AM_ENC_TOK_E_MALFORMED;
            if ((rc = store_bytes(t, ls->text.b, ls->text.n, &a.off)) != 0) return rc;
            a.len = (uint32_t)ls->text.n;
            have_content = 1;
        } else if (bb_equals(&ls->key, "single_word")) {
            if (rd_bool(r, &single_word) != 0) return AM_ENC_TOK_E_MALFORMED;
        } else if (bb_equals(&ls->key, "lstrip")) {
            if (rd_bool(r, &flag) != 0) return AM_ENC_TOK_E_MALFORMED;
            a.lstrip = (uint8_t)flag;
        } else if (bb_equals(&ls->key, "rstrip")) {
            if (rd_bool(r, &flag) != 0) return AM_ENC_TOK_E_MALFORMED;
            a.rstrip = (uint8_t)flag;
        } else if (bb_equals(&ls->key, "normalized")) {
            if (rd_bool(r, &flag) != 0) return AM_ENC_TOK_E_MALFORMED;
            a.normalized = (uint8_t)flag;
        } else if (bb_equals(&ls->key, "special")) {
            if (rd_bool(r, &flag) != 0) return AM_ENC_TOK_E_MALFORMED;
        } else {
            return AM_ENC_TOK_E_UNSUPPORTED;
        }
    }
    if (k < 0) return k;
    if (!have_id || !have_content) return AM_ENC_TOK_E_MALFORMED;
    if (single_word) return AM_ENC_TOK_E_UNSUPPORTED; /* whole-word matching is not implemented */
    if ((rc = tok_reserve_id(t, id)) != 0) return rc;
    a.id = (int32_t)id;

    if (t->n_added == t->cap_added) {
        uint32_t cap = t->cap_added ? t->cap_added * 2 : 64;
        added_token *list;
        if (cap > TOK_MAX_ADDED) return AM_ENC_TOK_E_UNSUPPORTED;
        list = (added_token *)realloc(t->added, (size_t)cap * sizeof(added_token));
        if (!list) return AM_ENC_TOK_E_OOM;
        t->added = list;
        t->cap_added = cap;
    }
    t->added[t->n_added++] = a;
    return 0;
}

/* "truncation" is null, or the one rule the caller applies itself: cut on the
 * right, the longer text first, no overlapping windows. Its limit is kept so
 * the caller can check it uses the same one. */
static int parse_truncation(load_state *ls, reader *r) {
    int first = 1, k, rc, seen = 0;
    long max_length = 0, stride = -1;
    if (rd_peek(r) == 'n') return rd_require_null(r);
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_UNSUPPORTED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (bb_equals(&ls->key, "direction")) {
            if ((rc = rd_require_string(r, &ls->text, "Right")) != 0) return rc;
            seen |= 1;
        } else if (bb_equals(&ls->key, "strategy")) {
            if ((rc = rd_require_string(r, &ls->text, "LongestFirst")) != 0) return rc;
            seen |= 2;
        } else if (bb_equals(&ls->key, "max_length")) {
            if (rd_long(r, &max_length) != 0) return AM_ENC_TOK_E_MALFORMED;
            if (max_length < 1 || max_length > (long)TOK_MAX_IDS) return AM_ENC_TOK_E_UNSUPPORTED;
            seen |= 4;
        } else if (bb_equals(&ls->key, "stride")) {
            if (rd_long(r, &stride) != 0) return AM_ENC_TOK_E_MALFORMED;
            if (stride != 0) return AM_ENC_TOK_E_UNSUPPORTED;
            seen |= 8;
        } else {
            return AM_ENC_TOK_E_UNSUPPORTED;
        }
    }
    if (k < 0) return k;
    if (seen != 15) return AM_ENC_TOK_E_UNSUPPORTED;
    ls->t->max_length = (uint32_t)max_length;
    return 0;
}

static int parse_added_tokens(load_state *ls, reader *r) {
    int first = 1, k, rc;
    if (rd_take(r, '[') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, ']', &first)) == 1) {
        if ((rc = parse_added_token(ls, r)) != 0) return rc;
    }
    return k;
}

static int parse_normalizer(load_state *ls, reader *r) {
    int first = 1, k, rc, seen_type = 0;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_UNSUPPORTED; /* e.g. null: no normaliser */
    while ((k = rd_next(r, '}', &first)) == 1) {
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (!bb_equals(&ls->key, "type")) return AM_ENC_TOK_E_UNSUPPORTED;
        if ((rc = rd_require_string(r, &ls->text, "NFC")) != 0) return rc;
        seen_type = 1;
    }
    if (k < 0) return k;
    return seen_type ? 0 : AM_ENC_TOK_E_MALFORMED;
}

static int parse_pre_tokenizer(load_state *ls, reader *r) {
    int first = 1, k, rc, flag = 0, seen_type = 0, seen_prefix = 0, seen_regex = 0;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_UNSUPPORTED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (bb_equals(&ls->key, "type")) {
            if ((rc = rd_require_string(r, &ls->text, "ByteLevel")) != 0) return rc;
            seen_type = 1;
        } else if (bb_equals(&ls->key, "add_prefix_space")) {
            if ((rc = rd_require_bool(r, 0)) != 0) return rc;
            seen_prefix = 1;
        } else if (bb_equals(&ls->key, "use_regex")) {
            if ((rc = rd_require_bool(r, 1)) != 0) return rc;
            seen_regex = 1;
        } else if (bb_equals(&ls->key, "trim_offsets")) {
            if (rd_bool(r, &flag) != 0) return AM_ENC_TOK_E_MALFORMED; /* affects offsets only, not ids */
        } else {
            return AM_ENC_TOK_E_UNSUPPORTED;
        }
    }
    if (k < 0) return k;
    return (seen_type && seen_prefix && seen_regex) ? 0 : AM_ENC_TOK_E_MALFORMED;
}

/* One template item: {"SpecialToken": {"id": "...", "type_id": 0}} or {"Sequence": {...}}.
 * Sets *is_special and copies the id into name. */
static int parse_template_item(load_state *ls, reader *r, int *is_special, char name[TOK_NAME_MAX]) {
    int first = 1, k, rc, members = 0;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        int inner_first = 1, inner, have_id = 0;
        long type_id = 0;
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (bb_equals(&ls->key, "SpecialToken")) *is_special = 1;
        else if (bb_equals(&ls->key, "Sequence")) *is_special = 0;
        else return AM_ENC_TOK_E_UNSUPPORTED;
        if (++members > 1) return AM_ENC_TOK_E_UNSUPPORTED;
        if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
        while ((inner = rd_next(r, '}', &inner_first)) == 1) {
            if ((rc = rd_string(r, &ls->key)) != 0) return rc;
            if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
            if (bb_equals(&ls->key, "id")) {
                if ((rc = rd_string(r, &ls->text)) != 0) return rc;
                if ((rc = copy_name(name, &ls->text)) != 0) return rc;
                have_id = 1;
            } else if (bb_equals(&ls->key, "type_id")) {
                if (rd_long(r, &type_id) != 0) return AM_ENC_TOK_E_MALFORMED;
                if (type_id != 0) return AM_ENC_TOK_E_UNSUPPORTED; /* the encoder has no segment ids */
            } else {
                return AM_ENC_TOK_E_UNSUPPORTED;
            }
        }
        if (inner < 0) return inner;
        if (!have_id) return AM_ENC_TOK_E_MALFORMED;
    }
    if (k < 0) return k;
    return members == 1 ? 0 : AM_ENC_TOK_E_MALFORMED;
}

/* A template must be [CLS] A [SEP] (pair == 0) or [CLS] A [SEP] B [SEP] (pair == 1),
 * whatever the two template tokens are called. */
static int parse_template(load_state *ls, reader *r, int pair) {
    static const char *const sequence_names[2] = {"A", "B"};
    char cls[TOK_NAME_MAX] = {0}, sep[TOK_NAME_MAX] = {0}, name[TOK_NAME_MAX];
    int first = 1, k, rc, index = 0, want = pair ? 5 : 3;
    if (rd_take(r, '[') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, ']', &first)) == 1) {
        int is_special = 0;
        if ((rc = parse_template_item(ls, r, &is_special, name)) != 0) return rc;
        if (index >= want) return AM_ENC_TOK_E_UNSUPPORTED;
        if (index == 0) {
            if (!is_special) return AM_ENC_TOK_E_UNSUPPORTED;
            memcpy(cls, name, TOK_NAME_MAX);
        } else if (index % 2 == 1) {
            if (is_special || strcmp(name, sequence_names[index / 2]) != 0) return AM_ENC_TOK_E_UNSUPPORTED;
        } else if (index == 2) {
            if (!is_special) return AM_ENC_TOK_E_UNSUPPORTED;
            memcpy(sep, name, TOK_NAME_MAX);
        } else {
            if (!is_special || strcmp(name, sep) != 0) return AM_ENC_TOK_E_UNSUPPORTED;
        }
        index++;
    }
    if (k < 0) return k;
    if (index != want) return AM_ENC_TOK_E_UNSUPPORTED;
    /* Both templates must use the same two tokens. */
    if (ls->cls_name[0] && (strcmp(ls->cls_name, cls) != 0 || strcmp(ls->sep_name, sep) != 0))
        return AM_ENC_TOK_E_UNSUPPORTED;
    memcpy(ls->cls_name, cls, TOK_NAME_MAX);
    memcpy(ls->sep_name, sep, TOK_NAME_MAX);
    return 0;
}

/* "special_tokens": {"[CLS]": {"id": "[CLS]", "ids": [50281], "tokens": ["[CLS]"]}, ...} */
static int parse_special_tokens(load_state *ls, reader *r) {
    int first = 1, k, rc;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        special_entry *e;
        int inner_first = 1, inner, have_ids = 0;
        if (ls->n_specials == TOK_SPECIALS_MAX) return AM_ENC_TOK_E_UNSUPPORTED;
        e = &ls->specials[ls->n_specials];
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if ((rc = copy_name(e->name, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0 || rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
        while ((inner = rd_next(r, '}', &inner_first)) == 1) {
            if ((rc = rd_string(r, &ls->key)) != 0) return rc;
            if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
            if (bb_equals(&ls->key, "ids")) {
                int id_first = 1, more, count = 0;
                if (rd_take(r, '[') != 0) return AM_ENC_TOK_E_MALFORMED;
                while ((more = rd_next(r, ']', &id_first)) == 1) {
                    if (rd_long(r, &e->id) != 0) return AM_ENC_TOK_E_MALFORMED;
                    count++;
                }
                if (more < 0) return more;
                if (count != 1) return AM_ENC_TOK_E_UNSUPPORTED; /* a template token is one id */
                have_ids = 1;
            } else if (bb_equals(&ls->key, "id") || bb_equals(&ls->key, "tokens")) {
                if (rd_skip(r, 0) != 0) return AM_ENC_TOK_E_MALFORMED;
            } else {
                return AM_ENC_TOK_E_UNSUPPORTED;
            }
        }
        if (inner < 0) return inner;
        if (!have_ids) return AM_ENC_TOK_E_MALFORMED;
        ls->n_specials++;
    }
    return k;
}

static int parse_post_processor(load_state *ls, reader *r) {
    int first = 1, k, rc, seen_type = 0, seen_specials = 0;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_UNSUPPORTED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (bb_equals(&ls->key, "type")) {
            if ((rc = rd_require_string(r, &ls->text, "TemplateProcessing")) != 0) return rc;
            seen_type = 1;
        } else if (bb_equals(&ls->key, "single")) {
            if ((rc = parse_template(ls, r, 0)) != 0) return rc;
            ls->seen_single = 1;
        } else if (bb_equals(&ls->key, "pair")) {
            if ((rc = parse_template(ls, r, 1)) != 0) return rc;
            ls->seen_pair = 1;
        } else if (bb_equals(&ls->key, "special_tokens")) {
            if ((rc = parse_special_tokens(ls, r)) != 0) return rc;
            seen_specials = 1;
        } else {
            return AM_ENC_TOK_E_UNSUPPORTED;
        }
    }
    if (k < 0) return k;
    return (seen_type && ls->seen_single && ls->seen_pair && seen_specials) ? 0 : AM_ENC_TOK_E_MALFORMED;
}

static int parse_vocab(load_state *ls, reader *r) {
    am_enc_tokenizer *t = ls->t;
    int first = 1, k, rc;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        long id = -1;
        token *tok;
        int byte_level;
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0 || rd_long(r, &id) != 0) return AM_ENC_TOK_E_MALFORMED;
        if ((rc = tok_reserve_id(t, id)) != 0) return rc;
        tok = &t->tok[id];
        if (tok->kind != TOKEN_UNKNOWN) return AM_ENC_TOK_E_MALFORMED; /* id used twice */
        byte_level = decode_byte_level(ls->inverse, &ls->key, &ls->raw);
        if (byte_level < 0) return byte_level;
        if (byte_level) {
            if ((rc = store_bytes(t, ls->raw.b, ls->raw.n, &tok->off)) != 0) return rc;
            tok->len = (uint32_t)ls->raw.n;
            tok->kind = TOKEN_BYTES;
        } else {
            if ((rc = store_bytes(t, ls->key.b, ls->key.n, &tok->off)) != 0) return rc;
            tok->len = (uint32_t)ls->key.n;
            tok->kind = TOKEN_TEXT;
        }
    }
    if (k < 0) return k;
    return vocab_build(t);
}

/* Id of the byte-level token written as ls->text, or -1. */
static int32_t merge_part_id(load_state *ls) {
    int byte_level = decode_byte_level(ls->inverse, &ls->text, &ls->raw);
    if (byte_level <= 0) return -1;
    return vocab_find(ls->t, ls->raw.b, ls->raw.n);
}

/* Record one merge of the two parts whose text is in ls->key and ls->text. */
static int add_merge(load_state *ls) {
    const am_enc_tokenizer *t = ls->t;
    byte_buffer swap;
    int32_t a, b, joined;
    size_t la, lb;

    /* key holds the left part, text the right part; resolve right first, then left. */
    b = merge_part_id(ls);
    swap = ls->key;
    ls->key = ls->text;
    ls->text = swap;
    a = merge_part_id(ls);
    if (a < 0 || b < 0) return AM_ENC_TOK_E_MALFORMED;

    la = t->tok[a].len;
    lb = t->tok[b].len;
    ls->joined.n = 0;
    if (bb_reserve(&ls->joined, la + lb) != 0) return AM_ENC_TOK_E_OOM;
    memcpy(ls->joined.b, t->bytes + t->tok[a].off, la);
    memcpy(ls->joined.b + la, t->bytes + t->tok[b].off, lb);
    joined = vocab_find(t, ls->joined.b, la + lb);
    if (joined < 0) return AM_ENC_TOK_E_MALFORMED;

    if (ls->n_merges == ls->cap_merges) {
        size_t cap = ls->cap_merges ? ls->cap_merges * 2 : 4096;
        uint32_t *m = (uint32_t *)realloc(ls->merges, cap * 3 * sizeof(uint32_t));
        if (!m) return AM_ENC_TOK_E_OOM;
        ls->merges = m;
        ls->cap_merges = cap;
    }
    ls->merges[ls->n_merges * 3 + 0] = (uint32_t)a;
    ls->merges[ls->n_merges * 3 + 1] = (uint32_t)b;
    ls->merges[ls->n_merges * 3 + 2] = (uint32_t)joined;
    ls->n_merges++;
    return 0;
}

/* "merges": [["a", "b"], ...] or, in older files, ["a b", ...]. */
static int parse_merges(load_state *ls, reader *r) {
    int first = 1, k, rc;
    if (!ls->seen_vocab) return AM_ENC_TOK_E_UNSUPPORTED; /* the vocabulary must come first */
    if (rd_take(r, '[') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, ']', &first)) == 1) {
        if (rd_peek(r) == '[') {
            r->p++;
            if ((rc = rd_string(r, &ls->key)) != 0) return rc;
            if (rd_take(r, ',') != 0) return AM_ENC_TOK_E_MALFORMED;
            if ((rc = rd_string(r, &ls->text)) != 0) return rc;
            if (rd_take(r, ']') != 0) return AM_ENC_TOK_E_MALFORMED;
        } else {
            size_t space = 0, i;
            if ((rc = rd_string(r, &ls->joined)) != 0) return rc;
            for (i = 0; i < ls->joined.n; i++) {
                if (ls->joined.b[i] == ' ') {
                    space = i;
                    break;
                }
            }
            if (space == 0 || space + 1 >= ls->joined.n) return AM_ENC_TOK_E_MALFORMED;
            ls->key.n = 0;
            ls->text.n = 0;
            if (bb_reserve(&ls->key, space) != 0 || bb_reserve(&ls->text, ls->joined.n - space - 1) != 0)
                return AM_ENC_TOK_E_OOM;
            memcpy(ls->key.b, ls->joined.b, space);
            ls->key.n = space;
            memcpy(ls->text.b, ls->joined.b + space + 1, ls->joined.n - space - 1);
            ls->text.n = ls->joined.n - space - 1;
        }
        if ((rc = add_merge(ls)) != 0) return rc;
    }
    return k;
}

static int parse_model(load_state *ls, reader *r) {
    int first = 1, k, rc, seen_type = 0;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (bb_equals(&ls->key, "type")) {
            if ((rc = rd_require_string(r, &ls->text, "BPE")) != 0) return rc;
            seen_type = 1;
        } else if (bb_equals(&ls->key, "dropout") || bb_equals(&ls->key, "unk_token") ||
                   bb_equals(&ls->key, "continuing_subword_prefix") ||
                   bb_equals(&ls->key, "end_of_word_suffix")) {
            if ((rc = rd_require_null(r)) != 0) return rc;
        } else if (bb_equals(&ls->key, "fuse_unk") || bb_equals(&ls->key, "byte_fallback") ||
                   bb_equals(&ls->key, "ignore_merges")) {
            if ((rc = rd_require_bool(r, 0)) != 0) return rc;
        } else if (bb_equals(&ls->key, "vocab")) {
            if (ls->seen_vocab) return AM_ENC_TOK_E_MALFORMED;
            if ((rc = parse_vocab(ls, r)) != 0) return rc;
            ls->seen_vocab = 1;
        } else if (bb_equals(&ls->key, "merges")) {
            if (ls->seen_merges) return AM_ENC_TOK_E_MALFORMED;
            if ((rc = parse_merges(ls, r)) != 0) return rc;
            ls->seen_merges = 1;
        } else {
            return AM_ENC_TOK_E_UNSUPPORTED;
        }
    }
    if (k < 0) return k;
    return (seen_type && ls->seen_vocab && ls->seen_merges) ? 0 : AM_ENC_TOK_E_MALFORMED;
}

static int parse_root(load_state *ls, reader *r) {
    int first = 1, k, rc;
    if (rd_take(r, '{') != 0) return AM_ENC_TOK_E_MALFORMED;
    while ((k = rd_next(r, '}', &first)) == 1) {
        if ((rc = rd_string(r, &ls->key)) != 0) return rc;
        if (rd_take(r, ':') != 0) return AM_ENC_TOK_E_MALFORMED;
        if (bb_equals(&ls->key, "version")) {
            rc = rd_require_string(r, &ls->text, "1.0");
        } else if (bb_equals(&ls->key, "truncation")) {
            rc = parse_truncation(ls, r);
        } else if (bb_equals(&ls->key, "padding")) {
            rc = rd_require_null(r); /* one sequence at a time: nothing is padded */
        } else if (bb_equals(&ls->key, "added_tokens")) {
            rc = ls->seen_added ? AM_ENC_TOK_E_MALFORMED : parse_added_tokens(ls, r);
            ls->seen_added = 1;
        } else if (bb_equals(&ls->key, "normalizer")) {
            rc = ls->seen_normalizer ? AM_ENC_TOK_E_MALFORMED : parse_normalizer(ls, r);
            ls->seen_normalizer = 1;
        } else if (bb_equals(&ls->key, "pre_tokenizer")) {
            rc = ls->seen_pre_tokenizer ? AM_ENC_TOK_E_MALFORMED : parse_pre_tokenizer(ls, r);
            ls->seen_pre_tokenizer = 1;
        } else if (bb_equals(&ls->key, "post_processor")) {
            rc = ls->seen_post_processor ? AM_ENC_TOK_E_MALFORMED : parse_post_processor(ls, r);
            ls->seen_post_processor = 1;
        } else if (bb_equals(&ls->key, "decoder")) {
            rc = rd_skip(r, 0); /* turns ids back into text; not used */
        } else if (bb_equals(&ls->key, "model")) {
            rc = ls->seen_model ? AM_ENC_TOK_E_MALFORMED : parse_model(ls, r);
            ls->seen_model = 1;
        } else {
            rc = AM_ENC_TOK_E_UNSUPPORTED;
        }
        if (rc != 0) return rc;
    }
    if (k < 0) return k;
    if (rd_peek(r) != -1) return AM_ENC_TOK_E_MALFORMED; /* text after the document */
    if (!ls->seen_normalizer || !ls->seen_pre_tokenizer || !ls->seen_post_processor || !ls->seen_model)
        return AM_ENC_TOK_E_MALFORMED;
    return 0;
}

static int build_merge_table(load_state *ls) {
    am_enc_tokenizer *t = ls->t;
    uint32_t size = 1024;
    size_t rank;
    while (size < ls->n_merges * 2) size *= 2;
    t->merge_slots = (merge_slot *)calloc(size, sizeof(merge_slot));
    if (!t->merge_slots) return AM_ENC_TOK_E_OOM;
    t->merge_mask = size - 1;
    for (rank = 0; rank < ls->n_merges; rank++) {
        uint32_t a = ls->merges[rank * 3 + 0], b = ls->merges[rank * 3 + 1];
        uint32_t i = hash_pair(a, b) & t->merge_mask;
        /* A pair listed twice keeps its last entry, as the reference implementation does. */
        while (t->merge_slots[i].rank_plus1 && !(t->merge_slots[i].a == a && t->merge_slots[i].b == b))
            i = (i + 1) & t->merge_mask;
        t->merge_slots[i].a = a;
        t->merge_slots[i].b = b;
        t->merge_slots[i].rank_plus1 = (uint32_t)rank + 1;
        t->merge_slots[i].new_id = ls->merges[rank * 3 + 2];
    }
    return 0;
}

static int special_id(const load_state *ls, const char *name, int32_t *out) {
    int i;
    for (i = 0; i < ls->n_specials; i++) {
        if (strcmp(ls->specials[i].name, name) == 0) {
            if (ls->specials[i].id < 0 || (unsigned long)ls->specials[i].id >= TOK_MAX_IDS)
                return AM_ENC_TOK_E_MALFORMED;
            *out = (int32_t)ls->specials[i].id;
            return 0;
        }
    }
    return AM_ENC_TOK_E_MALFORMED;
}

/* Give added tokens that the vocabulary does not list a text entry, and note
 * the bytes added tokens start with. */
static int finish_added_tokens(am_enc_tokenizer *t) {
    uint32_t i;
    for (i = 0; i < t->n_added; i++) {
        const added_token *a = &t->added[i];
        token *tok = &t->tok[a->id];
        if (tok->kind == TOKEN_UNKNOWN) {
            tok->off = a->off;
            tok->len = a->len;
            tok->kind = TOKEN_TEXT;
        }
        t->added_first[a->normalized ? 1 : 0][t->bytes[a->off]] = 1;
    }
    return 0;
}

int am_enc_tokenizer_load(const char *json, size_t len, am_enc_tokenizer **out) {
    load_state ls;
    reader r;
    am_enc_tokenizer *t;
    int rc;

    if (!json || !out) return AM_ENC_TOK_E_MALFORMED;
    *out = NULL;
    t = (am_enc_tokenizer *)calloc(1, sizeof(*t));
    if (!t) return AM_ENC_TOK_E_OOM;
    memset(&ls, 0, sizeof ls);
    ls.t = t;
    byte_alphabet_inverse(ls.inverse);
    r.p = json;
    r.end = json + len;

    rc = parse_root(&ls, &r);
    if (rc == 0) rc = build_merge_table(&ls);
    if (rc == 0) rc = special_id(&ls, ls.cls_name, &t->cls_id);
    if (rc == 0) rc = special_id(&ls, ls.sep_name, &t->sep_id);
    if (rc == 0) rc = tok_reserve_id(t, t->cls_id);
    if (rc == 0) rc = tok_reserve_id(t, t->sep_id);
    if (rc == 0) rc = finish_added_tokens(t);

    free(ls.key.b);
    free(ls.text.b);
    free(ls.raw.b);
    free(ls.joined.b);
    free(ls.merges);
    if (rc != 0) {
        am_enc_tokenizer_free(t);
        return rc;
    }
    *out = t;
    return 0;
}

void am_enc_tokenizer_free(am_enc_tokenizer *t) {
    if (!t) return;
    free(t->tok);
    free(t->bytes);
    free(t->vocab_slots);
    free(t->merge_slots);
    free(t->added);
    free(t);
}

int32_t am_enc_tokenizer_cls(const am_enc_tokenizer *t) { return t->cls_id; }
int32_t am_enc_tokenizer_sep(const am_enc_tokenizer *t) { return t->sep_id; }
uint32_t am_enc_tokenizer_id_count(const am_enc_tokenizer *t) { return t->n_tok; }
uint32_t am_enc_tokenizer_max_length(const am_enc_tokenizer *t) { return t->max_length; }

int am_enc_tokenizer_token_bytes(const am_enc_tokenizer *t, int32_t id, const uint8_t **bytes) {
    const token *tok;
    if (!t || !bytes || id < 0 || (uint32_t)id >= t->n_tok) return -1;
    tok = &t->tok[id];
    if (tok->kind == TOKEN_UNKNOWN) return -1;
    *bytes = t->bytes + tok->off;
    return (int)tok->len;
}

/* ---- encoding ---- */

typedef struct heap_item {
    uint32_t rank, pos, new_id;
} heap_item;

typedef struct encode_state {
    const am_enc_tokenizer *t;
    am_enc_ids *out;
    /* one word's symbols, as a doubly linked list over array positions */
    uint32_t *sym;
    int32_t *prev, *next;
    uint8_t *alive;
    size_t sym_cap;
    heap_item *heap;
    size_t heap_n, heap_cap;
} encode_state;

static void encode_state_free(encode_state *st) {
    free(st->sym);
    free(st->prev);
    free(st->next);
    free(st->alive);
    free(st->heap);
}

static int word_reserve(encode_state *st, size_t n) {
    if (n > st->sym_cap) {
        size_t cap = st->sym_cap ? st->sym_cap : 64;
        uint32_t *sym;
        int32_t *prev, *next;
        uint8_t *alive;
        while (cap < n) cap *= 2;
        sym = (uint32_t *)realloc(st->sym, cap * sizeof(uint32_t));
        if (sym) st->sym = sym;
        prev = (int32_t *)realloc(st->prev, cap * sizeof(int32_t));
        if (prev) st->prev = prev;
        next = (int32_t *)realloc(st->next, cap * sizeof(int32_t));
        if (next) st->next = next;
        alive = (uint8_t *)realloc(st->alive, cap);
        if (alive) st->alive = alive;
        if (!sym || !prev || !next || !alive) return AM_ENC_TOK_E_OOM;
        st->sym_cap = cap;
    }
    /* Each position is queued once at the start and at most twice per merge. */
    if (n * 3 + 4 > st->heap_cap) {
        size_t cap = n * 3 + 4;
        heap_item *heap = (heap_item *)realloc(st->heap, cap * sizeof(heap_item));
        if (!heap) return AM_ENC_TOK_E_OOM;
        st->heap = heap;
        st->heap_cap = cap;
    }
    return 0;
}

/* Lowest rank first; among equal ranks the leftmost position. */
static int heap_before(const heap_item *a, const heap_item *b) {
    if (a->rank != b->rank) return a->rank < b->rank;
    return a->pos < b->pos;
}

static void heap_push(encode_state *st, heap_item item) {
    size_t i = st->heap_n++;
    while (i > 0) {
        size_t parent = (i - 1) / 2;
        if (!heap_before(&item, &st->heap[parent])) break;
        st->heap[i] = st->heap[parent];
        i = parent;
    }
    st->heap[i] = item;
}

static heap_item heap_pop(encode_state *st) {
    heap_item top = st->heap[0];
    heap_item last = st->heap[--st->heap_n];
    size_t i = 0;
    for (;;) {
        size_t child = i * 2 + 1;
        if (child >= st->heap_n) break;
        if (child + 1 < st->heap_n && heap_before(&st->heap[child + 1], &st->heap[child])) child++;
        if (!heap_before(&st->heap[child], &last)) break;
        st->heap[i] = st->heap[child];
        i = child;
    }
    if (st->heap_n) st->heap[i] = last;
    return top;
}

static void queue_pair(encode_state *st, size_t pos, size_t right) {
    const merge_slot *m = merge_find(st->t, st->sym[pos], st->sym[right]);
    if (m) {
        heap_item item;
        item.rank = m->rank_plus1 - 1;
        item.pos = (uint32_t)pos;
        item.new_id = m->new_id;
        heap_push(st, item);
    }
}

/* BPE over one word: start from its bytes and repeatedly apply the merge of
 * lowest rank (leftmost first) until no listed pair is adjacent. */
static int encode_word(encode_state *st, const uint8_t *bytes, size_t n) {
    size_t i;
    int rc;
    if (n > (size_t)INT32_MAX / 4) return AM_ENC_TOK_E_TEXT;
    if ((rc = word_reserve(st, n)) != 0) return rc;
    for (i = 0; i < n; i++) {
        int32_t id = st->t->byte_id[bytes[i]];
        if (id < 0) return AM_ENC_TOK_E_TEXT; /* a byte the vocabulary cannot represent */
        st->sym[i] = (uint32_t)id;
        st->prev[i] = (int32_t)i - 1;
        st->next[i] = i + 1 < n ? (int32_t)(i + 1) : -1;
        st->alive[i] = 1;
    }
    st->heap_n = 0;
    for (i = 0; i + 1 < n; i++) queue_pair(st, i, i + 1);

    while (st->heap_n) {
        heap_item top = heap_pop(st);
        size_t pos = top.pos;
        int32_t right, after;
        const merge_slot *m;
        if (!st->alive[pos]) continue;
        right = st->next[pos];
        if (right < 0) continue;
        /* The queue entry may be out of date: the pair must still merge to the same token. */
        m = merge_find(st->t, st->sym[pos], st->sym[right]);
        if (!m || m->new_id != top.new_id) continue;

        st->sym[pos] = top.new_id;
        st->alive[right] = 0;
        after = st->next[right];
        st->next[pos] = after;
        if (after >= 0) st->prev[after] = (int32_t)pos;

        if (st->prev[pos] >= 0) queue_pair(st, (size_t)st->prev[pos], pos);
        if (after >= 0) queue_pair(st, pos, (size_t)after);
    }

    for (i = 0; i < n; i++) {
        if (st->alive[i] && (rc = ids_push(st->out, (int32_t)st->sym[i])) != 0) return rc;
    }
    return 0;
}

enum { CLASS_SPACE, CLASS_LETTER, CLASS_NUMBER, CLASS_OTHER };

static int char_class(uint32_t cp) {
    if (am_uni_is_space(cp)) return CLASS_SPACE;
    if (am_uni_is_letter(cp)) return CLASS_LETTER;
    if (am_uni_is_number(cp)) return CLASS_NUMBER;
    return CLASS_OTHER;
}

/* End of the run of characters of one class starting at i. */
static size_t class_run_end(const uint8_t *s, size_t n, size_t i, int class) {
    while (i < n) {
        uint32_t cp;
        size_t width = am_utf8_decode(s, n, i, &cp);
        if (char_class(cp) != class) break;
        i += width;
    }
    return i;
}

/* End of the word starting at s[i], by the byte-level splitting pattern
 *   's|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+
 * whose alternatives are tried in this order. Every position starts a word. */
static size_t next_word_end(const uint8_t *s, size_t n, size_t i) {
    static const char *const contractions[] = {"'s", "'t", "'re", "'ve", "'m", "'ll", "'d"};
    uint32_t cp;
    size_t k, body, end, last;
    int class;

    if (s[i] == '\'') {
        for (k = 0; k < sizeof contractions / sizeof contractions[0]; k++) {
            size_t len = strlen(contractions[k]);
            if (n - i >= len && memcmp(s + i, contractions[k], len) == 0) return i + len;
        }
    }

    /* Letters, numbers or other characters, with one optional leading space. */
    body = (s[i] == ' ' && i + 1 < n) ? i + 1 : i;
    am_utf8_decode(s, n, body, &cp);
    class = char_class(cp);
    if (class != CLASS_SPACE) return class_run_end(s, n, body, class);

    /* Whitespace. A run followed by more text gives up its last character,
     * which then leads the next word; a run of one, or one that ends the
     * text, is taken whole. */
    end = i;
    last = i;
    while (end < n) {
        size_t width = am_utf8_decode(s, n, end, &cp);
        if (!am_uni_is_space(cp)) break;
        last = end;
        end += width;
    }
    if (end == n) return end;
    return last > i ? last : end;
}

static int encode_words(encode_state *st, const uint8_t *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        size_t end = next_word_end(s, n, i);
        int rc = encode_word(st, s + i, end - i);
        if (rc != 0) return rc;
        i = end;
    }
    return 0;
}

/* Longest added token of the given kind that starts at s[i], or NULL. */
static const added_token *match_added(const am_enc_tokenizer *t, int normalized, const uint8_t *s,
                                      size_t n, size_t i) {
    const added_token *best = NULL;
    uint32_t k;
    if (!t->added_first[normalized][s[i]]) return NULL;
    for (k = 0; k < t->n_added; k++) {
        const added_token *a = &t->added[k];
        if ((a->normalized ? 1 : 0) != normalized) continue;
        if (a->len > n - i || (best && a->len <= best->len)) continue;
        if (memcmp(s + i, t->bytes + a->off, a->len) == 0) best = a;
    }
    return best;
}

/* Start of the whitespace run that ends at `end`, never below `floor`. */
static size_t space_run_start(const uint8_t *s, size_t floor, size_t end) {
    size_t i = end;
    while (i > floor) {
        size_t j = i - 1;
        uint32_t cp;
        while (j > floor && (s[j] & 0xC0) == 0x80) j--;
        am_utf8_decode(s, end, j, &cp);
        if (!am_uni_is_space(cp)) break;
        i = j;
    }
    return i;
}

static size_t space_run_end(const uint8_t *s, size_t n, size_t start) {
    size_t i = start;
    while (i < n) {
        uint32_t cp;
        size_t width = am_utf8_decode(s, n, i, &cp);
        if (!am_uni_is_space(cp)) break;
        i += width;
    }
    return i;
}

static int encode_between_added(encode_state *st, int normalized, const uint8_t *s, size_t n);

/* Text with the first kind of added token already removed: normalise it,
 * then remove the second kind. */
static int encode_normalized(encode_state *st, const uint8_t *s, size_t n) {
    uint8_t *nfc = NULL;
    size_t nfc_len = 0;
    int rc;
    if (am_uni_nfc(s, n, &nfc, &nfc_len) != 0) return AM_ENC_TOK_E_OOM;
    rc = nfc ? encode_between_added(st, 1, nfc, nfc_len) : encode_between_added(st, 1, s, n);
    free(nfc);
    return rc;
}

/* Cut the added tokens of one kind out of s (leftmost, then longest) and
 * encode the text between them. */
static int encode_between_added(encode_state *st, int normalized, const uint8_t *s, size_t n) {
    size_t i = 0, piece = 0;
    int rc;
    while (i < n) {
        const added_token *a = match_added(st->t, normalized, s, n, i);
        size_t start, stop;
        if (!a) {
            i++;
            continue;
        }
        start = a->lstrip ? space_run_start(s, piece, i) : i;
        stop = i + a->len;
        if (a->rstrip) stop = space_run_end(s, n, stop);
        if (piece < start) {
            rc = normalized ? encode_words(st, s + piece, start - piece)
                            : encode_normalized(st, s + piece, start - piece);
            if (rc != 0) return rc;
        }
        if ((rc = ids_push(st->out, a->id)) != 0) return rc;
        piece = stop;
        i = stop;
    }
    if (piece < n) {
        return normalized ? encode_words(st, s + piece, n - piece)
                          : encode_normalized(st, s + piece, n - piece);
    }
    return 0;
}

int am_enc_tokenizer_encode(const am_enc_tokenizer *t, const uint8_t *text, size_t len, am_enc_ids *out) {
    encode_state st;
    int rc;
    if (!t || !out || (!text && len)) return AM_ENC_TOK_E_MALFORMED;
    if (len == 0) return 0;
    if (!am_utf8_valid(text, len)) return AM_ENC_TOK_E_TEXT;
    memset(&st, 0, sizeof st);
    st.t = t;
    st.out = out;
    rc = encode_between_added(&st, 0, text, len);
    encode_state_free(&st);
    return rc;
}
