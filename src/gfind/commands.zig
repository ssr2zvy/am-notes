//! The commands typed on the results list and the corrections page. Pure,
//! so it is tested here.

const std = @import("std");

pub const Command = enum { correction, correct, remove, adjust_node, browse, confirm };

/// Longest message that quotes a typed command.
pub const MESSAGE_MAX = 64;

/// The command `text` (as typed, `/` first) names, or null. Spaces after
/// the word are allowed.
pub fn parse(text: []const u8) ?Command {
    const word = std.mem.trimRight(u8, text, " ");
    if (std.mem.eql(u8, word, "/correction")) return .correction;
    if (std.mem.eql(u8, word, "/correct")) return .correct;
    if (std.mem.eql(u8, word, "/remove")) return .remove;
    if (std.mem.eql(u8, word, "/adjust-node")) return .adjust_node;
    if (std.mem.eql(u8, word, "/browse")) return .browse;
    if (std.mem.eql(u8, word, "/confirm")) return .confirm;
    return null;
}

/// "unknown command: <text>", written into `buf`.
pub fn unknown(buf: []u8, text: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "unknown command: {s}", .{text}) catch "unknown command";
}

const testing = std.testing;

test "the commands are recognised, with or without trailing spaces" {
    try testing.expectEqual(@as(?Command, .correction), parse("/correction"));
    try testing.expectEqual(@as(?Command, .correct), parse("/correct "));
    try testing.expectEqual(@as(?Command, .remove), parse("/remove"));
    try testing.expectEqual(@as(?Command, .adjust_node), parse("/adjust-node"));
    try testing.expectEqual(@as(?Command, .browse), parse("/browse"));
    try testing.expectEqual(@as(?Command, .confirm), parse("/confirm"));
    try testing.expectEqual(@as(?Command, null), parse("/corr"));
    try testing.expectEqual(@as(?Command, null), parse("/correct x"));
    try testing.expectEqual(@as(?Command, null), parse("correct"));
}

test "an unknown command is quoted" {
    var buf: [MESSAGE_MAX]u8 = undefined;
    try testing.expectEqualStrings("unknown command: /x", unknown(&buf, "/x"));
    // The longest command a menu takes still fits.
    try testing.expect(std.mem.startsWith(u8, unknown(&buf, "/" ++ "x" ** 31), "unknown command: /x"));
}
