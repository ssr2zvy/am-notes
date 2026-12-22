/* enc_util.c — helpers shared by the encoder's files: SHA-256, aligned
 * allocation, whole-file reads and atomic writes. No model knowledge here. */
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif

#include "enc_internal.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

const char *am_enc_status_str(am_enc_status s) {
    switch (s) {
    case AM_ENC_OK: return "ok";
    case AM_ENC_E_MISSING: return "missing";
    case AM_ENC_E_UNSUPPORTED: return "unsupported";
    case AM_ENC_E_INVALID_PACKAGE: return "invalid_package";
    case AM_ENC_E_TOKENIZE: return "tokenize";
    case AM_ENC_E_SHAPE: return "shape";
    case AM_ENC_E_OOM: return "oom";
    case AM_ENC_E_INFER: return "infer";
    case AM_ENC_E_IO: return "io";
    case AM_ENC_E_ARG: return "arg";
    default: return "unknown";
    }
}

const char *am_enc_kind_name(am_enc_kind kind) {
    switch (kind) {
    case AM_ENC_KIND_EMBEDDER: return "embedder";
    case AM_ENC_KIND_RERANKER: return "reranker";
    default: return "unknown";
    }
}

/* ---- memory ---- */

void *am_enc_aligned_alloc(size_t alignment, size_t size) {
    void *p = NULL;
    if (size == 0) return NULL;
    if (alignment < sizeof(void *)) alignment = sizeof(void *);
    if ((alignment & (alignment - 1)) != 0) return NULL;
    if (posix_memalign(&p, alignment, size) != 0) return NULL;
    return p;
}

void am_enc_aligned_free(void *p) { free(p); }

/* ---- SHA-256 ---- */

typedef struct sha256_state {
    uint64_t bitlen;
    uint32_t state[8];
    uint8_t data[64];
    uint32_t datalen;
} sha256_state;

static uint32_t rotr(uint32_t x, uint32_t n) { return (x >> n) | (x << (32u - n)); }

