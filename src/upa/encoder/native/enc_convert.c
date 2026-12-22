/* enc_convert.c — builds a package (manifest.json, weights.bin, tokenizer.json)
 * from the files a publisher ships on Hugging Face. Nothing is downloaded and
 * no file other than the three package files is written.
 *
 * Files read, all inside `publisher_dir`:
 *   both kinds   config.json, model.safetensors, tokenizer.json, modules.json,
 *                1_Pooling/config.json
 *   embedder     sentence_bert_config.json
 *   reranker     2_Dense/, 3_LayerNorm/ and 4_Dense/ (each config.json and
 *                model.safetensors), config_sentence_transformers.json,
 *                tokenizer_config.json
 *
 * Every setting the engine depends on is checked against what it implements;
 * a model that needs anything else is refused rather than converted loosely.
 * Weights stored as 16-bit bfloat16 are widened to 32-bit floats, which is exact. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "enc_internal.h"
#include "json.h"
#include "safetensors.h"

#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define CONFIG_MAX_BYTES ((size_t)1 << 20)
#define ACT_GELU "torch.nn.modules.activation.GELU"
#define ACT_IDENTITY "torch.nn.modules.linear.Identity"

/* ---- reading the publisher's JSON files ---- */

typedef struct json_file {
    char *text;
    am_json_doc *doc;
    int root;
} json_file;

static void json_close(json_file *jf) {
    free(jf->text);
    free(jf->doc);
    jf->text = NULL;
    jf->doc = NULL;
}

/* Open `<dir>/<rel>`, which must hold a JSON object or (want_array) a JSON array. */
static am_enc_status json_open(const char *dir, const char *rel, int want_array, json_file *jf) {
    char path[AM_ENC_PATH_MAX];
    size_t len = 0;
    int rc;
    memset(jf, 0, sizeof(*jf));
    if (am_enc_path_join(path, sizeof path, dir, rel) != 0) return AM_ENC_E_ARG;
    rc = am_enc_read_file(path, CONFIG_MAX_BYTES, &jf->text, &len);
    if (rc == AM_ENC_READ_MISSING) return AM_ENC_E_MISSING;
    if (rc != AM_ENC_READ_OK) return AM_ENC_E_IO;
    jf->doc = (am_json_doc *)malloc(sizeof(*jf->doc));
    if (!jf->doc) {
        json_close(jf);
        return AM_ENC_E_OOM;
    }
    if (am_json_parse(jf->doc, jf->text, len) != 0 || jf->doc->n_toks < 1 ||
        jf->doc->toks[0].type != (want_array ? AM_JSON_ARRAY_BEGIN : AM_JSON_OBJECT_BEGIN)) {
        json_close(jf);
        return AM_ENC_E_INVALID_PACKAGE;
    }
    jf->root = 0;
    return AM_ENC_OK;
}

static int j_long(const json_file *jf, int obj, const char *key, long *out) {
    int t = am_json_object_get_unique(jf->doc, obj, key);
    return (t < 0 || am_json_number_long(jf->doc, t, out) != 0) ? -1 : 0;
}

static int j_u32(const json_file *jf, int obj, const char *key, uint32_t *out) {
    long v = 0;
    if (j_long(jf, obj, key, &v) != 0 || v < 0 || v > 0x7fffffffL) return -1;
    *out = (uint32_t)v;
    return 0;
}

static int j_double(const json_file *jf, int obj, const char *key, double *out) {
    int t = am_json_object_get_unique(jf->doc, obj, key);
    return (t < 0 || am_json_number_double(jf->doc, t, out) != 0) ? -1 : 0;
}

static int j_str_is(const json_file *jf, int obj, const char *key, const char *want) {
    char buf[AM_JSON_MAX_STR];
    int t = am_json_object_get_unique(jf->doc, obj, key);
    return t >= 0 && am_json_string_copy(jf->doc, t, buf, sizeof buf) == 0 && strcmp(buf, want) == 0;
}

