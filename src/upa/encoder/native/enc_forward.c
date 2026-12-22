/* enc_forward.c — runs the ModernBERT encoder on one token sequence.
 *
 * Per-token work (embedding lookup, normalisation, the linear layers and the
 * gated MLP) runs through GGML in chunks of AM_CHUNK_TOKENS tokens, so its
 * memory does not grow with the text. Attention, the only step that mixes
 * tokens, is computed here directly: rotary positions are applied to queries
 * and keys, then each row is scored against either the whole text or a
 * window around it, one row at a time, so no tokens-by-tokens table is ever
 * stored. Rows are shared out over threads.
 *
 * Only the first token's output is used, so the last layer computes
 * attention and the MLP for that one row only.
 *
 * Weights are never copied: GGML tensors are bound to the package buffer. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "enc_internal.h"

#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpu.h"

#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define AM_CHUNK_TOKENS 256u
#define AM_GRAPH_NODES 64
#define AM_GRAPH_TENSORS 64
#define AM_MAX_THREADS 64u
/* Rows times keys below which starting threads costs more than it saves. */
#define AM_PARALLEL_MIN_WORK 16384u

enum { ROPE_GLOBAL = 0, ROPE_LOCAL = 1 };

struct am_enc_ctx {
    am_enc_model *m;
    uint32_t n_threads;
    ggml_backend_t backend;
    ggml_gallocr_t allocr;
    ggml_backend_buffer_t weights_buf;
    void *meta; /* GGML tensor and graph headers for one step */
    size_t meta_bytes;
    int32_t *ids; /* [max_tokens] */

    /* Sized for cap_tokens tokens; grown on demand. */
    uint32_t cap_tokens;
    float *hid;         /* [tokens, hidden] */
    float *qkv;         /* [tokens, 3 * hidden]: query, key, value per token */
    float *att;         /* [tokens, hidden] */
    float *keys;        /* [heads, tokens, head_dim], positions applied */
    float *values;      /* [heads, tokens, head_dim] */
    float *rope_cos[2]; /* [tokens, head_dim / 2] for ROPE_GLOBAL and ROPE_LOCAL */
    float *rope_sin[2];
    float *scores;      /* [threads, tokens] */
};

/* ---- context ---- */

static void free_token_buffers(am_enc_ctx *ctx) {
    int k;
    free(ctx->hid);
    free(ctx->qkv);
    free(ctx->att);
    free(ctx->keys);
    free(ctx->values);
    free(ctx->scores);
    for (k = 0; k < 2; k++) {
        free(ctx->rope_cos[k]);
        free(ctx->rope_sin[k]);
        ctx->rope_cos[k] = ctx->rope_sin[k] = NULL;
    }
    ctx->hid = ctx->qkv = ctx->att = ctx->keys = ctx->values = ctx->scores = NULL;
    ctx->cap_tokens = 0;
}

/* cos and sin of position * theta^(-2j / head_dim), in 32-bit arithmetic as
 * the reference implementation computes them. */
static void fill_rope(float *cs, float *sn, uint32_t tokens, uint32_t head_dim, double theta) {
    uint32_t half = head_dim / 2, t, j;
    for (j = 0; j < half; j++) {
        float inv_freq = 1.0f / powf((float)theta, (float)(2 * j) / (float)head_dim);
        for (t = 0; t < tokens; t++) {
            float angle = (float)t * inv_freq;
            cs[(size_t)t * half + j] = cosf(angle);
            sn[(size_t)t * half + j] = sinf(angle);
        }
    }
}

