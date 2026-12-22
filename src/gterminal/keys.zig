const std = @import("std");

/// Special key codes
pub const Key = struct {
    pub const UP: u8 = 0x80;
    pub const DOWN: u8 = 0x81;
    pub const RIGHT: u8 = 0x82;
    pub const LEFT: u8 = 0x83;
    pub const SHIFT_RIGHT: u8 = 0x84;
    pub const SHIFT_LEFT: u8 = 0x85;
    pub const CLEAR_ENTRY: u8 = 0x86;
    pub const SELECT_MARK: u8 = 0x87;
    pub const COPY: u8 = 0x88;   // Ctrl+C
    pub const PASTE: u8 = 0x89;  // Ctrl+V
    pub const CUT: u8 = 0x8A;    // Ctrl+X
    pub const UNDO: u8 = 0x8B;   // Ctrl+Z
    pub const REDO: u8 = 0x8C;   // Ctrl+Y
    pub const TAB: u8 = 0x09;    // Tab
    pub const DELETE: u8 = 0x8D; // Delete (forward delete)
    pub const GOTO_END: u8 = 0x8E; // Alt+E (jump to end of file)
};

// ============================================================================
// Tests
// ============================================================================

test "Key constants values" {
    try std.testing.expectEqual(@as(u8, 0x80), Key.UP);
    try std.testing.expectEqual(@as(u8, 0x81), Key.DOWN);
    try std.testing.expectEqual(@as(u8, 0x82), Key.RIGHT);
    try std.testing.expectEqual(@as(u8, 0x83), Key.LEFT);
    try std.testing.expectEqual(@as(u8, 0x84), Key.SHIFT_RIGHT);
    try std.testing.expectEqual(@as(u8, 0x85), Key.SHIFT_LEFT);
    try std.testing.expectEqual(@as(u8, 0x86), Key.CLEAR_ENTRY);
    try std.testing.expectEqual(@as(u8, 0x87), Key.SELECT_MARK);
    try std.testing.expectEqual(@as(u8, 0x88), Key.COPY);
    try std.testing.expectEqual(@as(u8, 0x89), Key.PASTE);
}
