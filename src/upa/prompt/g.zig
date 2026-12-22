//! The command line's g/n question, answered the way the TUI's g/n
//! questions are: `g` goes on, anything else does not. Used by every command
//! that asks before it deletes or replaces something (`am embed reset`,
//! `am upaupa config`).

const std = @import("std");

/// How a g/n question was answered.
pub const Answer = enum {
    /// `g` (or `G`): go on.
    go,
    /// Anything else: `n`, another word, an empty line, the end of the
    /// input, an over-long line or a read error.
    no,
    /// A stop signal (Ctrl+C) came while waiting.
    stopped,
};

/// Room for one answer line; a longer line is not `g` and answers no.
const ANSWER_MAX = 64;

/// Write `question` and ` g/n: ` to `stderr`, then read one line from
/// `stdin`. Only `g` or `G` (spaces and a CR around it allowed) goes on.
/// When `stop` is given and set while waiting, the answer is `stopped`,
/// whatever was typed.
pub fn ask(
    stdin: anytype,
    stderr: anytype,
    question: []const u8,
    stop: ?*const std.atomic.Value(bool),
) Answer {
    stderr.print("{s} g/n: ", .{question}) catch {};
    var buf: [ANSWER_MAX]u8 = undefined;
    const line = stdin.readUntilDelimiterOrEof(&buf, '\n') catch return stoppedOr(stop, .no);
    if (stoppedOr(stop, .go) == .stopped) return .stopped;
    const answer = std.mem.trim(u8, line orelse return .no, " \t\r");
    return if (std.mem.eql(u8, answer, "g") or std.mem.eql(u8, answer, "G")) .go else .no;
}

fn stoppedOr(stop: ?*const std.atomic.Value(bool), otherwise: Answer) Answer {
    if (stop) |flag| {
        if (flag.load(.seq_cst)) return .stopped;
    }
    return otherwise;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn answerTo(typed: []const u8, stop: ?*const std.atomic.Value(bool)) Answer {
    var in = std.io.fixedBufferStream(typed);
    var err_buf: [256]u8 = undefined;
    var err = std.io.fixedBufferStream(&err_buf);
    return ask(in.reader(), err.writer(), "delete it?", stop);
}

test "the question ends in g/n" {
    var in = std.io.fixedBufferStream("g\n");
    var err_buf: [256]u8 = undefined;
    var err = std.io.fixedBufferStream(&err_buf);
    _ = ask(in.reader(), err.writer(), "am: delete it?", null);
    try testing.expectEqualStrings("am: delete it? g/n: ", err.getWritten());
}

test "only g goes on" {
    for ([_][]const u8{ "g\n", "G\n", "  g \r\n", "g" }) |typed| {
        try testing.expectEqual(Answer.go, answerTo(typed, null));
    }
    const others = [_][]const u8{ "", "\n", "n\n", "N\n", "yes\n", "go\n", "g please\n", "x" ** 200 ++ "\n" };
    for (others) |typed| {
        try testing.expectEqual(Answer.no, answerTo(typed, null));
    }
}

test "a stop signal wins over the answer" {
    var stop = std.atomic.Value(bool).init(true);
    try testing.expectEqual(Answer.stopped, answerTo("g\n", &stop));
    stop.store(false, .seq_cst);
    try testing.expectEqual(Answer.go, answerTo("g\n", &stop));
}
