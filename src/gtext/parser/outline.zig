//! A gtext body split into one text per topic, each written as a Markdown
//! outline, for readers that do not know gtext (the models behind `am find`).
//!
//! Every topic of the body, at any depth, gets its own text:
//!
//!   - the lines that lead to it from the top level: each topic above it and
//!     the connection under that topic that leads on (names only; the
//!     sentences of the topics above are left out);
//!   - then the topic itself with its own sentences and connections. Topics
//!     nested under those connections are not included: each is a text of
//!     its own.
//!
//! The nesting is kept and the gtext markers are dropped (the ':' after a
//! topic, the '[ ]' around a sentence, the '| |' around a connection):
//!
//!   a top-level topic         "## name"
//!   a line one level in       "- text"
//!   each level further in     two more spaces before the "- "
//!
//! Example (levels of the body shown here as indentation):
//!
//!   bike chain:                     text 1, path "bike chain:"
//!     [The chain is stretched.]       ## bike chain
//!     |caused by|                     - The chain is stretched.
//!       worn cassette:                - caused by
//!         [The teeth are hooked.]
//!                                   text 2, path "bike chain:/|caused by|/worn cassette:"
//!                                     ## bike chain
//!                                     - caused by
//!                                       - worn cassette
//!                                         - The teeth are hooked.
//!
//! Each text carries the path of its topic, written as `am entry` takes it
//! (see `structure.formatPath`), and the same lines as gtext (the excerpt
//! the TUI shows read-only: one tab per level, markers kept). Blank lines
//! are dropped. Only valid lines are read: a line that is invalid where it
//! stands, and whatever is under it, is left out, as everywhere else in
//! gtext. A body with no valid topic therefore gives no text at all.
//!
//! `nodeIndexAt` tells which of these texts a line of the body belongs to.

const std = @import("std");
const tree = @import("tree.zig");
const types = @import("types.zig");

const Node = types.Node;

/// Added before the "- " once for each level below the first.
const LEVEL_INDENT = "  ";

/// One topic of a body, readable on its own.
pub const NodeOutline = struct {
    /// The Markdown outline: the lines leading to the topic, then the topic
    /// with its own sentences and connections. No newline at the end.
    markdown: []const u8,
    /// The topic's path in the body ("cause:/|see|/cassette:").
    path: []const u8,
    /// The same lines as gtext: one tab per level, the markers kept, the
    /// text trimmed. No newline at the end.
    excerpt: []const u8,
};

/// The texts of `body`, one per valid topic, in the order the topics stand
/// in it. A body with no valid topic gives none. Everything returned belongs
/// to `arena`.
pub fn nodeOutlines(arena: std.mem.Allocator, body: []const u8) ![]NodeOutline {
    const root = try tree.buildTree(arena, body);

    var outlines = std.ArrayList(NodeOutline).init(arena);
    for (try topicsInOrder(arena, root)) |topic| try outlines.append(try topicOutline(arena, topic));
    return outlines.items;
}

/// Which of the texts of `body` (counted from 0, as `nodeOutlines` gives
/// them) the line at byte `offset` belongs to: a topic line is its own
/// text, a sentence or connection belongs to the topic it stands under.
/// Null for a blank line or a line that is not valid where it stands.
/// Uses `arena` for the parse.
pub fn nodeIndexAt(arena: std.mem.Allocator, body: []const u8, offset: usize) !?usize {
    const root = try tree.buildTree(arena, body);
    const at = @min(offset, body.len);
    const line_start = if (std.mem.lastIndexOfScalar(u8, body[0..at], '\n')) |nl| nl + 1 else 0;
    const line_end = std.mem.indexOfScalarPos(u8, body, at, '\n') orelse body.len;

    const node = lineNode(root, line_start, line_end) orelse return null;
    const topic = switch (node.node_type) {
        .upa => node,
        .sentence, .connection => node.parent orelse return null,
        .root, .invalid => return null,
    };
    if (topic.node_type != .upa) return null;
    for (try topicsInOrder(arena, root), 0..) |candidate, index| {
        if (candidate == topic) return index;
    }
    return null;
}

