const std = @import("std");

/// Result of handling Ctrl+G in gstage
pub const CtrlGResult = enum {
    exit_app,      // Not showing help, exit the app
    exited_help,   // Was showing help, now hidden
};

/// HelpState encapsulates help menu visibility state
pub const HelpState = struct {
    showing: bool = false,

    pub fn init() HelpState {
        return .{};
    }

    pub fn show(self: *HelpState) void {
        self.showing = true;
    }

    pub fn hide(self: *HelpState) void {
        self.showing = false;
    }

    pub fn isShowing(self: *const HelpState) bool {
        return self.showing;
    }

    /// Handle Ctrl+G: if showing help, hide it; otherwise signal app exit
    pub fn handleCtrlG(self: *HelpState) CtrlGResult {
        if (self.showing) {
            self.showing = false;
            return .exited_help;
        }
        return .exit_app;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "HelpState init" {
    const state = HelpState.init();
    try std.testing.expect(!state.isShowing());
}

test "HelpState show/hide" {
    var state = HelpState.init();
    state.show();
    try std.testing.expect(state.isShowing());
    state.hide();
    try std.testing.expect(!state.isShowing());
}
