//! Checks that need the two real model packages. Run with
//!   zig build test-encoder-models -Dmodels-dir=<folder holding embedder/ and reranker/>
//! Without `-Dmodels-dir` every test here is skipped.
//!
//! What is compared with the publishers:
//!   - reranker: the four example scores printed on the Ettin model card.
//!   - embedder: the Granite model card prints no numbers, so only the
//!     expected ordering of its example is checked.

const std = @import("std");
const encoder = @import("encoder");
const options = @import("encoder_test_options");

const testing = std.testing;

fn loadModel(name: []const u8, kind: encoder.Kind) !encoder.Model {
    if (options.models_dir.len == 0) return error.SkipZigTest;
    const path = try std.fs.path.joinZ(testing.allocator, &.{ options.models_dir, name });
    defer testing.allocator.free(path);
    return encoder.Model.load(path, kind);
}

fn cosine(a: []const f32, b: []const f32) f64 {
    var dot: f64 = 0;
    var na: f64 = 0;
    var nb: f64 = 0;
    for (a, b) |x, y| {
        dot += @as(f64, x) * @as(f64, y);
        na += @as(f64, x) * @as(f64, x);
        nb += @as(f64, y) * @as(f64, y);
    }
    return dot / (@sqrt(na) * @sqrt(nb));
}

// From the model card of cross-encoder/ettin-reranker-17m-v1 (revision 9e4aa353).
const RERANK_QUERY = "Which planet is known as the Red Planet?";
const RERANK_PASSAGES = [_][]const u8{
    "Venus is often called Earth's twin because of its similar size and proximity.",
    "Mars, known for its reddish appearance, is often referred to as the Red Planet.",
    "Jupiter, the largest planet in our solar system, has a prominent red spot.",
    "Saturn, famous for its rings, is sometimes mistaken for the Red Planet.",
};
const RERANK_PUBLISHED = [_]f32{ 6.59375, 10.5, 8.5625, 10.0 };
/// The card's numbers were computed in 16-bit bfloat16, whose neighbouring
/// values at this size are 0.0625 apart (0.03125 below 8); this engine
/// computes in 32-bit floats. One such step is allowed. Measured gaps when
/// this was written: 0.019, 0.026, 0.016 and 0.027.
const RERANK_TOLERANCE: f32 = 0.0625;

test "reranker reproduces the publisher's example scores" {
    var model = try loadModel("reranker", .reranker);
    defer model.unload();
    var ctx = try encoder.Context.init(&model, 4);
    defer ctx.deinit();

    var got: [RERANK_PASSAGES.len]f32 = undefined;
    for (RERANK_PASSAGES, 0..) |passage, i| {
        const scored = try ctx.score(RERANK_QUERY, passage);
        try testing.expect(!scored.usage.truncated);
        got[i] = scored.score;
    }
    std.debug.print("\nreranker scores: {d:.4} {d:.4} {d:.4} {d:.4} (published {d} {d} {d} {d})\n", .{
        got[0],              got[1],              got[2],              got[3],
        RERANK_PUBLISHED[0], RERANK_PUBLISHED[1], RERANK_PUBLISHED[2], RERANK_PUBLISHED[3],
    });
    for (got, RERANK_PUBLISHED) |mine, published| {
        try testing.expectApproxEqAbs(published, mine, RERANK_TOLERANCE);
    }
    // The published order: Mars, Saturn, Jupiter, Venus.
    try testing.expect(got[1] > got[3]);
    try testing.expect(got[3] > got[2]);
    try testing.expect(got[2] > got[0]);
}

// From the model card of ibm-granite/granite-embedding-small-english-r2 (revision 2ab6fa8e).
const EMBED_QUERIES = [_][]const u8{
    " Who made the song My achy breaky heart? ",
    "summit define",
};
const EMBED_PASSAGES = [_][]const u8{
    "Achy Breaky Heart is a country song written by Don Von Tress. Originally titled Don't Tell My Heart and performed by The Marcy Brothers in 1991. ",
    "Definition of summit for English Language Learners. : 1 the highest point of a mountain : the top of a mountain. : 2 the highest level. : 3 a meeting or series of meetings between the leaders of two or more governments.",
};

test "embedder ranks each example query's own passage first" {
    var model = try loadModel("embedder", .embedder);
    defer model.unload();
    var ctx = try encoder.Context.init(&model, 4);
    defer ctx.deinit();
    const a = testing.allocator;
    const n = model.vectorLen();
    try testing.expectEqual(@as(usize, 384), n);

    const vectors = try a.alloc(f32, n * 4);
    defer a.free(vectors);
    for (EMBED_QUERIES, 0..) |text, i| _ = try ctx.embed(text, vectors[i * n ..][0..n]);
    for (EMBED_PASSAGES, 0..) |text, i| _ = try ctx.embed(text, vectors[(2 + i) * n ..][0..n]);
    for (vectors) |x| try testing.expect(std.math.isFinite(x));

    var sim: [2][2]f64 = undefined;
    for (0..2) |q| {
        for (0..2) |p| sim[q][p] = cosine(vectors[q * n ..][0..n], vectors[(2 + p) * n ..][0..n]);
    }
    std.debug.print("\nembedder cosine: [[{d:.4} {d:.4}] [{d:.4} {d:.4}]]\n", .{
        sim[0][0], sim[0][1], sim[1][0], sim[1][1],
    });
    try testing.expect(sim[0][0] > sim[0][1]);
    try testing.expect(sim[1][1] > sim[1][0]);
}

