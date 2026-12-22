const std = @import("std");
const types = @import("types.zig");
const errors = @import("errors.zig");
const folds_mod = @import("folds.zig");

const GtextMode = types.GtextMode;
const ErrorCode = errors.ErrorCode;

/// State for gtext editor session
pub const GtextState = struct {
    mode: GtextMode,
    gid: []const u8,
    command_buf: [64]u8,
    command_len: usize,
    last_error: ?[]const u8,
    last_error_time: i64,
    /// Collapsed and truncated lines and the scope root (`::no` `::ni`
    /// `::nn` `::gi` `::go`).
    folds: folds_mod.Folds = .{},
    saved_cursor_pos: usize,
    /// Structure verification mode - colors delimiters by node type
    vv_mode: bool,
    /// A ':' was typed where it cannot start the line (an empty sentence /
    /// connection line); a second ':' then opens command mode.
    pending_colon: bool = false,
    /// Line number (1-based) and time of the last automatic repair, for vv.
    last_fix_line: usize = 0,
    last_fix_ms: i64 = 0,

    pub fn init(gid: []const u8) GtextState {
        return .{
            .mode = .editing,
            .gid = gid,
            .command_buf = undefined,
            .command_len = 0,
            .last_error = null,
            .last_error_time = 0,
            .saved_cursor_pos = 0,
            .vv_mode = false,
        };
    }

    pub fn toggleVvMode(self: *GtextState) void {
        self.vv_mode = !self.vv_mode;
    }

    pub fn enterCommandMode(self: *GtextState, cursor_pos: usize) void {
        self.mode = .command_input;
        self.saved_cursor_pos = cursor_pos;
        self.command_len = 0;
    }

    pub fn exitCommandMode(self: *GtextState) void {
        self.mode = .editing;
        self.command_len = 0;
    }

    pub fn appendCommand(self: *GtextState, char: u8) void {
        if (self.command_len < self.command_buf.len) {
            self.command_buf[self.command_len] = char;
            self.command_len += 1;
        }
    }

    /// Returns true if should exit command mode (backspaced past empty)
    pub fn backspaceCommand(self: *GtextState) bool {
        if (self.command_len == 0) {
            return true;
        }
        self.command_len -= 1;
        return false;
    }

    pub fn getCommand(self: *const GtextState) []const u8 {
        return self.command_buf[0..self.command_len];
    }

    pub fn setError(self: *GtextState, msg: []const u8) void {
        self.last_error = msg;
        self.last_error_time = std.time.milliTimestamp();
    }

    /// Set error from structured error code (spec 245-263).
    pub fn setErrorCode(self: *GtextState, err_code: ErrorCode) void {
        self.last_error = err_code.message();
        self.last_error_time = std.time.milliTimestamp();
    }

    pub fn clearError(self: *GtextState) void {
        self.last_error = null;
        self.last_error_time = 0;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "GtextState init" {
    const state = GtextState.init("g00000001");
    try std.testing.expect(state.mode == .editing);
    try std.testing.expectEqualStrings("g00000001", state.gid);
    try std.testing.expectEqual(@as(usize, 0), state.command_len);
}

test "GtextState command mode" {
    var state = GtextState.init("g00000001");
    state.enterCommandMode(10);
    try std.testing.expect(state.mode == .command_input);
    try std.testing.expectEqual(@as(usize, 10), state.saved_cursor_pos);

    state.appendCommand('n');
    state.appendCommand('n');
    try std.testing.expectEqualStrings("nn", state.getCommand());

    state.exitCommandMode();
    try std.testing.expect(state.mode == .editing);
    try std.testing.expectEqual(@as(usize, 0), state.command_len);
}

test "GtextState backspace command" {
    var state = GtextState.init("g00000001");
    state.enterCommandMode(0);
    state.appendCommand('g');
    state.appendCommand('i');

    const should_exit1 = state.backspaceCommand();
    try std.testing.expect(!should_exit1);
    try std.testing.expectEqual(@as(usize, 1), state.command_len);

    const should_exit2 = state.backspaceCommand();
    try std.testing.expect(!should_exit2);
    try std.testing.expectEqual(@as(usize, 0), state.command_len);

    const should_exit3 = state.backspaceCommand();
    try std.testing.expect(should_exit3);
}
