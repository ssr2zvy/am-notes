const std = @import("std");

/// Stage identifier for the source of an event.
pub const StageId = enum {
    gstage,
    gtext,
};

/// Mode identifier within a stage.
pub const ModeId = enum {
    // gstage modes
    gstage_input,
    gstage_help,

    // gtext modes
    gtext_editing,
    gtext_command_input,
    gtext_help,
};

/// Event identifier with baked-in metadata.
pub const EventId = enum {
    // App lifecycle events
    amupa,
    upa,
    upaPatch,
    
    // G-stage high-level events
    gstage_open,
    gstage_enter,
    gstage_exit,
    gstage_help_open,
    gstage_help_close,
    gstage_clear_entry,
    gstage_mark_selection,
    gstage_copy,
    gstage_paste,
    gstage_cut,
    gstage_undo,
    gstage_redo,

    // Gentry lifecycle events (gstage side)
    gentry_create,

    // G-stage low-level events
    gstage_text_edit,
    gstage_cursor_move,

    // Gtext events
    gtext_enter_command_mode,
    gtext_help_open,
    gtext_help_close,
    gtext_create,
    gtext_open,
    gtext_edit,
    gtext_exit,
    gtext_exit_blocked, // Ctrl+G refused: the body has invalid lines
    gtext_copy,
    gtext_paste,
    gtext_cut,
    gtext_undo,
    gtext_redo,
    gtext_mark_selection,
    gtext_cursor_move,
    cmd_ni,
    cmd_no,
    cmd_gi,
    cmd_go,
    cmd_nn,
    cmd_v,
    cmd_vv,
    cmd_gg,

    /// Whether this event represents a high-level command.
    pub fn isCommand(self: EventId) bool {
        return switch (self) {
            .amupa,
            .upa,
            .upaPatch,
            .gstage_open,
            .gstage_enter,
            .gstage_exit,
            .gstage_help_open,
            .gstage_help_close,
            .gstage_clear_entry,
            .gstage_mark_selection,
            .gstage_copy,
            .gstage_paste,
            .gstage_cut,
            .gstage_undo,
            .gstage_redo,
            .gentry_create,
            .gtext_enter_command_mode,
            .gtext_help_open,
            .gtext_help_close,
            .gtext_create,
            .gtext_open,
            .gtext_exit,
            .gtext_exit_blocked,
            .gtext_copy,
            .gtext_paste,
            .gtext_cut,
            .gtext_undo,
            .gtext_redo,
            .gtext_mark_selection,
            .cmd_ni,
            .cmd_no,
            .cmd_gi,
            .cmd_go,
            .cmd_nn,
            .cmd_v,
            .cmd_vv,
            .cmd_gg,
            => true,
            else => false,
        };
    }

    /// Whether this event represents a text entry/change.
    pub fn isTextEntry(self: EventId) bool {
        return switch (self) {
            .gstage_text_edit,
            .gtext_edit,
            => true,
            else => false,
        };
    }

    /// Whether this event represents a raw keystroke.
    /// (Keystroke logging removed - always returns false)
    pub fn isKeystroke(self: EventId) bool {
        _ = self;
        return false;
    }

    /// Human-readable description for debugging/analytics.
    pub fn description(self: EventId) []const u8 {
        return switch (self) {
            .amupa => "amupa",
            .upa => "upa",
            .upaPatch => "upaPatch",
            .gstage_open => "gstage_open",
            .gstage_enter => "gstage_enter",
            .gstage_exit => "gstage_exit",
            .gstage_help_open => "gstage_help_open",
            .gstage_help_close => "gstage_help_close",
            .gstage_clear_entry => "gstage_clear_entry",
            .gstage_mark_selection => "gstage_mark_selection",
            .gstage_copy => "gstage_copy",
            .gstage_paste => "gstage_paste",
            .gstage_cut => "gstage_cut",
            .gstage_undo => "gstage_undo",
            .gstage_redo => "gstage_redo",
            .gentry_create => "gentry_create",
            .gstage_text_edit => "gstage_text_edit",
            .gstage_cursor_move => "gstage_cursor_move",
            .gtext_enter_command_mode => "gtext_enter_command_mode",
            .gtext_help_open => "gtext_help_open",
            .gtext_help_close => "gtext_help_close",
            .gtext_create => "gtext_create",
            .gtext_open => "gtext_open",
            .gtext_edit => "gtext_edit",
            .gtext_exit => "gtext_exit",
            .gtext_exit_blocked => "gtext_exit_blocked",
            .gtext_copy => "gtext_copy",
            .gtext_paste => "gtext_paste",
            .gtext_cut => "gtext_cut",
            .gtext_undo => "gtext_undo",
            .gtext_redo => "gtext_redo",
            .gtext_mark_selection => "gtext_mark_selection",
            .gtext_cursor_move => "gtext_cursor_move",
            .cmd_ni => "gtext_cmd_ni",
            .cmd_no => "gtext_cmd_no",
            .cmd_gi => "gtext_cmd_gi",
            .cmd_go => "gtext_cmd_go",
            .cmd_nn => "gtext_cmd_nn",
            .cmd_v => "gtext_cmd_v",
            .cmd_vv => "gtext_cmd_vv",
            .cmd_gg => "gtext_cmd_gg",
        };
    }
};

/// Extra variables passed from the active screen when logging.
pub const EventContext = struct {
    /// Raw-text cursor offset before the action.
    beginniam_cursor_position: ?usize = null,

    /// Raw-text cursor offset after the action.
    endiam_cursor_position: ?usize = null,

    /// Trigger key(s), e.g. "ctrl+g", "enter", "down_arrow".
    keys_typed: ?[]const u8 = null,

    /// Content before the change (full buffer snapshots only).
    old_content: ?[]const u8 = null,

    /// Content after the change (full buffer snapshots only).
    new_content: ?[]const u8 = null,

    /// Diff representation between old and new content (optional).
    content_diff: ?[]const u8 = null,

    /// Text that was selected/highlighted (for selection, copy, cut events).
    selected_text: ?[]const u8 = null,

    /// Text in clipboard (for copy, cut, paste events).
    clipboard_text: ?[]const u8 = null,

    /// Scope path before a scope change (mainly gtext).
    old_scope: ?[]const u8 = null,

    /// Scope path after a scope change (mainly gtext).
    new_scope: ?[]const u8 = null,

    /// The 1-based numbers of the body lines that are invalid, as "3,7"
    /// (gtext, when closing was refused because of them).
    invalid_lines: ?[]const u8 = null,
};

/// Stage information for an event.
pub const Stage = struct {
    stage_id: StageId,
    mode_id: ModeId,
};

/// Event payload.
pub const Event = struct {
    event_id: EventId,
    /// Shared gid linking gentry and gtext (if any).
    gid: ?[]const u8 = null,
    context: EventContext = .{},
};

/// Top-level record written to the event log.
pub const EventRecord = struct {
    timestamp: i64,
    session_id: ?i64 = null,
    stage: Stage,
    event: Event,
};
