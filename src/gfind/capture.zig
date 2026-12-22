//! The node a line of a body belongs to, as the models would read it now:
//! what `::correct` takes. The same texts, paths and fingerprints as
//! `am find` (`flow.retrieval.nodeTexts`, `contentHash`), so a corrected
//! node and a found node compare.

const std = @import("std");
const gtext_parser = @import("gtext_parser");
const flow = @import("flow");

pub const Captured = struct {
    /// Its place among the entry's topics, counted from 0.
    node_index: u32,
    path: []const u8,
    /// The lines leading to the node and its own lines, as gtext.
    excerpt: []const u8,
    /// SHA-256 of the text the models read for it.
    fingerprint: [flow.retrieval_view.CONTENT_HASH_LEN]u8,
};

/// The node the line at byte `cursor` of `body` belongs to (a sentence or
/// connection belongs to its node), or null when that line is blank or not
/// valid where it stands. `title` is the entry's title. Everything returned
/// belongs to `arena`.
pub fn nodeAt(arena: std.mem.Allocator, title: []const u8, body: []const u8, cursor: usize) !?Captured {
    const index = (try gtext_parser.outline.nodeIndexAt(arena, body, cursor)) orelse return null;
    const texts = try flow.retrieval.nodeTexts(arena, title, body);
    if (index >= texts.len) return null;
    const text = texts[index];
    return .{
        .node_index = @intCast(index),
        .path = text.path,
        .excerpt = text.excerpt,
        .fingerprint = flow.retrieval.contentHash(text.text),
    };
}

const testing = std.testing;

test "the node of the cursor's line, with the fingerprint find gives it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const body = "cause:\n\t[The chain is stretched.]\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]\nnot valid";

    // On the nested topic's sentence.
    const got = (try nodeAt(a, "bike chain", body, 60)).?;
    try testing.expectEqual(@as(u32, 1), got.node_index);
    try testing.expectEqualStrings("cause:/|see|/cassette:", got.path);
    try testing.expectEqualStrings("cause:\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]", got.excerpt);
    const texts = try flow.retrieval.nodeTexts(a, "bike chain", body);
    try testing.expectEqual(flow.retrieval.contentHash(texts[1].text), got.fingerprint);

    // On the connection: it belongs to the topic above it.
    try testing.expectEqual(@as(u32, 0), (try nodeAt(a, "bike chain", body, 36)).?.node_index);
    // On a line that is not valid: nothing.
    try testing.expect((try nodeAt(a, "bike chain", body, body.len)) == null);
}