static am_enc_status reserve_tokens(am_enc_ctx *ctx, uint32_t tokens) {
    const am_enc_config *c = &ctx->m->cfg;
    const size_t H = c->hidden_size, half = c->hidden_size / c->num_heads / 2;
    size_t cap;
    int k;
    if (tokens <= ctx->cap_tokens) return AM_ENC_OK;
    free_token_buffers(ctx);
    cap = ((size_t)tokens + AM_CHUNK_TOKENS - 1) / AM_CHUNK_TOKENS * AM_CHUNK_TOKENS;
    if (cap > c->max_tokens) cap = c->max_tokens;

    ctx->hid = (float *)malloc(cap * H * sizeof(float));
    ctx->qkv = (float *)malloc(cap * 3 * H * sizeof(float));
    ctx->att = (float *)malloc(cap * H * sizeof(float));
    ctx->keys = (float *)malloc(cap * H * sizeof(float));
    ctx->values = (float *)malloc(cap * H * sizeof(float));
    ctx->scores = (float *)malloc((size_t)ctx->n_threads * cap * sizeof(float));
    for (k = 0; k < 2; k++) {
        ctx->rope_cos[k] = (float *)malloc(cap * half * sizeof(float));
        ctx->rope_sin[k] = (float *)malloc(cap * half * sizeof(float));
    }
    if (!ctx->hid || !ctx->qkv || !ctx->att || !ctx->keys || !ctx->values || !ctx->scores ||
        !ctx->rope_cos[0] || !ctx->rope_sin[0] || !ctx->rope_cos[1] || !ctx->rope_sin[1]) {
        free_token_buffers(ctx);
        return AM_ENC_E_OOM;
    }
    fill_rope(ctx->rope_cos[ROPE_GLOBAL], ctx->rope_sin[ROPE_GLOBAL], (uint32_t)cap,
              c->hidden_size / c->num_heads, c->global_rope_theta);
    fill_rope(ctx->rope_cos[ROPE_LOCAL], ctx->rope_sin[ROPE_LOCAL], (uint32_t)cap,
              c->hidden_size / c->num_heads, c->local_rope_theta);
    ctx->cap_tokens = (uint32_t)cap;
    return AM_ENC_OK;
}

am_enc_status am_enc_ctx_create(am_enc_model *model, uint32_t threads, am_enc_ctx **out) {
    am_enc_ctx *ctx;
    if (!model || !out || threads < 1 || threads > AM_MAX_THREADS) return AM_ENC_E_ARG;
    *out = NULL;
    ctx = (am_enc_ctx *)calloc(1, sizeof(*ctx));
    if (!ctx) return AM_ENC_E_OOM;
    ctx->m = model;
    ctx->n_threads = threads;
    ctx->meta_bytes = ggml_tensor_overhead() * AM_GRAPH_TENSORS +
                      ggml_graph_overhead_custom(AM_GRAPH_NODES, false) + 16 * 1024;
    ctx->meta = malloc(ctx->meta_bytes);
    ctx->ids = (int32_t *)malloc((size_t)model->cfg.max_tokens * sizeof(int32_t));
    ctx->backend = ggml_backend_cpu_init();
    if (ctx->backend) {
        ggml_backend_cpu_set_n_threads(ctx->backend, (int)threads);
        ctx->allocr = ggml_gallocr_new(ggml_backend_get_default_buffer_type(ctx->backend));
        ctx->weights_buf = ggml_backend_cpu_buffer_from_ptr(model->weights, (size_t)model->weights_nbytes);
    }
    if (!ctx->meta || !ctx->ids || !ctx->backend || !ctx->allocr || !ctx->weights_buf) {
        am_enc_ctx_destroy(ctx);
        return AM_ENC_E_OOM;
    }
    *out = ctx;
    return AM_ENC_OK;
}

void am_enc_ctx_destroy(am_enc_ctx *ctx) {
    if (!ctx) return;
    free_token_buffers(ctx);
    if (ctx->weights_buf) ggml_backend_buffer_free(ctx->weights_buf);
    if (ctx->allocr) ggml_gallocr_free(ctx->allocr);
    if (ctx->backend) ggml_backend_free(ctx->backend);
    free(ctx->meta);
    free(ctx->ids);
    free(ctx);
}

/* ---- GGML steps ---- */

static struct ggml_context *graph_begin(am_enc_ctx *ctx) {
    struct ggml_init_params params;
    params.mem_size = ctx->meta_bytes;
    params.mem_buffer = ctx->meta;
    params.no_alloc = true;
    return ggml_init(params);
}