/* 1 when `key` is present with exactly this boolean. */
static int j_bool_is(const json_file *jf, int obj, const char *key, int want) {
    int t = am_json_object_get_unique(jf->doc, obj, key);
    return t >= 0 && jf->doc->toks[t].type == (want ? AM_JSON_TRUE : AM_JSON_FALSE);
}

/* 1 when `key` is missing or false: an optional feature that must be off. */
static int j_absent_or_false(const json_file *jf, int obj, const char *key) {
    int t = am_json_object_get(jf->doc, obj, key);
    return t < 0 || jf->doc->toks[t].type == AM_JSON_FALSE;
}

static int j_object(const json_file *jf, int obj, const char *key) {
    int t = am_json_object_get_unique(jf->doc, obj, key);
    return (t >= 0 && jf->doc->toks[t].type == AM_JSON_OBJECT_BEGIN) ? t : -1;
}

/* ---- settings ---- */

/* Either the newer "rope_parameters" object or the older two top-level keys. */
static am_enc_status read_rope_thetas(const json_file *jf, am_enc_config *c) {
    int params = am_json_object_get(jf->doc, jf->root, "rope_parameters");
    if (params >= 0) {
        int full = j_object(jf, params, "full_attention");
        int sliding = j_object(jf, params, "sliding_attention");
        if (jf->doc->toks[params].type != AM_JSON_OBJECT_BEGIN || full < 0 || sliding < 0)
            return AM_ENC_E_UNSUPPORTED;
        if (!j_str_is(jf, full, "rope_type", "default") || !j_str_is(jf, sliding, "rope_type", "default"))
            return AM_ENC_E_UNSUPPORTED;
        if (j_double(jf, full, "rope_theta", &c->global_rope_theta) != 0 ||
            j_double(jf, sliding, "rope_theta", &c->local_rope_theta) != 0)
            return AM_ENC_E_UNSUPPORTED;
        return AM_ENC_OK;
    }
    if (j_double(jf, jf->root, "global_rope_theta", &c->global_rope_theta) != 0) return AM_ENC_E_UNSUPPORTED;
    {
        /* A missing or null local theta means the local layers use the global one. */
        int local = am_json_object_get(jf->doc, jf->root, "local_rope_theta");
        if (local < 0 || jf->doc->toks[local].type == AM_JSON_NULL) {
            c->local_rope_theta = c->global_rope_theta;
        } else if (j_double(jf, jf->root, "local_rope_theta", &c->local_rope_theta) != 0) {
            return AM_ENC_E_UNSUPPORTED;
        }
    }
    return AM_ENC_OK;
}

/* When the config lists each layer's attention type, it must be the pattern
 * the engine computes: whole-text attention every `global_every` layers. */
static am_enc_status check_layer_types(const json_file *jf, const am_enc_config *c) {
    int types = am_json_object_get(jf->doc, jf->root, "layer_types");
    uint32_t i;
    if (types < 0) return AM_ENC_OK;
    if (jf->doc->toks[types].type != AM_JSON_ARRAY_BEGIN ||
        am_json_container_count(jf->doc, types) != (int)c->num_layers)
        return AM_ENC_E_UNSUPPORTED;
    for (i = 0; i < c->num_layers; i++) {
        const char *want = (i % c->global_every == 0) ? "full_attention" : "sliding_attention";
        char got[32];
        int el = am_json_array_at(jf->doc, types, (int)i);
        if (el < 0 || am_json_string_copy(jf->doc, el, got, sizeof got) != 0 || strcmp(got, want) != 0)
            return AM_ENC_E_UNSUPPORTED;
    }
    return AM_ENC_OK;
}

