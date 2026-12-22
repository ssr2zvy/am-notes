/* json_test.c — checks of the JSON reader (json.c) and the SHA-256 helper
 * (enc_util.c). No model files. Built and run by `zig build test-native-json`. */
#include "enc_internal.h"
#include "json.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

static int failures = 0;

/* The token array is large; keep the document off the stack. */
static am_json_doc d;

static void expect(int cond, const char *msg) {
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", msg);
        failures++;
    }
}

static void test_json_ok(void) {
    const char *s = "{\"a\":1,\"b\":[2,3],\"c\":{\"d\":true}}";
    int root, b, c, dtok;
    long v = 0;
    expect(am_json_parse(&d, s, strlen(s)) == 0, "parse ok object");
    root = am_json_root_object(&d);
    expect(root == 0, "root object");
    expect(am_json_object_get_unique(&d, root, "a") >= 0, "key a");
    expect(am_json_number_long(&d, am_json_object_get_unique(&d, root, "a"), &v) == 0 && v == 1, "a==1");
    b = am_json_object_get_unique(&d, root, "b");
    expect(b >= 0 && d.toks[b].type == AM_JSON_ARRAY_BEGIN, "b array");
    expect(am_json_container_count(&d, b) == 2, "b len 2");
    c = am_json_object_get_unique(&d, root, "c");
    expect(c >= 0, "c object");
    dtok = am_json_object_get_unique(&d, c, "d");
    expect(dtok >= 0 && d.toks[dtok].type == AM_JSON_TRUE, "nested d true");
    expect(am_json_object_get_unique(&d, root, "missing") < 0, "missing key");
}

static void test_json_duplicates(void) {
    const char *s = "{\"a\":1,\"a\":2}";
    int root;
    expect(am_json_parse(&d, s, strlen(s)) == 0, "dup keys parse structure");
    root = am_json_root_object(&d);
    expect(root == 0, "dup root");
    expect(am_json_object_get_unique(&d, root, "a") < 0, "duplicate key rejected by get_unique");
}

/* A key looked up in the root must not be found inside a nested object. */
static void test_json_nested_scope(void) {
    const char *s = "{\"outer\":{\"hidden_size\":999},\"hidden_size\":768}";
    int root, outer;
    long v = 0;
    expect(am_json_parse(&d, s, strlen(s)) == 0, "nested parse");
    root = am_json_root_object(&d);
    expect(am_json_number_long(&d, am_json_object_get_unique(&d, root, "hidden_size"), &v) == 0 && v == 768,
           "root hidden_size not nested");
    outer = am_json_object_get_unique(&d, root, "outer");
    expect(outer >= 0, "outer");
    expect(am_json_number_long(&d, am_json_object_get_unique(&d, outer, "hidden_size"), &v) == 0 && v == 999,
           "nested hidden_size scoped");
}

static void test_json_escape_and_junk(void) {
    char buf[64];
    const char *ok = "{\"s\":\"a\\\"b\\\\c\"}";
    const char *junk = "{\"a\":1} trailing";
    const char *bad_esc = "{\"s\":\"\\q\"}";
    const char *ctrl = "{\"s\":\"a\nb\"}";
    expect(am_json_parse(&d, ok, strlen(ok)) == 0, "escape parse");
    expect(am_json_string_copy(&d, am_json_object_get_unique(&d, 0, "s"), buf, sizeof buf) == 0, "escape copy");
    expect(strcmp(buf, "a\"b\\c") == 0, "escape value");
    expect(am_json_parse(&d, junk, strlen(junk)) != 0, "trailing junk rejected");
    expect(am_json_parse(&d, bad_esc, strlen(bad_esc)) != 0, "bad escape rejected");
    expect(am_json_parse(&d, ctrl, strlen(ctrl)) != 0, "raw control in string rejected");
}

static void test_json_overflow_depth(void) {
    char buf[512];
    int i, n = 0;
    for (i = 0; i < AM_JSON_MAX_DEPTH + 5; i++) buf[n++] = '[';
    buf[n++] = '0';
    for (i = 0; i < AM_JSON_MAX_DEPTH + 5; i++) buf[n++] = ']';
    buf[n] = 0;
    expect(am_json_parse(&d, buf, (size_t)n) != 0, "depth overflow rejected");
}

