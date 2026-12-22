const std = @import("std");
const state_mod = @import("../state.zig");

const GtextState = state_mod.GtextState;

pub const CommandInputResult = enum {
    continue_input,
    execute,
    cancel,
    exit_to_editing, // backspace past empty
};

/// Handle a key while in gtext command_input mode.
/// This operates only on GtextState.command_buf / command_len.
pub fn handleCommandKey(state: *GtextState, key: u21) CommandInputResult {
    // Ctrl+G (0x07) or Escape (0x1B) cancel the command.
    if (key == 0x07 or key == 0x1B) return .cancel;

    // Enter executes the current command.
    if (key == '\r' or key == '\n') return .execute;

    // Backspace: either delete a char or exit to editing when empty.
    if (key == 127 or key == 8) {
        if (state.backspaceCommand()) return .exit_to_editing;
        return .continue_input;
    }

    // Printable ASCII: append to command buffer.
    if (key >= 32 and key < 127) {
        state.appendCommand(@intCast(key));
    }

    return .continue_input;
}

// ============================================================================
// Tests
// ============================================================================

test "handleCommandKey basic" {
    var state = GtextState.init("g00000001");
    state.enterCommandMode(0);

    const r1 = handleCommandKey(&state, 'n');
    try std.testing.expect(r1 == .continue_input);

    const r2 = handleCommandKey(&state, '\n');
    try std.testing.expect(r2 == .execute);
}