/* config.json: the encoder's sizes, and proof that it is the variant implemented. */
static am_enc_status read_model_config(const char *dir, am_enc_config *c, uint32_t *max_positions) {
    json_file jf;
    long cls = 0, sep = 0;
    am_enc_status st = json_open(dir, "config.json", 0, &jf);
    if (st != AM_ENC_OK) return st;
    st = AM_ENC_E_UNSUPPORTED;
    if (!j_str_is(&jf, jf.root, "model_type", "modernbert")) goto done;
    if (!j_str_is(&jf, jf.root, "hidden_activation", "gelu")) goto done;
    /* No bias terms anywhere, and attention in both directions. */
    if (!j_bool_is(&jf, jf.root, "attention_bias", 0) || !j_bool_is(&jf, jf.root, "mlp_bias", 0) ||
        !j_bool_is(&jf, jf.root, "norm_bias", 0))
        goto done;
    if (!j_absent_or_false(&jf, jf.root, "causal_mask") || !j_absent_or_false(&jf, jf.root, "is_causal"))
        goto done;
    if (j_u32(&jf, jf.root, "vocab_size", &c->vocab_size) != 0 ||
        j_u32(&jf, jf.root, "hidden_size", &c->hidden_size) != 0 ||
        j_u32(&jf, jf.root, "num_hidden_layers", &c->num_layers) != 0 ||
        j_u32(&jf, jf.root, "num_attention_heads", &c->num_heads) != 0 ||
        j_u32(&jf, jf.root, "intermediate_size", &c->intermediate_size) != 0 ||
        j_u32(&jf, jf.root, "max_position_embeddings", max_positions) != 0 ||
        j_u32(&jf, jf.root, "local_attention", &c->local_attention) != 0 ||
        j_u32(&jf, jf.root, "global_attn_every_n_layers", &c->global_every) != 0 ||
        j_double(&jf, jf.root, "norm_eps", &c->norm_eps) != 0 ||
        j_long(&jf, jf.root, "cls_token_id", &cls) != 0 || j_long(&jf, jf.root, "sep_token_id", &sep) != 0)
        goto done;
    if (cls < 0 || cls > 0x7fffffffL || sep < 0 || sep > 0x7fffffffL) goto done;
    c->cls_token_id = (int32_t)cls;
    c->sep_token_id = (int32_t)sep;
    if (c->global_every == 0) goto done;
    if ((st = read_rope_thetas(&jf, c)) != AM_ENC_OK) goto done;
    st = check_layer_types(&jf, c);
done:
    json_close(&jf);
    return st;
}

static am_enc_status check_module_count(const char *dir, int want) {
    json_file jf;
    am_enc_status st = json_open(dir, "modules.json", 1, &jf);
    if (st != AM_ENC_OK) return st;
    st = am_json_container_count(jf.doc, jf.root) == want ? AM_ENC_OK : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    return st;
}

/* Embedder: encoder, then "take the first token". Two steps, no normalising step. */
static am_enc_status read_embedder_settings(const char *dir, am_enc_config *c, uint32_t max_positions) {
    json_file jf;
    am_enc_status st;
    long dim = 0;
    if ((st = check_module_count(dir, 2)) != AM_ENC_OK) return st;

    if ((st = json_open(dir, "1_Pooling/config.json", 0, &jf)) != AM_ENC_OK) return st;
    st = (j_long(&jf, jf.root, "word_embedding_dimension", &dim) == 0 && dim == (long)c->hidden_size &&
          j_bool_is(&jf, jf.root, "pooling_mode_cls_token", 1) &&
          j_absent_or_false(&jf, jf.root, "pooling_mode_mean_tokens") &&
          j_absent_or_false(&jf, jf.root, "pooling_mode_max_tokens") &&
          j_absent_or_false(&jf, jf.root, "pooling_mode_mean_sqrt_len_tokens") &&
          j_absent_or_false(&jf, jf.root, "pooling_mode_weightedmean_tokens") &&
          j_absent_or_false(&jf, jf.root, "pooling_mode_lasttoken"))
             ? AM_ENC_OK
             : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    if (st != AM_ENC_OK) return st;

    if ((st = json_open(dir, "sentence_bert_config.json", 0, &jf)) != AM_ENC_OK) return st;
    st = (j_u32(&jf, jf.root, "max_seq_length", &c->max_tokens) == 0 && c->max_tokens <= max_positions &&
          j_absent_or_false(&jf, jf.root, "do_lower_case"))
             ? AM_ENC_OK
             : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    return st;
}

