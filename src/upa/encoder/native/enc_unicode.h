/* enc_unicode.h — the Unicode facts the tokenizer needs: UTF-8 coding, the
 * letter / number / whitespace classes its word-splitting rule uses, and NFC
 * normalisation. Tables come from enc_unicode_tables.h (generated). */
#ifndef AM_ENC_UNICODE_H
#define AM_ENC_UNICODE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 1 when the bytes are well-formed UTF-8 (no overlong forms, no surrogates). */
int am_utf8_valid(const uint8_t *s, size_t n);

/* Decode the character starting at s[i] of well-formed UTF-8; returns its byte length. */
size_t am_utf8_decode(const uint8_t *s, size_t n, size_t i, uint32_t *cp);

/* Encode cp into out; returns its byte length (1..4). cp must be a scalar value. */
size_t am_utf8_encode(uint32_t cp, uint8_t out[4]);

/* General category L* (letter) and N* (number). */
int am_uni_is_letter(uint32_t cp);
int am_uni_is_number(uint32_t cp);

/* Unicode White_Space: tab, line feed, vertical tab, form feed, carriage
 * return, U+0085 and the separator categories Zs, Zl and Zp. */
int am_uni_is_space(uint32_t cp);

/* NFC of well-formed UTF-8. On success returns 0. *out is NULL when the input
 * is already in NFC (use the input as it is); otherwise *out is a malloc'ed
 * buffer of *out_len bytes that the caller frees. Returns -1 when out of memory. */
int am_uni_nfc(const uint8_t *s, size_t n, uint8_t **out, size_t *out_len);

#ifdef __cplusplus
}
#endif
#endif /* AM_ENC_UNICODE_H */