/// The node of the line that starts at `line_start` and ends at `line_end`.
fn lineNode(node: *Node, line_start: usize, line_end: usize) ?*Node {
    for (node.children.items) |child| {
        if (child.start_offset >= line_start and child.start_offset <= line_end) return child;
        if (lineNode(child, line_start, line_end)) |found| return found;
    }
    return null;
}

/// Every valid topic of the tree, in the order they stand in the body.
fn topicsInOrder(arena: std.mem.Allocator, root: *Node) ![]*Node {
    var topics = std.ArrayList(*Node).init(arena);
    for (root.children.items) |child| {
        if (child.node_type == .upa) try appendTopics(&topics, child);
    }
    return topics.items;
}

/// `topic`, then the topics nested under its connections.
fn appendTopics(topics: *std.ArrayList(*Node), topic: *Node) !void {
    try topics.append(topic);
    for (topic.children.items) |child| {
        if (child.node_type != .connection) continue;
        for (child.children.items) |nested| {
            if (nested.node_type == .upa) try appendTopics(topics, nested);
        }
    }
}

fn topicOutline(arena: std.mem.Allocator, topic: *Node) !NodeOutline {
    // From the topic up to the top level, then turned round.
    var chain = std.ArrayList(*Node).init(arena);
    var cursor: ?*Node = topic;
    while (cursor) |node| : (cursor = node.parent) {
        if (node.node_type == .root) break;
        try chain.append(node);
    }
    std.mem.reverse(*Node, chain.items);

    var lines = Lines.init(arena);
    var path = std.ArrayList(u8).init(arena);
    for (chain.items, 0..) |node, i| {
        try lines.line(node);
        if (i > 0) try path.append('/');
        try appendPathStep(&path, node.content);
    }

    // The topic's own sentences and connections. The topics under a
    // connection are texts of their own; invalid lines are left out.
    for (topic.children.items) |child| {
        if (child.node_type == .sentence or child.node_type == .connection) try lines.line(child);
    }
    return .{ .markdown = lines.text.items, .path = path.items, .excerpt = lines.gtext.items };
}

/// One step of a path: the line's text with '/' and '\' escaped, the same
/// way `structure.formatPath` writes it and `structure.parsePath` reads it.
fn appendPathStep(path: *std.ArrayList(u8), line_text: []const u8) !void {
    for (line_text) |c| {
        if (c == '/' or c == '\\') try path.append('\\');
        try path.append(c);
    }
}

/// Outline lines being written, as Markdown and as gtext.
const Lines = struct {
    text: std.ArrayList(u8),
    gtext: std.ArrayList(u8),

    fn init(arena: std.mem.Allocator) Lines {
        return .{ .text = std.ArrayList(u8).init(arena), .gtext = std.ArrayList(u8).init(arena) };
    }

    /// Add one valid line at its level. A line at the top level is a topic.
    fn line(self: *Lines, node: *const Node) !void {
        if (self.gtext.items.len > 0) try self.gtext.append('\n');
        try self.gtext.appendNTimes('\t', node.indent_level);
        try self.gtext.appendSlice(node.content);
        if (node.indent_level == 0) {
            try self.text.appendSlice("## ");
        } else {
            try self.text.append('\n');
            for (1..node.indent_level) |_| try self.text.appendSlice(LEVEL_INDENT);
            try self.text.appendSlice("- ");
        }
        try self.text.appendSlice(std.mem.trim(u8, node.name, " \t"));
    }
};

// ============================================================================
// Tests
// ============================================================================

const structure = @import("structure.zig");
const testing = std.testing;

const Expected = struct {
    path: []const u8,
    markdown: []const u8,
};

fn expectOutlines(expected: []const Expected, body: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const outlines = try nodeOutlines(arena_state.allocator(), body);
    try testing.expectEqual(expected.len, outlines.len);
    for (expected, outlines) |want, got| {
        try testing.expectEqualStrings(want.path, got.path);
        try testing.expectEqualStrings(want.markdown, got.markdown);
    }
}

