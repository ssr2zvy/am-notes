/* json.c — fail-closed JSON tokenizer + structural walk. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "json.h"

#include <ctype.h>
#include <errno.h>
#include <float.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

/* The exact decimal conversion below relies on IEEE double arithmetic without excess precision. */
#if !defined(FLT_EVAL_METHOD) || FLT_EVAL_METHOD != 0
#error "json.c requires FLT_EVAL_METHOD == 0 (x86_64 SSE2 double arithmetic)"
#endif

static int is_ws(char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r'; }

static int push_tok(am_json_doc *d, am_json_type t, const char *s, size_t n, int depth, int parent) {
    am_json_tok *tok;
    if (d->n_toks >= AM_JSON_MAX_TOKENS) {
        d->err = 1; d->err_msg = "token overflow";
        return -1;
    }
    tok = &d->toks[d->n_toks];
    tok->type = t;
    tok->start = s;
    tok->len = n;
    tok->depth = depth;
    tok->parent = parent;
    return d->n_toks++;
}

static int parse_string(am_json_doc *d, const char **pp, const char *end, int depth, int parent) {
    const char *p = *pp;
    const char *s;
    if (p >= end || *p != '"') { d->err = 1; d->err_msg = "string expected"; return -1; }
    p++; s = p;
    while (p < end) {
        unsigned char c = (unsigned char)*p;
        if (c == '"') {
            int ti = push_tok(d, AM_JSON_STRING, s, (size_t)(p - s), depth, parent);
            *pp = p + 1;
            return ti;
        }
        if (c < 0x20) { d->err = 1; d->err_msg = "control in string"; return -1; }
        if (c == '\\') {
            p++;
            if (p >= end) { d->err = 1; d->err_msg = "bad escape"; return -1; }
            switch (*p) {
            case '"': case '\\': case '/': case 'b': case 'f': case 'n': case 'r': case 't':
                break;
            case 'u':
                if (p + 4 >= end) { d->err = 1; d->err_msg = "bad unicode escape"; return -1; }
                {
                    int k;
                    for (k = 1; k <= 4; k++) {
                        char h = p[k];
                        if (!isxdigit((unsigned char)h)) { d->err = 1; d->err_msg = "bad unicode escape"; return -1; }
                    }
                    p += 4;
                }
                break;
            default:
                d->err = 1; d->err_msg = "bad escape"; return -1;
            }
        }
        p++;
    }
    d->err = 1; d->err_msg = "unterminated string";
    return -1;
}

static int parse_number(am_json_doc *d, const char **pp, const char *end, int depth, int parent) {
    const char *p = *pp;
    const char *s = p;
    if (p < end && (*p == '-')) p++;
    if (p >= end || !isdigit((unsigned char)*p)) { d->err = 1; d->err_msg = "bad number"; return -1; }
    if (*p == '0') {
        p++;
        if (p < end && isdigit((unsigned char)*p)) { d->err = 1; d->err_msg = "leading zero"; return -1; }
    } else {
        while (p < end && isdigit((unsigned char)*p)) p++;
    }
    if (p < end && *p == '.') {
        p++;
        if (p >= end || !isdigit((unsigned char)*p)) { d->err = 1; d->err_msg = "bad fraction"; return -1; }
        while (p < end && isdigit((unsigned char)*p)) p++;
    }
    if (p < end && (*p == 'e' || *p == 'E')) {
        p++;
        if (p < end && (*p == '+' || *p == '-')) p++;
        if (p >= end || !isdigit((unsigned char)*p)) { d->err = 1; d->err_msg = "bad exponent"; return -1; }
        while (p < end && isdigit((unsigned char)*p)) p++;
    }
    {
        int ti = push_tok(d, AM_JSON_NUMBER, s, (size_t)(p - s), depth, parent);
        *pp = p;
        return ti;
    }
}

static int parse_value(am_json_doc *d, const char **pp, const char *end, int depth, int parent);

static int parse_object(am_json_doc *d, const char **pp, const char *end, int depth, int parent) {
    const char *p = *pp;
    int oi, need_comma = 0;
    if (depth >= AM_JSON_MAX_DEPTH) { d->err = 1; d->err_msg = "depth"; return -1; }
    if (p >= end || *p != '{') { d->err = 1; d->err_msg = "object"; return -1; }
    oi = push_tok(d, AM_JSON_OBJECT_BEGIN, p, 1, depth, parent);
    if (oi < 0) return -1;
    p++;
    for (;;) {
        while (p < end && is_ws(*p)) p++;
        if (p >= end) { d->err = 1; d->err_msg = "unclosed object"; return -1; }
        if (*p == '}') {
            if (push_tok(d, AM_JSON_OBJECT_END, p, 1, depth, oi) < 0) return -1;
            *pp = p + 1;
            return oi;
        }
        if (need_comma) {
            if (*p != ',') { d->err = 1; d->err_msg = "object comma"; return -1; }
            if (push_tok(d, AM_JSON_COMMA, p, 1, depth, oi) < 0) return -1;
            p++;
            while (p < end && is_ws(*p)) p++;
            if (p >= end || *p == '}') { d->err = 1; d->err_msg = "trailing comma"; return -1; }
        }
        if (*p != '"') { d->err = 1; d->err_msg = "object key"; return -1; }
        if (parse_string(d, &p, end, depth + 1, oi) < 0) return -1;
        while (p < end && is_ws(*p)) p++;
        if (p >= end || *p != ':') { d->err = 1; d->err_msg = "colon"; return -1; }
        if (push_tok(d, AM_JSON_COLON, p, 1, depth + 1, oi) < 0) return -1;
        p++;
        while (p < end && is_ws(*p)) p++;
        if (parse_value(d, &p, end, depth + 1, oi) < 0) return -1;
        need_comma = 1;
    }
}

static int parse_array(am_json_doc *d, const char **pp, const char *end, int depth, int parent) {
    const char *p = *pp;
    int ai, need_comma = 0;
    if (depth >= AM_JSON_MAX_DEPTH) { d->err = 1; d->err_msg = "depth"; return -1; }
    if (p >= end || *p != '[') { d->err = 1; d->err_msg = "array"; return -1; }
    ai = push_tok(d, AM_JSON_ARRAY_BEGIN, p, 1, depth, parent);
    if (ai < 0) return -1;
    p++;
    for (;;) {
        while (p < end && is_ws(*p)) p++;
        if (p >= end) { d->err = 1; d->err_msg = "unclosed array"; return -1; }
        if (*p == ']') {
            if (push_tok(d, AM_JSON_ARRAY_END, p, 1, depth, ai) < 0) return -1;
            *pp = p + 1;
            return ai;
        }
        if (need_comma) {
            if (*p != ',') { d->err = 1; d->err_msg = "array comma"; return -1; }
            if (push_tok(d, AM_JSON_COMMA, p, 1, depth, ai) < 0) return -1;
            p++;
            while (p < end && is_ws(*p)) p++;
            if (p >= end || *p == ']') { d->err = 1; d->err_msg = "trailing comma"; return -1; }
        }
        if (parse_value(d, &p, end, depth + 1, ai) < 0) return -1;
        need_comma = 1;
    }
}

static int parse_value(am_json_doc *d, const char **pp, const char *end, int depth, int parent) {
    const char *p = *pp;
    while (p < end && is_ws(*p)) p++;
    if (p >= end) { d->err = 1; d->err_msg = "value eof"; return -1; }
    *pp = p;
    if (*p == '{') return parse_object(d, pp, end, depth, parent);
    if (*p == '[') return parse_array(d, pp, end, depth, parent);
    if (*p == '"') return parse_string(d, pp, end, depth, parent);
    if (*p == '-' || isdigit((unsigned char)*p)) return parse_number(d, pp, end, depth, parent);
    if (p + 4 <= end && strncmp(p, "true", 4) == 0) {
        int ti = push_tok(d, AM_JSON_TRUE, p, 4, depth, parent);
        *pp = p + 4; return ti;
    }
    if (p + 5 <= end && strncmp(p, "false", 5) == 0) {
        int ti = push_tok(d, AM_JSON_FALSE, p, 5, depth, parent);
        *pp = p + 5; return ti;
    }
    if (p + 4 <= end && strncmp(p, "null", 4) == 0) {
        int ti = push_tok(d, AM_JSON_NULL, p, 4, depth, parent);
        *pp = p + 4; return ti;
    }
    d->err = 1; d->err_msg = "value";
    return -1;
}

int am_json_parse(am_json_doc *doc, const char *src, size_t len) {
    const char *p, *end;
    memset(doc, 0, sizeof(*doc));
    if (!src) { doc->err = 1; doc->err_msg = "null src"; return -1; }
    if (len > (16u << 20)) { doc->err = 1; doc->err_msg = "too large"; return -1; }
    doc->src = src;
    doc->src_len = len;
    p = src;
    end = src + len;
    while (p < end && is_ws(*p)) p++;
    if (p >= end) { doc->err = 1; doc->err_msg = "empty"; return -1; }
    if (parse_value(doc, &p, end, 0, -1) < 0) return -1;
    while (p < end && is_ws(*p)) p++;
    if (p != end) { doc->err = 1; doc->err_msg = "trailing junk"; return -1; }
    return 0;
}

int am_json_root_object(const am_json_doc *doc) {
    if (!doc || doc->err || doc->n_toks < 1) return -1;
    if (doc->toks[0].type != AM_JSON_OBJECT_BEGIN || doc->toks[0].parent != -1) return -1;
    return 0;
}

static int skip_value(const am_json_doc *doc, int ti) {
    int cont;
    int depth;
    if (ti < 0 || ti >= doc->n_toks) return -1;
    if (doc->toks[ti].type != AM_JSON_OBJECT_BEGIN && doc->toks[ti].type != AM_JSON_ARRAY_BEGIN)
        return ti + 1;
    cont = ti;
    depth = doc->toks[ti].depth;
    ti++;
    while (ti < doc->n_toks) {
        if ((doc->toks[ti].type == AM_JSON_OBJECT_END || doc->toks[ti].type == AM_JSON_ARRAY_END) &&
            doc->toks[ti].parent == cont && doc->toks[ti].depth == depth)
            return ti + 1;
        ti++;
    }
    return -1;
}

/* Walk direct children of container begin token `cont`. */
static int each_child_start(const am_json_doc *doc, int cont, int *out_keys_or_vals, int max_out, int want_keys) {
    int n = 0;
    int ti;
    int depth;
    if (cont < 0 || cont >= doc->n_toks) return -1;
    if (doc->toks[cont].type != AM_JSON_OBJECT_BEGIN && doc->toks[cont].type != AM_JSON_ARRAY_BEGIN) return -1;
    depth = doc->toks[cont].depth;
    ti = cont + 1;
    while (ti < doc->n_toks) {
        if ((doc->toks[ti].type == AM_JSON_OBJECT_END || doc->toks[ti].type == AM_JSON_ARRAY_END) &&
            doc->toks[ti].depth == depth && doc->toks[ti].parent == cont)
            break;
        if (doc->toks[ti].parent != cont) {
            ti++;
            continue;
        }
        if (doc->toks[cont].type == AM_JSON_OBJECT_BEGIN) {
            /* pattern: STRING COLON value [COMMA] */
            if (doc->toks[ti].type == AM_JSON_STRING) {
                int key_i = ti;
                int colon_i = ti + 1;
                int val_i;
                if (colon_i >= doc->n_toks || doc->toks[colon_i].type != AM_JSON_COLON) return -1;
                val_i = colon_i + 1;
                if (val_i >= doc->n_toks) return -1;
                if (n < max_out) out_keys_or_vals[n] = want_keys ? key_i : val_i;
                n++;
                ti = skip_value(doc, val_i);
                if (ti < 0) return -1;
                if (ti < doc->n_toks && doc->toks[ti].type == AM_JSON_COMMA && doc->toks[ti].parent == cont)
                    ti++;
                continue;
            }
            if (doc->toks[ti].type == AM_JSON_COMMA) { ti++; continue; }
            return -1;
        } else {
            /* array values */
            if (doc->toks[ti].type == AM_JSON_COMMA) { ti++; continue; }
            if (n < max_out) out_keys_or_vals[n] = ti;
            n++;
            ti = skip_value(doc, ti);
            if (ti < 0) return -1;
            continue;
        }
    }
    return n;
}

int am_json_container_count(const am_json_doc *doc, int cont_tok) {
    int buf[AM_JSON_MAX_TOKENS];
    int n = each_child_start(doc, cont_tok, buf, AM_JSON_MAX_TOKENS, 0);
    return n;
}

int am_json_array_at(const am_json_doc *doc, int arr_tok, int i) {
    int buf[AM_JSON_MAX_TOKENS];
    int n = each_child_start(doc, arr_tok, buf, AM_JSON_MAX_TOKENS, 0);
    if (n < 0 || i < 0 || i >= n) return -1;
    return buf[i];
}

int am_json_object_get(const am_json_doc *doc, int obj_tok, const char *key) {
    int keys[AM_JSON_MAX_TOKENS];
    int vals[AM_JSON_MAX_TOKENS];
    int nk, nv, i;
    char tmp[AM_JSON_MAX_KEY];
    nk = each_child_start(doc, obj_tok, keys, AM_JSON_MAX_TOKENS, 1);
    nv = each_child_start(doc, obj_tok, vals, AM_JSON_MAX_TOKENS, 0);
    if (nk < 0 || nk != nv) return -1;
    for (i = 0; i < nk; i++) {
        if (am_json_string_copy(doc, keys[i], tmp, sizeof tmp) != 0) return -1;
        if (strcmp(tmp, key) == 0) return vals[i];
    }
    return -1;
}

int am_json_object_get_unique(const am_json_doc *doc, int obj_tok, const char *key) {
    int keys[AM_JSON_MAX_TOKENS];
    int vals[AM_JSON_MAX_TOKENS];
    int nk, nv, i, found = -1;
    char tmp[AM_JSON_MAX_KEY];
    nk = each_child_start(doc, obj_tok, keys, AM_JSON_MAX_TOKENS, 1);
    nv = each_child_start(doc, obj_tok, vals, AM_JSON_MAX_TOKENS, 0);
    if (nk < 0 || nk != nv) return -1;
    for (i = 0; i < nk; i++) {
        if (am_json_string_copy(doc, keys[i], tmp, sizeof tmp) != 0) return -1;
        if (strcmp(tmp, key) == 0) {
            if (found >= 0) return -1; /* duplicate */
            found = vals[i];
        }
    }
    return found;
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

static int utf8_encode(unsigned cp, char *dst, size_t dst_sz, size_t *i) {
    if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return -1;
    if (cp <= 0x7F) {
        if (*i + 1 >= dst_sz) return -1;
        dst[(*i)++] = (char)cp;
    } else if (cp <= 0x7FF) {
        if (*i + 2 >= dst_sz) return -1;
        dst[(*i)++] = (char)(0xC0 | (cp >> 6));
        dst[(*i)++] = (char)(0x80 | (cp & 0x3F));
    } else if (cp <= 0xFFFF) {
        if (*i + 3 >= dst_sz) return -1;
        dst[(*i)++] = (char)(0xE0 | (cp >> 12));
        dst[(*i)++] = (char)(0x80 | ((cp >> 6) & 0x3F));
        dst[(*i)++] = (char)(0x80 | (cp & 0x3F));
    } else {
        if (*i + 4 >= dst_sz) return -1;
        dst[(*i)++] = (char)(0xF0 | (cp >> 18));
        dst[(*i)++] = (char)(0x80 | ((cp >> 12) & 0x3F));
        dst[(*i)++] = (char)(0x80 | ((cp >> 6) & 0x3F));
        dst[(*i)++] = (char)(0x80 | (cp & 0x3F));
    }
    return 0;
}

int am_json_string_copy(const am_json_doc *doc, int tok, char *dst, size_t dst_sz) {
    const char *p, *end;
    size_t i = 0;
    if (!doc || tok < 0 || tok >= doc->n_toks || doc->toks[tok].type != AM_JSON_STRING) return -1;
    if (!dst || dst_sz == 0) return -1;
    p = doc->toks[tok].start;
    end = p + doc->toks[tok].len;
    while (p < end) {
        if (*p == '\0') return -1;
        if (*p == '\\') {
            p++;
            if (p >= end) return -1;
            switch (*p) {
            case '"': case '\\': case '/':
                if (i + 1 >= dst_sz) return -1;
                dst[i++] = *p;
                p++;
                break;
            case 'b': if (i + 1 >= dst_sz) return -1; dst[i++] = '\b'; p++; break;
            case 'f': if (i + 1 >= dst_sz) return -1; dst[i++] = '\f'; p++; break;
            case 'n': if (i + 1 >= dst_sz) return -1; dst[i++] = '\n'; p++; break;
            case 'r': if (i + 1 >= dst_sz) return -1; dst[i++] = '\r'; p++; break;
            case 't': if (i + 1 >= dst_sz) return -1; dst[i++] = '\t'; p++; break;
            case 'u': {
                unsigned cu = 0, cp = 0;
                if (p + 4 >= end) return -1;
                if (hex4(p + 1, &cu) != 0) return -1;
                p += 5;
                if (cu >= 0xD800 && cu <= 0xDBFF) {
                    unsigned cu2 = 0;
                    if (p + 5 >= end || p[0] != '\\' || p[1] != 'u') return -1;
                    if (hex4(p + 2, &cu2) != 0) return -1;
                    if (cu2 < 0xDC00 || cu2 > 0xDFFF) return -1;
                    cp = 0x10000 + (((cu - 0xD800) << 10) | (cu2 - 0xDC00));
                    p += 6;
                } else if (cu >= 0xDC00 && cu <= 0xDFFF) {
                    return -1; /* lone trail surrogate */
                } else {
                    cp = cu;
                }
                if (utf8_encode(cp, dst, dst_sz, &i) != 0) return -1;
                break;
            }
            default: return -1;
            }
            continue;
        }
        if (i + 1 >= dst_sz) return -1;
        dst[i++] = *p++;
    }
    dst[i] = 0;
    return 0;
}

int am_json_number_long(const am_json_doc *doc, int tok, long *out) {
    char buf[64];
    char *end = NULL;
    long v;
    size_t n;
    if (!doc || !out || tok < 0 || tok >= doc->n_toks || doc->toks[tok].type != AM_JSON_NUMBER) return -1;
    n = doc->toks[tok].len;
    if (n >= sizeof buf) return -1;
    memcpy(buf, doc->toks[tok].start, n);
    buf[n] = 0;
    errno = 0;
    v = strtol(buf, &end, 10);
    if (end == buf || *end != '\0') return -1;
    if (errno == ERANGE) return -1;
    *out = v;
    return 0;
}

/* Decimal number token -> double WITHOUT the libc float parser.
 *
 * Why: every binary is statically linked against musl 1.2.5 (bundled with Zig 0.14.1), whose
 * strtod/strtof/scanf share decfloat() in floatscan.c. musl commit dd856098 (2026-09-22, in no
 * release yet) fixes an out-of-bounds store one word below the mantissa buffer on x86_64 for long
 * mantissas (e.g. "710542735760100185871124267578125e-33"). The doubles we read are the model
 * settings in manifest.json and the publisher's config.json (norm_eps, the RoPE thetas), each a
 * few significant digits. Those files are not hash-pinned, so they must not reach strtod.
 *
 * How (Clinger's fast path): accept at most AM_JSON_DOUBLE_MAX_DIGITS significant decimal digits
 * (leading and trailing zeros are not counted) and a final decimal exponent e with |e| <= 22.
 * Then the integer mantissa m < 10^15 < 2^53 and 10^|e| <= 10^22 are both exact doubles, so the
 * single IEEE multiplication m * 10^e or division m / 10^-e is correctly rounded, i.e. identical to
 * a correct strtod. Every other number (more digits, larger/smaller magnitude) is rejected; callers
 * treat that as an invalid package. The token grammar was already validated by parse_number(). */
#define AM_JSON_DOUBLE_MAX_DIGITS 15
#define AM_JSON_DOUBLE_MAX_EXP10 22

static const double am_json_pow10[AM_JSON_DOUBLE_MAX_EXP10 + 1] = {
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

static int am_json_decimal_to_double(const char *p, size_t n, double *out) {
    const char *end = p + n;
    uint64_t mant = 0;      /* significant digits, without leading/trailing zeros */
    int sig = 0;            /* number of digits in mant */
    long pending_zeros = 0; /* zeros seen after the last nonzero digit, not yet in mant */
    long dec_exp = 0;       /* value = mant * 10^dec_exp */
    long frac_digits = 0;
    int neg = 0, in_frac = 0;
    double v;

    if (p < end && *p == '-') { neg = 1; p++; }
    if (p >= end || !isdigit((unsigned char)*p)) return -1;
    for (; p < end; p++) {
        unsigned char c = (unsigned char)*p;
        if (c == '.') {
            if (in_frac) return -1;
            in_frac = 1;
            continue;
        }
        if (c == 'e' || c == 'E') break;
        if (!isdigit(c)) return -1;
        if (in_frac) frac_digits++;
        if (c == '0') {
            if (sig > 0) pending_zeros++; /* leading zeros are simply dropped */
            continue;
        }
        if (sig + pending_zeros + 1 > AM_JSON_DOUBLE_MAX_DIGITS) return -1;
        while (pending_zeros > 0) { mant *= 10u; sig++; pending_zeros--; }
        mant = mant * 10u + (uint64_t)(c - '0');
        sig++;
    }
    dec_exp = pending_zeros - frac_digits; /* trailing zeros move into the exponent */
    if (p < end) { /* exponent part: [eE][+-]?digits */
        long e = 0;
        int eneg = 0;
        p++;
        if (p < end && (*p == '+' || *p == '-')) { eneg = (*p == '-'); p++; }
        if (p >= end) return -1;
        for (; p < end; p++) {
            if (!isdigit((unsigned char)*p)) return -1;
            if (e < 100000) e = e * 10 + (*p - '0'); /* clamp: far beyond any accepted range */
        }
        dec_exp += eneg ? -e : e;
    }
    if (mant == 0) {
        *out = neg ? -0.0 : 0.0;
        return 0;
    }
    if (dec_exp > AM_JSON_DOUBLE_MAX_EXP10 || dec_exp < -AM_JSON_DOUBLE_MAX_EXP10) return -1;
    v = (double)mant; /* exact: mant < 10^15 < 2^53 */
    v = dec_exp >= 0 ? v * am_json_pow10[dec_exp] : v / am_json_pow10[-dec_exp];
    *out = neg ? -v : v;
    return 0;
}

int am_json_number_double(const am_json_doc *doc, int tok, double *out) {
    double v;
    if (!doc || !out || tok < 0 || tok >= doc->n_toks || doc->toks[tok].type != AM_JSON_NUMBER) return -1;
    if (am_json_decimal_to_double(doc->toks[tok].start, doc->toks[tok].len, &v) != 0) return -1;
    if (!isfinite(v)) return -1;
    *out = v;
    return 0;
}
