/* enc_internal.h — private layout shared by the encoder's C files.
 * Not part of the public interface (encoder.h). */
#ifndef AM_ENC_INTERNAL_H
#define AM_ENC_INTERNAL_H

#include "encoder.h"
#include "enc_tokenizer.h"

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AM_ENC_SCHEMA_VERSION 1
#define AM_ENC_ARCHITECTURE "modernbert"
#define AM_ENC_WEIGHTS_FILE "weights.bin"
#define AM_ENC_TOKENIZER_FILE "tokenizer.json"
#define AM_ENC_MANIFEST_FILE "manifest.json"

/* Every tensor in weights.bin starts on this boundary. */
#define AM_ENC_WEIGHT_ALIGN 64
#define AM_ENC_MAX_LAYERS 64
/* Largest hidden_size / num_heads the attention code handles. */
#define AM_ENC_MAX_HEAD_DIM 256
/* embeddings (2) + per layer (7) + final norm (1) + reranker head (5) */
#define AM_ENC_MAX_TENSORS (2 + AM_ENC_MAX_LAYERS * 7 + 1 + 5)
/* The reranker head's normalisation uses the framework default, which its settings file does not state. */
#define AM_ENC_HEAD_NORM_EPS 1e-5f

#define AM_ENC_MANIFEST_MAX_BYTES ((size_t)1 << 20)
#define AM_ENC_TOKENIZER_MAX_BYTES ((size_t)64 << 20)
#define AM_ENC_PATH_MAX 1024

/* Everything that fixes the model's shape and arithmetic. */
typedef struct am_enc_config {
    am_enc_kind kind;
    uint32_t vocab_size;
    uint32_t hidden_size;
    uint32_t num_layers;
    uint32_t num_heads;
    uint32_t intermediate_size;
    uint32_t max_tokens;
    uint32_t local_attention; /* window of the local layers: |i - j| <= local_attention / 2 */
    uint32_t global_every;    /* layer i attends to the whole text when i % global_every == 0 */
    double global_rope_theta;
    double local_rope_theta;
    double norm_eps;
    int32_t cls_token_id;
    int32_t sep_token_id;
} am_enc_config;

typedef enum am_enc_role {
    AM_ENC_T_TOK_EMB,     /* [vocab, hidden] */
    AM_ENC_T_EMB_NORM,    /* [hidden] */
    AM_ENC_T_ATTN_NORM,   /* [hidden]; layers 1.. only */
    AM_ENC_T_WQKV,        /* [3 * hidden, hidden] */
    AM_ENC_T_ATTN_OUT,    /* [hidden, hidden] */
    AM_ENC_T_MLP_NORM,    /* [hidden] */
    AM_ENC_T_MLP_IN,      /* [intermediate, hidden]: first half of the publisher's Wi */
    AM_ENC_T_MLP_GATE,    /* [intermediate, hidden]: second half of the publisher's Wi */
    AM_ENC_T_MLP_OUT,     /* [hidden, intermediate] */
    AM_ENC_T_FINAL_NORM,  /* [hidden] */
    AM_ENC_T_HEAD_DENSE,  /* [hidden, hidden]; reranker only, as are the four below */
    AM_ENC_T_HEAD_NORM_W, /* [hidden] */
    AM_ENC_T_HEAD_NORM_B, /* [hidden] */
    AM_ENC_T_HEAD_OUT_W,  /* [hidden] */
    AM_ENC_T_HEAD_OUT_B,  /* [1] */
} am_enc_role;

typedef struct am_enc_tensor {
    am_enc_role role;
    uint32_t layer;
    uint64_t n_floats;
    uint64_t offset; /* bytes from the start of weights.bin */
} am_enc_tensor;

typedef struct am_enc_layer {
    const float *attn_norm; /* NULL for layer 0 */
    const float *wqkv;
    const float *attn_out;
    const float *mlp_norm;
    const float *mlp_in;
    const float *mlp_gate;
    const float *mlp_out;
} am_enc_layer;

struct am_enc_model {
    am_enc_config cfg;
    am_enc_model_info info;
    uint8_t *weights; /* aligned; the tensor pointers below point into it */
    uint64_t weights_nbytes;
    const float *tok_emb;
    const float *emb_norm;
    const float *final_norm;
    am_enc_layer layers[AM_ENC_MAX_LAYERS];
    const float *head_dense;
    const float *head_norm_w;
    const float *head_norm_b;
    const float *head_out_w;
    const float *head_out_b;
    am_enc_tokenizer *tokenizer;
};

/* Refuses sizes this engine cannot run. */
am_enc_status am_enc_config_check(const am_enc_config *cfg);

/* The tensors of weights.bin in file order. Returns how many; sets *total_bytes
 * to the exact file size. `cfg` must have passed am_enc_config_check. */
uint32_t am_enc_layout(const am_enc_config *cfg, am_enc_tensor specs[AM_ENC_MAX_TENSORS],
                       uint64_t *total_bytes);

const char *am_enc_kind_name(am_enc_kind kind);

/* ---- helpers (enc_util.c) ---- */

void *am_enc_aligned_alloc(size_t alignment, size_t size);
void am_enc_aligned_free(void *p);
int am_enc_sha256_buf(const void *data, size_t n, char out_hex[65]);

int am_enc_path_join(char *dst, size_t dst_sz, const char *a, const char *b);

#define AM_ENC_READ_OK 0
#define AM_ENC_READ_MISSING (-1)
#define AM_ENC_READ_FAILED (-2)
/* Read a whole file of at most max_bytes into a malloc'ed, NUL-terminated buffer. */
int am_enc_read_file(const char *path, size_t max_bytes, char **out, size_t *out_len);
/* Read exactly n bytes, the whole file, into dst. */
int am_enc_read_exact(const char *path, void *dst, uint64_t n);
/* Write through a temporary file and rename, so a failure leaves no partial file. 0 on success. */
int am_enc_write_file_atomic(const char *final_path, const void *data, size_t n);

#ifdef __cplusplus
}
#endif
#endif /* AM_ENC_INTERNAL_H */
