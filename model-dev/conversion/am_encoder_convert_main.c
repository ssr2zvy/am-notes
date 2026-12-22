/* am_encoder_convert_main.c — command-line entry for am_enc_convert.
 * Run with: zig build model-convert -- --kind <embedder|reranker> --in <publisher_dir>
 *           --out <package_dir> --model-id <id> --revision <revision>
 * Reads the publisher's files, writes manifest.json, weights.bin and
 * tokenizer.json. Downloads nothing. */
#include "encoder.h"

#include <stdio.h>
#include <string.h>

static void usage(const char *argv0) {
    fprintf(stderr,
            "Usage: %s --kind <embedder|reranker> --in <publisher_dir> --out <package_dir>\n"
            "          --model-id <id> --revision <revision>\n"
            "Writes manifest.json, weights.bin and tokenizer.json to <package_dir>.\n",
            argv0);
}

int main(int argc, char **argv) {
    const char *kind_name = NULL, *in = NULL, *out = NULL, *model_id = NULL, *revision = NULL;
    am_enc_kind kind;
    am_enc_status st;
    int i;
    for (i = 1; i < argc; i++) {
        const char **target = NULL;
        if (strcmp(argv[i], "--kind") == 0) target = &kind_name;
        else if (strcmp(argv[i], "--in") == 0) target = &in;
        else if (strcmp(argv[i], "--out") == 0) target = &out;
        else if (strcmp(argv[i], "--model-id") == 0) target = &model_id;
        else if (strcmp(argv[i], "--revision") == 0) target = &revision;
        else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            usage(argv[0]);
            return 0;
        }
        if (!target || i + 1 >= argc) {
            usage(argv[0]);
            return 2;
        }
        *target = argv[++i];
    }
    if (!kind_name || !in || !out || !model_id || !revision) {
        usage(argv[0]);
        return 2;
    }
    if (strcmp(kind_name, "embedder") == 0) kind = AM_ENC_KIND_EMBEDDER;
    else if (strcmp(kind_name, "reranker") == 0) kind = AM_ENC_KIND_RERANKER;
    else {
        usage(argv[0]);
        return 2;
    }

    st = am_enc_convert(in, kind, model_id, revision, out);
    if (st != AM_ENC_OK) {
        fprintf(stderr, "convert failed: %s (%d)\n", am_enc_status_str(st), (int)st);
        return 1;
    }
    printf("ok: %s package written to %s\n", kind_name, out);
    return 0;
}
