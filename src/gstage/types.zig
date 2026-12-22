const std = @import("std");

/// How the title page ends.
pub const GstageResult = union(enum) {
    back, // Ctrl+G: back to the entry menu
    submit: []const u8, // Enter on a title: create the entry
    show_prefix, // /gprefix: manage the project's title prefixes
};

/// What the title page opens with: a title kept from a refused Enter and
/// the message saying why (shown on the shared message line until the next
/// key). `title` must not point into the page's own input buffer.
pub const Initial = struct {
    title: []const u8 = "",
    notice: ?[]const u8 = null,
};

// ============================================================================
// Tests
// ============================================================================

test "GstageResult back variant" {
    const result: GstageResult = .back;
    try std.testing.expect(result == .back);
}

test "GstageResult submit variant" {
    const text = "hello";
    const result = GstageResult{ .submit = text };
    try std.testing.expectEqualStrings("hello", result.submit);
}

test "Initial starts empty with no message" {
    const initial = Initial{};
    try std.testing.expectEqualStrings("", initial.title);
    try std.testing.expect(initial.notice == null);
}
