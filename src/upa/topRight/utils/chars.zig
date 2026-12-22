const std = @import("std");

/// Check if character is a letter (a-z, A-Z)
pub fn isLetter(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

// ============================================================================
// Tests
// ============================================================================

test "isLetter lowercase" {
    try std.testing.expect(isLetter('a'));
    try std.testing.expect(isLetter('m'));
    try std.testing.expect(isLetter('z'));
}

test "isLetter uppercase" {
    try std.testing.expect(isLetter('A'));
    try std.testing.expect(isLetter('M'));
    try std.testing.expect(isLetter('Z'));
}

test "isLetter non-letters" {
    try std.testing.expect(!isLetter('1'));
    try std.testing.expect(!isLetter(' '));
    try std.testing.expect(!isLetter('-'));
    try std.testing.expect(!isLetter('@'));
}
