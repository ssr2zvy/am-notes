const std = @import("std");
const state = @import("state.zig");
const InputState = state.InputState;

/// Move cursor left by one word (skip spaces, then skip word)
pub fn handleWordLeft(state: *InputState) void {
    state.cursor_at_eol = false;
    // Skip spaces before cursor
    while (state.cursor_pos > 0 and state.input_buf[state.cursor_pos - 1] == ' ') {
        state.cursor_pos -= 1;
    }
    // Skip word (non-spaces) to reach start of word
    while (state.cursor_pos > 0 and state.input_buf[state.cursor_pos - 1] != ' ') {
        state.cursor_pos -= 1;
    }
}

/// Move cursor right by one word (skip word, then skip spaces)
pub fn handleWordRight(state: *InputState) void {
    state.cursor_at_eol = false;
    // Skip current word (non-spaces)
    while (state.cursor_pos < state.input_len and state.input_buf[state.cursor_pos] != ' ') {
        state.cursor_pos += 1;
    }
    // Skip spaces after the word
    while (state.cursor_pos < state.input_len and state.input_buf[state.cursor_pos] == ' ') {
        state.cursor_pos += 1;
    }
}

/// Toggle selection mark (first mark starts selection, second completes it)
pub fn handleSelectionMark(state: *InputState) void {
    if (state.selection_start == null) {
        // First mark - start selection
        state.selection_start = state.cursor_pos;
        state.selection_end = null;
    } else if (state.selection_end == null) {
        // Second mark - if same position, cancel; otherwise complete selection
        if (state.cursor_pos == state.selection_start.?) {
            state.selection_start = null;
            state.selection_end = null;
        } else {
            state.selection_end = state.cursor_pos;
        }
    } else {
        // Selection already complete - cancel it
        state.selection_start = null;
        state.selection_end = null;
    }
}

/// Check if in marking mode (first mark set, no second mark)
pub fn isInMarkingMode(state: *const InputState) bool {
    return state.selection_start != null and state.selection_end == null;
}

// ============================================================================
// Tests
// ============================================================================

test "handleWordLeft" {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..11], "hello world");
    var state = InputState.init(&buf);
    state.input_len = 11;
    state.cursor_pos = 11;  // At end
    
    handleWordLeft(&state);
    try std.testing.expectEqual(@as(usize, 6), state.cursor_pos);  // At start of "world"
    
    handleWordLeft(&state);
    try std.testing.expectEqual(@as(usize, 0), state.cursor_pos);  // At start of "hello"
}

test "handleWordRight" {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..11], "hello world");
    var state = InputState.init(&buf);
    state.input_len = 11;
    state.cursor_pos = 0;  // At start
    
    handleWordRight(&state);
    try std.testing.expectEqual(@as(usize, 6), state.cursor_pos);  // At start of "world"
    
    handleWordRight(&state);
    try std.testing.expectEqual(@as(usize, 11), state.cursor_pos);  // At end
}

test "handleSelectionMark" {
    var buf: [256]u8 = undefined;
    var state = InputState.init(&buf);
    state.cursor_pos = 5;
    
    // First mark
    handleSelectionMark(&state);
    try std.testing.expectEqual(@as(?usize, 5), state.selection_start);
    try std.testing.expect(state.selection_end == null);
    try std.testing.expect(isInMarkingMode(&state));
    
    // Move cursor and second mark
    state.cursor_pos = 10;
    handleSelectionMark(&state);
    try std.testing.expectEqual(@as(?usize, 5), state.selection_start);
    try std.testing.expectEqual(@as(?usize, 10), state.selection_end);
    try std.testing.expect(!isInMarkingMode(&state));
    
    // Third mark cancels
    handleSelectionMark(&state);
    try std.testing.expect(state.selection_start == null);
    try std.testing.expect(state.selection_end == null);
}
