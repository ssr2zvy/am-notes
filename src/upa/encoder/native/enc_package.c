/* enc_package.c — loads a model package and refuses anything it cannot
 * verify: the manifest must have exactly the expected keys, weights.bin must
 * have exactly the size the manifest's settings imply and the SHA-256 the
 * manifest states, and tokenizer.json must match its stated SHA-256 and agree
 * with the manifest on the template token ids. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "enc_internal.h"
#include "json.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- settings and layout ---- */

am_enc_status am_enc_config_check(const am_enc_config *c) {
    uint32_t head_dim;
    if (c->kind != AM_ENC_KIND_EMBEDDER && c->kind != AM_ENC_KIND_RERANKER) return AM_ENC_E_UNSUPPORTED;
    if (c->vocab_size < 2 || c->vocab_size > (1u << 22)) return AM_ENC_E_UNSUPPORTED;
    if (c->hidden_size < 8 || c->hidden_size > 4096) return AM_ENC_E_UNSUPPORTED;
    if (c->num_layers < 1 || c->num_layers > AM_ENC_MAX_LAYERS) return AM_ENC_E_UNSUPPORTED;
    if (c->num_heads < 1 || c->num_heads > 64 || c->hidden_size % c->num_heads != 0) return AM_ENC_E_UNSUPPORTED;
    head_dim = c->hidden_size / c->num_heads;
    if (head_dim % 2 != 0) return AM_ENC_E_UNSUPPORTED; /* rotary positions pair up dimensions */
    if (head_dim > AM_ENC_MAX_HEAD_DIM) return AM_ENC_E_UNSUPPORTED;
    if (c->intermediate_size < 1 || c->intermediate_size > 16384) return AM_ENC_E_UNSUPPORTED;
    if (c->max_tokens < 3 || c->max_tokens > 65536) return AM_ENC_E_UNSUPPORTED;
    if (c->local_attention < 2 || c->local_attention > 65536 || c->local_attention % 2 != 0)
        return AM_ENC_E_UNSUPPORTED;
    if (c->global_every < 1 || c->global_every > AM_ENC_MAX_LAYERS) return AM_ENC_E_UNSUPPORTED;
    if (!(c->global_rope_theta > 1.0) || !(c->global_rope_theta <= 1e9)) return AM_ENC_E_UNSUPPORTED;
    if (!(c->local_rope_theta > 1.0) || !(c->local_rope_theta <= 1e9)) return AM_ENC_E_UNSUPPORTED;
    if (!(c->norm_eps > 0.0) || !(c->norm_eps <= 1e-2)) return AM_ENC_E_UNSUPPORTED;
    if (c->cls_token_id < 0 || (uint32_t)c->cls_token_id >= c->vocab_size) return AM_ENC_E_INVALID_PACKAGE;
    if (c->sep_token_id < 0 || (uint32_t)c->sep_token_id >= c->vocab_size) return AM_ENC_E_INVALID_PACKAGE;
    if (c->cls_token_id == c->sep_token_id) return AM_ENC_E_INVALID_PACKAGE;
    return AM_ENC_OK;
}

static void layout_add(am_enc_tensor *specs, uint32_t *count, uint64_t *cursor, am_enc_role role,
                       uint32_t layer, uint64_t n_floats) {
    am_enc_tensor *t = &specs[(*count)++];
    *cursor = (*cursor + (AM_ENC_WEIGHT_ALIGN - 1)) & ~((uint64_t)AM_ENC_WEIGHT_ALIGN - 1);
    t->role = role;
    t->layer = layer;
    t->n_floats = n_floats;
    t->offset = *cursor;
    *cursor += n_floats * sizeof(float);
}

