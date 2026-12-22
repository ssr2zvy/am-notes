const std = @import("std");

/// Detect if the last two characters in [0..len) are '::'.
pub fn detectDoubleColon(buffer: []const u8, len: usize) bool {
    if (len < 2) return false;
    return buffer[len - 2] == ':' and buffer[len - 1] == ':';
}

/// Remove the last two characters (assumed to be '::') by shrinking len.
pub fn removeDoubleColon(len: *usize) void {
    if (len.* >= 2) len.* -= 2;
}

// ============================================================================
// Tests
// ============================================================================

test "detectDoubleColon true" {
    const buf = ":abc::";
    try std.testing.expect(detectDoubleColon(buf, buf.len));
}

test "detectDoubleColon false" {
    const buf = ":abc:";
    try std.testing.expect(!detectDoubleColon(buf, buf.len));
}

test "removeDoubleColon" {
    var len: usize = 6;
    removeDoubleColon(&len);
    try std.testing.expectEqual(@as(usize, 4), len);
}
