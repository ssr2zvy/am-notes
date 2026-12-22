//! Native embedder and reranker: a typed wrapper over the C library in
//! `native/` (see `native/encoder.h`).
//!
//! A model is a package folder with `manifest.json`, `weights.bin` and
//! `tokenizer.json`. Loading verifies all three; a missing or damaged package
//! is an error and nothing ever stands in for a real result.
//!
//! This module knows nothing about flow, configuration or the database.

const std = @import("std");
const c = @cImport({
    @cInclude("encoder.h");
});

pub const Error = error{
    Missing,
    Unsupported,
    InvalidPackage,
    TokenizeFailed,
    ShapeMismatch,
    OutOfMemory,
    InferenceFailed,
    Io,
    Arg,
};

fn check(status: c.am_enc_status) Error!void {
    return switch (status) {
        c.AM_ENC_OK => {},
        c.AM_ENC_E_MISSING => error.Missing,
        c.AM_ENC_E_UNSUPPORTED => error.Unsupported,
        c.AM_ENC_E_INVALID_PACKAGE => error.InvalidPackage,
        c.AM_ENC_E_TOKENIZE => error.TokenizeFailed,
        c.AM_ENC_E_SHAPE => error.ShapeMismatch,
        c.AM_ENC_E_OOM => error.OutOfMemory,
        c.AM_ENC_E_INFER => error.InferenceFailed,
        c.AM_ENC_E_IO => error.Io,
        c.AM_ENC_E_ARG => error.Arg,
        else => error.InferenceFailed,
    };
}

pub const Kind = enum {
    embedder,
    reranker,

    fn toC(self: Kind) c.am_enc_kind {
        return switch (self) {
            .embedder => c.AM_ENC_KIND_EMBEDDER,
            .reranker => c.AM_ENC_KIND_RERANKER,
        };
    }
};

/// What one call read.
pub const Usage = struct {
    /// Tokens given to the model, template tokens included.
    token_count: u32,
    /// The text was longer than the model reads and was cut.
    truncated: bool,

    fn fromC(usage: c.am_enc_usage) Usage {
        return .{ .token_count = usage.token_count, .truncated = usage.truncated != 0 };
    }
};

pub const Scored = struct {
    /// Raw relevance; higher is more relevant. Not a probability.
    score: f32,
    usage: Usage,
};

pub const Model = struct {
    ptr: *c.am_enc_model,
    info: c.am_enc_model_info,

    /// Load and verify the package in `package_dir`, which must be of `kind`.
    pub fn load(package_dir: [:0]const u8, kind: Kind) Error!Model {
        var raw: ?*c.am_enc_model = null;
        try check(c.am_enc_package_load(package_dir.ptr, kind.toC(), &raw));
        const ptr = raw orelse return error.InferenceFailed;
        var info: c.am_enc_model_info = undefined;
        check(c.am_enc_package_info(ptr, &info)) catch |err| {
            c.am_enc_package_unload(ptr);
            return err;
        };
        return .{ .ptr = ptr, .info = info };
    }

    pub fn unload(self: *Model) void {
        c.am_enc_package_unload(self.ptr);
        self.* = undefined;
    }

    /// Borrowed; valid until `unload`.
    pub fn modelId(self: *const Model) []const u8 {
        return std.mem.sliceTo(&self.info.model_id, 0);
    }

    /// SHA-256 of weights.bin as 64 hex characters. Borrowed; valid until `unload`.
    pub fn weightsSha256(self: *const Model) []const u8 {
        return std.mem.sliceTo(&self.info.weights_sha256, 0);
    }

    /// Length of an embedding.
    pub fn vectorLen(self: *const Model) usize {
        return self.info.hidden_size;
    }

    /// Longest sequence the model reads, template tokens included.
    pub fn maxTokens(self: *const Model) u32 {
        return self.info.max_tokens;
    }

    /// The bytes token `id` stands for, or null for an id the tokenizer does
    /// not know. Borrowed; valid until `unload`.
    pub fn tokenBytes(self: *const Model, id: i32) ?[]const u8 {
        var bytes: [*c]const u8 = null;
        const len = c.am_enc_token_bytes(self.ptr, id, &bytes);
        if (len < 0) return null;
        if (len == 0) return "";
        return bytes[0..@intCast(len)];
    }
};

