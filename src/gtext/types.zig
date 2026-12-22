const std = @import("std");

/// Result returned from gtext main loop
pub const GtextResult = union(enum) {
    exit,
};

/// Mode the gtext editor is currently in
pub const GtextMode = enum {
    editing,
    command_input,
    help,
    path_view,
};

/// Result from executing a command
pub const CommandResult = enum {
    executed,
    invalid,
    cancelled,
    help_requested,
    block_deleted,  // ::gg deleted a block - needs buffer update
    correct_requested, // ::correct - the caller hands the cursor's node to the correction
    nodepad_requested, // ::np - the caller adds the cursor's node path to the nodepad file
};

// ============================================================================
// Tests
// ============================================================================

test "GtextMode enum values" {
    const mode: GtextMode = .editing;
    try std.testing.expect(mode == .editing);
}

test "CommandResult enum values" {
    const result: CommandResult = .executed;
    try std.testing.expect(result == .executed);
}

test "GtextResult union" {
    const result: GtextResult = .exit;
    try std.testing.expect(result == .exit);
}
