/* enc_tokenizer.h — reader for a Hugging Face `tokenizer.json` of the kind the
 * ModernBERT family ships: NFC normaliser, byte-level word splitting, BPE
 * merges, added tokens, and a [CLS] A [SEP] / [CLS] A [SEP] B [SEP] template.
 *
 * Anything else in the file (another normaliser, another model type, options
 * this reader does not implement) is refused at load, so a tokenizer is either
 * reproduced as its publisher defined it or not loaded at all. */
#ifndef AM_ENC_TOKENIZER_H
#define AM_ENC_TOKENIZER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct am_enc_tokenizer am_enc_tokenizer;

/* Growable list of token ids. Zero-initialise; release with am_enc_ids_free. */
typedef struct am_enc_ids {
    int32_t *v;
    size_t n, cap;
} am_enc_ids;

void am_enc_ids_free(am_enc_ids *ids);

#define AM_ENC_TOK_OK 0
#define AM_ENC_TOK_E_MALFORMED (-1)   /* not valid JSON, or a required part is missing */
#define AM_ENC_TOK_E_UNSUPPORTED (-2) /* valid, but uses something this reader does not implement */
#define AM_ENC_TOK_E_OOM (-3)
#define AM_ENC_TOK_E_TEXT (-4)        /* the text is not well-formed UTF-8 */

/* Parse tokenizer.json. On success *out owns the tokenizer. */
int am_enc_tokenizer_load(const char *json, size_t len, am_enc_tokenizer **out);
void am_enc_tokenizer_free(am_enc_tokenizer *t);

/* Ids of the two template tokens. */
int32_t am_enc_tokenizer_cls(const am_enc_tokenizer *t);
int32_t am_enc_tokenizer_sep(const am_enc_tokenizer *t);

/* One more than the largest id the tokenizer can produce. */
uint32_t am_enc_tokenizer_id_count(const am_enc_tokenizer *t);

/* The sequence length limit the file states for itself, template tokens
 * included, or 0 when it states none. The reader does not truncate; the
 * caller applies its own limit and checks it against this one. */
uint32_t am_enc_tokenizer_max_length(const am_enc_tokenizer *t);

/* Append the ids of `text` to `out`. No template tokens are added and nothing
 * is truncated; the caller assembles the sequence. */
int am_enc_tokenizer_encode(const am_enc_tokenizer *t, const uint8_t *text, size_t len, am_enc_ids *out);

/* The bytes token `id` stands for (for added tokens, their text). Returns the
 * length and sets *bytes, or returns -1 for an id the tokenizer does not know. */
int am_enc_tokenizer_token_bytes(const am_enc_tokenizer *t, int32_t id, const uint8_t **bytes);

#ifdef __cplusplus
}
#endif
#endif /* AM_ENC_TOKENIZER_H */
