const std = @import("std");

/// Compute a standardized diff string between old and new content.
/// Format:
///   "@<pos>+<len>:<inserted>" for insertions
///   "@<pos>-<len>:<deleted>" for deletions
///   "@<pos>~<len>:<old>:<new>" for replacements
/// Multiple operations separated by "|".
///
/// For simple single-character edits (common case), this produces compact output.
/// For more complex edits, it identifies the changed region.
///
/// Returns the number of bytes written to out_buf, or 0 if buffer too small.
pub fn computeDiff(
    old: []const u8,
    new: []const u8,
    out_buf: []u8,
) usize {
    // Find common prefix length
    var prefix_len: usize = 0;
    const min_len = @min(old.len, new.len);
    while (prefix_len < min_len and old[prefix_len] == new[prefix_len]) {
        prefix_len += 1;
    }

    // Find common suffix length (from the non-prefix portion)
    var suffix_len: usize = 0;
    while (suffix_len < (old.len - prefix_len) and
        suffix_len < (new.len - prefix_len) and
        old[old.len - 1 - suffix_len] == new[new.len - 1 - suffix_len])
    {
        suffix_len += 1;
    }

    // The changed regions
    const old_changed_start = prefix_len;
    const old_changed_end = old.len - suffix_len;
    const new_changed_start = prefix_len;
    const new_changed_end = new.len - suffix_len;

    const old_changed = old[old_changed_start..old_changed_end];
    const new_changed = new[new_changed_start..new_changed_end];

    // No change
    if (old_changed.len == 0 and new_changed.len == 0) {
        return 0;
    }

    // Pure insertion
    if (old_changed.len == 0 and new_changed.len > 0) {
        return formatInsertion(out_buf, prefix_len, new_changed);
    }

    // Pure deletion
    if (old_changed.len > 0 and new_changed.len == 0) {
        return formatDeletion(out_buf, prefix_len, old_changed);
    }

    // Replacement
    return formatReplacement(out_buf, prefix_len, old_changed, new_changed);
}

/// Format: "@<pos>+<len>:<inserted>"
fn formatInsertion(buf: []u8, pos: usize, inserted: []const u8) usize {
    var fbs = std.io.fixedBufferStream(buf);
    const writer = fbs.writer();

    writer.print("@{d}+{d}:", .{ pos, inserted.len }) catch return 0;
    // We must write the full content for accurate reconstruction.
    // The buffer size passed to computeDiff must be large enough.
    writer.writeAll(inserted) catch return 0;

    return fbs.pos;
}

/// Format: "@<pos>-<len>:<deleted>"
fn formatDeletion(buf: []u8, pos: usize, deleted: []const u8) usize {
    var fbs = std.io.fixedBufferStream(buf);
    const writer = fbs.writer();

    writer.print("@{d}-{d}:", .{ pos, deleted.len }) catch return 0;
    writer.writeAll(deleted) catch return 0;

    return fbs.pos;
}

/// Format: "@<pos>~<old_len>:<old>:<new>"
fn formatReplacement(buf: []u8, pos: usize, old_text: []const u8, new_text: []const u8) usize {
    var fbs = std.io.fixedBufferStream(buf);
    const writer = fbs.writer();

    writer.print("@{d}~{d}:", .{ pos, old_text.len }) catch return 0;
    writer.writeAll(old_text) catch return 0;
    writer.writeAll(":") catch return 0;
    writer.writeAll(new_text) catch return 0;

    return fbs.pos;
}

// ============================================================================
// Tests
// ============================================================================

test "computeDiff insertion at end" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello", "hellox", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@5+1:x", buf[0..len]);
}

test "computeDiff insertion at start" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello", "xhello", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@0+1:x", buf[0..len]);
}

test "computeDiff insertion in middle" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("helo", "hello", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@3+1:l", buf[0..len]);
}

test "computeDiff deletion at end" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello", "hell", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@4-1:o", buf[0..len]);
}

test "computeDiff deletion at start" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello", "ello", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@0-1:h", buf[0..len]);
}

test "computeDiff replacement single char" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello", "hallo", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@1~1:e:a", buf[0..len]);
}

test "computeDiff replacement multiple chars" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello world", "hello earth", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@6~5:world:earth", buf[0..len]);
}

test "computeDiff no change" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello", "hello", &buf);
    try std.testing.expectEqual(@as(usize, 0), len);
}

test "computeDiff empty to something" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("", "hello", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@0+5:hello", buf[0..len]);
}

test "computeDiff something to empty" {
    var buf: [256]u8 = undefined;
    const len = computeDiff("hello", "", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expectEqualStrings("@0-5:hello", buf[0..len]);
}
