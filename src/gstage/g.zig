const std = @import("std");
const root = @import("root");

// APIs - import only from g.zig entry points
const gid = @import("gid");
const gterminal = @import("gterminal");
const topRight = @import("topRight");
const handleEvent = @import("handleEvent");
const am_errors = @import("errors");
const session = @import("session");

// Local modules
const types = @import("types.zig");
const help_mod = @import("help.zig");
const enter = @import("enter.zig");

// Re-exports from upa/
const TextEditor = topRight.TextEditor;
const TextTracker = topRight.TextTracker;
const renderHint = topRight.renderHint;
const renderErrorStatus = topRight.renderErrorStatus;
const renderHeaderWithPipe = topRight.renderHeaderWithPipe;
const EventTracker = handleEvent.EventTracker;
const ModeId = handleEvent.ModeId;
const EventId = handleEvent.EventId;
const Stage = handleEvent.Stage;
const Event = handleEvent.Event;

// Local re-exports
const HelpState = help_mod.HelpState;
const EnterHandler = enter.EnterHandler;

pub const Screen = gterminal.Screen;
pub const Terminal = gterminal.Terminal;
pub const Key = gterminal.Key;
pub const GstageResult = types.GstageResult;
pub const Initial = types.Initial;

fn makeStage(mode: ModeId) Stage {
    return .{ .stage_id = .gstage, .mode_id = mode };
}

/// Current gstage mode for logging.
fn modeForState(help: *const HelpState) ModeId {
    return if (help.isShowing()) ModeId.gstage_help else ModeId.gstage_input;
}