test "a top-level topic is its own sentences and connections, without the topics nested under them" {
    try expectOutlines(&.{
        .{
            .path = "bike chain:",
            .markdown = "## bike chain\n" ++
                "- The chain is stretched.\n" ++
                "- caused by",
        },
        .{
            .path = "bike chain:/|caused by|/worn cassette:",
            .markdown = "## bike chain\n" ++
                "- caused by\n" ++
                "  - worn cassette\n" ++
                "    - The teeth are hooked.",
        },
        .{
            .path = "second topic:",
            .markdown = "## second topic\n- one sentence",
        },
    },
        "bike chain:\n" ++
        "\t[The chain is stretched.]\n" ++
        "\t|caused by|\n" ++
        "\t\tworn cassette:\n" ++
        "\t\t\t[The teeth are hooked.]\n" ++
        "second topic:\n" ++
        "\t[one sentence]");
}

test "a nested topic is reached through the names above it and the connections that lead on" {
    // Three topics deep, with sentences and other connections at every
    // level: only the leading lines of the levels above are kept.
    const body =
        "tour:\n" ++
        "\t[Two weeks in June.]\n" ++
        "\t|other trips|\n" ++
        "\t\tcoast:\n" ++
        "\t\t\t[Flat and windy.]\n" ++
        "\t|days|\n" ++
        "\t\tday three:\n" ++
        "\t\t\t[Rain until noon.]\n" ++
        "\t\t\t|repairs|\n" ++
        "\t\t\t\tbrake:\n" ++
        "\t\t\t\t\t[The rear disc rubbed.]\n" ++
        "\t\t\t\t\t|fixed by|\n" ++
        "\t\t\t\t\t\tshop:\n" ++
        "\t\t\t\t\t\t\t[Trued in ten minutes.]\n" ++
        "\t\t\t|weather|\n" ++
        "\t\tday four:\n" ++
        "\t\t\t[Sun.]";
    try expectOutlines(&.{
        .{
            .path = "tour:",
            .markdown = "## tour\n- Two weeks in June.\n- other trips\n- days",
        },
        .{
            .path = "tour:/|other trips|/coast:",
            .markdown = "## tour\n- other trips\n  - coast\n    - Flat and windy.",
        },
        .{
            .path = "tour:/|days|/day three:",
            .markdown = "## tour\n- days\n  - day three\n    - Rain until noon.\n    - repairs\n    - weather",
        },
        .{
            .path = "tour:/|days|/day three:/|repairs|/brake:",
            .markdown = "## tour\n- days\n  - day three\n    - repairs\n      - brake\n" ++
                "        - The rear disc rubbed.\n        - fixed by",
        },
        .{
            .path = "tour:/|days|/day three:/|repairs|/brake:/|fixed by|/shop:",
            .markdown = "## tour\n- days\n  - day three\n    - repairs\n      - brake\n" ++
                "        - fixed by\n          - shop\n            - Trued in ten minutes.",
        },
        .{
            .path = "tour:/|days|/day four:",
            .markdown = "## tour\n- days\n  - day four\n    - Sun.",
        },
    }, body);
}

test "each path names its topic for the path functions, with '/' and '\\' escaped" {
    const body = "a/b:\n\t|see c\\d|\n\t\tratio 3:1:\n\t\t\t[use [brackets] here]\n\t\t\t|a | b|";
    try expectOutlines(&.{
        .{ .path = "a\\/b:", .markdown = "## a/b\n- see c\\d" },
        .{
            .path = "a\\/b:/|see c\\\\d|/ratio 3:1:",
            // Colons, brackets and bars inside the text are part of the text.
            .markdown = "## a/b\n- see c\\d\n  - ratio 3:1\n    - use [brackets] here\n    - a | b",
        },
    }, body);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const outlines = try nodeOutlines(arena_state.allocator(), body);
    var buf: [64]u8 = undefined;
    const path = try structure.parsePath(outlines[1].path, &buf);
    const target = try structure.resolvePath(body, &path);
    try testing.expectEqualStrings("ratio 3:1:", structure.lineText(body, target.line));
}

test "blank lines are dropped, eight spaces are one level, text is trimmed" {
    try expectOutlines(&.{
        .{ .path = "topic:", .markdown = "## topic\n- first\n- second" },
    }, "\n  \ntopic:  \r\n\n        [ first ]\n\t\n\t[second]\t\n\n");
}

test "a topic with nothing under it is its name alone" {
    try expectOutlines(&.{
        .{ .path = "empty:", .markdown = "## empty" },
        .{ .path = "full:", .markdown = "## full\n- link" },
        .{ .path = "full:/|link|/leaf:", .markdown = "## full\n- link\n  - leaf" },
    }, "empty:\nfull:\n\t|link|\n\t\tleaf:");
}

