/* enc_unicode.c — UTF-8, character classes and NFC for the tokenizer.
 * All character data comes from enc_unicode_tables.h (generated from the
 * Unicode Character Database); Hangul syllables are handled by arithmetic,
 * as the Unicode standard specifies. */
#include "enc_unicode.h"
#include "enc_unicode_tables.h"

#include <stdlib.h>
#include <string.h>

/* ---- UTF-8 ---- */

static int is_continuation(uint8_t c) { return (c & 0xC0) == 0x80; }

int am_utf8_valid(const uint8_t *s, size_t n) {
    size_t i = 0;
    while (i < n) {
        uint8_t c = s[i];
        if (c < 0x80) {
            i += 1;
        } else if (c >= 0xC2 && c <= 0xDF) {
            if (n - i < 2 || !is_continuation(s[i + 1])) return 0;
            i += 2;
        } else if (c >= 0xE0 && c <= 0xEF) {
            if (n - i < 3 || !is_continuation(s[i + 1]) || !is_continuation(s[i + 2])) return 0;
            if (c == 0xE0 && s[i + 1] < 0xA0) return 0; /* overlong */
            if (c == 0xED && s[i + 1] > 0x9F) return 0; /* surrogate */
            i += 3;
        } else if (c >= 0xF0 && c <= 0xF4) {
            if (n - i < 4 || !is_continuation(s[i + 1]) || !is_continuation(s[i + 2]) ||
                !is_continuation(s[i + 3]))
                return 0;
            if (c == 0xF0 && s[i + 1] < 0x90) return 0; /* overlong */
            if (c == 0xF4 && s[i + 1] > 0x8F) return 0; /* above U+10FFFF */
            i += 4;
        } else {
            return 0;
        }
    }
    return 1;
}

size_t am_utf8_decode(const uint8_t *s, size_t n, size_t i, uint32_t *cp) {
    uint8_t c = s[i];
    (void)n;
    if (c < 0x80) {
        *cp = c;
        return 1;
    }
    if (c < 0xE0) {
        *cp = ((uint32_t)(c & 0x1F) << 6) | (uint32_t)(s[i + 1] & 0x3F);
        return 2;
    }
    if (c < 0xF0) {
        *cp = ((uint32_t)(c & 0x0F) << 12) | ((uint32_t)(s[i + 1] & 0x3F) << 6) |
              (uint32_t)(s[i + 2] & 0x3F);
        return 3;
    }
    *cp = ((uint32_t)(c & 0x07) << 18) | ((uint32_t)(s[i + 1] & 0x3F) << 12) |
          ((uint32_t)(s[i + 2] & 0x3F) << 6) | (uint32_t)(s[i + 3] & 0x3F);
    return 4;
}

size_t am_utf8_encode(uint32_t cp, uint8_t out[4]) {
    if (cp < 0x80) {
        out[0] = (uint8_t)cp;
        return 1;
    }
    if (cp < 0x800) {
        out[0] = (uint8_t)(0xC0 | (cp >> 6));
        out[1] = (uint8_t)(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = (uint8_t)(0xE0 | (cp >> 12));
        out[1] = (uint8_t)(0x80 | ((cp >> 6) & 0x3F));
        out[2] = (uint8_t)(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = (uint8_t)(0xF0 | (cp >> 18));
    out[1] = (uint8_t)(0x80 | ((cp >> 12) & 0x3F));
    out[2] = (uint8_t)(0x80 | ((cp >> 6) & 0x3F));
    out[3] = (uint8_t)(0x80 | (cp & 0x3F));
    return 4;
}

/* ---- character classes ---- */

static int in_ranges(const uint32_t (*ranges)[2], size_t count, uint32_t cp) {
    size_t lo = 0, hi = count;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid][0]) hi = mid;
        else if (cp > ranges[mid][1]) lo = mid + 1;
        else return 1;
    }
    return 0;
}

int am_uni_is_letter(uint32_t cp) {
    if (cp < 0x80) return (cp >= 'a' && cp <= 'z') || (cp >= 'A' && cp <= 'Z');
    return in_ranges(AM_UNI_LETTER, AM_UNI_LETTER_COUNT, cp);
}