/* A weight tensor that points into the package buffer; no copy. */
static struct ggml_tensor *bind_weight(struct ggml_context *g, am_enc_ctx *ctx, const float *data,
                                       int64_t ne0, int64_t ne1) {
    struct ggml_tensor *t = ne1 ? ggml_new_tensor_2d(g, GGML_TYPE_F32, ne0, ne1)
                                : ggml_new_tensor_1d(g, GGML_TYPE_F32, ne0);
    if (!t) return NULL;
    if (ggml_backend_tensor_alloc(ctx->weights_buf, t, (void *)data) != GGML_STATUS_SUCCESS) return NULL;
    return t;
}

/* The publisher stores a linear layer as [out, in] rows; read column-major by
 * GGML that is a tensor of ne0 = in, ne1 = out, which is what mul_mat takes. */
static struct ggml_tensor *linear(struct ggml_context *g, am_enc_ctx *ctx, const float *weight,
                                  int64_t in, int64_t out, struct ggml_tensor *x) {
    struct ggml_tensor *w = bind_weight(g, ctx, weight, in, out);
    return w ? ggml_mul_mat(g, w, x) : NULL;
}

/* Normalisation with a scale and no bias, as every norm inside the encoder is. */
static struct ggml_tensor *scaled_norm(struct ggml_context *g, am_enc_ctx *ctx, const float *scale,
                                       struct ggml_tensor *x) {
    struct ggml_tensor *w = bind_weight(g, ctx, scale, ctx->m->cfg.hidden_size, 0);
    return w ? ggml_mul(g, ggml_norm(g, x, (float)ctx->m->cfg.norm_eps), w) : NULL;
}

static struct ggml_tensor *input_tokens(struct ggml_context *g, int64_t width, uint32_t n) {
    struct ggml_tensor *t = ggml_new_tensor_2d(g, GGML_TYPE_F32, width, n);
    if (t) ggml_set_input(t);
    return t;
}

/* Reserve memory for the step that ends in `out`. Inputs are set after this. */
static am_enc_status graph_alloc(am_enc_ctx *ctx, struct ggml_context *g, struct ggml_tensor *out,
                                 struct ggml_cgraph **graph) {
    if (!out) return AM_ENC_E_INFER;
    ggml_set_output(out);
    *graph = ggml_new_graph_custom(g, AM_GRAPH_NODES, false);
    ggml_build_forward_expand(*graph, out);
    if (!ggml_gallocr_reserve(ctx->allocr, *graph) || !ggml_gallocr_alloc_graph(ctx->allocr, *graph))
        return AM_ENC_E_OOM;
    return AM_ENC_OK;
}

static am_enc_status graph_compute(am_enc_ctx *ctx, struct ggml_cgraph *graph) {
    return ggml_backend_graph_compute(ctx->backend, graph) == GGML_STATUS_SUCCESS ? AM_ENC_OK
                                                                                  : AM_ENC_E_INFER;
}

/* hid = norm(embedding[ids]) */
static am_enc_status embed_chunk(am_enc_ctx *ctx, const int32_t *ids, uint32_t n, float *out) {
    const am_enc_model *m = ctx->m;
    const int64_t H = m->cfg.hidden_size;
    struct ggml_context *g = graph_begin(ctx);
    struct ggml_tensor *table, *tokens, *y = NULL;
    struct ggml_cgraph *graph;
    am_enc_status st;
    if (!g) return AM_ENC_E_OOM;
    table = bind_weight(g, ctx, m->tok_emb, H, m->cfg.vocab_size);
    tokens = ggml_new_tensor_1d(g, GGML_TYPE_I32, n);
    if (table && tokens) {
        ggml_set_input(tokens);
        y = scaled_norm(g, ctx, m->emb_norm, ggml_get_rows(g, table, tokens));
    }
    if ((st = graph_alloc(ctx, g, y, &graph)) == AM_ENC_OK) {
        ggml_backend_tensor_set(tokens, ids, 0, (size_t)n * sizeof(int32_t));
        if ((st = graph_compute(ctx, graph)) == AM_ENC_OK)
            ggml_backend_tensor_get(y, out, 0, (size_t)n * H * sizeof(float));
    }
    ggml_free(g);
    return st;
}

