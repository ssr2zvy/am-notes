const std = @import("std");
const types = @import("../types.zig");
const parser = @import("gtext_parser");
const cmd_types = @import("types.zig");

const structure = parser.structure;
const Command = cmd_types.Command;
const GtextState = @import("../state.zig").GtextState;
const CommandResult = types.CommandResult;

/// Execute a parsed command against the body and the cursor position.
/// Fold and scope commands change `state.folds`; the caller keeps the cursor
/// visible and redraws. `gg` only reports that there is a block to delete:
/// the caller deletes it through the editor so it is one undo step.
pub fn execute(command: Command, state: *GtextState, body: []const u8, cursor: usize) CommandResult {
    const f = &state.folds;
    return switch (command) {
        .nn => if (f.toggleTruncatedAt(body, cursor)) .executed else .invalid,
        .no => if (f.collapseAt(body, cursor) != null) .executed else .invalid,
        .ni => if (f.expandAt(body, cursor)) .executed else .invalid,
        .gi => if (f.scopeIn(body, cursor)) .executed else .invalid,
        .go => if (f.scopeOut(body)) .executed else .invalid,
        .v => blk: {
            state.mode = .path_view;
            break :blk .executed;
        },
        .vv => blk: {
            state.toggleVvMode();
            break :blk .executed;
        },
        .gg => if (structure.lineAt(body, cursor).line_type == .empty) .invalid else .block_deleted,
        // Which node the cursor's line belongs to is the caller's business.
        .correct => .correct_requested,
        // Writing the nodepad file is the caller's business too.
        .np => .nodepad_requested,
        .help => .help_requested,
        .invalid => .invalid,
    };
}

// ============================================================================
// Tests
// ============================================================================

test "fold and scope commands act on the cursor's line" {
    const body = "a:\n\t[x]\nb:";
    var state = GtextState.init("g00000001");
    try std.testing.expectEqual(CommandResult.executed, execute(.no, &state, body, 1));
    try std.testing.expect(state.folds.isCollapsed(0));
    try std.testing.expectEqual(CommandResult.executed, execute(.ni, &state, body, 1));
    try std.testing.expectEqual(CommandResult.invalid, execute(.ni, &state, body, 1));
    try std.testing.expectEqual(CommandResult.executed, execute(.gi, &state, body, 5));
    try std.testing.expectEqual(CommandResult.executed, execute(.go, &state, body, 5));
    try std.testing.expectEqual(CommandResult.invalid, execute(.go, &state, body, 5));
    try std.testing.expectEqual(CommandResult.block_deleted, execute(.gg, &state, body, 9));
    try std.testing.expectEqual(CommandResult.correct_requested, execute(.correct, &state, body, 3));
    try std.testing.expectEqual(CommandResult.nodepad_requested, execute(.np, &state, body, 3));
    try std.testing.expectEqual(CommandResult.executed, execute(.v, &state, body, 0));
    try std.testing.expect(state.mode == .path_view);
}