pub const Context = struct {
    ptr: *c.am_enc_ctx,

    /// `threads` is 1..64. The model must outlive the context.
    pub fn init(model: *const Model, threads: u32) Error!Context {
        var raw: ?*c.am_enc_ctx = null;
        try check(c.am_enc_ctx_create(model.ptr, threads, &raw));
        return .{ .ptr = raw orelse return error.InferenceFailed };
    }

    pub fn deinit(self: *Context) void {
        c.am_enc_ctx_destroy(self.ptr);
        self.* = undefined;
    }

    /// Embedder: fills `out`, which must hold `Model.vectorLen()` numbers.
    /// The vector is not normalised.
    pub fn embed(self: *Context, text: []const u8, out: []f32) Error!Usage {
        var usage: c.am_enc_usage = undefined;
        try check(c.am_enc_embed(self.ptr, text.ptr, text.len, out.ptr, @intCast(out.len), &usage));
        return Usage.fromC(usage);
    }

    /// Reranker: one raw score for (query, text).
    pub fn score(self: *Context, query: []const u8, text: []const u8) Error!Scored {
        var usage: c.am_enc_usage = undefined;
        var value: f32 = 0;
        try check(c.am_enc_score(self.ptr, query.ptr, query.len, text.ptr, text.len, &value, &usage));
        return .{ .score = value, .usage = Usage.fromC(usage) };
    }

    /// The token ids the model would read for `text`, or for the pair
    /// (`text`, `pair`). `buffer` must hold `Model.maxTokens()` ids; the
    /// returned slice is its filled part.
    pub fn tokenize(self: *Context, text: []const u8, pair: ?[]const u8, buffer: []i32, usage: *Usage) Error![]i32 {
        var raw_usage: c.am_enc_usage = undefined;
        var n: u32 = 0;
        const pair_ptr: [*c]const u8 = if (pair) |p| p.ptr else null;
        const pair_len: usize = if (pair) |p| p.len else 0;
        try check(c.am_enc_tokenize(
            self.ptr,
            text.ptr,
            text.len,
            pair_ptr,
            pair_len,
            buffer.ptr,
            @intCast(buffer.len),
            &n,
            &raw_usage,
        ));
        usage.* = Usage.fromC(raw_usage);
        return buffer[0..n];
    }
};

/// Build a package from a publisher's files. See `native/enc_convert.c`.
pub fn convert(
    publisher_dir: [:0]const u8,
    kind: Kind,
    model_id: [:0]const u8,
    source_revision: [:0]const u8,
    out_package_dir: [:0]const u8,
) Error!void {
    try check(c.am_enc_convert(
        publisher_dir.ptr,
        kind.toC(),
        model_id.ptr,
        source_revision.ptr,
        out_package_dir.ptr,
    ));
}

// ============================================================================
// Tests (no model weights: Unicode tables and a small hand-made tokenizer)
// ============================================================================

const testing = std.testing;
const internal = @cImport({
    @cInclude("enc_unicode.h");
    @cInclude("enc_tokenizer.h");
});

test "status codes map to errors" {
    try check(c.AM_ENC_OK);
    try testing.expectError(error.Missing, check(c.AM_ENC_E_MISSING));
    try testing.expectError(error.InvalidPackage, check(c.AM_ENC_E_INVALID_PACKAGE));
    try testing.expectError(error.TokenizeFailed, check(c.AM_ENC_E_TOKENIZE));
}

test "loading a folder without a package reports it missing" {
    try testing.expectError(error.Missing, Model.load("/nonexistent-am-encoder-package", .embedder));
}