/* qkv = Wqkv(norm(hid)); the first layer has no norm here. */
static am_enc_status qkv_chunk(am_enc_ctx *ctx, const am_enc_layer *layer, const float *hid, uint32_t n,
                               float *out) {
    const int64_t H = ctx->m->cfg.hidden_size;
    struct ggml_context *g = graph_begin(ctx);
    struct ggml_tensor *x, *y = NULL;
    struct ggml_cgraph *graph;
    am_enc_status st;
    if (!g) return AM_ENC_E_OOM;
    x = input_tokens(g, H, n);
    if (x) {
        struct ggml_tensor *normed = layer->attn_norm ? scaled_norm(g, ctx, layer->attn_norm, x) : x;
        if (normed) y = linear(g, ctx, layer->wqkv, H, 3 * H, normed);
    }
    if ((st = graph_alloc(ctx, g, y, &graph)) == AM_ENC_OK) {
        ggml_backend_tensor_set(x, hid, 0, (size_t)n * H * sizeof(float));
        if ((st = graph_compute(ctx, graph)) == AM_ENC_OK)
            ggml_backend_tensor_get(y, out, 0, (size_t)n * 3 * H * sizeof(float));
    }
    ggml_free(g);
    return st;
}

/* x = hid + Wo(att);  hid = x + Wout(gelu(Win(norm(x))) * Wgate(norm(x))) */
static am_enc_status tail_chunk(am_enc_ctx *ctx, const am_enc_layer *layer, const float *att, float *hid,
                                uint32_t n) {
    const int64_t H = ctx->m->cfg.hidden_size, I = ctx->m->cfg.intermediate_size;
    struct ggml_context *g = graph_begin(ctx);
    struct ggml_tensor *a, *h, *y = NULL;
    struct ggml_cgraph *graph;
    am_enc_status st;
    if (!g) return AM_ENC_E_OOM;
    a = input_tokens(g, H, n);
    h = input_tokens(g, H, n);
    if (a && h) {
        struct ggml_tensor *mixed = linear(g, ctx, layer->attn_out, H, H, a);
        struct ggml_tensor *x = mixed ? ggml_add(g, mixed, h) : NULL;
        struct ggml_tensor *normed = x ? scaled_norm(g, ctx, layer->mlp_norm, x) : NULL;
        struct ggml_tensor *value = normed ? linear(g, ctx, layer->mlp_in, H, I, normed) : NULL;
        struct ggml_tensor *gate = normed ? linear(g, ctx, layer->mlp_gate, H, I, normed) : NULL;
        if (value && gate) {
            struct ggml_tensor *gated = ggml_mul(g, ggml_gelu_erf(g, value), gate);
            struct ggml_tensor *back = linear(g, ctx, layer->mlp_out, I, H, gated);
            if (back) y = ggml_add(g, back, x);
        }
    }
    if ((st = graph_alloc(ctx, g, y, &graph)) == AM_ENC_OK) {
        ggml_backend_tensor_set(a, att, 0, (size_t)n * H * sizeof(float));
        ggml_backend_tensor_set(h, hid, 0, (size_t)n * H * sizeof(float));
        if ((st = graph_compute(ctx, graph)) == AM_ENC_OK)
            ggml_backend_tensor_get(y, hid, 0, (size_t)n * H * sizeof(float));
    }
    ggml_free(g);
    return st;
}

/* ---- attention ---- */

static inline float dot(const float *a, const float *b, uint32_t n) {
    float s0 = 0, s1 = 0, s2 = 0, s3 = 0;
    uint32_t i = 0;
    for (; i + 4 <= n; i += 4) {
        s0 += a[i] * b[i];
        s1 += a[i + 1] * b[i + 1];
        s2 += a[i + 2] * b[i + 2];
        s3 += a[i + 3] * b[i + 3];
    }
    for (; i < n; i++) s0 += a[i] * b[i];
    return (s0 + s1) + (s2 + s3);
}