int am_uni_is_number(uint32_t cp) {
    if (cp < 0x80) return cp >= '0' && cp <= '9';
    return in_ranges(AM_UNI_NUMBER, AM_UNI_NUMBER_COUNT, cp);
}

int am_uni_is_space(uint32_t cp) {
    if (cp < 0x80) return cp == ' ' || (cp >= 0x09 && cp <= 0x0D);
    if (cp == 0x85) return 1;
    return in_ranges(AM_UNI_SEPARATOR, AM_UNI_SEPARATOR_COUNT, cp);
}

/* ---- NFC ---- */

#define HANGUL_S_BASE 0xAC00u
#define HANGUL_L_BASE 0x1100u
#define HANGUL_V_BASE 0x1161u
#define HANGUL_T_BASE 0x11A7u
#define HANGUL_L_COUNT 19u
#define HANGUL_V_COUNT 21u
#define HANGUL_T_COUNT 28u
#define HANGUL_N_COUNT (HANGUL_V_COUNT * HANGUL_T_COUNT)
#define HANGUL_S_COUNT (HANGUL_L_COUNT * HANGUL_N_COUNT)

/* Deepest chain of canonical decompositions that is followed. The longest
 * chain in Unicode is far shorter; the limit only bounds a damaged table. */
#define DECOMPOSE_MAX_DEPTH 8

static int combining_class(uint32_t cp) {
    size_t lo = 0, hi = AM_UNI_CCC_COUNT;
    if (cp < 0x300) return 0;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (cp < AM_UNI_CCC[mid].lo) hi = mid;
        else if (cp > AM_UNI_CCC[mid].hi) lo = mid + 1;
        else return AM_UNI_CCC[mid].ccc;
    }
    return 0;
}

static const am_uni_decomp *find_decomposition(uint32_t cp) {
    size_t lo = 0, hi = AM_UNI_DECOMP_COUNT;
    if (cp < 0xC0) return NULL;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (cp < AM_UNI_DECOMP[mid].cp) hi = mid;
        else if (cp > AM_UNI_DECOMP[mid].cp) lo = mid + 1;
        else return &AM_UNI_DECOMP[mid];
    }
    return NULL;
}

/* The character first + second recombine into, or 0 when they do not combine. */
static uint32_t compose_pair(uint32_t first, uint32_t second) {
    size_t lo = 0, hi = AM_UNI_COMPOSE_COUNT;
    if (first >= HANGUL_L_BASE && first < HANGUL_L_BASE + HANGUL_L_COUNT &&
        second >= HANGUL_V_BASE && second < HANGUL_V_BASE + HANGUL_V_COUNT) {
        return HANGUL_S_BASE +
               ((first - HANGUL_L_BASE) * HANGUL_V_COUNT + (second - HANGUL_V_BASE)) * HANGUL_T_COUNT;
    }
    if (first >= HANGUL_S_BASE && first < HANGUL_S_BASE + HANGUL_S_COUNT &&
        (first - HANGUL_S_BASE) % HANGUL_T_COUNT == 0 &&
        second > HANGUL_T_BASE && second < HANGUL_T_BASE + HANGUL_T_COUNT) {
        return first + (second - HANGUL_T_BASE);
    }
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        const am_uni_composite *c = &AM_UNI_COMPOSE[mid];
        if (first < c->first || (first == c->first && second < c->second)) hi = mid;
        else if (first > c->first || second > c->second) lo = mid + 1;
        else return c->composed;
    }
    return 0;
}

typedef struct cp_buffer {
    uint32_t *v;
    size_t n, cap;
} cp_buffer;

static int cp_push(cp_buffer *b, uint32_t cp) {
    if (b->n == b->cap) {
        size_t cap = b->cap ? b->cap * 2 : 256;
        uint32_t *v = (uint32_t *)realloc(b->v, cap * sizeof(uint32_t));
        if (!v) return -1;
        b->v = v;
        b->cap = cap;
    }
    b->v[b->n++] = cp;
    return 0;
}

