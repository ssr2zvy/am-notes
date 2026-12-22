const std = @import("std");

/// Configuration for a gtext file, parsed from optional header lines.
pub const GtextConfig = struct {
    /// Wrap width for text. If null, uses screen width.
    wrap_length: ?u16 = null,
    /// Number of blank lines between items (cushion).
    cushion_gap: u8 = 1,
    /// Markers for sentences: [open, close]
    sentence_markers: [2]u8 = .{ '[', ']' },
    /// Markers for connections: [open, close]
    connection_markers: [2]u8 = .{ '|', '|' },

    /// Get effective wrap width, falling back to screen width.
    pub fn effectiveWrapLength(self: GtextConfig, screen_cols: u16) u16 {
        return self.wrap_length orelse screen_cols;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "GtextConfig defaults" {
    const config = GtextConfig{};
    try std.testing.expectEqual(@as(?u16, null), config.wrap_length);
    try std.testing.expectEqual(@as(u8, 1), config.cushion_gap);
    try std.testing.expectEqual(@as(u8, '['), config.sentence_markers[0]);
    try std.testing.expectEqual(@as(u8, ']'), config.sentence_markers[1]);
}

test "GtextConfig effectiveWrapLength" {
    var config = GtextConfig{};
    try std.testing.expectEqual(@as(u16, 80), config.effectiveWrapLength(80));

    config.wrap_length = 60;
    try std.testing.expectEqual(@as(u16, 60), config.effectiveWrapLength(80));
}