static void test_sha256_vectors(void) {
    char hex[65];
    expect(am_enc_sha256_buf("", 0, hex) == 0, "sha empty ok");
    expect(strcmp(hex, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855") == 0,
           "sha empty vector");
    expect(am_enc_sha256_buf("abc", 3, hex) == 0, "sha abc ok");
    expect(strcmp(hex, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad") == 0,
           "sha abc vector");
}

static void test_unicode_and_erange(void) {
    char buf[32];
    const char *u = "{\"s\":\"\\u0041\\u00e9\"}"; /* A + e-acute */
    const char *lone = "{\"s\":\"\\uDC00\"}";
    const char *pair = "{\"s\":\"\\uD83D\\uDE00\"}"; /* grinning face */
    const char *huge = "{\"n\":999999999999999999999999999999}";
    long v = 0;
    int nt;
    expect(am_json_parse(&d, u, strlen(u)) == 0, "unicode bmp parse");
    expect(am_json_string_copy(&d, am_json_object_get_unique(&d, 0, "s"), buf, sizeof buf) == 0, "unicode copy");
    expect(strcmp(buf, "A\xC3\xA9") == 0, "unicode utf8 A+eacute");
    expect(am_json_parse(&d, lone, strlen(lone)) == 0, "lone trail tokenizes");
    expect(am_json_string_copy(&d, am_json_object_get_unique(&d, 0, "s"), buf, sizeof buf) != 0, "lone trail rejected");
    expect(am_json_parse(&d, pair, strlen(pair)) == 0, "surrogate pair parse");
    expect(am_json_string_copy(&d, am_json_object_get_unique(&d, 0, "s"), buf, sizeof buf) == 0, "surrogate pair copy");
    expect(am_json_parse(&d, huge, strlen(huge)) == 0, "huge number tokenizes");
    nt = am_json_object_get_unique(&d, 0, "n");
    expect(nt >= 0 && am_json_number_long(&d, nt, &v) != 0, "out-of-range long rejected");
}

/* Parse {"n":<num>} and convert with am_json_number_double. Returns its result code. */
static int number_double(const char *num, double *out) {
    char src[160];
    int nt;
    if (snprintf(src, sizeof src, "{\"n\":%s}", num) >= (int)sizeof src) return -2;
    if (am_json_parse(&d, src, strlen(src)) != 0) return -2;
    nt = am_json_object_get_unique(&d, 0, "n");
    if (nt < 0) return -2;
    return am_json_number_double(&d, nt, out);
}

/* Expected values are C literals, converted by the compiler (correctly rounded), so exact
 * equality checks that the reader rounds correctly without using libc strtod. */
static void test_number_double(void) {
    static const struct { const char *in; double want; } ok[] = {
        { "1.5", 1.5 },
        { "1.20000005", 1.20000005 },
        { "0.25", 0.25 },
        { "-2", -2.0 },
        { "1e3", 1e3 },
        { "1E-2", 1e-2 },
        { "0.1", 0.1 },
        { "3.14159", 3.14159 },
        { "0.0000001", 1e-7 },
        { "1e-05", 1e-05 },                       /* the form the models' norm_eps is written in */
        { "160000.0", 160000.0 },                 /* and their rope theta */
        { "123456789012345", 123456789012345.0 }, /* 15 significant digits */
        { "12345678901234.5", 12345678901234.5 },
        { "1.0000000000000000000", 1.0 },         /* trailing zeros are not significant */
        { "100000000000000000000", 1e20 },
        { "5e22", 5e22 },
        { "1e-22", 1e-22 },
        { "0e999", 0.0 },
    };
    static const char *const bad[] = {
        "1234567890123456",                      /* 16 significant digits */
        "710542735760100185871124267578125e-33", /* musl floatscan out-of-bounds trigger: never parsed */
        "1e23",
        "1e-23",
        "1e999999999",
    };
    size_t i;
    double v;
    char msg[96];
    for (i = 0; i < sizeof ok / sizeof ok[0]; i++) {
        v = -12345.0;
        snprintf(msg, sizeof msg, "double %s exact", ok[i].in);
        expect(number_double(ok[i].in, &v) == 0 && v == ok[i].want, msg);
    }
    for (i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        snprintf(msg, sizeof msg, "double %s rejected", bad[i]);
        expect(number_double(bad[i], &v) == -1, msg);
    }
    v = 1.0;
    expect(number_double("-0.0", &v) == 0 && v == 0.0 && signbit(v), "double -0.0 negative zero");
}

int main(void) {
    test_json_ok();
    test_json_duplicates();
    test_json_nested_scope();
    test_json_escape_and_junk();
    test_json_overflow_depth();
    test_sha256_vectors();
    test_unicode_and_erange();
    test_number_double();
    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    return 0;
}