test "embedding does not depend on the thread count" {
    var model = try loadModel("embedder", .embedder);
    defer model.unload();
    const a = testing.allocator;
    const n = model.vectorLen();
    const one = try a.alloc(f32, n);
    defer a.free(one);
    const many = try a.alloc(f32, n);
    defer a.free(many);

    // Long enough to cross a 256-token chunk and the local attention window.
    var text = std.ArrayList(u8).init(a);
    defer text.deinit();
    for (0..60) |i| try text.writer().print("Entry {d}: the quick brown fox jumps over the lazy dog. ", .{i});

    var usage: encoder.Usage = undefined;
    {
        var ctx = try encoder.Context.init(&model, 1);
        defer ctx.deinit();
        usage = try ctx.embed(text.items, one);
    }
    {
        var ctx = try encoder.Context.init(&model, 4);
        defer ctx.deinit();
        _ = try ctx.embed(text.items, many);
    }
    try testing.expect(usage.token_count > 512);
    try testing.expect(!usage.truncated);
    for (one, many) |x, y| try testing.expectApproxEqAbs(x, y, 1e-4);
}

test "tokens put back together give the original text" {
    var model = try loadModel("embedder", .embedder);
    defer model.unload();
    var ctx = try encoder.Context.init(&model, 1);
    defer ctx.deinit();
    const a = testing.allocator;

    const text =
        "fix: bicycle chain   (2 links, 3.5mm)\n" ++
        "It's the rider's job; don't oil it twice!\n\n" ++
        "  indented line\tand a tab. Total: $12.99 at 100% \u{2014} caf\u{00E9} na\u{00EF}ve.";
    const buffer = try a.alloc(i32, model.maxTokens());
    defer a.free(buffer);
    var usage: encoder.Usage = undefined;
    const ids = try ctx.tokenize(text, null, buffer, &usage);

    var joined = std.ArrayList(u8).init(a);
    defer joined.deinit();
    // Skip the leading [CLS] and trailing [SEP].
    for (ids[1 .. ids.len - 1]) |id| try joined.appendSlice(model.tokenBytes(id) orelse return error.UnknownToken);
    try testing.expectEqualStrings(text, joined.items);
    try testing.expectEqual(@as(u32, @intCast(ids.len)), usage.token_count);
}

test "text longer than the model reads is cut and reported" {
    const a = testing.allocator;
    var long_text = std.ArrayList(u8).init(a);
    defer long_text.deinit();
    for (0..12000) |i| try long_text.writer().print("word{d} ", .{i});

    {
        var model = try loadModel("embedder", .embedder);
        defer model.unload();
        var ctx = try encoder.Context.init(&model, 1);
        defer ctx.deinit();
        const buffer = try a.alloc(i32, model.maxTokens());
        defer a.free(buffer);
        var usage: encoder.Usage = undefined;
        const ids = try ctx.tokenize(long_text.items, null, buffer, &usage);
        try testing.expectEqual(@as(usize, 8192), ids.len);
        try testing.expect(usage.truncated);
        try testing.expectEqual(@as(i32, 50281), ids[0]); // [CLS]
        try testing.expectEqual(@as(i32, 50282), ids[ids.len - 1]); // [SEP]
    }
    {
        var model = try loadModel("reranker", .reranker);
        defer model.unload();
        var ctx = try encoder.Context.init(&model, 1);
        defer ctx.deinit();
        const buffer = try a.alloc(i32, model.maxTokens());
        defer a.free(buffer);
        var usage: encoder.Usage = undefined;
        // A short query keeps all its tokens; only the long text is cut.
        const ids = try ctx.tokenize("which word comes first?", long_text.items, buffer, &usage);
        try testing.expectEqual(@as(usize, 7999), ids.len);
        try testing.expect(usage.truncated);
        try testing.expectEqual(@as(i32, 50281), ids[0]);
        try testing.expectEqual(@as(i32, 50282), ids[ids.len - 1]);
        try testing.expectEqual(@as(usize, 2), std.mem.count(i32, ids, &.{50282}));
    }
}

test "a package is refused when asked for as the other kind" {
    if (options.models_dir.len == 0) return error.SkipZigTest;
    try testing.expectError(error.Unsupported, loadModel("embedder", .reranker));
    try testing.expectError(error.Unsupported, loadModel("reranker", .embedder));
}
