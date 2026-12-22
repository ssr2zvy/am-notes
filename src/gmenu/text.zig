//! Fitting a menu line into the space it has. Pure, so it is tested here.

const std = @import("std");

const ELLIPSIS = "\u{2026}";

pub const Fitted = struct {
    text: []const u8,
    /// Columns it takes, one per code point.
    cols: usize,
};

/// The first line of `text`, cut to `width` columns and ending in "…" when
/// it is longer. Counts one column per code point and never splits one.
/// The result points into `text`, or into `buf` when it was cut.
pub fn fit(text: []const u8, width: usize, buf: []u8) Fitted {
    const line = text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len];
    const cols = codePoints(line);
    if (cols <= width) return .{ .text = line, .cols = cols };
    if (width == 0) return .{ .text = "", .cols = 0 };

    // Keep `width - 1` code points, then the ellipsis, within `buf`.
    var end: usize = 0;
    var kept: usize = 0;
    while (end < line.len and kept < width - 1) {
        const next = nextStart(line, end);
        if (next + ELLIPSIS.len > buf.len) break;
        end = next;
        kept += 1;
    }
    if (end + ELLIPSIS.len > buf.len) return .{ .text = "", .cols = 0 };
    @memcpy(buf[0..end], line[0..end]);
    @memcpy(buf[end .. end + ELLIPSIS.len], ELLIPSIS);
    return .{ .text = buf[0 .. end + ELLIPSIS.len], .cols = kept + 1 };
}

/// `text` cut to its last `width` columns, starting with "…" when it is
/// longer: the end, where typing happens, stays in view. Counts one column
/// per code point and never splits one. The result points into `text`, or
/// into `buf` when it was cut.
pub fn fitTail(text: []const u8, width: usize, buf: []u8) Fitted {
    const cols = codePoints(text);
    if (cols <= width) return .{ .text = text, .cols = cols };
    if (width == 0) return .{ .text = "", .cols = 0 };

    // Keep the last `width - 1` code points after the ellipsis, within `buf`.
    var start = text.len;
    var kept: usize = 0;
    while (start > 0 and kept < width - 1) {
        const prev = prevStart(text, start);
        if (ELLIPSIS.len + (text.len - prev) > buf.len) break;
        start = prev;
        kept += 1;
    }
    const tail = text[start..];
    if (ELLIPSIS.len + tail.len > buf.len) return .{ .text = "", .cols = 0 };
    @memcpy(buf[0..ELLIPSIS.len], ELLIPSIS);
    @memcpy(buf[ELLIPSIS.len .. ELLIPSIS.len + tail.len], tail);
    return .{ .text = buf[0 .. ELLIPSIS.len + tail.len], .cols = kept + 1 };
}

fn isContinuation(byte: u8) bool {
    return byte & 0xC0 == 0x80;
}

fn codePoints(s: []const u8) usize {
    var n: usize = 0;
    for (s) |byte| {
        if (!isContinuation(byte)) n += 1;
    }
    return n;
}

/// Where the code point after the one starting at `i` starts.
fn nextStart(s: []const u8, i: usize) usize {
    var j = i + 1;
    while (j < s.len and isContinuation(s[j])) j += 1;
    return j;
}

/// Where the code point ending just before `i` starts.
fn prevStart(s: []const u8, i: usize) usize {
    var j = i - 1;
    while (j > 0 and isContinuation(s[j])) j -= 1;
    return j;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "a line that fits is left as it is" {
    var buf: [64]u8 = undefined;
    const got = fit("fix: chain", 20, &buf);
    try testing.expectEqualStrings("fix: chain", got.text);
    try testing.expectEqual(@as(usize, 10), got.cols);
    try testing.expectEqual(@as(usize, 10), fit("fix: chain", 10, &buf).cols);
}

test "a longer line is cut to the width and ends in an ellipsis" {
    var buf: [64]u8 = undefined;
    const got = fit("how to bake bread", 8, &buf);
    try testing.expectEqualStrings("how to \u{2026}", got.text);
    try testing.expectEqual(@as(usize, 8), got.cols);
    try testing.expectEqualStrings("\u{2026}", fit("abc", 1, &buf).text);
    try testing.expectEqualStrings("", fit("abc", 0, &buf).text);
}

test "only the first line is shown" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("title", fit("title\nmore", 20, &buf).text);
    try testing.expectEqualStrings("title", fit("title\r\nmore", 20, &buf).text);
}

test "code points are counted as one column and never split" {
    var buf: [64]u8 = undefined;
    const got = fit("caf\u{e9} cr\u{e8}me br\u{fb}l\u{e9}e", 6, &buf);
    try testing.expectEqualStrings("caf\u{e9} \u{2026}", got.text);
    try testing.expectEqual(@as(usize, 6), got.cols);
    try testing.expectEqual(@as(usize, 4), fit("caf\u{e9}", 10, &buf).cols);
}

test "a field longer than the line shows its end, after an ellipsis" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("short", fitTail("short", 10, &buf).text);
    const got = fitTail("how to bake bread", 6, &buf);
    try testing.expectEqualStrings("\u{2026}bread", got.text);
    try testing.expectEqual(@as(usize, 6), got.cols);
    try testing.expectEqualStrings("\u{2026}cr\u{e8}me", fitTail("caf\u{e9} cr\u{e8}me", 6, &buf).text);
    try testing.expectEqualStrings("", fitTail("abc", 0, &buf).text);
}

test "a buffer too small for the cut line gives what fits" {
    var buf: [5]u8 = undefined;
    const got = fit("abcdefgh", 6, &buf);
    try testing.expectEqualStrings("ab\u{2026}", got.text);
    try testing.expectEqual(@as(usize, 3), got.cols);
}