/* One `<n>_Dense/config.json` of the reranker head. */
static am_enc_status check_dense(const char *dir, const char *rel, long in, long out, int bias,
                                 const char *activation) {
    json_file jf;
    long got_in = 0, got_out = 0;
    am_enc_status st = json_open(dir, rel, 0, &jf);
    if (st != AM_ENC_OK) return st;
    st = (j_long(&jf, jf.root, "in_features", &got_in) == 0 && got_in == in &&
          j_long(&jf, jf.root, "out_features", &got_out) == 0 && got_out == out &&
          j_bool_is(&jf, jf.root, "bias", bias) && j_str_is(&jf, jf.root, "activation_function", activation))
             ? AM_ENC_OK
             : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    return st;
}

/* Reranker: encoder, first token, dense + GELU, normalisation, dense to one
 * number, and no activation on the final score. */
static am_enc_status read_reranker_settings(const char *dir, am_enc_config *c, uint32_t max_positions) {
    json_file jf;
    am_enc_status st;
    long dim = 0, H = (long)c->hidden_size;
    if ((st = check_module_count(dir, 5)) != AM_ENC_OK) return st;

    if ((st = json_open(dir, "1_Pooling/config.json", 0, &jf)) != AM_ENC_OK) return st;
    st = j_str_is(&jf, jf.root, "pooling_mode", "cls") ? AM_ENC_OK : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    if (st != AM_ENC_OK) return st;

    if ((st = check_dense(dir, "2_Dense/config.json", H, H, 0, ACT_GELU)) != AM_ENC_OK) return st;
    if ((st = json_open(dir, "3_LayerNorm/config.json", 0, &jf)) != AM_ENC_OK) return st;
    st = (j_long(&jf, jf.root, "dimension", &dim) == 0 && dim == H) ? AM_ENC_OK : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    if (st != AM_ENC_OK) return st;
    if ((st = check_dense(dir, "4_Dense/config.json", H, 1, 1, ACT_IDENTITY)) != AM_ENC_OK) return st;

    if ((st = json_open(dir, "config_sentence_transformers.json", 0, &jf)) != AM_ENC_OK) return st;
    st = (j_str_is(&jf, jf.root, "model_type", "CrossEncoder") &&
          j_str_is(&jf, jf.root, "activation_fn", ACT_IDENTITY))
             ? AM_ENC_OK
             : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    if (st != AM_ENC_OK) return st;

    if ((st = json_open(dir, "tokenizer_config.json", 0, &jf)) != AM_ENC_OK) return st;
    st = (j_u32(&jf, jf.root, "model_max_length", &c->max_tokens) == 0 && c->max_tokens <= max_positions)
             ? AM_ENC_OK
             : AM_ENC_E_UNSUPPORTED;
    json_close(&jf);
    return st;
}

/* ---- weights ---- */

typedef struct sources {
    am_st_file *encoder;    /* model.safetensors */
    am_st_file *head_dense; /* 2_Dense/model.safetensors */
    am_st_file *head_norm;  /* 3_LayerNorm/model.safetensors */
    am_st_file *head_out;   /* 4_Dense/model.safetensors */
} sources;