/// Run the title page for the project of `gid_mgr` until it ends. It opens
/// with `initial.title` in the text field and `initial.notice` on the shared
/// message line (until the next key).
pub fn run(
    screen: *Screen,
    term: *Terminal,
    input_buf: []u8,
    gid_mgr: *gid.GidStore,
    info_dir: []const u8,
    initial: Initial,
) !GstageResult {
    const prompt = "am";

    // Calculate right column with safe margin (10 chars from right edge)
    const right_col: u16 = if (screen.cols > 15) screen.cols - 10 else 70;
    // Left margin for text area
    const left_col: u16 = 5;

    // Create TextEditor instance for text editing operations
    var editor = TextEditor.init(screen, .{ .right_col = right_col, .left_col = left_col }, input_buf);
    editor.setText(initial.title);
    var tracker = TextTracker.init();
    tracker.update(editor.getText());

    // A refusal shown when the page opens, until the next key.
    var notice = initial.notice;

    // Draw bolded prompt on row 1, right-aligned with pipe
    _ = try renderHeaderWithPipe(screen, 1, right_col, prompt, true);

    var help = HelpState.init();

    // Event tracking API
    var events = EventTracker.init(info_dir, session.getSessionId());

    _ = try editor.render(2);
    try renderErrorStatus(screen, notice orelse am_errors.getMessage());
    try screen.flush();

    // Main input loop
    while (true) {
        // Check for SIGWINCH (terminal resize)
        if (root.checkResizeRequested()) {
            screen.refreshSize();
            try editor.clearRows(1, screen.rows);
            editor.resetRenderState();
            _ = try renderHeaderWithPipe(screen, 1, right_col, prompt, true);
            _ = try editor.render(2);
            try renderErrorStatus(screen, notice orelse am_errors.getMessage());
            try screen.flush();
        }

        if (try term.readKeyEx()) |key| {
            const before_cursor = editor.getCursorPos();
            notice = null;

            // Ctrl+G: either cancel /g help menu or go back to the entry menu
            if (key == 0x07) {
                events.resetScreenTime();
                const stage = makeStage(modeForState(&help));
                switch (help.handleCtrlG()) {
                    .exited_help => {
                        events.log(stage, .{ .event_id = .gstage_help_close, .context = .{ .keys_typed = "ctrl+g" } });
                        try editor.clearRows(1, screen.rows);
                        editor.resetRenderState();
                        _ = try renderHeaderWithPipe(screen, 1, right_col, prompt, true);
                        try screen.cursorShow();
                        // Re-render editor and continue (don't process Ctrl+G further)
                        _ = try editor.render(2);
                        try screen.flush();
                        continue;
                    },
                    .exit_app => {
                        events.log(stage, .{ .event_id = .gstage_exit, .context = .{ .keys_typed = "ctrl+g" } });
                        return .back;
                    },
                }
            }

            if (help.isShowing()) continue;

            // Enter submits or triggers /g help
            if (key == '\r' or key == '\n') {
                var enter_handler = EnterHandler{
                    .screen = screen,
                    .editor = &editor,
                    .help = &help,
                    .events = &events,
                    .input_buf = input_buf,
                    .right_col = right_col,
                    .prompt = prompt,
                };
                switch (try enter_handler.handle()) {
                    .exit => |result| return result,
                    .cont => {
                        // Update tracker to current text to prevent spurious diffs
                        // (e.g., after /g is stripped from buffer)
                        tracker.update(editor.getText());
                        continue;
                    },
                }
            }

            // Power keys reset screen time
            if (key == Key.CLEAR_ENTRY or key == Key.COPY or key == Key.PASTE or key == Key.SELECT_MARK) {
                events.resetScreenTime();
            }

            // Alt+G - clear entry (command: gstage_clear_entry)
            if (key == Key.CLEAR_ENTRY) {
                const stage = makeStage(modeForState(&help));
                const old_text = editor.getText();
                const evt = Event{
                    .event_id = EventId.gstage_clear_entry,
                    .context = .{
                        .keys_typed = "alt+g",
                        .beginniam_cursor_position = before_cursor,
                        .old_content = old_text,
                    },
                };
                events.log(stage, evt);
                editor.clear();
                // Update tracker to prevent spurious text_edit (clear is implicit in gstage_clear_entry)
                tracker.update(editor.getText());
            }
            // All other keys (arrows included) - delegate to TextEditor
            else {
                const result = editor.handleKey(key);
                const after_cursor = editor.getCursorPos();
                switch (result) {
                    .consumed, .not_handled, .enter_pressed, .exit_requested, .clear_pressed => {},
                    .copy_pressed => {
                        // Log copy command
                        const stage = makeStage(modeForState(&help));
                        const clipboard = editor.getClipboard();
                        const evt = Event{
                            .event_id = EventId.gstage_copy,
                            .context = .{
                                .keys_typed = "ctrl+c",
                                .beginniam_cursor_position = before_cursor,
                                .endiam_cursor_position = after_cursor,
                                .clipboard_text = clipboard,
                            },
                        };
                        events.log(stage, evt);
                    },
                    .paste_pressed => {
                        // Log paste command
                        const stage = makeStage(modeForState(&help));
                        const selection = editor.getSelection();
                        const clipboard = editor.getClipboard();
                        const evt = Event{
                            .event_id = EventId.gstage_paste,
                            .context = .{
                                .keys_typed = "ctrl+v",
                                .beginniam_cursor_position = before_cursor,
                                .endiam_cursor_position = after_cursor,
                                .selected_text = selection,
                                .clipboard_text = clipboard,
                            },
                        };
                        events.log(stage, evt);
                    },
                    .select_mark_pressed => {
                        // Log mark selection command with state context
                        const stage = makeStage(modeForState(&help));
                        const selection = editor.getSelection();
                        const is_marking = editor.isInMarkingMode();
                        const has_complete = editor.hasCompleteSelection();

                        // Determine action: "start" / "end" / "cancel"
                        const action = if (is_marking) "marking" else if (has_complete) "complete" else "cleared";

                        const evt = Event{
                            .event_id = EventId.gstage_mark_selection,
                            .context = .{
                                .keys_typed = action, // Use keys_typed to indicate state
                                .beginniam_cursor_position = before_cursor,
                                .endiam_cursor_position = after_cursor,
                                .selected_text = selection,
                            },
                        };
                        events.log(stage, evt);
                    },
                    .cut_pressed => {
                        // Log cut command
                        const stage = makeStage(modeForState(&help));
                        const clipboard = editor.getClipboard();
                        const evt = Event{
                            .event_id = EventId.gstage_cut,
                            .context = .{
                                .keys_typed = "ctrl+x",
                                .beginniam_cursor_position = before_cursor,
                                .endiam_cursor_position = after_cursor,
                                .clipboard_text = clipboard,
                            },
                        };
                        events.log(stage, evt);
                    },
                    .undo_pressed => {
                        // Marker event only (like paste/cut) - actual buffer change
                        // captured by subsequent gstage_text_edit diff
                        const stage = makeStage(modeForState(&help));
                        events.log(stage, .{
                            .event_id = EventId.gstage_undo,
                            .context = .{
                                .keys_typed = "ctrl+z",
                                .beginniam_cursor_position = before_cursor,
                                .endiam_cursor_position = after_cursor,
                            },
                        });
                    },
                    .redo_pressed => {
                        // Marker event only - actual change in subsequent gstage_text_edit
                        const stage = makeStage(modeForState(&help));
                        events.log(stage, .{
                            .event_id = EventId.gstage_redo,
                            .context = .{
                                .keys_typed = "ctrl+y",
                                .beginniam_cursor_position = before_cursor,
                                .endiam_cursor_position = after_cursor,
                            },
                        });
                    },
                }
            }

            _ = try editor.render(2);
            events.tick();

            // Log text-edit event if content changed (diff only, no full buffer)
            const text = editor.getText();
            const after_cursor_final = editor.getCursorPos();
            if (tracker.check(text)) |change| {
                events.log(makeStage(modeForState(&help)), .{
                    .event_id = .gstage_text_edit,
                    .context = .{
                        .beginniam_cursor_position = before_cursor,
                        .endiam_cursor_position = after_cursor_final,
                        .content_diff = change.diff,
                        .new_content = if (change.diff == null) text else null,
                    },
                });
                tracker.update(text);
            } else if (handleEvent.ENABLE_CURSOR_MOVE_LOGGING and before_cursor != after_cursor_final) {
                // No text change but cursor moved - log cursor move event
                events.log(makeStage(modeForState(&help)), .{
                    .event_id = .gstage_cursor_move,
                    .context = .{
                        .beginniam_cursor_position = before_cursor,
                        .endiam_cursor_position = after_cursor_final,
                    },
                });
            }

            // Update heartbeat periodically (proves we're alive for instance detection)
            session.updateHeartbeat();

            // Hint display at bottom of screen
            const has_entries = gid_mgr.count() > 0;
            const should_show_hint = events.shouldShowHint(has_entries, help.isShowing());
            const instance_num = session.getInstanceNumber();
            try renderHint(screen, should_show_hint, instance_num);
            try renderErrorStatus(screen, am_errors.getMessage());

            try screen.flush();
        }
    }
}

test "gstage types" {
    try std.testing.expect(@sizeOf(Screen) > 0);
    try std.testing.expect(@sizeOf(GstageResult) > 0);
}