uint32_t am_enc_layout(const am_enc_config *c, am_enc_tensor specs[AM_ENC_MAX_TENSORS],
                       uint64_t *total_bytes) {
    const uint64_t V = c->vocab_size, H = c->hidden_size, I = c->intermediate_size;
    uint32_t count = 0, layer;
    uint64_t cursor = 0;

    layout_add(specs, &count, &cursor, AM_ENC_T_TOK_EMB, 0, V * H);
    layout_add(specs, &count, &cursor, AM_ENC_T_EMB_NORM, 0, H);
    for (layer = 0; layer < c->num_layers; layer++) {
        /* The first layer has no normalisation before attention. */
        if (layer > 0) layout_add(specs, &count, &cursor, AM_ENC_T_ATTN_NORM, layer, H);
        layout_add(specs, &count, &cursor, AM_ENC_T_WQKV, layer, 3 * H * H);
        layout_add(specs, &count, &cursor, AM_ENC_T_ATTN_OUT, layer, H * H);
        layout_add(specs, &count, &cursor, AM_ENC_T_MLP_NORM, layer, H);
        layout_add(specs, &count, &cursor, AM_ENC_T_MLP_IN, layer, I * H);
        layout_add(specs, &count, &cursor, AM_ENC_T_MLP_GATE, layer, I * H);
        layout_add(specs, &count, &cursor, AM_ENC_T_MLP_OUT, layer, H * I);
    }
    layout_add(specs, &count, &cursor, AM_ENC_T_FINAL_NORM, 0, H);
    if (c->kind == AM_ENC_KIND_RERANKER) {
        layout_add(specs, &count, &cursor, AM_ENC_T_HEAD_DENSE, 0, H * H);
        layout_add(specs, &count, &cursor, AM_ENC_T_HEAD_NORM_W, 0, H);
        layout_add(specs, &count, &cursor, AM_ENC_T_HEAD_NORM_B, 0, H);
        layout_add(specs, &count, &cursor, AM_ENC_T_HEAD_OUT_W, 0, H);
        layout_add(specs, &count, &cursor, AM_ENC_T_HEAD_OUT_B, 0, 1);
    }
    *total_bytes = cursor;
    return count;
}

/* Point the model's tensor fields into its weights buffer. */
static void bind_tensors(am_enc_model *m, const am_enc_tensor *specs, uint32_t count) {
    uint32_t i;
    for (i = 0; i < count; i++) {
        const float *p = (const float *)(m->weights + specs[i].offset);
        am_enc_layer *layer = &m->layers[specs[i].layer];
        switch (specs[i].role) {
        case AM_ENC_T_TOK_EMB: m->tok_emb = p; break;
        case AM_ENC_T_EMB_NORM: m->emb_norm = p; break;
        case AM_ENC_T_ATTN_NORM: layer->attn_norm = p; break;
        case AM_ENC_T_WQKV: layer->wqkv = p; break;
        case AM_ENC_T_ATTN_OUT: layer->attn_out = p; break;
        case AM_ENC_T_MLP_NORM: layer->mlp_norm = p; break;
        case AM_ENC_T_MLP_IN: layer->mlp_in = p; break;
        case AM_ENC_T_MLP_GATE: layer->mlp_gate = p; break;
        case AM_ENC_T_MLP_OUT: layer->mlp_out = p; break;
        case AM_ENC_T_FINAL_NORM: m->final_norm = p; break;
        case AM_ENC_T_HEAD_DENSE: m->head_dense = p; break;
        case AM_ENC_T_HEAD_NORM_W: m->head_norm_w = p; break;
        case AM_ENC_T_HEAD_NORM_B: m->head_norm_b = p; break;
        case AM_ENC_T_HEAD_OUT_W: m->head_out_w = p; break;
        case AM_ENC_T_HEAD_OUT_B: m->head_out_b = p; break;
        }
    }
}

/* ---- manifest ---- */

typedef struct manifest {
    am_enc_config cfg;
    char model_id[128];
    char weights_sha256[65];
    char tokenizer_sha256[65];
    uint64_t weights_nbytes;
} manifest;

/* Every key a manifest has; no other key is accepted. */
static const char *const MANIFEST_KEYS[] = {
    "schema_version", "kind", "architecture", "model_id", "source_revision", "vocab_size",
    "hidden_size", "num_layers", "num_heads", "intermediate_size", "max_tokens", "local_attention",
    "global_attn_every_n_layers", "global_rope_theta", "local_rope_theta", "norm_eps",
    "cls_token_id", "sep_token_id", "tensor_dtype", "weights_file", "weights_nbytes",
    "weights_sha256", "tokenizer_file", "tokenizer_sha256",
};
#define MANIFEST_KEY_COUNT ((int)(sizeof MANIFEST_KEYS / sizeof MANIFEST_KEYS[0]))

