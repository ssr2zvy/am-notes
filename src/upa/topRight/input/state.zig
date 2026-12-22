const std = @import("std");

/// InputState bundles all mutable state for the gstage input loop.
/// This replaces 15+ loose variables with a single manageable struct.
pub const InputState = struct {
    // Core input buffer (borrowed, not owned)
    input_buf: []u8,
    input_len: usize = 0,
    
    // Cursor state
    cursor_pos: usize = 0,
    cursor_at_eol: bool = false,  // Cursor at "empty block" at end of visual line
    
    // Selection state (Alt+K marks)
    selection_start: ?usize = null,
    selection_end: ?usize = null,
    
    // Internal clipboard
    clipboard: [1024]u8 = undefined,
    clipboard_len: usize = 0,
    
    // History navigation
    history_index: ?usize = null,  // null = typing new/draft, some = browsing history
    selected_gid: ?[]const u8 = null,
    
    // Draft cache - preserves current typing when navigating history
    draft_buf: [1024]u8 = undefined,
    draft_len: usize = 0,
    
    // UI state
    showiam_help: bool = false,
    prev_num_lines: u16 = 1,
    
    /// Initialize with the provided input buffer
    pub fn init(input_buf: []u8) InputState {
        return InputState{
            .input_buf = input_buf,
        };
    }
    
    /// Reset all state (clear entry)
    pub fn reset(self: *InputState) void {
        self.input_len = 0;
        self.cursor_pos = 0;
        self.cursor_at_eol = false;
        self.history_index = null;
        self.selected_gid = null;
        self.draft_len = 0;
        self.selection_start = null;
        self.selection_end = null;
    }
    
    /// Cache current input as draft before browsing history
    pub fn cacheAsDraft(self: *InputState) void {
        const cache_len = @min(self.input_len, self.draft_buf.len);
        @memcpy(self.draft_buf[0..cache_len], self.input_buf[0..cache_len]);
        self.draft_len = cache_len;
    }
    
    /// Restore draft from cache
    pub fn restoreDraft(self: *InputState) void {
        const restore_len = @min(self.draft_len, self.input_buf.len);
        @memcpy(self.input_buf[0..restore_len], self.draft_buf[0..restore_len]);
        self.input_len = restore_len;
        self.cursor_pos = restore_len;
        self.cursor_at_eol = true;
        self.history_index = null;
        self.selected_gid = null;
    }
    
    /// Clear selection state
    pub fn clearSelection(self: *InputState) void {
        self.selection_start = null;
        self.selection_end = null;
    }
    
    /// Copy selection to clipboard, returns true if copied
    pub fn copySelectionToClipboard(self: *InputState, sel_start: usize, sel_end: usize) bool {
        const sel_len = sel_end - sel_start;
        if (sel_len > 0) {
            const copy_len = @min(sel_len, self.clipboard.len);
            @memcpy(self.clipboard[0..copy_len], self.input_buf[sel_start .. sel_start + copy_len]);
            self.clipboard_len = copy_len;
            return true;
        }
        return false;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "InputState init" {
    var buf: [256]u8 = undefined;
    const state = InputState.init(&buf);
    try std.testing.expectEqual(@as(usize, 0), state.input_len);
    try std.testing.expectEqual(@as(usize, 0), state.cursor_pos);
    try std.testing.expectEqual(false, state.cursor_at_eol);
}

test "InputState reset" {
    var buf: [256]u8 = undefined;
    var state = InputState.init(&buf);
    state.input_len = 10;
    state.cursor_pos = 5;
    state.selection_start = 2;
    state.reset();
    try std.testing.expectEqual(@as(usize, 0), state.input_len);
    try std.testing.expectEqual(@as(usize, 0), state.cursor_pos);
    try std.testing.expect(state.selection_start == null);
}

test "InputState cacheAsDraft and restoreDraft" {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..5], "hello");
    var state = InputState.init(&buf);
    state.input_len = 5;
    
    state.cacheAsDraft();
    try std.testing.expectEqual(@as(usize, 5), state.draft_len);
    
    // Modify input
    state.input_len = 0;
    state.cursor_pos = 0;
    
    // Restore
    state.restoreDraft();
    try std.testing.expectEqual(@as(usize, 5), state.input_len);
    try std.testing.expectEqual(@as(usize, 5), state.cursor_pos);
}