static void sha256_transform(sha256_state *ctx, const uint8_t data[64]) {
    static const uint32_t K[64] = {
        0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
        0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
        0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
        0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
        0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
        0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
        0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
        0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
    };
    uint32_t m[64], a, b, c, d, e, f, g, h, t1, t2;
    uint32_t i, j;
    for (i = 0, j = 0; i < 16; ++i, j += 4)
        m[i] = ((uint32_t)data[j] << 24) | ((uint32_t)data[j + 1] << 16) | ((uint32_t)data[j + 2] << 8) |
               (uint32_t)data[j + 3];
    for (; i < 64; ++i) {
        uint32_t s0 = rotr(m[i - 15], 7) ^ rotr(m[i - 15], 18) ^ (m[i - 15] >> 3);
        uint32_t s1 = rotr(m[i - 2], 17) ^ rotr(m[i - 2], 19) ^ (m[i - 2] >> 10);
        m[i] = m[i - 16] + s0 + m[i - 7] + s1;
    }
    a = ctx->state[0]; b = ctx->state[1]; c = ctx->state[2]; d = ctx->state[3];
    e = ctx->state[4]; f = ctx->state[5]; g = ctx->state[6]; h = ctx->state[7];
    for (i = 0; i < 64; ++i) {
        uint32_t S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        t1 = h + S1 + ch + K[i] + m[i];
        t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static void sha256_init(sha256_state *ctx) {
    ctx->datalen = 0;
    ctx->bitlen = 0;
    ctx->state[0] = 0x6a09e667u; ctx->state[1] = 0xbb67ae85u;
    ctx->state[2] = 0x3c6ef372u; ctx->state[3] = 0xa54ff53au;
    ctx->state[4] = 0x510e527fu; ctx->state[5] = 0x9b05688cu;
    ctx->state[6] = 0x1f83d9abu; ctx->state[7] = 0x5be0cd19u;
}

static void sha256_update(sha256_state *ctx, const uint8_t *data, size_t len) {
    size_t i = 0;
    /* Whole blocks straight from the input once the pending block is flushed. */
    while (i < len) {
        if (ctx->datalen == 0 && len - i >= 64) {
            sha256_transform(ctx, data + i);
            ctx->bitlen += 512;
            i += 64;
            continue;
        }
        ctx->data[ctx->datalen++] = data[i++];
        if (ctx->datalen == 64) {
            sha256_transform(ctx, ctx->data);
            ctx->bitlen += 512;
            ctx->datalen = 0;
        }
    }
}

static void sha256_final(sha256_state *ctx, uint8_t hash[32]) {
    uint32_t i = ctx->datalen;
    ctx->data[i++] = 0x80;
    if (ctx->datalen >= 56) {
        while (i < 64) ctx->data[i++] = 0x00;
        sha256_transform(ctx, ctx->data);
        i = 0;
    }
    while (i < 56) ctx->data[i++] = 0x00;
    ctx->bitlen += (uint64_t)ctx->datalen * 8ull;
    for (i = 0; i < 8; i++) ctx->data[63 - i] = (uint8_t)(ctx->bitlen >> (8 * i));
    sha256_transform(ctx, ctx->data);
    for (i = 0; i < 4; ++i) {
        uint32_t k;
        for (k = 0; k < 8; k++) hash[i + k * 4] = (uint8_t)((ctx->state[k] >> (24 - i * 8)) & 0xff);
    }
}

int am_enc_sha256_buf(const void *data, size_t n, char out_hex[65]) {
    static const char hexd[] = "0123456789abcdef";
    sha256_state ctx;
    uint8_t hash[32];
    int i;
    if (!out_hex) return -1;
    sha256_init(&ctx);
    if (data && n) sha256_update(&ctx, (const uint8_t *)data, n);
    sha256_final(&ctx, hash);
    for (i = 0; i < 32; i++) {
        out_hex[i * 2] = hexd[(hash[i] >> 4) & 0xf];
        out_hex[i * 2 + 1] = hexd[hash[i] & 0xf];
    }
    out_hex[64] = 0;
    return 0;
}

/* ---- files ---- */

int am_enc_path_join(char *dst, size_t dst_sz, const char *a, const char *b) {
    int n = snprintf(dst, dst_sz, "%s/%s", a, b);
    return (n < 0 || (size_t)n >= dst_sz) ? -1 : 0;
}

static int file_size(FILE *f, uint64_t *out) {
    long sz;
    if (fseek(f, 0, SEEK_END) != 0) return -1;
    sz = ftell(f);
    if (sz < 0 || fseek(f, 0, SEEK_SET) != 0) return -1;
    *out = (uint64_t)sz;
    return 0;
}

int am_enc_read_file(const char *path, size_t max_bytes, char **out, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    uint64_t sz = 0;
    char *buf;
    if (!f) return errno == ENOENT ? AM_ENC_READ_MISSING : AM_ENC_READ_FAILED;
    if (file_size(f, &sz) != 0 || sz > max_bytes) {
        fclose(f);
        return AM_ENC_READ_FAILED;
    }
    buf = (char *)malloc((size_t)sz + 1);
    if (!buf) {
        fclose(f);
        return AM_ENC_READ_FAILED;
    }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) {
        free(buf);
        fclose(f);
        return AM_ENC_READ_FAILED;
    }
    fclose(f);
    buf[sz] = 0;
    *out = buf;
    *out_len = (size_t)sz;
    return AM_ENC_READ_OK;
}

int am_enc_read_exact(const char *path, void *dst, uint64_t n) {
    FILE *f = fopen(path, "rb");
    uint64_t sz = 0;
    if (!f) return errno == ENOENT ? AM_ENC_READ_MISSING : AM_ENC_READ_FAILED;
    if (file_size(f, &sz) != 0 || sz != n || fread(dst, 1, (size_t)n, f) != (size_t)n) {
        fclose(f);
        return AM_ENC_READ_FAILED;
    }
    fclose(f);
    return AM_ENC_READ_OK;
}

int am_enc_write_file_atomic(const char *final_path, const void *data, size_t n) {
    char tmpl[AM_ENC_PATH_MAX + 32];
    int fd;
    FILE *f;
    if (snprintf(tmpl, sizeof tmpl, "%s.partial-XXXXXX", final_path) >= (int)sizeof tmpl) return -1;
    fd = mkstemp(tmpl);
    if (fd < 0) return -1;
    f = fdopen(fd, "wb");
    if (!f) {
        close(fd);
        unlink(tmpl);
        return -1;
    }
    if (fwrite(data, 1, n, f) != n || fflush(f) != 0 || fsync(fileno(f)) != 0) {
        fclose(f);
        unlink(tmpl);
        return -1;
    }
    if (fclose(f) != 0 || rename(tmpl, final_path) != 0) {
        unlink(tmpl);
        return -1;
    }
    return 0;
}