/* Rotary position: each pair (x[j], x[j + half]) is turned by the angle of
 * its position, given as cos and sin per pair. */
static void rotate(const float *x, const float *cs, const float *sn, uint32_t head_dim, float *out) {
    uint32_t half = head_dim / 2, j;
    for (j = 0; j < half; j++) {
        float a = x[j], b = x[j + half];
        out[j] = a * cs[j] - b * sn[j];
        out[j + half] = b * cs[j] + a * sn[j];
    }
}

/* Apply positions to the queries of the first `rows` tokens (in place) and
 * lay keys and values out per head, so a row's scan reads memory in order. */
static void prepare_attention(am_enc_ctx *ctx, uint32_t tokens, uint32_t rows, int rope) {
    const am_enc_config *c = &ctx->m->cfg;
    const uint32_t H = c->hidden_size, heads = c->num_heads, hd = H / heads, half = hd / 2;
    uint32_t t, h;
    for (t = 0; t < tokens; t++) {
        float *token = ctx->qkv + (size_t)t * 3 * H;
        const float *cs = ctx->rope_cos[rope] + (size_t)t * half;
        const float *sn = ctx->rope_sin[rope] + (size_t)t * half;
        for (h = 0; h < heads; h++) {
            size_t slot = ((size_t)h * tokens + t) * hd;
            float turned[AM_ENC_MAX_HEAD_DIM];
            if (t < rows) {
                rotate(token + h * hd, cs, sn, hd, turned);
                memcpy(token + h * hd, turned, hd * sizeof(float));
            }
            rotate(token + H + h * hd, cs, sn, hd, ctx->keys + slot);
            memcpy(ctx->values + slot, token + 2 * H + h * hd, hd * sizeof(float));
        }
    }
}

typedef struct attention_job {
    const am_enc_ctx *ctx;
    uint32_t tokens;
    uint32_t row_begin, row_end;
    int32_t half_window; /* negative: the whole text */
    float *scores;       /* [tokens] scratch owned by this job */
} attention_job;

/* For each row and head: softmax over the scaled query-key products of the
 * keys in reach, then the same weights applied to the values. */
static void attend_rows(const attention_job *job) {
    const am_enc_ctx *ctx = job->ctx;
    const am_enc_config *c = &ctx->m->cfg;
    const uint32_t H = c->hidden_size, heads = c->num_heads, hd = H / heads, T = job->tokens;
    const float scale = 1.0f / sqrtf((float)hd);
    uint32_t i, h, j, d;
    for (i = job->row_begin; i < job->row_end; i++) {
        uint32_t lo = 0, hi = T;
        if (job->half_window >= 0) {
            uint32_t reach = (uint32_t)job->half_window;
            lo = i > reach ? i - reach : 0;
            hi = (T - i > reach + 1) ? i + reach + 1 : T;
        }
        for (h = 0; h < heads; h++) {
            const float *q = ctx->qkv + (size_t)i * 3 * H + h * hd;
            const float *keys = ctx->keys + ((size_t)h * T + lo) * hd;
            const float *values = ctx->values + ((size_t)h * T + lo) * hd;
            float *out = ctx->att + (size_t)i * H + h * hd;
            float best = -INFINITY, sum = 0, inv;
            for (j = 0; j < hi - lo; j++) {
                float s = dot(q, keys + (size_t)j * hd, hd) * scale;
                job->scores[j] = s;
                if (s > best) best = s;
            }
            for (j = 0; j < hi - lo; j++) {
                float e = expf(job->scores[j] - best);
                job->scores[j] = e;
                sum += e;
            }
            inv = 1.0f / sum;
            memset(out, 0, hd * sizeof(float));
            for (j = 0; j < hi - lo; j++) {
                const float weight = job->scores[j] * inv;
                const float *v = values + (size_t)j * hd;
                for (d = 0; d < hd; d++) out[d] += weight * v[d];
            }
        }
    }
}

