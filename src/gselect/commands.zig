//! The commands typed in the project and entry menus, and the messages they
//! put on the message line. Pure, so it is tested here.

const std = @import("std");

pub const Command = enum { rename, delete, move, find, corrections };

/// Longest name or title a message quotes (an entry title).
pub const QUOTE_MAX = 4096;
/// Room for a message that quotes a name or title.
pub const MESSAGE_MAX = QUOTE_MAX + 64;

/// The command `text` (as typed, `/` first) names, or null. Spaces after
/// the word are allowed.
pub fn parse(text: []const u8) ?Command {
    const word = std.mem.trimRight(u8, text, " ");
    if (std.mem.eql(u8, word, "/rename")) return .rename;
    if (std.mem.eql(u8, word, "/delete")) return .delete;
    if (std.mem.eql(u8, word, "/move")) return .move;
    if (std.mem.eql(u8, word, "/find")) return .find;
    if (std.mem.eql(u8, word, "/corrections")) return .corrections;
    return null;
}

/// "unknown command: <text>", written into `buf`.
pub fn unknown(buf: []u8, text: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "unknown command: {s}", .{text}) catch "unknown command";
}

/// "delete <name>? g/n", written into `buf`.
pub fn deleteQuestion(buf: []u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "delete {s}? g/n", .{name}) catch "delete? g/n";
}

/// "invalid prefix for <project>", written into `buf`.
pub fn prefixRefusedFor(buf: []u8, project: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "invalid prefix for {s}", .{project}) catch "invalid prefix";
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "the commands are recognised, with or without trailing spaces" {
    try testing.expectEqual(@as(?Command, .rename), parse("/rename"));
    try testing.expectEqual(@as(?Command, .delete), parse("/delete "));
    try testing.expectEqual(@as(?Command, .move), parse("/move"));
    try testing.expectEqual(@as(?Command, .find), parse("/find"));
    try testing.expectEqual(@as(?Command, null), parse("/find x"));
    try testing.expectEqual(@as(?Command, .corrections), parse("/corrections "));
    try testing.expectEqual(@as(?Command, null), parse("/correction"));
}

test "anything else is no command" {
    try testing.expectEqual(@as(?Command, null), parse("/"));
    try testing.expectEqual(@as(?Command, null), parse("/Rename"));
    try testing.expectEqual(@as(?Command, null), parse("/renam"));
    try testing.expectEqual(@as(?Command, null), parse("/rename x"));
    try testing.expectEqual(@as(?Command, null), parse("rename"));
}

test "the messages quote what they are about" {
    var buf: [MESSAGE_MAX]u8 = undefined;
    try testing.expectEqualStrings("unknown command: /xyz", unknown(&buf, "/xyz"));
    try testing.expectEqualStrings("delete notes? g/n", deleteQuestion(&buf, "notes"));
    try testing.expectEqualStrings("invalid prefix for work", prefixRefusedFor(&buf, "work"));
    // A title as long as a field holds still fits.
    const long = "t" ** QUOTE_MAX;
    try testing.expect(std.mem.endsWith(u8, deleteQuestion(&buf, long), "? g/n"));
}