test "character classes follow the Unicode categories" {
    try testing.expect(internal.am_uni_is_letter('a') != 0);
    try testing.expect(internal.am_uni_is_letter(0x00E9) != 0); // é
    try testing.expect(internal.am_uni_is_letter(0x4E2D) != 0); // inside a First/Last block
    try testing.expect(internal.am_uni_is_letter(0xAC00) != 0); // Hangul syllable
    try testing.expect(internal.am_uni_is_letter('1') == 0);
    try testing.expect(internal.am_uni_is_letter('_') == 0);
    try testing.expect(internal.am_uni_is_letter(0x2019) == 0); // right single quotation mark

    try testing.expect(internal.am_uni_is_number('7') != 0);
    try testing.expect(internal.am_uni_is_number(0x00BD) != 0); // one half
    try testing.expect(internal.am_uni_is_number(0x0663) != 0); // Arabic-Indic digit three
    try testing.expect(internal.am_uni_is_number('a') == 0);

    try testing.expect(internal.am_uni_is_space(' ') != 0);
    try testing.expect(internal.am_uni_is_space('\n') != 0);
    try testing.expect(internal.am_uni_is_space(0x0085) != 0);
    try testing.expect(internal.am_uni_is_space(0x00A0) != 0); // no-break space
    try testing.expect(internal.am_uni_is_space(0x2028) != 0); // line separator
    try testing.expect(internal.am_uni_is_space(0x200B) == 0); // zero width space is not whitespace
    try testing.expect(internal.am_uni_is_space('a') == 0);
}

test "UTF-8 validation refuses overlong forms, surrogates and stray bytes" {
    const valid: []const u8 = "plain \u{00E9} \u{4E2D} \u{1F600}";
    try testing.expect(internal.am_utf8_valid(valid.ptr, valid.len) != 0);
    const bad = [_][]const u8{
        "\xff",
        "\xc0\x80", // overlong NUL
        "\xed\xa0\x80", // surrogate
        "\xf4\x90\x80\x80", // above U+10FFFF
        "\xe2\x82", // cut short
        "\x80", // stray continuation
    };
    for (bad) |text| try testing.expect(internal.am_utf8_valid(text.ptr, text.len) == 0);
}

/// NFC of `text`, or null when the text is unchanged. Caller frees.
fn nfc(text: []const u8) !?[]u8 {
    var out: [*c]u8 = null;
    var out_len: usize = 0;
    if (internal.am_uni_nfc(text.ptr, text.len, &out, &out_len) != 0) return error.OutOfMemory;
    if (out == null) return null;
    defer std.c.free(out);
    return try testing.allocator.dupe(u8, out[0..out_len]);
}

fn expectNfc(expected: []const u8, text: []const u8) !void {
    const got = (try nfc(text)) orelse return error.TestExpectedChange;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(expected, got);
}

test "NFC composes, reorders marks and leaves composed text alone" {
    try expectNfc("\u{00C5}", "A\u{030A}"); // A + ring above
    try expectNfc("\u{00C5}", "\u{212B}"); // angstrom sign is a one-character mapping
    try expectNfc("\u{AC00}", "\u{1100}\u{1161}"); // Hangul L + V
    try expectNfc("\u{AC01}", "\u{1100}\u{1161}\u{11A8}"); // Hangul L + V + T
    try expectNfc("\u{AC01}", "\u{AC00}\u{11A8}"); // Hangul LV + T
    // dot above (230) then dot below (220): the lower class moves first and combines.
    try expectNfc("\u{1EA1}\u{0307}", "a\u{0307}\u{0323}");
    try expectNfc("q\u{0323}\u{0307}", "q\u{0307}\u{0323}"); // reordered, nothing to combine with
    try expectNfc("\u{0915}\u{093C}", "\u{0958}"); // excluded from composition: stays apart

    try testing.expect((try nfc("plain ascii")) == null);
    try testing.expect((try nfc("caf\u{00E9}")) == null); // already composed
    try testing.expect((try nfc("\u{1EA1}\u{0307}")) == null); // already NFC
}