static am_enc_status open_weights(const char *dir, const char *rel, uint32_t want_tensors, am_st_file **out) {
    char path[AM_ENC_PATH_MAX];
    FILE *probe;
    am_st_file *f;
    if (am_enc_path_join(path, sizeof path, dir, rel) != 0) return AM_ENC_E_ARG;
    probe = fopen(path, "rb");
    if (!probe) return errno == ENOENT ? AM_ENC_E_MISSING : AM_ENC_E_IO;
    fclose(probe);
    f = (am_st_file *)calloc(1, sizeof(*f));
    if (!f) return AM_ENC_E_OOM;
    if (am_st_open(path, f, 1) != 0) {
        free(f);
        return AM_ENC_E_INVALID_PACKAGE;
    }
    /* A file with tensors the engine does not use is a different model. */
    if (f->n_tensors != want_tensors) {
        am_st_close(f);
        free(f);
        return AM_ENC_E_UNSUPPORTED;
    }
    *out = f;
    return AM_ENC_OK;
}

static void close_weights(am_st_file *f) {
    if (!f) return;
    am_st_close(f);
    free(f);
}

static void close_sources(sources *s) {
    close_weights(s->encoder);
    close_weights(s->head_dense);
    close_weights(s->head_norm);
    close_weights(s->head_out);
}

static am_enc_status open_sources(const char *dir, const am_enc_config *c, sources *s) {
    /* Per layer: Wqkv, Wo, mlp_norm, Wi, Wo; attn_norm from the second layer on. Plus three. */
    uint32_t encoder_tensors = 3 + c->num_layers * 5 + (c->num_layers - 1);
    am_enc_status st;
    memset(s, 0, sizeof(*s));
    if ((st = open_weights(dir, "model.safetensors", encoder_tensors, &s->encoder)) != AM_ENC_OK) return st;
    if (c->kind != AM_ENC_KIND_RERANKER) return AM_ENC_OK;
    if ((st = open_weights(dir, "2_Dense/model.safetensors", 1, &s->head_dense)) == AM_ENC_OK &&
        (st = open_weights(dir, "3_LayerNorm/model.safetensors", 2, &s->head_norm)) == AM_ENC_OK)
        st = open_weights(dir, "4_Dense/model.safetensors", 2, &s->head_out);
    if (st != AM_ENC_OK) close_sources(s);
    return st;
}

/* Copy tensor `name` into dst as 32-bit floats. It must have exactly the
 * shape [d0] (d1 == 0) or [d0, d1]. */
static am_enc_status fetch(const am_st_file *f, const char *name, uint64_t d0, uint64_t d1, float *dst) {
    const am_st_tensor *t = am_st_find(f, name);
    uint64_t n = d1 ? d0 * d1 : d0, i;
    if (!t) return AM_ENC_E_UNSUPPORTED;
    if (t->ndim != (d1 ? 2u : 1u) || (uint64_t)t->shape[0] != d0 || (d1 && (uint64_t)t->shape[1] != d1))
        return AM_ENC_E_UNSUPPORTED;
    if (strcmp(t->dtype, "F32") == 0) {
        if (am_st_copy_tensor(f, t, dst, n * sizeof(float), "F32") != 0) return AM_ENC_E_INVALID_PACKAGE;
    } else if (strcmp(t->dtype, "BF16") == 0) {
        /* bfloat16 is the upper half of a 32-bit float: widening adds sixteen zero bits. */
        uint16_t *half = (uint16_t *)malloc((size_t)n * sizeof(uint16_t));
        if (!half) return AM_ENC_E_OOM;
        if (am_st_copy_tensor(f, t, half, n * sizeof(uint16_t), "BF16") != 0) {
            free(half);
            return AM_ENC_E_INVALID_PACKAGE;
        }
        for (i = 0; i < n; i++) {
            uint32_t bits = (uint32_t)half[i] << 16;
            memcpy(&dst[i], &bits, sizeof bits);
        }
        free(half);
    } else {
        return AM_ENC_E_UNSUPPORTED;
    }
    for (i = 0; i < n; i++) {
        if (!isfinite(dst[i])) return AM_ENC_E_INVALID_PACKAGE;
    }
    return AM_ENC_OK;
}

/* Fill one tensor of weights.bin from the publisher's files. `scratch` holds
 * the publisher's Wi (2 * intermediate rows), which is stored as two halves. */
