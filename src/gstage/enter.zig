const std = @import("std");
const gterminal = @import("gterminal");
const topRight = @import("topRight");
const handleEvent = @import("handleEvent");
const help = @import("help.zig");
const types = @import("types.zig");

const TextEditor = topRight.TextEditor;
const renderHelpMenu = topRight.renderHelpMenu;
const renderHint = topRight.renderHint;
const Screen = gterminal.Screen;
const HelpState = help.HelpState;
const GstageResult = types.GstageResult;
const EventTracker = handleEvent.EventTracker;
const EventId = handleEvent.EventId;
const ModeId = handleEvent.ModeId;
const Stage = handleEvent.Stage;
const Event = handleEvent.Event;

/// Result of handling Enter key press
pub const EnterResult = enum {
    /// Showed /g help menu - continue main loop
    showed_help,
    /// Needs to continue main loop (no action taken)
    continue_loop,
};

/// Unified Enter handler context
pub const EnterHandler = struct {
    screen: *Screen,
    editor: *TextEditor,
    help: *HelpState,
    events: *EventTracker,
    input_buf: []u8,
    right_col: u16,
    prompt: []const u8,

    fn makeStage(_: *const EnterHandler) Stage {
        return .{ .stage_id = .gstage, .mode_id = ModeId.gstage_input };
    }

    /// Handle Enter key press. Returns GstageResult if should exit run(), or EnterResult to continue.
    pub fn handle(self: *EnterHandler) !union(enum) {
        exit: GstageResult,
        cont: EnterResult,
    } {
        const stage = self.makeStage();

        // Check for /gprefix trigger (BEFORE /g since it contains /g)
        if (self.editor.hasSlashGPrefixAtCursor()) {
            const evt = Event{
                .event_id = EventId.gstage_help_open,
                .context = .{ .keys_typed = "/gprefix+enter" },
            };
            self.events.log(stage, evt);
            _ = self.editor.stripSlashGPrefixAtCursor();
            return .{ .exit = .show_prefix };
        }

        // Check for /g help trigger
        if (self.editor.hasSlashGAtCursor()) {
            const evt = Event{
                .event_id = EventId.gstage_help_open,
                .context = .{ .keys_typed = "/g+enter" },
            };
            self.events.log(stage, evt);

            // Strip /g and show help
            _ = self.editor.stripSlashGAtCursor();

            const input_last_row: u16 = self.editor.getLineCount() + 1;
            try self.editor.clearRows(2, input_last_row);
            self.editor.resetRenderState();

            self.help.show();
            try self.screen.cursorHide();
            // Clear the hint before rendering help so it doesn't persist
            try renderHint(self.screen, false, 1);
            try renderHelpMenu(self.screen, self.right_col, self.prompt);
            try self.screen.moveTo(2, self.right_col);
            try self.screen.flush();
            return .{ .cont = .showed_help };
        }

        // Submit new text if non-empty
        const input_len = self.editor.getLength();
        if (input_len > 0) {
            const evt = Event{
                .event_id = EventId.gstage_enter,
                .context = .{
                    .keys_typed = "enter",
                    .new_content = self.input_buf[0..input_len],
                },
            };
            self.events.log(stage, evt);
            return .{ .exit = .{ .submit = self.input_buf[0..input_len] } };
        }

        return .{ .cont = .continue_loop };
    }
};

// ============================================================================
// Tests
// ============================================================================

test "EnterResult enum" {
    try std.testing.expect(@sizeOf(EnterResult) > 0);
}

test "EnterHandler struct" {
    try std.testing.expect(@sizeOf(EnterHandler) > 0);
}
