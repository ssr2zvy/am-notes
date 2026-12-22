/* safetensors.c — bounds-checked reader; header via the fail-closed parser in json.c. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "safetensors.h"
#include "json.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int read_file(const char *path, uint8_t **out, uint64_t *out_size) {
    FILE *f = fopen(path, "rb");
    long sz;
    uint8_t *buf;
    if (!f) return -1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    sz = ftell(f);
    if (sz < 8) { fclose(f); return -1; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return -1; }
    buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) { fclose(f); return -1; }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) {
        free(buf); fclose(f); return -1;
    }
    fclose(f);
    *out = buf;
    *out_size = (uint64_t)sz;
    return 0;
}

/*
 * Parse safetensors header JSON with the parser in json.c.
 * Top-level object: keys = tensor names or "__metadata__".
 * Tensor value object requires unique dtype (string), shape (array of ints),
 * data_offsets (array of exactly 2 non-neg ints, end >= begin).
 * Rejects: duplicate tensor names, overlapping data ranges, OOB vs file size,
 * trailing junk, malformed JSON, missing fields, non-f32 if later filtered by caller.
 */
static int parse_header_strict(const char *json, size_t json_len, am_st_file *out, uint64_t file_size) {
    am_json_doc doc;
    int root, nkeys, i, j;
    int key_toks[AM_JSON_MAX_TOKENS];
    int val_toks[AM_JSON_MAX_TOKENS];

    if (am_json_parse(&doc, json, json_len) != 0) return -1;
    root = am_json_root_object(&doc);
    if (root < 0) return -1;

    /* Collect direct key/value pairs via unique walks */
    nkeys = am_json_container_count(&doc, root);
    if (nkeys < 0 || nkeys > AM_ST_MAX_TENSORS + 1) return -1; /* +1 for optional metadata */

    /* Rebuild child lists */
    {
        /* am_json_object_get_unique walks; we need all keys — iterate by counting */
        /* Use internal approach: for each possible we can't list keys without helper.
         * Walk tokens: depth 1 strings with parent root that are keys. */
        int ti = root + 1;
        int depth = doc.toks[root].depth;
        nkeys = 0;
        while (ti < doc.n_toks) {
            if ((doc.toks[ti].type == AM_JSON_OBJECT_END) && doc.toks[ti].parent == root &&
                doc.toks[ti].depth == depth)
                break;
            if (doc.toks[ti].parent == root && doc.toks[ti].type == AM_JSON_STRING) {
                int colon = ti + 1;
                int val;
                if (colon >= doc.n_toks || doc.toks[colon].type != AM_JSON_COLON) return -1;
                val = colon + 1;
                if (val >= doc.n_toks) return -1;
                if (nkeys >= (int)(sizeof key_toks / sizeof key_toks[0])) return -1;
                key_toks[nkeys] = ti;
                val_toks[nkeys] = val;
                nkeys++;
                /* skip value */
                if (doc.toks[val].type == AM_JSON_OBJECT_BEGIN || doc.toks[val].type == AM_JSON_ARRAY_BEGIN) {
                    int cont = val;
                    int d = doc.toks[val].depth;
                    ti = val + 1;
                    while (ti < doc.n_toks) {
                        if ((doc.toks[ti].type == AM_JSON_OBJECT_END || doc.toks[ti].type == AM_JSON_ARRAY_END) &&
                            doc.toks[ti].parent == cont && doc.toks[ti].depth == d) {
                            ti++;
                            break;
                        }
                        ti++;
                    }
                } else {
                    ti = val + 1;
                }
                if (ti < doc.n_toks && doc.toks[ti].type == AM_JSON_COMMA && doc.toks[ti].parent == root)
                    ti++;
                continue;
            }
            ti++;
        }
    }

    out->n_tensors = 0;
    for (i = 0; i < nkeys; i++) {
        char name[AM_ST_MAX_NAME];
        int v = val_toks[i];
        int shape_t, off_t, dtype_t, nd, k;
        long dim;
        uint64_t off0, off1;
        am_st_tensor *t;

        if (am_json_string_copy(&doc, key_toks[i], name, sizeof name) != 0) return -1;
        if (strcmp(name, "__metadata__") == 0) {
            /* metadata must be object; ignore contents */
            if (doc.toks[v].type != AM_JSON_OBJECT_BEGIN) return -1;
            continue;
        }
        if (doc.toks[v].type != AM_JSON_OBJECT_BEGIN) return -1;

        /* duplicate name? */
        for (j = 0; j < (int)out->n_tensors; j++) {
            if (strcmp(out->tensors[j].name, name) == 0) return -1;
        }
        if (out->n_tensors >= AM_ST_MAX_TENSORS) return -1;

        dtype_t = am_json_object_get_unique(&doc, v, "dtype");
        shape_t = am_json_object_get_unique(&doc, v, "shape");
        off_t = am_json_object_get_unique(&doc, v, "data_offsets");
        if (dtype_t < 0 || shape_t < 0 || off_t < 0) return -1;
        /* tensor object must not have unknown required-only — allow only these 3 keys */
        if (am_json_container_count(&doc, v) != 3) return -1;

        t = &out->tensors[out->n_tensors];
        memset(t, 0, sizeof(*t));
        strncpy(t->name, name, AM_ST_MAX_NAME - 1);
        if (am_json_string_copy(&doc, dtype_t, t->dtype, sizeof t->dtype) != 0) return -1;

        if (doc.toks[shape_t].type != AM_JSON_ARRAY_BEGIN) return -1;
        nd = am_json_container_count(&doc, shape_t);
        if (nd < 0 || nd > (int)AM_ST_MAX_DIMS) return -1;
        t->ndim = (uint32_t)nd;
        for (k = 0; k < nd; k++) {
            int el = am_json_array_at(&doc, shape_t, k);
            if (el < 0 || am_json_number_long(&doc, el, &dim) != 0) return -1;
            if (dim < 0) return -1;
            t->shape[k] = (int64_t)dim;
        }

        if (doc.toks[off_t].type != AM_JSON_ARRAY_BEGIN) return -1;
        if (am_json_container_count(&doc, off_t) != 2) return -1;
        {
            int e0 = am_json_array_at(&doc, off_t, 0);
            int e1 = am_json_array_at(&doc, off_t, 1);
            long a = 0, b = 0;
            if (e0 < 0 || e1 < 0) return -1;
            if (am_json_number_long(&doc, e0, &a) != 0) return -1;
            if (am_json_number_long(&doc, e1, &b) != 0) return -1;
            if (a < 0 || b < 0 || (uint64_t)b < (uint64_t)a) return -1;
            off0 = (uint64_t)a;
            off1 = (uint64_t)b;
        }
        t->data_begin = off0;
        t->data_end = off1;

        /* bounds vs file: data lives after header */
        /* file_size checked after data_offset known by caller — store relative offsets as-is */
        out->n_tensors++;
    }

    /* Overlap + OOB once data_offset known: deferred to am_st_open after header_len set */
    (void)file_size;
    return 0;
}