static am_enc_status fill_tensor(const sources *s, const am_enc_config *c, const am_enc_tensor *spec,
                                 float *dst, float *scratch) {
    const uint64_t V = c->vocab_size, H = c->hidden_size, I = c->intermediate_size;
    char name[96];
    am_enc_status st;
    switch (spec->role) {
    case AM_ENC_T_TOK_EMB:
        return fetch(s->encoder, "embeddings.tok_embeddings.weight", V, H, dst);
    case AM_ENC_T_EMB_NORM:
        return fetch(s->encoder, "embeddings.norm.weight", H, 0, dst);
    case AM_ENC_T_ATTN_NORM:
        snprintf(name, sizeof name, "layers.%u.attn_norm.weight", spec->layer);
        return fetch(s->encoder, name, H, 0, dst);
    case AM_ENC_T_WQKV:
        snprintf(name, sizeof name, "layers.%u.attn.Wqkv.weight", spec->layer);
        return fetch(s->encoder, name, 3 * H, H, dst);
    case AM_ENC_T_ATTN_OUT:
        snprintf(name, sizeof name, "layers.%u.attn.Wo.weight", spec->layer);
        return fetch(s->encoder, name, H, H, dst);
    case AM_ENC_T_MLP_NORM:
        snprintf(name, sizeof name, "layers.%u.mlp_norm.weight", spec->layer);
        return fetch(s->encoder, name, H, 0, dst);
    case AM_ENC_T_MLP_IN:
    case AM_ENC_T_MLP_GATE:
        snprintf(name, sizeof name, "layers.%u.mlp.Wi.weight", spec->layer);
        if ((st = fetch(s->encoder, name, 2 * I, H, scratch)) != AM_ENC_OK) return st;
        memcpy(dst, scratch + (spec->role == AM_ENC_T_MLP_GATE ? I * H : 0), (size_t)(I * H) * sizeof(float));
        return AM_ENC_OK;
    case AM_ENC_T_MLP_OUT:
        snprintf(name, sizeof name, "layers.%u.mlp.Wo.weight", spec->layer);
        return fetch(s->encoder, name, H, I, dst);
    case AM_ENC_T_FINAL_NORM:
        return fetch(s->encoder, "final_norm.weight", H, 0, dst);
    case AM_ENC_T_HEAD_DENSE:
        return fetch(s->head_dense, "linear.weight", H, H, dst);
    case AM_ENC_T_HEAD_NORM_W:
        return fetch(s->head_norm, "norm.weight", H, 0, dst);
    case AM_ENC_T_HEAD_NORM_B:
        return fetch(s->head_norm, "norm.bias", H, 0, dst);
    case AM_ENC_T_HEAD_OUT_W:
        return fetch(s->head_out, "linear.weight", 1, H, dst);
    case AM_ENC_T_HEAD_OUT_B:
        return fetch(s->head_out, "linear.bias", 1, 0, dst);
    }
    return AM_ENC_E_UNSUPPORTED;
}

/* weights.bin in memory: every tensor in layout order, zero padding between. */
static am_enc_status pack_weights(const char *dir, const am_enc_config *c, uint8_t **out, uint64_t *out_bytes) {
    am_enc_tensor *specs = (am_enc_tensor *)malloc(sizeof(am_enc_tensor) * AM_ENC_MAX_TENSORS);
    float *scratch = (float *)malloc((size_t)c->intermediate_size * 2 * c->hidden_size * sizeof(float));
    uint8_t *packed = NULL;
    uint64_t total = 0;
    uint32_t count, i;
    sources src;
    am_enc_status st = AM_ENC_E_OOM;

    memset(&src, 0, sizeof src);
    if (!specs || !scratch) goto done;
    count = am_enc_layout(c, specs, &total);
    packed = (uint8_t *)am_enc_aligned_alloc(AM_ENC_WEIGHT_ALIGN, (size_t)total);
    if (!packed) goto done;
    memset(packed, 0, (size_t)total);
    if ((st = open_sources(dir, c, &src)) != AM_ENC_OK) goto done;
    for (i = 0; i < count; i++) {
        st = fill_tensor(&src, c, &specs[i], (float *)(packed + specs[i].offset), scratch);
        if (st != AM_ENC_OK) goto done;
    }
    *out = packed;
    *out_bytes = total;
    packed = NULL;

done:
    close_sources(&src);
    am_enc_aligned_free(packed);
    free(scratch);
    free(specs);
    return st;
}