/// A tokenizer small enough to work out by hand: bytes a b c ! ' s 1 2,
/// space (\u0120), newline (\u010a) and the two bytes of e-acute, six merges,
/// two template tokens, a two-space token and a [MASK] that absorbs the
/// whitespace before it.
const TINY_TOKENIZER =
    \\{
    \\  "version": "1.0",
    \\  "truncation": null,
    \\  "padding": null,
    \\  "added_tokens": [
    \\    {"id": 20, "content": "[CLS]", "single_word": false, "lstrip": false, "rstrip": false, "normalized": false, "special": true},
    \\    {"id": 21, "content": "[SEP]", "single_word": false, "lstrip": false, "rstrip": false, "normalized": false, "special": true},
    \\    {"id": 22, "content": "  ", "single_word": false, "lstrip": false, "rstrip": false, "normalized": true, "special": false},
    \\    {"id": 23, "content": "[MASK]", "single_word": false, "lstrip": true, "rstrip": false, "normalized": false, "special": true}
    \\  ],
    \\  "normalizer": {"type": "NFC"},
    \\  "pre_tokenizer": {"type": "ByteLevel", "add_prefix_space": false, "trim_offsets": true, "use_regex": true},
    \\  "post_processor": {
    \\    "type": "TemplateProcessing",
    \\    "single": [
    \\      {"SpecialToken": {"id": "[CLS]", "type_id": 0}},
    \\      {"Sequence": {"id": "A", "type_id": 0}},
    \\      {"SpecialToken": {"id": "[SEP]", "type_id": 0}}
    \\    ],
    \\    "pair": [
    \\      {"SpecialToken": {"id": "[CLS]", "type_id": 0}},
    \\      {"Sequence": {"id": "A", "type_id": 0}},
    \\      {"SpecialToken": {"id": "[SEP]", "type_id": 0}},
    \\      {"Sequence": {"id": "B", "type_id": 0}},
    \\      {"SpecialToken": {"id": "[SEP]", "type_id": 0}}
    \\    ],
    \\    "special_tokens": {
    \\      "[CLS]": {"id": "[CLS]", "ids": [20], "tokens": ["[CLS]"]},
    \\      "[SEP]": {"id": "[SEP]", "ids": [21], "tokens": ["[SEP]"]}
    \\    }
    \\  },
    \\  "decoder": {"type": "ByteLevel", "add_prefix_space": false, "trim_offsets": true, "use_regex": true},
    \\  "model": {
    \\    "type": "BPE",
    \\    "dropout": null,
    \\    "unk_token": null,
    \\    "continuing_subword_prefix": null,
    \\    "end_of_word_suffix": null,
    \\    "fuse_unk": false,
    \\    "byte_fallback": false,
    \\    "ignore_merges": false,
    \\    "vocab": {
    \\      "a": 0, "b": 1, "c": 2, "\u0120": 3, "ab": 4, "\u0120ab": 5, "abc": 6, "!": 7, "'": 8,
    \\      "s": 9, "'s": 10, "1": 11, "2": 12, "12": 13, "\u010a": 14, "\u00c3": 15, "\u00a9": 16,
    \\      "\u00c3\u00a9": 17
    \\    },
    \\    "merges": [["a", "b"], ["\u0120", "ab"], ["ab", "c"], ["'", "s"], ["1", "2"], ["\u00c3", "\u00a9"]]
    \\  }
    \\}
;

const TinyTokenizer = struct {
    ptr: *internal.am_enc_tokenizer,

    fn load(json: []const u8) !TinyTokenizer {
        var raw: ?*internal.am_enc_tokenizer = null;
        const rc = internal.am_enc_tokenizer_load(json.ptr, json.len, &raw);
        if (rc == internal.AM_ENC_TOK_E_UNSUPPORTED) return error.Unsupported;
        if (rc != internal.AM_ENC_TOK_OK) return error.Malformed;
        return .{ .ptr = raw.? };
    }

    fn deinit(self: *TinyTokenizer) void {
        internal.am_enc_tokenizer_free(self.ptr);
    }

    fn expectIds(self: *const TinyTokenizer, expected: []const i32, text: []const u8) !void {
        var ids = std.mem.zeroes(internal.am_enc_ids);
        defer internal.am_enc_ids_free(&ids);
        try testing.expectEqual(
            @as(c_int, internal.AM_ENC_TOK_OK),
            internal.am_enc_tokenizer_encode(self.ptr, text.ptr, text.len, &ids),
        );
        const got: []const i32 = if (ids.n == 0) &.{} else ids.v[0..ids.n];
        try testing.expectEqualSlices(i32, expected, got);
    }
};

