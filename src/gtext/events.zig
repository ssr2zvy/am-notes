const std = @import("std");
const handleEvent = @import("handleEvent");

const EventTracker = handleEvent.EventTracker;
const StageId = handleEvent.StageId;
const ModeId = handleEvent.ModeId;
const EventId = handleEvent.EventId;
const EventContext = handleEvent.EventContext;
const Stage = handleEvent.Stage;
const Event = handleEvent.Event;

/// Gtext-specific wrapper around the shared EventTracker.
pub const GtextEventTracker = struct {
    tracker: EventTracker,
    gid: []const u8,

    pub fn init(info_dir: []const u8, gid: []const u8, session_id: ?i64) GtextEventTracker {
        return .{
            .tracker = EventTracker.init(info_dir, session_id),
            .gid = gid,
        };
    }

    fn stageForMode(mode: ModeId) Stage {
        return .{ .stage_id = .gtext, .mode_id = mode };
    }

    pub fn logOpen(self: *GtextEventTracker, mode: ModeId, content: []const u8) void {
        const stage = stageForMode(mode);
        const event = Event{ .event_id = .gtext_open, .gid = self.gid, .context = .{ .new_content = content } };
        self.tracker.log(stage, event);
    }

    pub fn logExit(self: *GtextEventTracker, mode: ModeId, keys_typed: []const u8) void {
        const stage = stageForMode(mode);
        const event = Event{ .event_id = .gtext_exit, .gid = self.gid, .context = .{ .keys_typed = keys_typed } };
        self.tracker.log(stage, event);
    }

    /// Closing was refused because the body has invalid lines. Their numbers
    /// are recorded here only; the screen does not show them.
    pub fn logExitBlocked(self: *GtextEventTracker, mode: ModeId, keys_typed: []const u8, invalid_lines: []const u8) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{ .keys_typed = keys_typed, .invalid_lines = invalid_lines };
        const event = Event{ .event_id = .gtext_exit_blocked, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    pub fn logEnterCommandMode(self: *GtextEventTracker, mode: ModeId) void {
        const stage = stageForMode(mode);
        const event = Event{ .event_id = .gtext_enter_command_mode, .gid = self.gid, .context = .{} };
        self.tracker.log(stage, event);
    }

    pub fn logHelpOpen(self: *GtextEventTracker, mode: ModeId, keys_typed: []const u8) void {
        const stage = stageForMode(mode);
        const event = Event{ .event_id = .gtext_help_open, .gid = self.gid, .context = .{ .keys_typed = keys_typed } };
        self.tracker.log(stage, event);
    }

    pub fn logHelpClose(self: *GtextEventTracker, mode: ModeId, keys_typed: []const u8) void {
        const stage = stageForMode(mode);
        const event = Event{ .event_id = .gtext_help_close, .gid = self.gid, .context = .{ .keys_typed = keys_typed } };
        self.tracker.log(stage, event);
    }

    pub fn logCommand(
        self: *GtextEventTracker,
        mode: ModeId,
        cmd: EventId,
        old_scope: ?[]const u8,
        new_scope: ?[]const u8,
    ) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .old_scope = old_scope,
            .new_scope = new_scope,
        };
        const event = Event{ .event_id = cmd, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    pub fn logCopy(self: *GtextEventTracker, mode: ModeId, before_cursor: usize, after_cursor: usize, clipboard: []const u8) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .keys_typed = "ctrl+c",
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
            .clipboard_text = clipboard,
        };
        const event = Event{ .event_id = .gtext_copy, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    pub fn logPaste(self: *GtextEventTracker, mode: ModeId, before_cursor: usize, after_cursor: usize, selection: ?[]const u8, clipboard: []const u8) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .keys_typed = "ctrl+v",
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
            .selected_text = selection,
            .clipboard_text = clipboard,
        };
        const event = Event{ .event_id = .gtext_paste, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    pub fn logCut(self: *GtextEventTracker, mode: ModeId, before_cursor: usize, after_cursor: usize, clipboard: []const u8) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .keys_typed = "ctrl+x",
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
            .clipboard_text = clipboard,
        };
        const event = Event{ .event_id = .gtext_cut, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    /// Marker event only - actual buffer change captured by subsequent gtext_edit diff.
    /// No content snapshots (avoids JSON buffer overflow for large gtext content).
    pub fn logUndo(self: *GtextEventTracker, mode: ModeId, before_cursor: usize, after_cursor: usize) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .keys_typed = "ctrl+z",
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
        };
        const event = Event{ .event_id = .gtext_undo, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    pub fn logRedo(self: *GtextEventTracker, mode: ModeId, before_cursor: usize, after_cursor: usize) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .keys_typed = "ctrl+y",
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
        };
        const event = Event{ .event_id = .gtext_redo, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    pub fn logMarkSelection(self: *GtextEventTracker, mode: ModeId, before_cursor: usize, after_cursor: usize, selection: ?[]const u8, action: []const u8) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .keys_typed = action,  // "marking", "complete", or "cleared"
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
            .selected_text = selection,
        };
        const event = Event{ .event_id = .gtext_mark_selection, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    /// Log a text edit with diff + cursor positions.
    /// new_content is a fallback full-buffer snapshot when diff overflows.
    pub fn logEdit(
        self: *GtextEventTracker,
        mode: ModeId,
        diff: ?[]const u8,
        new_content: ?[]const u8,
        before_cursor: usize,
        after_cursor: usize,
    ) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
            .content_diff = diff,
            .new_content = new_content,
        };
        const event = Event{ .event_id = .gtext_edit, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }

    /// Log a cursor move (no content change).
    pub fn logCursorMove(
        self: *GtextEventTracker,
        mode: ModeId,
        before_cursor: usize,
        after_cursor: usize,
    ) void {
        const stage = stageForMode(mode);
        const ctx = EventContext{
            .beginniam_cursor_position = before_cursor,
            .endiam_cursor_position = after_cursor,
        };
        const event = Event{ .event_id = .gtext_cursor_move, .gid = self.gid, .context = ctx };
        self.tracker.log(stage, event);
    }
};