/* ---- writing the package ---- */

/* Only characters that need no JSON escaping and cannot leave a path segment. */
static int is_plain_name(const char *s, size_t max_len) {
    size_t i, n = strlen(s);
    if (n == 0 || n > max_len) return 0;
    for (i = 0; i < n; i++) {
        char ch = s[i];
        if (!((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') ||
              ch == '.' || ch == '_' || ch == '-' || ch == '/'))
            return 0;
    }
    return 1;
}

static am_enc_status write_manifest(const char *out_dir, const am_enc_config *c, const char *model_id,
                                    const char *revision, uint64_t weights_nbytes,
                                    const char *weights_sha256, const char *tokenizer_sha256) {
    char path[AM_ENC_PATH_MAX], text[4096];
    int n;
    if (am_enc_path_join(path, sizeof path, out_dir, AM_ENC_MANIFEST_FILE) != 0) return AM_ENC_E_ARG;
    n = snprintf(text, sizeof text,
                 "{\n"
                 "  \"schema_version\": %d,\n"
                 "  \"kind\": \"%s\",\n"
                 "  \"architecture\": \"%s\",\n"
                 "  \"model_id\": \"%s\",\n"
                 "  \"source_revision\": \"%s\",\n"
                 "  \"vocab_size\": %u,\n"
                 "  \"hidden_size\": %u,\n"
                 "  \"num_layers\": %u,\n"
                 "  \"num_heads\": %u,\n"
                 "  \"intermediate_size\": %u,\n"
                 "  \"max_tokens\": %u,\n"
                 "  \"local_attention\": %u,\n"
                 "  \"global_attn_every_n_layers\": %u,\n"
                 "  \"global_rope_theta\": %.9g,\n"
                 "  \"local_rope_theta\": %.9g,\n"
                 "  \"norm_eps\": %.9g,\n"
                 "  \"cls_token_id\": %d,\n"
                 "  \"sep_token_id\": %d,\n"
                 "  \"tensor_dtype\": \"f32\",\n"
                 "  \"weights_file\": \"%s\",\n"
                 "  \"weights_nbytes\": %llu,\n"
                 "  \"weights_sha256\": \"%s\",\n"
                 "  \"tokenizer_file\": \"%s\",\n"
                 "  \"tokenizer_sha256\": \"%s\"\n"
                 "}\n",
                 AM_ENC_SCHEMA_VERSION, am_enc_kind_name(c->kind), AM_ENC_ARCHITECTURE, model_id, revision,
                 c->vocab_size, c->hidden_size, c->num_layers, c->num_heads, c->intermediate_size,
                 c->max_tokens, c->local_attention, c->global_every, c->global_rope_theta,
                 c->local_rope_theta, c->norm_eps, (int)c->cls_token_id, (int)c->sep_token_id,
                 AM_ENC_WEIGHTS_FILE, (unsigned long long)weights_nbytes, weights_sha256,
                 AM_ENC_TOKENIZER_FILE, tokenizer_sha256);
    if (n < 0 || (size_t)n >= sizeof text) return AM_ENC_E_ARG;
    return am_enc_write_file_atomic(path, text, (size_t)n) == 0 ? AM_ENC_OK : AM_ENC_E_IO;
}

/* Copy the publisher's tokenizer.json unchanged and report its SHA-256. */
static am_enc_status copy_tokenizer(const char *dir, const char *out_dir, char sha256[65]) {
    char src[AM_ENC_PATH_MAX], dst[AM_ENC_PATH_MAX];
    char *text = NULL;
    size_t len = 0;
    am_enc_status st = AM_ENC_OK;
    int rc;
    if (am_enc_path_join(src, sizeof src, dir, AM_ENC_TOKENIZER_FILE) != 0 ||
        am_enc_path_join(dst, sizeof dst, out_dir, AM_ENC_TOKENIZER_FILE) != 0)
        return AM_ENC_E_ARG;
    rc = am_enc_read_file(src, AM_ENC_TOKENIZER_MAX_BYTES, &text, &len);
    if (rc == AM_ENC_READ_MISSING) return AM_ENC_E_MISSING;
    if (rc != AM_ENC_READ_OK) return AM_ENC_E_IO;
    if (am_enc_sha256_buf(text, len, sha256) != 0 || am_enc_write_file_atomic(dst, text, len) != 0)
        st = AM_ENC_E_IO;
    free(text);
    return st;
}

static am_enc_status write_weights(const char *out_dir, const uint8_t *packed, uint64_t nbytes,
                                   char sha256[65]) {
    char path[AM_ENC_PATH_MAX];
    if (am_enc_path_join(path, sizeof path, out_dir, AM_ENC_WEIGHTS_FILE) != 0) return AM_ENC_E_ARG;
    if (am_enc_sha256_buf(packed, (size_t)nbytes, sha256) != 0) return AM_ENC_E_IO;
    return am_enc_write_file_atomic(path, packed, (size_t)nbytes) == 0 ? AM_ENC_OK : AM_ENC_E_IO;
}

am_enc_status am_enc_convert(const char *publisher_dir, am_enc_kind kind, const char *model_id,
                             const char *source_revision, const char *out_package_dir) {
    am_enc_config c;
    am_enc_model *check = NULL;
    uint8_t *packed = NULL;
    uint64_t nbytes = 0;
    uint32_t max_positions = 0;
    char weights_sha256[65], tokenizer_sha256[65];
    am_enc_status st;

    if (!publisher_dir || !model_id || !source_revision || !out_package_dir) return AM_ENC_E_ARG;
    if (kind != AM_ENC_KIND_EMBEDDER && kind != AM_ENC_KIND_RERANKER) return AM_ENC_E_ARG;
    if (!is_plain_name(model_id, 127) || !is_plain_name(source_revision, 127)) return AM_ENC_E_ARG;

    memset(&c, 0, sizeof c);
    c.kind = kind;
    if ((st = read_model_config(publisher_dir, &c, &max_positions)) != AM_ENC_OK) return st;
    st = kind == AM_ENC_KIND_EMBEDDER ? read_embedder_settings(publisher_dir, &c, max_positions)
                                      : read_reranker_settings(publisher_dir, &c, max_positions);
    if (st != AM_ENC_OK) return st;
    if ((st = am_enc_config_check(&c)) != AM_ENC_OK) return st;

    if ((st = pack_weights(publisher_dir, &c, &packed, &nbytes)) != AM_ENC_OK) return st;
    if (mkdir(out_package_dir, 0755) != 0 && errno != EEXIST) {
        am_enc_aligned_free(packed);
        return AM_ENC_E_IO;
    }
    st = write_weights(out_package_dir, packed, nbytes, weights_sha256);
    am_enc_aligned_free(packed);
    if (st != AM_ENC_OK) return st;
    if ((st = copy_tokenizer(publisher_dir, out_package_dir, tokenizer_sha256)) != AM_ENC_OK) return st;
    st = write_manifest(out_package_dir, &c, model_id, source_revision, nbytes, weights_sha256,
                        tokenizer_sha256);
    if (st != AM_ENC_OK) return st;

    /* The package must load through the same checks `am` applies. */
    if ((st = am_enc_package_load(out_package_dir, kind, &check)) != AM_ENC_OK) return st;
    am_enc_package_unload(check);
    return AM_ENC_OK;
}