test "tokenizer merges bytes by rank and splits words by the byte-level rule" {
    var tok = try TinyTokenizer.load(TINY_TOKENIZER);
    defer tok.deinit();

    try testing.expectEqual(@as(i32, 20), internal.am_enc_tokenizer_cls(tok.ptr));
    try testing.expectEqual(@as(i32, 21), internal.am_enc_tokenizer_sep(tok.ptr));
    try testing.expectEqual(@as(u32, 24), internal.am_enc_tokenizer_id_count(tok.ptr));

    try tok.expectIds(&.{}, "");
    try tok.expectIds(&.{6}, "abc"); // a b c -> ab c -> abc
    // "ab", " abc", "!": the space leads its word; " ab" outranks "abc".
    try tok.expectIds(&.{ 4, 5, 2, 7 }, "ab abc!");
    try tok.expectIds(&.{ 0, 10 }, "a's"); // the contraction is its own word
    try tok.expectIds(&.{ 13, 0 }, "12a"); // digits and letters are separate words
    try tok.expectIds(&.{ 0, 14, 1 }, "a\nb"); // a lone newline is a word
    try tok.expectIds(&.{ 0, 3 }, "a "); // trailing space is a word
}

test "tokenizer cuts added tokens out before splitting words" {
    var tok = try TinyTokenizer.load(TINY_TOKENIZER);
    defer tok.deinit();

    try tok.expectIds(&.{ 0, 22, 1 }, "a  b"); // two spaces are one added token
    try tok.expectIds(&.{ 0, 22, 3, 1 }, "a   b"); // three: the token, then " b"
    try tok.expectIds(&.{ 0, 3, 21, 3, 1 }, "a [SEP] b"); // template token found in the text
    try tok.expectIds(&.{ 0, 23, 1 }, "a [MASK]b"); // [MASK] takes the space before it
}

test "tokenizer normalises to NFC before merging" {
    var tok = try TinyTokenizer.load(TINY_TOKENIZER);
    defer tok.deinit();
    // e + combining acute becomes the two bytes of e-acute, which merge.
    try tok.expectIds(&.{17}, "e\u{0301}");
    try tok.expectIds(&.{17}, "\u{00E9}");
}

test "tokenizer refuses text that is not UTF-8 or that the vocabulary cannot represent" {
    var tok = try TinyTokenizer.load(TINY_TOKENIZER);
    defer tok.deinit();
    var ids = std.mem.zeroes(internal.am_enc_ids);
    defer internal.am_enc_ids_free(&ids);
    const not_utf8: []const u8 = "a\xffb";
    try testing.expectEqual(
        @as(c_int, internal.AM_ENC_TOK_E_TEXT),
        internal.am_enc_tokenizer_encode(tok.ptr, not_utf8.ptr, not_utf8.len, &ids),
    );
    const unknown_byte: []const u8 = "z"; // valid text, but this tiny vocabulary has no token for it
    try testing.expectEqual(
        @as(c_int, internal.AM_ENC_TOK_E_TEXT),
        internal.am_enc_tokenizer_encode(tok.ptr, unknown_byte.ptr, unknown_byte.len, &ids),
    );
}

