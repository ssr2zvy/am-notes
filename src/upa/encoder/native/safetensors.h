/* Native safetensors reader — bounds-checked, F32-focused. No Python. */
#ifndef AM_SAFETENSORS_H
#define AM_SAFETENSORS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AM_ST_MAX_TENSORS 256
#define AM_ST_MAX_NAME    256
#define AM_ST_MAX_DIMS    4

typedef struct am_st_tensor {
    char     name[AM_ST_MAX_NAME];
    char     dtype[16];          /* "F32", "F16", ... */
    uint32_t ndim;
    int64_t  shape[AM_ST_MAX_DIMS];
    uint64_t data_begin;         /* offset from start of data segment */
    uint64_t data_end;
} am_st_tensor;

typedef struct am_st_file {
    uint8_t     *map;            /* full file mapping or heap copy of header+selective */
    uint64_t     map_size;
    uint64_t     header_len;
    uint64_t     data_offset;    /* 8 + header_len */
    uint32_t     n_tensors;
    am_st_tensor tensors[AM_ST_MAX_TENSORS];
    int          owns_map;
} am_st_file;

/* Open path read-only; loads header and optionally full map (full_map!=0). */
int am_st_open(const char *path, am_st_file *out, int full_map);
void am_st_close(am_st_file *f);

const am_st_tensor *am_st_find(const am_st_file *f, const char *name);

/* Copy tensor bytes into dst; requires dst_nbytes == (data_end-data_begin).
 * Validates dtype if expect_dtype non-NULL (e.g. "F32"). Returns 0 ok. */
int am_st_copy_tensor(const am_st_file *f, const am_st_tensor *t,
                      void *dst, uint64_t dst_nbytes, const char *expect_dtype);

uint64_t am_st_nbytes(const am_st_tensor *t);

#ifdef __cplusplus
}
#endif
#endif