static int get_long(const am_json_doc *d, int obj, const char *key, long lo, long hi, long *out) {
    int t = am_json_object_get_unique(d, obj, key);
    if (t < 0 || am_json_number_long(d, t, out) != 0) return -1;
    return (*out < lo || *out > hi) ? -1 : 0;
}

static int get_u32(const am_json_doc *d, int obj, const char *key, uint32_t *out) {
    long v = 0;
    if (get_long(d, obj, key, 0, 0x7fffffffL, &v) != 0) return -1;
    *out = (uint32_t)v;
    return 0;
}

static int get_double(const am_json_doc *d, int obj, const char *key, double *out) {
    int t = am_json_object_get_unique(d, obj, key);
    if (t < 0 || am_json_number_double(d, t, out) != 0) return -1;
    return isfinite(*out) ? 0 : -1;
}

static int get_str(const am_json_doc *d, int obj, const char *key, char *dst, size_t dst_sz) {
    int t = am_json_object_get_unique(d, obj, key);
    if (t < 0) return -1;
    return am_json_string_copy(d, t, dst, dst_sz);
}

static int str_is(const am_json_doc *d, int obj, const char *key, const char *want) {
    char buf[AM_JSON_MAX_STR];
    return get_str(d, obj, key, buf, sizeof buf) == 0 && strcmp(buf, want) == 0;
}

static int is_sha256_hex(const char *s) {
    size_t i;
    if (strlen(s) != 64) return 0;
    for (i = 0; i < 64; i++) {
        if (!((s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'f'))) return 0;
    }
    return 1;
}

static am_enc_status parse_manifest(const char *json, size_t len, manifest *m) {
    am_json_doc *doc = (am_json_doc *)malloc(sizeof(*doc));
    am_enc_status st = AM_ENC_E_INVALID_PACKAGE;
    char kind[32], revision[128];
    long version = 0, nbytes = 0, cls = 0, sep = 0;
    int root, k;

    if (!doc) return AM_ENC_E_OOM;
    memset(m, 0, sizeof(*m));
    if (am_json_parse(doc, json, len) != 0) goto done;
    root = am_json_root_object(doc);
    if (root < 0) goto done;
    if (am_json_container_count(doc, root) != MANIFEST_KEY_COUNT) goto done;
    for (k = 0; k < MANIFEST_KEY_COUNT; k++) {
        if (am_json_object_get_unique(doc, root, MANIFEST_KEYS[k]) < 0) goto done;
    }

    if (get_long(doc, root, "schema_version", 0, 1000, &version) != 0) goto done;
    st = AM_ENC_E_UNSUPPORTED;
    if (version != AM_ENC_SCHEMA_VERSION) goto done;
    if (!str_is(doc, root, "architecture", AM_ENC_ARCHITECTURE)) goto done;
    if (!str_is(doc, root, "tensor_dtype", "f32")) goto done;
    if (!str_is(doc, root, "weights_file", AM_ENC_WEIGHTS_FILE)) goto done;
    if (!str_is(doc, root, "tokenizer_file", AM_ENC_TOKENIZER_FILE)) goto done;
    if (get_str(doc, root, "kind", kind, sizeof kind) != 0) goto done;
    if (strcmp(kind, "embedder") == 0) m->cfg.kind = AM_ENC_KIND_EMBEDDER;
    else if (strcmp(kind, "reranker") == 0) m->cfg.kind = AM_ENC_KIND_RERANKER;
    else goto done;

    st = AM_ENC_E_INVALID_PACKAGE;
    if (get_str(doc, root, "model_id", m->model_id, sizeof m->model_id) != 0 || !m->model_id[0]) goto done;
    if (get_str(doc, root, "source_revision", revision, sizeof revision) != 0) goto done;
    if (get_u32(doc, root, "vocab_size", &m->cfg.vocab_size) != 0) goto done;
    if (get_u32(doc, root, "hidden_size", &m->cfg.hidden_size) != 0) goto done;
    if (get_u32(doc, root, "num_layers", &m->cfg.num_layers) != 0) goto done;
    if (get_u32(doc, root, "num_heads", &m->cfg.num_heads) != 0) goto done;
    if (get_u32(doc, root, "intermediate_size", &m->cfg.intermediate_size) != 0) goto done;
    if (get_u32(doc, root, "max_tokens", &m->cfg.max_tokens) != 0) goto done;
    if (get_u32(doc, root, "local_attention", &m->cfg.local_attention) != 0) goto done;
    if (get_u32(doc, root, "global_attn_every_n_layers", &m->cfg.global_every) != 0) goto done;
    if (get_double(doc, root, "global_rope_theta", &m->cfg.global_rope_theta) != 0) goto done;
    if (get_double(doc, root, "local_rope_theta", &m->cfg.local_rope_theta) != 0) goto done;
    if (get_double(doc, root, "norm_eps", &m->cfg.norm_eps) != 0) goto done;
    if (get_long(doc, root, "cls_token_id", 0, 0x7fffffffL, &cls) != 0) goto done;
    if (get_long(doc, root, "sep_token_id", 0, 0x7fffffffL, &sep) != 0) goto done;
    m->cfg.cls_token_id = (int32_t)cls;
    m->cfg.sep_token_id = (int32_t)sep;
    if (get_long(doc, root, "weights_nbytes", 1, 0x7fffffffffffL, &nbytes) != 0) goto done;
    m->weights_nbytes = (uint64_t)nbytes;
    if (get_str(doc, root, "weights_sha256", m->weights_sha256, sizeof m->weights_sha256) != 0 ||
        !is_sha256_hex(m->weights_sha256))
        goto done;
    if (get_str(doc, root, "tokenizer_sha256", m->tokenizer_sha256, sizeof m->tokenizer_sha256) != 0 ||
        !is_sha256_hex(m->tokenizer_sha256))
        goto done;
    st = AM_ENC_OK;

done:
    free(doc);
    return st;
}

