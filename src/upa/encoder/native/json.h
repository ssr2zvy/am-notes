/* json.h — small owned fail-closed JSON token parser (no dependencies). */
#ifndef AM_ENC_JSON_H
#define AM_ENC_JSON_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AM_JSON_MAX_DEPTH 32
#define AM_JSON_MAX_TOKENS 8192
#define AM_JSON_MAX_KEY 256
#define AM_JSON_MAX_STR 512

typedef enum am_json_type {
    AM_JSON_EOF = 0,
    AM_JSON_OBJECT_BEGIN,
    AM_JSON_OBJECT_END,
    AM_JSON_ARRAY_BEGIN,
    AM_JSON_ARRAY_END,
    AM_JSON_STRING,
    AM_JSON_NUMBER,
    AM_JSON_TRUE,
    AM_JSON_FALSE,
    AM_JSON_NULL,
    AM_JSON_COLON,
    AM_JSON_COMMA,
    AM_JSON_ERROR
} am_json_type;

typedef struct am_json_tok {
    am_json_type type;
    const char *start; /* into source */
    size_t len;
    int depth;
    int parent; /* token index of container, -1 root */
} am_json_tok;

typedef struct am_json_doc {
    const char *src;
    size_t src_len;
    am_json_tok toks[AM_JSON_MAX_TOKENS];
    int n_toks;
    int err; /* 0 ok */
    const char *err_msg;
} am_json_doc;

/* Parse entire document; reject trailing junk, bad escapes, depth overflow, token overflow. */
int am_json_parse(am_json_doc *doc, const char *src, size_t len);

/* Object helpers: child of object token oi; key exact match; returns value token index or -1. */
int am_json_object_get(const am_json_doc *doc, int obj_tok, const char *key);

/* Require unique key among direct children of object; -1 if missing/duplicate. */
int am_json_object_get_unique(const am_json_doc *doc, int obj_tok, const char *key);

/* Direct child count of container token. */
int am_json_container_count(const am_json_doc *doc, int cont_tok);

/* ith direct child of array (0-based); -1 if OOB. */
int am_json_array_at(const am_json_doc *doc, int arr_tok, int i);

/* Decode string token into dst (unescaped, no NULs allowed in content). */
int am_json_string_copy(const am_json_doc *doc, int tok, char *dst, size_t dst_sz);

/* Parse number token as long/double; reject non-finite / trailing junk in token.
 * am_json_number_double does not use libc strtod (musl floatscan out-of-bounds store, see
 * json.c): it accepts at most 15 significant digits and a decimal exponent within
 * +-22 after normalisation, converts exactly (correctly rounded), and rejects anything else. */
int am_json_number_long(const am_json_doc *doc, int tok, long *out);
int am_json_number_double(const am_json_doc *doc, int tok, double *out);

/* Root must be object; returns token index 0 or -1. */
int am_json_root_object(const am_json_doc *doc);

#ifdef __cplusplus
}
#endif
#endif
