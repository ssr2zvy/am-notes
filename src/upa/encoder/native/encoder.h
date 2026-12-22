/* encoder.h — native ModernBERT encoder used two ways:
 *   embedder: text -> one vector (the first token's output)
 *   reranker: (query, text) -> one raw relevance score
 *
 * A model is a package folder holding exactly three files:
 *   manifest.json   sizes and settings, and the SHA-256 of the two files below
 *   weights.bin     32-bit float tensors in a fixed order
 *   tokenizer.json  the publisher's tokenizer file, unchanged
 *
 * Nothing here invents a result: a missing, damaged or unsupported package is
 * an error. CPU only, through GGML. */
#ifndef AM_ENCODER_H
#define AM_ENCODER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum am_enc_status {
    AM_ENC_OK = 0,
    AM_ENC_E_MISSING = 1,         /* a package file does not exist */
    AM_ENC_E_UNSUPPORTED = 2,     /* a well-formed package this engine cannot run */
    AM_ENC_E_INVALID_PACKAGE = 3, /* a damaged or inconsistent package */
    AM_ENC_E_TOKENIZE = 4,        /* the text cannot be tokenized (not UTF-8) */
    AM_ENC_E_SHAPE = 5,
    AM_ENC_E_OOM = 6,
    AM_ENC_E_INFER = 7,
    AM_ENC_E_IO = 8,
    AM_ENC_E_ARG = 9,
} am_enc_status;

typedef enum am_enc_kind {
    AM_ENC_KIND_EMBEDDER = 1,
    AM_ENC_KIND_RERANKER = 2,
} am_enc_kind;

typedef struct am_enc_model am_enc_model;
typedef struct am_enc_ctx am_enc_ctx;

typedef struct am_enc_model_info {
    am_enc_kind kind;
    char model_id[128];
    char weights_sha256[65];
    uint32_t hidden_size; /* also the length of an embedding */
    uint32_t num_layers;
    uint32_t num_heads;
    uint32_t intermediate_size;
    uint32_t max_tokens; /* longest sequence the model reads, template tokens included */
    uint32_t vocab_size;
    uint64_t weights_nbytes;
} am_enc_model_info;

/* What one call read. */
typedef struct am_enc_usage {
    uint32_t token_count; /* tokens given to the model, template tokens included */
    int truncated;        /* 1 when the text was longer than max_tokens and was cut */
} am_enc_usage;

const char *am_enc_status_str(am_enc_status s);

/* ---- package ---- */

/* Load and verify a package. `expect` is the kind the caller needs; a package
 * of the other kind is AM_ENC_E_UNSUPPORTED. */
am_enc_status am_enc_package_load(const char *package_dir, am_enc_kind expect, am_enc_model **out);
void am_enc_package_unload(am_enc_model *model);
am_enc_status am_enc_package_info(const am_enc_model *model, am_enc_model_info *out);

/* The bytes token `id` stands for. Returns their count and sets *bytes (valid
 * until unload), or returns -1 for an id the tokenizer does not know. */
int am_enc_token_bytes(const am_enc_model *model, int32_t id, const uint8_t **bytes);

/* Build a package from the publisher's files (see enc_convert.c for the files
 * each kind needs). `out_package_dir` is created if missing. The package is
 * loaded once before success is reported. */
am_enc_status am_enc_convert(const char *publisher_dir, am_enc_kind kind, const char *model_id,
                             const char *source_revision, const char *out_package_dir);

/* ---- running ---- */

/* One context per thread of use. `threads` is 1..64. */
am_enc_status am_enc_ctx_create(am_enc_model *model, uint32_t threads, am_enc_ctx **out);
void am_enc_ctx_destroy(am_enc_ctx *ctx);

/* Embedder: writes hidden_size numbers to `out`. The vector is not normalised. */
am_enc_status am_enc_embed(am_enc_ctx *ctx, const char *text, size_t text_len, float *out,
                           uint32_t out_cap, am_enc_usage *usage);

/* Reranker: one raw score for (query, text); higher is more relevant. Not a probability. */
am_enc_status am_enc_score(am_enc_ctx *ctx, const char *query, size_t query_len, const char *text,
                           size_t text_len, float *out_score, am_enc_usage *usage);

/* The token ids the model would read, template tokens included. Pass
 * pair == NULL for a single text. `out_ids` must hold max_tokens ids. */
am_enc_status am_enc_tokenize(am_enc_ctx *ctx, const char *text, size_t text_len, const char *pair,
                              size_t pair_len, int32_t *out_ids, uint32_t out_cap, uint32_t *out_n,
                              am_enc_usage *usage);

#ifdef __cplusplus
}
#endif
#endif /* AM_ENCODER_H */