static void *attention_thread(void *arg) {
    attend_rows((const attention_job *)arg);
    return NULL;
}

/* att[row] for the first `rows` tokens. half_window < 0 attends to the whole text. */
static void attend(am_enc_ctx *ctx, uint32_t tokens, uint32_t rows, int32_t half_window) {
    attention_job jobs[AM_MAX_THREADS];
    pthread_t threads[AM_MAX_THREADS];
    int started[AM_MAX_THREADS] = {0};
    uint32_t reach = half_window < 0 ? tokens : (uint32_t)half_window * 2 + 1;
    uint32_t n_jobs = ctx->n_threads, k, next = 0;
    if (reach > tokens) reach = tokens;
    if ((uint64_t)rows * reach < AM_PARALLEL_MIN_WORK) n_jobs = 1;
    if (n_jobs > rows) n_jobs = rows;

    for (k = 0; k < n_jobs; k++) {
        uint32_t share = (rows - next) / (n_jobs - k);
        jobs[k].ctx = ctx;
        jobs[k].tokens = tokens;
        jobs[k].row_begin = next;
        jobs[k].row_end = next + share;
        jobs[k].half_window = half_window;
        jobs[k].scores = ctx->scores + (size_t)k * ctx->cap_tokens;
        next += share;
    }
    /* The calling thread takes the first share; a thread that cannot be
     * started has its share run here instead. */
    for (k = 1; k < n_jobs; k++) {
        started[k] = pthread_create(&threads[k], NULL, attention_thread, &jobs[k]) == 0;
    }
    attend_rows(&jobs[0]);
    for (k = 1; k < n_jobs; k++) {
        if (started[k]) pthread_join(threads[k], NULL);
        else attend_rows(&jobs[k]);
    }
}

/* ---- the encoder ---- */

static void layer_norm(const float *x, const float *scale, const float *bias, float eps, uint32_t n,
                       float *out) {
    double mean = 0, var = 0;
    float inv;
    uint32_t i;
    for (i = 0; i < n; i++) mean += x[i];
    mean /= n;
    for (i = 0; i < n; i++) var += (x[i] - mean) * (x[i] - mean);
    var /= n;
    inv = (float)(1.0 / sqrt(var + (double)eps));
    for (i = 0; i < n; i++) out[i] = (float)(x[i] - mean) * inv * scale[i] + (bias ? bias[i] : 0.0f);
}

/* Run the encoder over `tokens` ids and write the first token's final
 * output, hidden_size numbers, to `first`. */
static am_enc_status encode(am_enc_ctx *ctx, const int32_t *ids, uint32_t tokens, float *first) {
    const am_enc_model *m = ctx->m;
    const am_enc_config *c = &m->cfg;
    const uint32_t H = c->hidden_size;
    uint32_t layer, t, n, i;
    am_enc_status st;

    if (tokens < 2 || tokens > c->max_tokens) return AM_ENC_E_SHAPE;
    for (i = 0; i < tokens; i++) {
        if (ids[i] < 0 || (uint32_t)ids[i] >= c->vocab_size) return AM_ENC_E_SHAPE;
    }
    if ((st = reserve_tokens(ctx, tokens)) != AM_ENC_OK) return st;

    for (t = 0; t < tokens; t += n) {
        n = tokens - t < AM_CHUNK_TOKENS ? tokens - t : AM_CHUNK_TOKENS;
        if ((st = embed_chunk(ctx, ids + t, n, ctx->hid + (size_t)t * H)) != AM_ENC_OK) return st;
    }

    for (layer = 0; layer < c->num_layers; layer++) {
        const am_enc_layer *weights = &m->layers[layer];
        const int whole_text = layer % c->global_every == 0;
        /* After the last layer only the first token is read. */
        const uint32_t rows = layer + 1 == c->num_layers ? 1 : tokens;

        for (t = 0; t < tokens; t += n) {
            n = tokens - t < AM_CHUNK_TOKENS ? tokens - t : AM_CHUNK_TOKENS;
            st = qkv_chunk(ctx, weights, ctx->hid + (size_t)t * H, n, ctx->qkv + (size_t)t * 3 * H);
            if (st != AM_ENC_OK) return st;
        }
        prepare_attention(ctx, tokens, rows, whole_text ? ROPE_GLOBAL : ROPE_LOCAL);
        attend(ctx, tokens, rows, whole_text ? -1 : (int32_t)(c->local_attention / 2));
        for (t = 0; t < rows; t += n) {
            n = rows - t < AM_CHUNK_TOKENS ? rows - t : AM_CHUNK_TOKENS;
            st = tail_chunk(ctx, weights, ctx->att + (size_t)t * H, ctx->hid + (size_t)t * H, n);
            if (st != AM_ENC_OK) return st;
        }
    }

    layer_norm(ctx->hid, m->final_norm, NULL, (float)c->norm_eps, H, first);
    for (i = 0; i < H; i++) {
        if (!isfinite(first[i])) return AM_ENC_E_INFER;
    }
    return AM_ENC_OK;
}

