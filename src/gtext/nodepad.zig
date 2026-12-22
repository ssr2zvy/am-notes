//! `::np`: the entry path of the node the cursor's line belongs to
//! (`<gid>/<path>`, the topic a sentence or connection stands under, the
//! form `am find` prints and `am find correct -cn` and `am entry` take),
//! added as one line at the end of the nodepad file. The nodepad is set
//! with `am upaupa nodepad <file>` (`paths.nodepad`); without it `::np`
//! only says so. The body is not changed and nothing is logged.

const std = @import("std");
const parser = @import("gtext_parser");
const app_config = @import("config");

pub const NOT_SET = "nodepad not set: am upaupa nodepad <file>";
pub const NOT_ON_A_NODE = "not on a node: put the cursor on a valid line";
pub const CANNOT_WRITE = "cannot write the nodepad (am upaupa nodepad shows the file)";

/// Holds the message of the last path added, until the next `::np`.
var added_buf: [512]u8 = undefined;

/// `::np` on the line at byte `cursor` of `body`, the body of entry `gid`.
/// Returns the message for the message line; it lasts until the next
/// `::np` (a constant, or `added_buf`).
pub fn add(gid: []const u8, body: []const u8, cursor: usize) []const u8 {
    const file = app_config.nodepadPath() orelse return NOT_SET;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const entry_path = (nodePath(arena.allocator(), gid, body, cursor) catch return NOT_ON_A_NODE) orelse return NOT_ON_A_NODE;
    appendLine(file, entry_path) catch return CANNOT_WRITE;
    return std.fmt.bufPrint(&added_buf, "nodepad: added {s}", .{entry_path}) catch "nodepad: added";
}

/// The entry path (`<gid>/<path>`) of the node the line at byte `cursor`
/// belongs to: the line's own topic, or the topic a sentence or connection
/// stands under. Null on a blank line or a line that is not valid where it
/// stands. Belongs to `arena`.
pub fn nodePath(arena: std.mem.Allocator, gid: []const u8, body: []const u8, cursor: usize) !?[]const u8 {
    const index = (try parser.outline.nodeIndexAt(arena, body, cursor)) orelse return null;
    const outlines = try parser.outline.nodeOutlines(arena, body);
    if (index >= outlines.len) return null;
    return try std.fmt.allocPrint(arena, "{s}/{s}", .{ gid, outlines[index].path });
}

/// `line` and a line break at the end of the file at `path`, made when it
/// is not there.
pub fn appendLine(path: []const u8, line: []const u8) !void {
    const file = try std.fs.cwd().createFile(path, .{ .truncate = false });
    defer file.close();
    try file.seekFromEnd(0);
    try file.writeAll(line);
    try file.writeAll("\n");
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "the node path of the cursor's line: its own topic, or the topic it stands under" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "cause:\n\t[The chain is stretched.]\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]\nnot valid";

    // On the nested topic's sentence: the nested topic.
    try testing.expectEqualStrings("g00000012/cause:/|see|/cassette:", (try nodePath(a, "g00000012", body, 60)).?);
    // On the connection: the topic above it.
    try testing.expectEqualStrings("g00000012/cause:", (try nodePath(a, "g00000012", body, 36)).?);
    // On the first topic itself.
    try testing.expectEqualStrings("g00000012/cause:", (try nodePath(a, "g00000012", body, 0)).?);
    // On a line that is not valid: none.
    try testing.expect((try nodePath(a, "g00000012", body, body.len)) == null);
}

test "lines are added at the end of the nodepad, which is made when missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "nodepad.txt" });
    defer testing.allocator.free(path);

    try appendLine(path, "g00000012/cause:");
    try appendLine(path, "g00000015/fix:");
    const text = try tmp.dir.readFileAlloc(testing.allocator, "nodepad.txt", 1024);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("g00000012/cause:\ng00000015/fix:\n", text);
}