static int validate_ranges(am_st_file *f) {
    uint32_t i, j;
    uint64_t data_size;
    if (f->map_size < f->data_offset) return -1;
    data_size = f->map_size - f->data_offset;
    for (i = 0; i < f->n_tensors; i++) {
        am_st_tensor *a = &f->tensors[i];
        if (a->data_end < a->data_begin) return -1;
        if (a->data_end > data_size) return -1; /* OOB */
        for (j = i + 1; j < f->n_tensors; j++) {
            am_st_tensor *b = &f->tensors[j];
            /* overlap if ranges intersect */
            if (!(a->data_end <= b->data_begin || b->data_end <= a->data_begin))
                return -1;
        }
    }
    return 0;
}

int am_st_open(const char *path, am_st_file *out, int full_map) {
    uint8_t *buf = NULL;
    uint64_t sz = 0;
    uint64_t header_len = 0;
    (void)full_map;
    memset(out, 0, sizeof(*out));
    if (read_file(path, &buf, &sz) != 0) return -1;
    memcpy(&header_len, buf, 8);
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
#error "safetensors header length is little-endian"
#endif
    if (header_len == 0 || header_len + 8 > sz) { free(buf); return -1; }
    if (header_len > (16u << 20)) { free(buf); return -1; }
    if (parse_header_strict((const char *)(buf + 8), (size_t)header_len, out, sz) != 0) {
        free(buf); return -1;
    }
    out->header_len = header_len;
    out->data_offset = 8 + header_len;
    out->map = buf;
    out->map_size = sz;
    out->owns_map = 1;
    if (validate_ranges(out) != 0) {
        am_st_close(out);
        return -1;
    }
    return 0;
}

void am_st_close(am_st_file *f) {
    if (!f) return;
    if (f->owns_map && f->map) free(f->map);
    memset(f, 0, sizeof(*f));
}

const am_st_tensor *am_st_find(const am_st_file *f, const char *name) {
    uint32_t i;
    for (i = 0; i < f->n_tensors; i++) {
        if (strcmp(f->tensors[i].name, name) == 0) return &f->tensors[i];
    }
    return NULL;
}

uint64_t am_st_nbytes(const am_st_tensor *t) {
    return t->data_end - t->data_begin;
}

int am_st_copy_tensor(const am_st_file *f, const am_st_tensor *t,
                      void *dst, uint64_t dst_nbytes, const char *expect_dtype) {
    uint64_t nb, off;
    if (!f || !t || !dst || !f->map) return -1;
    if (expect_dtype && strcmp(t->dtype, expect_dtype) != 0) return -1;
    nb = am_st_nbytes(t);
    if (nb != dst_nbytes) return -1;
    off = f->data_offset + t->data_begin;
    if (off + nb > f->map_size) return -1;
    memcpy(dst, f->map + off, (size_t)nb);
    return 0;
}
