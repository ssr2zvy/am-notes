const std = @import("std");
const state = @import("state.zig");
const InputState = state.InputState;

/// Insert a character at cursor position
pub fn insertCharAtCursor(state: *InputState, char: u8) void {
    if (state.input_len < state.input_buf.len) {
        // Shift chars right to make room
        if (state.cursor_pos < state.input_len) {
            var i: usize = state.input_len;
            while (i > state.cursor_pos) : (i -= 1) {
                state.input_buf[i] = state.input_buf[i - 1];
            }
        }
        state.input_buf[state.cursor_pos] = char;
        state.input_len += 1;
        state.cursor_pos += 1;
        state.cursor_at_eol = false;
        state.history_index = null;
        state.selected_gid = null;
    }
}

/// Delete selection range from buffer, returns true if deleted
pub fn deleteSelectionRange(state: *InputState, sel_start: usize, sel_end: usize) bool {
    const sel_len = sel_end - sel_start;
    if (sel_len > 0 and sel_start < state.input_len) {
        // Shift remaining chars left
        var i: usize = sel_start;
        while (i < state.input_len - sel_len) : (i += 1) {
            state.input_buf[i] = state.input_buf[i + sel_len];
        }
        state.input_len -= sel_len;
        state.cursor_pos = sel_start;
        state.cursor_at_eol = false;
        return true;
    }
    return false;
}

/// Delete character before cursor (backspace at normal position)
pub fn deleteCharBeforeCursor(state: *InputState) void {
    if (state.cursor_pos > 0) {
        if (state.cursor_pos < state.input_len) {
            // Shift remaining chars left
            var i: usize = state.cursor_pos - 1;
            while (i < state.input_len - 1) : (i += 1) {
                state.input_buf[i] = state.input_buf[i + 1];
            }
        }
        state.input_len -= 1;
        state.cursor_pos -= 1;
        state.cursor_at_eol = false;
        state.history_index = null;
        state.selected_gid = null;
    }
}

/// Delete character at specific position (for EOL backspace)
pub fn deleteCharAtPos(state: *InputState, del_pos: usize) void {
    if (del_pos < state.input_len) {
        if (del_pos < state.input_len - 1) {
            var i: usize = del_pos;
            while (i < state.input_len - 1) : (i += 1) {
                state.input_buf[i] = state.input_buf[i + 1];
            }
        }
        state.input_len -= 1;
        state.cursor_pos = del_pos;
        state.cursor_at_eol = false;
        state.history_index = null;
        state.selected_gid = null;
    }
}

/// Paste from clipboard at cursor position
pub fn pasteFromClipboard(state: *InputState) void {
    if (state.clipboard_len > 0 and state.input_len < state.input_buf.len) {
        const max_insertable = state.input_buf.len - state.input_len;
        const ins_len: usize = @min(state.clipboard_len, max_insertable);

        // Insert at cursor_pos, shifting tail to the right
        if (state.cursor_pos < state.input_len) {
            var i: usize = state.input_len;
            while (i > state.cursor_pos) : (i -= 1) {
                state.input_buf[i + ins_len - 1] = state.input_buf[i - 1];
            }
        }

        @memcpy(state.input_buf[state.cursor_pos .. state.cursor_pos + ins_len], state.clipboard[0..ins_len]);
        state.input_len += ins_len;
        state.cursor_pos += ins_len;
        state.cursor_at_eol = false;
        state.history_index = null;
        state.selected_gid = null;
    }
}

/// Strip /g from end of input (for /g command detection)
/// Returns true if /g was found and stripped
pub fn stripSlashGFromEnd(state: *InputState) bool {
    if (state.input_len >= 2 and
        state.input_buf[state.input_len - 2] == '/' and
        state.input_buf[state.input_len - 1] == 'g')
    {
        state.input_len -= 2;
        // Also strip trailing space if present before /g
        if (state.input_len > 0 and state.input_buf[state.input_len - 1] == ' ') {
            state.input_len -= 1;
        }
        state.cursor_pos = state.input_len;
        state.cursor_at_eol = (state.input_len > 0);
        state.history_index = null;
        state.selected_gid = null;
        state.clearSelection();
        return true;
    }
    return false;
}

// ============================================================================
// Tests
// ============================================================================

test "insertCharAtCursor at end" {
    var buf: [256]u8 = undefined;
    var state = InputState.init(&buf);
    
    insertCharAtCursor(&state, 'a');
    try std.testing.expectEqual(@as(usize, 1), state.input_len);
    try std.testing.expectEqual(@as(u8, 'a'), state.input_buf[0]);
    try std.testing.expectEqual(@as(usize, 1), state.cursor_pos);
}

test "insertCharAtCursor in middle" {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..2], "ac");
    var state = InputState.init(&buf);
    state.input_len = 2;
    state.cursor_pos = 1;  // Between 'a' and 'c'
    
    insertCharAtCursor(&state, 'b');
    try std.testing.expectEqual(@as(usize, 3), state.input_len);
    try std.testing.expectEqualSlices(u8, "abc", state.input_buf[0..3]);
}

test "deleteCharBeforeCursor" {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..3], "abc");
    var state = InputState.init(&buf);
    state.input_len = 3;
    state.cursor_pos = 2;  // After 'b'
    
    deleteCharBeforeCursor(&state);
    try std.testing.expectEqual(@as(usize, 2), state.input_len);
    try std.testing.expectEqualSlices(u8, "ac", state.input_buf[0..2]);
}

test "deleteSelectionRange" {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..5], "hello");
    var state = InputState.init(&buf);
    state.input_len = 5;
    
    const deleted = deleteSelectionRange(&state, 1, 4);  // Delete "ell"
    try std.testing.expect(deleted);
    try std.testing.expectEqual(@as(usize, 2), state.input_len);
    try std.testing.expectEqualSlices(u8, "ho", state.input_buf[0..2]);
}

test "stripSlashGFromEnd" {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..8], "hello /g");
    var state = InputState.init(&buf);
    state.input_len = 8;
    
    const stripped = stripSlashGFromEnd(&state);
    try std.testing.expect(stripped);
    try std.testing.expectEqual(@as(usize, 5), state.input_len);  // "hello" without trailing space
    try std.testing.expectEqualSlices(u8, "hello", state.input_buf[0..5]);
}