test "a line that is not valid where it stands is left out, with what is under it" {
    try expectOutlines(&.{
        // A line under a sentence, a topic directly under a topic (and the
        // line under it), and a sentence under a connection are invalid.
        .{ .path = "topic:", .markdown = "## topic\n- kept\n- link" },
        .{ .path = "topic:/|link|/nested:", .markdown = "## topic\n- link\n  - nested\n    - fine" },
    },
        "topic:\n" ++
        "\t[kept]\n" ++
        "\t\t[under a sentence]\n" ++
        "\tstray:\n" ++
        "\t\t[deeper]\n" ++
        "\t|link|\n" ++
        "\t\t[not a topic]\n" ++
        "\t\tnested:\n" ++
        "\t\t\t[fine]");
}

test "lines under no valid topic are left out" {
    try expectOutlines(&.{
        .{ .path = "topic:", .markdown = "## topic\n- kept" },
    }, "plain words\n\t[open\n\t\tstray\ntopic:\n\t[kept]\n[lone sentence]");
}

test "a body with no valid topic gives no texts" {
    try expectOutlines(&.{}, "");
    try expectOutlines(&.{}, " \n\t\n");
    try expectOutlines(&.{}, "flour water yeast salt");
    try expectOutlines(&.{}, "[a sentence at the top level]\n\t[under it]");
}

test "the excerpt is the same lines as gtext, one tab per level, markers kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const outlines = try nodeOutlines(arena_state.allocator(), "bike chain:  \n" ++
        "        [The chain is stretched.]\n" ++
        "\t|caused by|\n" ++
        "\t\tworn cassette:\n" ++
        "\t\t\t[The teeth are hooked.]\n" ++
        "\t\t\tnot valid here");
    try testing.expectEqual(@as(usize, 2), outlines.len);
    try testing.expectEqualStrings(
        "bike chain:\n\t[The chain is stretched.]\n\t|caused by|",
        outlines[0].excerpt,
    );
    try testing.expectEqualStrings(
        "bike chain:\n\t|caused by|\n\t\tworn cassette:\n\t\t\t[The teeth are hooked.]",
        outlines[1].excerpt,
    );
}

test "a line belongs to its topic's text: the topic line, its sentences and its connections" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const body = "cause:\n" ++ // 0..6
        "\t[The chain is stretched.]\n" ++ // 7..33
        "\t|see|\n" ++ // 34..40
        "\t\tcassette:\n" ++ // 41..52
        "\t\t\t[worn teeth]\n" ++ // 53..68
        "\n" ++ // 69
        "stray words\n" ++ // 70..81
        "fix:\n" ++ // 82..86
        "\t[Replace both.]"; // 87..

    try testing.expectEqual(@as(?usize, 0), try nodeIndexAt(a, body, 0));
    try testing.expectEqual(@as(?usize, 0), try nodeIndexAt(a, body, 3));
    try testing.expectEqual(@as(?usize, 0), try nodeIndexAt(a, body, 10)); // its sentence
    try testing.expectEqual(@as(?usize, 0), try nodeIndexAt(a, body, 34)); // its connection, on the tab
    try testing.expectEqual(@as(?usize, 1), try nodeIndexAt(a, body, 45)); // the nested topic
    try testing.expectEqual(@as(?usize, 1), try nodeIndexAt(a, body, 60)); // its sentence
    try testing.expectEqual(@as(?usize, null), try nodeIndexAt(a, body, 69)); // blank line
    try testing.expectEqual(@as(?usize, null), try nodeIndexAt(a, body, 75)); // invalid line
    try testing.expectEqual(@as(?usize, 2), try nodeIndexAt(a, body, 84));
    try testing.expectEqual(@as(?usize, 2), try nodeIndexAt(a, body, body.len)); // end of the body

    // The index is the place of the topic's text.
    const outlines = try nodeOutlines(a, body);
    try testing.expectEqualStrings("cause:/|see|/cassette:", outlines[1].path);
    try testing.expectEqual(@as(?usize, null), try nodeIndexAt(a, "", 0));
}