/* ---- load ---- */

static am_enc_status load_tokenizer(const char *path, const manifest *man, am_enc_tokenizer **out) {
    char *json = NULL;
    size_t len = 0;
    char measured[65];
    int rc = am_enc_read_file(path, AM_ENC_TOKENIZER_MAX_BYTES, &json, &len);
    if (rc == AM_ENC_READ_MISSING) return AM_ENC_E_MISSING;
    if (rc != AM_ENC_READ_OK) return AM_ENC_E_IO;
    if (am_enc_sha256_buf(json, len, measured) != 0 || strcmp(measured, man->tokenizer_sha256) != 0) {
        free(json);
        return AM_ENC_E_INVALID_PACKAGE;
    }
    rc = am_enc_tokenizer_load(json, len, out);
    free(json);
    switch (rc) {
    case AM_ENC_TOK_OK: break;
    case AM_ENC_TOK_E_UNSUPPORTED: return AM_ENC_E_UNSUPPORTED;
    case AM_ENC_TOK_E_OOM: return AM_ENC_E_OOM;
    default: return AM_ENC_E_INVALID_PACKAGE;
    }
    /* The tokenizer and the manifest must describe the same model, and a
     * length limit the tokenizer states must be the one the engine applies. */
    if (am_enc_tokenizer_cls(*out) != man->cfg.cls_token_id ||
        am_enc_tokenizer_sep(*out) != man->cfg.sep_token_id ||
        am_enc_tokenizer_id_count(*out) > man->cfg.vocab_size ||
        (am_enc_tokenizer_max_length(*out) != 0 &&
         am_enc_tokenizer_max_length(*out) != man->cfg.max_tokens)) {
        am_enc_tokenizer_free(*out);
        *out = NULL;
        return AM_ENC_E_INVALID_PACKAGE;
    }
    return AM_ENC_OK;
}

static am_enc_status load_weights(const char *path, const manifest *man, uint64_t expected_bytes,
                                  uint8_t **out) {
    char measured[65];
    uint8_t *weights;
    int rc;
    if (man->weights_nbytes != expected_bytes) return AM_ENC_E_INVALID_PACKAGE;
    weights = (uint8_t *)am_enc_aligned_alloc(AM_ENC_WEIGHT_ALIGN, (size_t)expected_bytes);
    if (!weights) return AM_ENC_E_OOM;
    rc = am_enc_read_exact(path, weights, expected_bytes);
    if (rc != AM_ENC_READ_OK) {
        am_enc_aligned_free(weights);
        return rc == AM_ENC_READ_MISSING ? AM_ENC_E_MISSING : AM_ENC_E_INVALID_PACKAGE;
    }
    if (am_enc_sha256_buf(weights, (size_t)expected_bytes, measured) != 0 ||
        strcmp(measured, man->weights_sha256) != 0) {
        am_enc_aligned_free(weights);
        return AM_ENC_E_INVALID_PACKAGE;
    }
    *out = weights;
    return AM_ENC_OK;
}