test "tokenizer gives each token's bytes back" {
    var tok = try TinyTokenizer.load(TINY_TOKENIZER);
    defer tok.deinit();
    var bytes: [*c]const u8 = null;
    try testing.expectEqual(@as(c_int, 3), internal.am_enc_tokenizer_token_bytes(tok.ptr, 5, &bytes));
    try testing.expectEqualStrings(" ab", bytes[0..3]);
    try testing.expectEqual(@as(c_int, 5), internal.am_enc_tokenizer_token_bytes(tok.ptr, 21, &bytes));
    try testing.expectEqualStrings("[SEP]", bytes[0..5]);
    try testing.expectEqual(@as(c_int, -1), internal.am_enc_tokenizer_token_bytes(tok.ptr, 19, &bytes));
}

fn replaceOnce(a: std.mem.Allocator, text: []const u8, needle: []const u8, with: []const u8) ![]u8 {
    const at = std.mem.indexOf(u8, text, needle) orelse return error.NeedleNotFound;
    return std.mem.concat(a, u8, &.{ text[0..at], with, text[at + needle.len ..] });
}

test "tokenizer refuses a file that asks for something it does not implement" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "\"type\": \"NFC\"", "\"type\": \"NFKC\"" },
        .{ "\"add_prefix_space\": false, \"trim_offsets\": true, \"use_regex\": true},\n  \"post", "\"add_prefix_space\": true, \"trim_offsets\": true, \"use_regex\": true},\n  \"post" },
        .{ "\"type\": \"BPE\"", "\"type\": \"WordPiece\"" },
        .{ "\"unk_token\": null", "\"unk_token\": \"[UNK]\"" },
        .{ "\"truncation\": null", "\"truncation\": {\"max_length\": 8}" },
        .{ "\"truncation\": null", "\"truncation\": {\"direction\": \"Left\", \"max_length\": 8, \"strategy\": \"LongestFirst\", \"stride\": 0}" },
        .{ "\"truncation\": null", "\"truncation\": {\"direction\": \"Right\", \"max_length\": 8, \"strategy\": \"OnlyFirst\", \"stride\": 0}" },
        .{ "\"content\": \"[MASK]\", \"single_word\": false", "\"content\": \"[MASK]\", \"single_word\": true" },
    };
    for (cases) |case| {
        const json = try replaceOnce(a, TINY_TOKENIZER, case[0], case[1]);
        defer a.free(json);
        try testing.expectError(error.Unsupported, TinyTokenizer.load(json));
    }
}

test "tokenizer accepts the truncation rule the engine applies and reports its limit" {
    const a = testing.allocator;
    var plain = try TinyTokenizer.load(TINY_TOKENIZER);
    defer plain.deinit();
    try testing.expectEqual(@as(u32, 0), internal.am_enc_tokenizer_max_length(plain.ptr));

    const json = try replaceOnce(
        a,
        TINY_TOKENIZER,
        "\"truncation\": null",
        "\"truncation\": {\"direction\": \"Right\", \"max_length\": 7999, \"strategy\": \"LongestFirst\", \"stride\": 0}",
    );
    defer a.free(json);
    var limited = try TinyTokenizer.load(json);
    defer limited.deinit();
    try testing.expectEqual(@as(u32, 7999), internal.am_enc_tokenizer_max_length(limited.ptr));
    // The reader itself never cuts; the limit is the caller's to apply.
    try limited.expectIds(&.{ 4, 5, 2, 7 }, "ab abc!");
}

test "tokenizer refuses a damaged file" {
    const a = testing.allocator;
    try testing.expectError(error.Malformed, TinyTokenizer.load("{"));
    try testing.expectError(error.Malformed, TinyTokenizer.load("{} trailing"));

    // A merge whose result is not in the vocabulary.
    const bad_merge = try replaceOnce(a, TINY_TOKENIZER, "[\"1\", \"2\"]", "[\"1\", \"a\"]");
    defer a.free(bad_merge);
    try testing.expectError(error.Malformed, TinyTokenizer.load(bad_merge));

    // The same id used by two vocabulary entries.
    const reused_id = try replaceOnce(a, TINY_TOKENIZER, "\"b\": 1", "\"b\": 0");
    defer a.free(reused_id);
    try testing.expectError(error.Malformed, TinyTokenizer.load(reused_id));
}