/* Append the full canonical decomposition of cp. */
static int decompose(cp_buffer *b, uint32_t cp, int depth) {
    const am_uni_decomp *d;
    if (cp >= HANGUL_S_BASE && cp < HANGUL_S_BASE + HANGUL_S_COUNT) {
        uint32_t s = cp - HANGUL_S_BASE;
        uint32_t t = HANGUL_T_BASE + s % HANGUL_T_COUNT;
        if (cp_push(b, HANGUL_L_BASE + s / HANGUL_N_COUNT) != 0) return -1;
        if (cp_push(b, HANGUL_V_BASE + (s % HANGUL_N_COUNT) / HANGUL_T_COUNT) != 0) return -1;
        if (t != HANGUL_T_BASE) return cp_push(b, t);
        return 0;
    }
    d = depth < DECOMPOSE_MAX_DEPTH ? find_decomposition(cp) : NULL;
    if (!d) return cp_push(b, cp);
    if (decompose(b, d->first, depth + 1) != 0) return -1;
    if (d->second) return decompose(b, d->second, depth + 1);
    return 0;
}

/* Canonical ordering: within each run of combining marks, sort by combining
 * class, keeping the original order of marks of the same class. */
static void reorder_marks(uint32_t *v, size_t n) {
    size_t i = 0;
    while (i < n) {
        size_t j, k;
        if (combining_class(v[i]) == 0) {
            i++;
            continue;
        }
        j = i;
        while (j < n && combining_class(v[j]) != 0) j++;
        for (k = i + 1; k < j; k++) {
            uint32_t moved = v[k];
            int moved_class = combining_class(moved);
            size_t m = k;
            while (m > i && combining_class(v[m - 1]) > moved_class) {
                v[m] = v[m - 1];
                m--;
            }
            v[m] = moved;
        }
        i = j;
    }
}

/* Canonical composition in place; returns the new length. A character
 * combines with the last starter unless a mark of the same or a higher
 * class, or another starter, stands between them. */
static size_t compose_marks(uint32_t *v, size_t n) {
    size_t w = 0, r;
    size_t starter = 0;
    int have_starter = 0;
    int highest_class = -1;
    for (r = 0; r < n; r++) {
        uint32_t c = v[r];
        int class = combining_class(c);
        if (have_starter && class > highest_class) {
            uint32_t composed = compose_pair(v[starter], c);
            if (composed) {
                v[starter] = composed;
                continue;
            }
        }
        v[w] = c;
        if (class) {
            if (class > highest_class) highest_class = class;
        } else {
            starter = w;
            have_starter = 1;
            highest_class = -1;
        }
        w++;
    }
    return w;
}

int am_uni_nfc(const uint8_t *s, size_t n, uint8_t **out, size_t *out_len) {
    cp_buffer b = {0};
    uint8_t *bytes;
    size_t i, len = 0;

    *out = NULL;
    *out_len = 0;

    /* Characters below U+0300 are never changed by NFC and never combine
     * with each other; their UTF-8 uses no byte of 0xCC or above. */
    for (i = 0; i < n; i++) {
        if (s[i] >= 0xCC) break;
    }
    if (i == n) return 0;

    for (i = 0; i < n;) {
        uint32_t cp;
        i += am_utf8_decode(s, n, i, &cp);
        if (decompose(&b, cp, 0) != 0) {
            free(b.v);
            return -1;
        }
    }
    reorder_marks(b.v, b.n);
    b.n = compose_marks(b.v, b.n);

    bytes = (uint8_t *)malloc(b.n * 4 + 1);
    if (!bytes) {
        free(b.v);
        return -1;
    }
    for (i = 0; i < b.n; i++) len += am_utf8_encode(b.v[i], bytes + len);
    free(b.v);

    if (len == n && memcmp(bytes, s, n) == 0) {
        free(bytes);
        return 0;
    }
    *out = bytes;
    *out_len = len;
    return 0;
}