static void fill_info(am_enc_model *m, const manifest *man) {
    am_enc_model_info *info = &m->info;
    memset(info, 0, sizeof(*info));
    info->kind = m->cfg.kind;
    memcpy(info->model_id, man->model_id, sizeof info->model_id);
    memcpy(info->weights_sha256, man->weights_sha256, sizeof info->weights_sha256);
    info->hidden_size = m->cfg.hidden_size;
    info->num_layers = m->cfg.num_layers;
    info->num_heads = m->cfg.num_heads;
    info->intermediate_size = m->cfg.intermediate_size;
    info->max_tokens = m->cfg.max_tokens;
    info->vocab_size = m->cfg.vocab_size;
    info->weights_nbytes = m->weights_nbytes;
}

am_enc_status am_enc_package_load(const char *package_dir, am_enc_kind expect, am_enc_model **out) {
    char manifest_path[AM_ENC_PATH_MAX], weights_path[AM_ENC_PATH_MAX], tokenizer_path[AM_ENC_PATH_MAX];
    am_enc_tensor *specs = NULL;
    am_enc_model *m = NULL;
    manifest man;
    char *json = NULL;
    size_t json_len = 0;
    uint64_t total = 0;
    uint32_t count;
    am_enc_status st;
    int rc;

    if (!package_dir || !out) return AM_ENC_E_ARG;
    *out = NULL;
    if (am_enc_path_join(manifest_path, sizeof manifest_path, package_dir, AM_ENC_MANIFEST_FILE) != 0 ||
        am_enc_path_join(weights_path, sizeof weights_path, package_dir, AM_ENC_WEIGHTS_FILE) != 0 ||
        am_enc_path_join(tokenizer_path, sizeof tokenizer_path, package_dir, AM_ENC_TOKENIZER_FILE) != 0)
        return AM_ENC_E_ARG;

    rc = am_enc_read_file(manifest_path, AM_ENC_MANIFEST_MAX_BYTES, &json, &json_len);
    if (rc == AM_ENC_READ_MISSING) return AM_ENC_E_MISSING;
    if (rc != AM_ENC_READ_OK) return AM_ENC_E_IO;
    st = parse_manifest(json, json_len, &man);
    free(json);
    if (st != AM_ENC_OK) return st;
    if (man.cfg.kind != expect) return AM_ENC_E_UNSUPPORTED;
    if ((st = am_enc_config_check(&man.cfg)) != AM_ENC_OK) return st;

    specs = (am_enc_tensor *)malloc(sizeof(am_enc_tensor) * AM_ENC_MAX_TENSORS);
    m = (am_enc_model *)calloc(1, sizeof(*m));
    if (!specs || !m) {
        st = AM_ENC_E_OOM;
        goto fail;
    }
    m->cfg = man.cfg;
    count = am_enc_layout(&m->cfg, specs, &total);

    if ((st = load_weights(weights_path, &man, total, &m->weights)) != AM_ENC_OK) goto fail;
    m->weights_nbytes = total;
    if ((st = load_tokenizer(tokenizer_path, &man, &m->tokenizer)) != AM_ENC_OK) goto fail;

    bind_tensors(m, specs, count);
    fill_info(m, &man);
    free(specs);
    *out = m;
    return AM_ENC_OK;

fail:
    free(specs);
    am_enc_package_unload(m);
    return st;
}

void am_enc_package_unload(am_enc_model *model) {
    if (!model) return;
    am_enc_tokenizer_free(model->tokenizer);
    am_enc_aligned_free(model->weights);
    free(model);
}

am_enc_status am_enc_package_info(const am_enc_model *model, am_enc_model_info *out) {
    if (!model || !out) return AM_ENC_E_ARG;
    *out = model->info;
    return AM_ENC_OK;
}

int am_enc_token_bytes(const am_enc_model *model, int32_t id, const uint8_t **bytes) {
    if (!model) return -1;
    return am_enc_tokenizer_token_bytes(model->tokenizer, id, bytes);
}