/* Reranker head: dense, exact GELU, normalisation, then one output number. */
static am_enc_status rerank_head(const am_enc_model *m, const float *first, float *out_score) {
    const uint32_t H = m->cfg.hidden_size;
    float *work = (float *)malloc((size_t)H * 2 * sizeof(float));
    float *normed;
    uint32_t o;
    if (!work) return AM_ENC_E_OOM;
    normed = work + H;
    for (o = 0; o < H; o++) {
        float x = dot(m->head_dense + (size_t)o * H, first, H);
        work[o] = 0.5f * x * (1.0f + erff(x * 0.70710678118654752440f));
    }
    layer_norm(work, m->head_norm_w, m->head_norm_b, AM_ENC_HEAD_NORM_EPS, H, normed);
    *out_score = dot(m->head_out_w, normed, H) + m->head_out_b[0];
    free(work);
    return isfinite(*out_score) ? AM_ENC_OK : AM_ENC_E_INFER;
}

/* ---- text to token sequence ---- */

static am_enc_status tokenizer_status(int rc) {
    switch (rc) {
    case AM_ENC_TOK_OK: return AM_ENC_OK;
    case AM_ENC_TOK_E_TEXT: return AM_ENC_E_TOKENIZE;
    case AM_ENC_TOK_E_OOM: return AM_ENC_E_OOM;
    default: return AM_ENC_E_ARG;
    }
}

/* Lengths to keep of two token lists so that together they fit `budget`:
 * only the longer one is cut while that is enough, otherwise both are cut to
 * half each (the reference "longest first" rule). */
static void pair_budget(size_t *first, size_t *second, size_t budget) {
    size_t shorter = *first < *second ? *first : *second;
    size_t longer = *first < *second ? *second : *first;
    int first_is_shorter = *first <= *second;
    if (shorter + longer <= budget) return;
    longer = shorter > budget ? shorter : (shorter > budget - shorter ? shorter : budget - shorter);
    if (shorter + longer > budget) {
        shorter = budget / 2;
        longer = shorter + budget % 2;
    }
    *first = first_is_shorter ? shorter : longer;
    *second = first_is_shorter ? longer : shorter;
}

/* [CLS] text [SEP], or [CLS] text [SEP] pair [SEP], in ctx->ids. */
static am_enc_status build_sequence(am_enc_ctx *ctx, const char *text, size_t text_len, const char *pair,
                                    size_t pair_len, uint32_t *out_n, am_enc_usage *usage) {
    const am_enc_model *m = ctx->m;
    const am_enc_tokenizer *tok = m->tokenizer;
    const size_t template_tokens = pair ? 3 : 2;
    const size_t budget = m->cfg.max_tokens - template_tokens;
    am_enc_ids a = {0}, b = {0};
    size_t keep_a, keep_b = 0, n = 0;
    am_enc_status st;

    st = tokenizer_status(am_enc_tokenizer_encode(tok, (const uint8_t *)text, text_len, &a));
    if (st == AM_ENC_OK && pair)
        st = tokenizer_status(am_enc_tokenizer_encode(tok, (const uint8_t *)pair, pair_len, &b));
    if (st != AM_ENC_OK) {
        am_enc_ids_free(&a);
        am_enc_ids_free(&b);
        return st;
    }

    keep_a = a.n;
    if (pair) {
        keep_b = b.n;
        pair_budget(&keep_a, &keep_b, budget);
    } else if (keep_a > budget) {
        keep_a = budget;
    }

    ctx->ids[n++] = m->cfg.cls_token_id;
    if (keep_a) memcpy(ctx->ids + n, a.v, keep_a * sizeof(int32_t));
    n += keep_a;
    ctx->ids[n++] = m->cfg.sep_token_id;
    if (pair) {
        if (keep_b) memcpy(ctx->ids + n, b.v, keep_b * sizeof(int32_t));
        n += keep_b;
        ctx->ids[n++] = m->cfg.sep_token_id;
    }
    if (usage) {
        usage->token_count = (uint32_t)n;
        usage->truncated = keep_a < a.n || keep_b < b.n;
    }
    *out_n = (uint32_t)n;
    am_enc_ids_free(&a);
    am_enc_ids_free(&b);
    return AM_ENC_OK;
}

/* ---- public calls ---- */

am_enc_status am_enc_tokenize(am_enc_ctx *ctx, const char *text, size_t text_len, const char *pair,
                              size_t pair_len, int32_t *out_ids, uint32_t out_cap, uint32_t *out_n,
                              am_enc_usage *usage) {
    uint32_t n = 0;
    am_enc_status st;
    if (!ctx || !out_ids || !out_n || (!text && text_len) || (!pair && pair_len)) return AM_ENC_E_ARG;
    if ((st = build_sequence(ctx, text ? text : "", text_len, pair, pair_len, &n, usage)) != AM_ENC_OK)
        return st;
    if (n > out_cap) return AM_ENC_E_ARG;
    memcpy(out_ids, ctx->ids, (size_t)n * sizeof(int32_t));
    *out_n = n;
    return AM_ENC_OK;
}

am_enc_status am_enc_embed(am_enc_ctx *ctx, const char *text, size_t text_len, float *out,
                           uint32_t out_cap, am_enc_usage *usage) {
    uint32_t n = 0;
    am_enc_status st;
    if (!ctx || !out || (!text && text_len)) return AM_ENC_E_ARG;
    if (ctx->m->cfg.kind != AM_ENC_KIND_EMBEDDER || out_cap < ctx->m->cfg.hidden_size) return AM_ENC_E_ARG;
    if ((st = build_sequence(ctx, text ? text : "", text_len, NULL, 0, &n, usage)) != AM_ENC_OK) return st;
    return encode(ctx, ctx->ids, n, out);
}

am_enc_status am_enc_score(am_enc_ctx *ctx, const char *query, size_t query_len, const char *text,
                           size_t text_len, float *out_score, am_enc_usage *usage) {
    float *first;
    uint32_t n = 0;
    am_enc_status st;
    if (!ctx || !out_score || (!query && query_len) || (!text && text_len)) return AM_ENC_E_ARG;
    if (ctx->m->cfg.kind != AM_ENC_KIND_RERANKER) return AM_ENC_E_ARG;
    st = build_sequence(ctx, query ? query : "", query_len, text ? text : "", text_len, &n, usage);
    if (st != AM_ENC_OK) return st;
    first = (float *)malloc((size_t)ctx->m->cfg.hidden_size * sizeof(float));
    if (!first) return AM_ENC_E_OOM;
    st = encode(ctx, ctx->ids, n, first);
    if (st == AM_ENC_OK) st = rerank_head(ctx->m, first, out_score);
    free(first);
    return st;
}
