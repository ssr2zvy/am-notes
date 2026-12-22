const std = @import("std");
const root = @import("root");
const gterminal = @import("gterminal");
const topRight = @import("topRight");
const sqlite = @import("sqlite");
const handleEvent = @import("handleEvent");
const am_errors = @import("errors");
const session = @import("session");
const parser = @import("gtext_parser");
const input = @import("input/g.zig");
const render = @import("render/g.zig");
const events = @import("events.zig");
const gtext_types = @import("types.zig");
const state_file = @import("state.zig");
const commands = @import("commands/g.zig");
const config_mod = @import("config/g.zig");
const autofix = @import("autofix.zig");
const folds_mod = @import("folds.zig");
const correct_mod = @import("correct.zig");
const readonly = @import("readonly.zig");
const nodepad = @import("nodepad.zig");
const app_config = @import("config");

const structure = parser.structure;
const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;
const Key = gterminal.Key;
const TextEditor = topRight.TextEditor;
const TextEditorConfig = topRight.TextEditorConfig;
pub const GtextResult = gtext_types.GtextResult;
/// Where `::correct` hands the cursor's node (see `correct.zig`).
pub const Correct = correct_mod.Correct;
/// A node shown read-only (see `readonly.zig`).
pub const viewNode = readonly.viewNode;
const GtextState = state_file.GtextState;
const ModeId = handleEvent.ModeId;
const EventId = handleEvent.EventId;
const GtextEventTracker = events.GtextEventTracker;
const Command = commands.Command;
const GtextConfig = config_mod.GtextConfig;
const Folds = folds_mod.Folds;
const errors = @import("errors.zig");
const ErrorCode = errors.ErrorCode;

const content_max = 65536;

/// Convert GtextState.mode to ModeId for event logging.
fn modeToModeId(mode: gtext_types.GtextMode) ModeId {
    return switch (mode) {
        .editing => .gtext_editing,
        .command_input => .gtext_command_input,
        .help => .gtext_help,
        .path_view => .gtext_editing, // treat as editing for logging
    };
}

/// Screen layout values that change with the header height.
const Layout = struct {
    right_col: u16,
    body_start: u16 = 0,
    available_rows: u16 = 0,

    /// The blank row between the header and the body (vv status and scope).
    fn statusRow(self: Layout) u16 {
        return self.body_start -| 1;
    }
};

/// What follows the body as it is edited: the last saved copy (for diffs,
/// saves and moving folds with the text), the parse tree (vv colours) and
/// the repair timers.
const Doc = struct {
    gid: []const u8,
    tracker: GtextEventTracker,
    last_content: [content_max]u8 = undefined,
    last_len: usize = 0,
    tree_arena: std.heap.ArenaAllocator,
    tree: *parser.Node = undefined,
    fixer: autofix.Tracker = .{},

    fn last(self: *const Doc) []const u8 {
        return self.last_content[0..self.last_len];
    }

    /// After a key or a repair: when the text changed, the folds follow it,
    /// the edit is logged and saved, the tree is rebuilt and the repair
    /// timers refreshed. Returns whether the text changed.
    fn update(self: *Doc, folds: *Folds, mode_id: ModeId, current: []const u8, before_cursor: usize, after_cursor: usize, now: i64) !bool {
        if (std.mem.eql(u8, current, self.last())) return false;
        folds.remap(self.last(), current);
        try recordChange(&self.tracker, mode_id, self.gid, &self.last_content, &self.last_len, current, before_cursor, after_cursor);
        self.tree = try rebuildTree(&self.tree_arena, current);
        self.fixer.refresh(current, now);
        return true;
    }
};

/// The folded view handed to the editor's layout (`TextEditor.layout`
/// points into it, so it must stay put while the editor runs).
const ViewState = struct {
    view: folds_mod.View = .{},
    ranges: [folds_mod.max_marks + 2]topRight.LayoutRange = undefined,
};

/// Run the gtext editor for a given gid and gentry text.
///
/// This wires together topRight's editor, the gtext parser and folds, input
/// handling, rendering, and event tracking. It intentionally avoids
/// duplicating any low-level editing, rendering, or sqlite logic.
///
/// `correct` is set only while a find is being corrected: `::correct` then
/// hands it the cursor's node. Otherwise `::correct` is not a command.
pub fn run(
    screen: *Screen,
    term: *Terminal,
    gid: []const u8,
    gentry_text: []const u8,
    info_dir: []const u8,
    correct: ?Correct,
) !GtextResult {
    // Use arena allocator to avoid memory leak warnings on exit.
    // All allocations are freed when the arena is deinitialized.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Load existing gtext content or start empty.
    var content_buf: [content_max]u8 = undefined;
    var content_len: usize = 0;
    const content_capacity: usize = @min(content_buf.len, @as(usize, app_config.gtextContentBytes()));
    if (try sqlite.loadGtext(allocator, gid)) |loaded| {
        if (loaded.len > content_capacity) return error.ContentTooLarge;
        const len = loaded.len;
        @memcpy(content_buf[0..len], loaded[0..len]);
        content_len = len;
    }

    // The parse tree is rebuilt after every change; its own arena is reset
    // each time so memory does not grow with every keystroke.
    var doc = Doc{
        .gid = gid,
        .tracker = GtextEventTracker.init(info_dir, gid, session.getSessionId()),
        .tree_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
    };
    defer doc.tree_arena.deinit();
    doc.tree = try rebuildTree(&doc.tree_arena, content_buf[0..content_len]);
    @memcpy(doc.last_content[0..content_len], content_buf[0..content_len]);
    doc.last_len = content_len;
    // Invalid lines and their 5-minute repair timers.
    doc.fixer.refresh(content_buf[0..content_len], std.time.milliTimestamp());

    var state = GtextState.init(gid);
    var vs = ViewState{};

    // Initialize topRight text editor backed by content_buf.
    // Match gstage margins: right column with 10 char margin, left margin at 5.
    // Indentation is shown as distance from the right edge, and typed spaces
    // stay spaces (levels are managed structurally; see input/handler.zig).
    var layout = Layout{ .right_col = if (screen.cols > 15) screen.cols - 10 else 70 };
    const config = TextEditorConfig{
        .right_col = layout.right_col,
        .left_col = 5,
        .enter_creates_newline = true,
        .indent_from_right = true,
        .tabs_from_spaces = false,
    };
    var editor = TextEditor.init(screen, config, content_buf[0..content_capacity]);
    editor.input_len = content_len;
    editor.cursor_pos = content_len;
    editor.resetHistory();
    refreshView(&editor, &state.folds, &vs, editor.cursor_pos);

    doc.tracker.logOpen(modeToModeId(state.mode), content_buf[0..content_len]);

    var status_second: i64 = -1;

    // Initial render before loop
    try redraw(screen, &editor, &state, &doc, &vs, &layout, gentry_text);

    while (true) {
        // Check if SIGWINCH was received (terminal resize)
        if (root.checkResizeRequested()) {
            screen.refreshSize();
            try screen.clear();
            editor.resetRenderState();
            try redraw(screen, &editor, &state, &doc, &vs, &layout, gentry_text);
        }

        const now = std.time.milliTimestamp();

        // A line that stayed invalid and untouched for 5 minutes is repaired.
        if (state.mode == .editing) {
            if (doc.fixer.due(now)) |entry| {
                const before_cursor = editor.getCursorPos();
                if (try applyRepair(&editor, &content_buf, &content_len, content_capacity, entry.line_start)) {
                    _ = try doc.update(&state.folds, modeToModeId(state.mode), content_buf[0..content_len], before_cursor, editor.getCursorPos(), now);
                    state.last_fix_line = entry.line_index + 1;
                    state.last_fix_ms = now;
                    refreshView(&editor, &state.folds, &vs, before_cursor);
                    try redraw(screen, &editor, &state, &doc, &vs, &layout, gentry_text);
                } else {
                    doc.fixer.postpone(entry.line_start, now);
                }
            }
        }

        // vv mode: keep the repair countdown current, once per second.
        if (state.vv_mode and state.mode == .editing and doc.fixer.count > 0) {
            const second = @divFloor(now, 1000);
            if (second != status_second) {
                status_second = second;
                try drawStatusRow(screen, layout, &editor, &state, &doc.fixer, now);
                try screen.flush();
            }
        }

        const mode_id = modeToModeId(state.mode);

        // Read key.
        if (try term.readKeyEx()) |key| {
            const before_cursor = editor.getCursorPos();
            // A message on the error line lasts until the next key.
            state.clearError();

            switch (state.mode) {
                .editing => {
                    // An edit next to collapsed lines would reach into lines
                    // that are not shown: open them first.
                    if (reachesHiddenLines(key)) {
                        const body = content_buf[0..content_len];
                        if (key == '\r' or key == '\n') _ = state.folds.expandAt(body, editor.cursor_pos);
                        state.folds.expandAround(body, editor.cursor_pos);
                        refreshView(&editor, &state.folds, &vs, editor.cursor_pos);
                    }

                    const result = input.handleEditingKey(
                        &state,
                        &editor,
                        key,
                        content_buf[0..content_capacity],
                        &content_len,
                    );

                    switch (result) {
                        .exit => {
                            const body = content_buf[0..content_len];
                            if (structure.firstInvalid(body) == null) {
                                // Leave the body in canonical form (see `structure.canonicalize`).
                                const canonical = try structure.canonicalize(allocator, body);
                                try sqlite.saveGtext(gid, canonical);
                                doc.tracker.logExit(mode_id, "ctrl+g");
                                return .exit;
                            }
                            // A body with invalid lines cannot be closed: the
                            // error line says so, and the line numbers go to
                            // the event log only. The lines are fixed by hand
                            // or by the 5-minute repair, then Ctrl+G closes.
                            var numbers_buf: [256]u8 = undefined;
                            doc.tracker.logExitBlocked(mode_id, "ctrl+g", structure.invalidLineNumbers(body, &numbers_buf));
                            state.setErrorCode(ErrorCode.AM_GTEXT_007);
                        },
                        .enter_command_mode => {
                            doc.tracker.logEnterCommandMode(mode_id);
                        },
                        // Structure changes (new line, level change) are picked
                        // up by the change detection below like any edit.
                        .trigger_parse => {},
                        .show_help => {
                            doc.tracker.logHelpOpen(mode_id, "/g+enter");
                            state.mode = .help;
                        },
                        .copy_pressed => {
                            doc.tracker.logCopy(mode_id, before_cursor, editor.getCursorPos(), editor.getClipboard());
                        },
                        .paste_pressed => {
                            doc.tracker.logPaste(mode_id, before_cursor, editor.getCursorPos(), editor.getSelection(), editor.getClipboard());
                        },
                        .cut_pressed => {
                            doc.tracker.logCut(mode_id, before_cursor, editor.getCursorPos(), editor.getClipboard());
                        },
                        .undo_pressed => {
                            // The change itself is captured by the gtext_edit diff below.
                            doc.tracker.logUndo(mode_id, before_cursor, editor.getCursorPos());
                        },
                        .redo_pressed => {
                            doc.tracker.logRedo(mode_id, before_cursor, editor.getCursorPos());
                        },
                        .mark_selection_pressed => {
                            const is_marking = editor.isInMarkingMode();
                            const has_complete = editor.hasCompleteSelection();
                            const action = if (is_marking) "marking" else if (has_complete) "complete" else "cleared";
                            doc.tracker.logMarkSelection(mode_id, before_cursor, editor.getCursorPos(), editor.getSelection(), action);
                        },
                        .text_changed, .consumed => {},
                    }
                },
                .command_input => {
                    const ci_result = input.handleCommandKey(&state, key);
                    switch (ci_result) {
                        .execute => {
                            const cmd = commands.parseCommand(state.getCommand());
                            const body = content_buf[0..content_len];
                            const cursor = editor.getCursorPos();
                            var old_buf: [512]u8 = undefined;
                            var new_buf: [512]u8 = undefined;
                            const old_scope = scopeText(body, &state.folds, gid, &old_buf) orelse "(root)";
                            const exec_result = commands.execute(cmd, &state, body, cursor);
                            const new_scope = scopeText(body, &state.folds, gid, &new_buf) orelse "(root)";

                            var restore_cursor = true;
                            switch (exec_result) {
                                .executed => doc.tracker.logCommand(mode_id, cmdToEventId(cmd), old_scope, new_scope),
                                .invalid => state.setErrorCode(ErrorCode.AM_GTEXT_003),
                                .help_requested => {
                                    state.mode = .help;
                                },
                                .block_deleted => {
                                    deleteBlock(&editor, cursor);
                                    content_len = editor.input_len;
                                    restore_cursor = false;
                                    doc.tracker.logCommand(mode_id, .cmd_gg, old_scope, new_scope);
                                },
                                // The node is taken as the body is now (it is
                                // saved on every key); the message says what
                                // happened. Not logged: corrections are kept in
                                // the find log.
                                .correct_requested => if (correct) |sink| {
                                    state.setError(sink.call(gid, gentry_text, body, cursor));
                                } else {
                                    state.setErrorCode(ErrorCode.AM_GTEXT_003);
                                },
                                // The node path goes to the nodepad file; the
                                // message says what happened. Not logged.
                                .nodepad_requested => state.setError(nodepad.add(gid, body, cursor)),
                                .cancelled => {},
                            }
                            // A command may have switched to help or the path
                            // view; only plain commands return to editing.
                            if (state.mode == .command_input) state.exitCommandMode() else state.command_len = 0;
                            // Back to where :: was typed (spec 172).
                            if (restore_cursor) editor.setCursorPos(state.saved_cursor_pos);
                        },
                        .cancel => {
                            state.exitCommandMode();
                        },
                        .exit_to_editing => {
                            // Mode already changed by backspace logic.
                        },
                        .continue_input => {},
                    }
                },
                .help => {
                    if (key == 0x07) {
                        doc.tracker.logHelpClose(mode_id, "ctrl+g");
                        state.mode = .editing;
                        // Clear the entire screen to remove help menu
                        try screen.clear();
                        editor.resetRenderState();
                    }
                },
                .path_view => {
                    if (key == 0x07) {
                        state.mode = .editing;
                        try screen.clear();
                        editor.resetRenderState();
                    }
                },
            }

            // Detect content change and log edit + save.
            const after_cursor = editor.getCursorPos();
            const changed = try doc.update(&state.folds, mode_id, content_buf[0..content_len], before_cursor, after_cursor, std.time.milliTimestamp());
            if (!changed and handleEvent.ENABLE_CURSOR_MOVE_LOGGING and before_cursor != after_cursor) {
                // No content change but cursor moved - log cursor move event
                doc.tracker.logCursorMove(mode_id, before_cursor, after_cursor);
            }

            refreshView(&editor, &state.folds, &vs, before_cursor);
            try redraw(screen, &editor, &state, &doc, &vs, &layout, gentry_text);
        }
    }
}

/// Keys whose edit can reach past the end of the cursor's line or the start
/// of the next one, into lines a collapsed line hides.
fn reachesHiddenLines(key: u21) bool {
    return key == '\r' or key == '\n' or key == 127 or key == 8 or key == Key.DELETE or key == Key.PASTE;
}

/// Recompute what the folds hide, keep the cursor out of hidden lines
/// (after them when it moved forward, before them otherwise, and never in a
/// line's indentation), and hand the result to the editor's layout.
fn refreshView(editor: *TextEditor, folds: *const Folds, vs: *ViewState, before_cursor: usize) void {
    const body = editor.input_buf[0..editor.input_len];
    folds.computeView(body, editor.cursor_pos, &vs.view);
    if (vs.view.isHidden(body, editor.cursor_pos)) {
        var p = vs.view.nearestShown(body, editor.cursor_pos, editor.cursor_pos >= before_cursor);
        const line = structure.lineAt(body, p);
        if (p < line.text_start) p = line.text_start;
        editor.cursor_pos = p;
        editor.cursor_at_eol = p == line.end and line.end > line.text_start;
        // Truncation follows the cursor's line.
        folds.computeView(body, p, &vs.view);
    }
    for (vs.view.hiddenRanges(), 0..) |r, i| vs.ranges[i] = .{ .start = r.start, .end = r.end };
    editor.layout = .{
        .hidden = vs.ranges[0..vs.view.hidden_len],
        .truncated = vs.view.truncatedStarts(),
    };
}

/// The scope root as an entry path (`<gid>/<path>`, see
/// `structure.formatPath`), or null when the whole body is in view.
fn scopeText(body: []const u8, folds: *const Folds, gid: []const u8, buf: []u8) ?[]const u8 {
    const line = folds.scopeLine(body) orelse return null;
    var chain_buf: [structure.max_depth]structure.Line = undefined;
    const chain = structure.ancestors(body, line.start, &chain_buf);
    if (buf.len < gid.len + 1) return null;
    @memcpy(buf[0..gid.len], gid);
    buf[gid.len] = '/';
    const path = structure.formatPath(body, chain, buf[gid.len + 1 ..]) orelse return null;
    return buf[0 .. gid.len + 1 + path.len];
}

/// Delete the line at `cursor` and everything under it (`::gg`) as one undo
/// step, with one line break, leaving the cursor on what follows.
fn deleteBlock(editor: *TextEditor, cursor: usize) void {
    const body = editor.input_buf[0..editor.input_len];
    const line = structure.lineAt(body, cursor);
    const end = structure.subtreeEnd(body, line);
    var start = line.start;
    var stop = end;
    if (end < body.len) {
        stop = end + 1;
    } else if (line.start > 0) {
        start = line.start - 1;
    }

    editor.takeSnapshot();
    editor.clearSelection();
    editor.deleteRange(start, stop);
    if (start == line.start) {
        const rest = editor.input_buf[0..editor.input_len];
        editor.cursor_pos = structure.lineAt(rest, start).text_start;
    }
    editor.cursor_at_eol = false;
    editor.pushUndoFromSnapshot();
}

/// Parse `content` into a fresh tree, reusing the tree arena's memory.
fn rebuildTree(tree_arena: *std.heap.ArenaAllocator, content: []const u8) !*parser.Node {
    _ = tree_arena.reset(.retain_capacity);
    return parser.buildTree(tree_arena.allocator(), content);
}

/// Log the edit as a diff, save the body, and remember it for the next diff.
fn recordChange(
    tracker: *GtextEventTracker,
    mode_id: ModeId,
    gid: []const u8,
    last_content: *[content_max]u8,
    last_len: *usize,
    current: []const u8,
    before_cursor: usize,
    after_cursor: usize,
) !void {
    // Compute diff using shared topRight diff helper.
    var diff_buf: [2048]u8 = undefined;
    const diff_len = topRight.computeDiff(last_content[0..last_len.*], current, &diff_buf);
    const diff_slice: ?[]const u8 = if (diff_len > 0) diff_buf[0..diff_len] else null;
    const fallback_content: ?[]const u8 = if (diff_slice == null) current else null;
    tracker.logEdit(mode_id, diff_slice, fallback_content, before_cursor, after_cursor);

    try sqlite.saveGtext(gid, current);

    // last_content is a separate buffer, so the copy cannot overlap.
    @memcpy(last_content[0..current.len], current);
    last_len.* = current.len;
}

/// Repair the invalid line starting at `line_start` in place, or delete it
/// when it has no usable name (see `structure.repairLine`), keeping the
/// cursor on the same text and making the repair one undo step. False when
/// the repair cannot be applied (it would not fit, or it changes nothing).
fn applyRepair(
    editor: *TextEditor,
    content_buf: *[content_max]u8,
    content_len: *usize,
    capacity: usize,
    line_start: usize,
) !bool {
    const gpa = std.heap.page_allocator;
    const current = content_buf[0..content_len.*];
    const r = try structure.repairLineInBody(gpa, current, line_start);
    defer gpa.free(r.body);
    if (r.body.len > capacity or std.mem.eql(u8, r.body, current)) return false;

    editor.takeSnapshot();
    @memcpy(content_buf[0..r.body.len], r.body);
    content_len.* = r.body.len;
    editor.input_len = r.body.len;
    const cur = editor.cursor_pos;
    const old_end = r.start + r.old_len;
    if (cur >= old_end) {
        editor.cursor_pos = cur - old_end + r.start + r.new_len;
    } else if (cur >= r.start) {
        editor.cursor_pos = @min(r.start + r.new_len, r.body.len);
        editor.cursor_at_eol = false;
    }
    editor.pushUndoFromSnapshot();
    return true;
}

/// Draw the header, the body (or the help menu, or the path view), the
/// collapse markers, vv colours and the status row, and the error line,
/// then flush.
fn redraw(
    screen: *Screen,
    editor: *TextEditor,
    state: *const GtextState,
    doc: *const Doc,
    vs: *const ViewState,
    layout: *Layout,
    gentry_text: []const u8,
) !void {
    const hdr_rows = try topRight.renderHeaderWithPipe(screen, 1, layout.right_col, gentry_text, true);
    layout.body_start = 1 + hdr_rows + 1; // +1 for empty line between header and body
    layout.available_rows = if (screen.rows > layout.body_start) screen.rows - layout.body_start else 10;
    editor.setViewportRows(layout.available_rows);

    switch (state.mode) {
        .help => {
            try topRight.renderHelpMenu(screen, layout.right_col, "gtext");
        },
        .path_view => {
            try renderPathView(screen, editor, state.gid);
        },
        .editing, .command_input => {
            _ = try editor.render(layout.body_start);
            try drawCollapseMarkers(screen, editor, &state.folds, vs, layout.body_start);
            if (state.vv_mode) try render.applyVvDelimiterColors(screen, editor, doc.tree, layout.body_start);
            try drawStatusRow(screen, layout.*, editor, state, &doc.fixer, std.time.milliTimestamp());
        },
    }
    // Update heartbeat for instance detection
    session.updateHeartbeat();
    // The error line: the editor's own message (closing refused, unknown
    // command) while it lasts, else the application's last failure.
    try topRight.renderErrorStatus(screen, state.last_error orelse am_errors.getMessage());
    try screen.flush();
}

/// The status row: the vv repair status on the left (in vv mode) and the
/// scope, as a path, on the right.
fn drawStatusRow(
    screen: *Screen,
    layout: Layout,
    editor: *const TextEditor,
    state: *const GtextState,
    fixer: *const autofix.Tracker,
    now: i64,
) !void {
    const row = layout.statusRow();
    if (state.vv_mode) {
        try render.renderVvStatus(screen, row, fixer, state, now);
    } else {
        try render.clearVvStatus(screen, row);
    }
    var path_buf: [512]u8 = undefined;
    const path = scopeText(editor.input_buf[0..editor.input_len], &state.folds, state.gid, &path_buf) orelse return;
    var text_buf: [520]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buf, "scope: {s}", .{path}) catch path;
    try render.renderBreadcrumb(screen, row, layout.right_col, text);
}

/// A "▒" just right of each line whose lines under it are collapsed.
fn drawCollapseMarkers(screen: *Screen, editor: *const TextEditor, folds: *const Folds, vs: *const ViewState, body_start: u16) !void {
    const body = editor.input_buf[0..editor.input_len];
    var vlines: [256]topRight.VisualLine = undefined;
    const n = editor.visualLines(&vlines);
    if (n == 0) return;
    for (vs.view.hiddenRanges()) |r| {
        // Collapsed lines' ranges start at the line break ending the line
        // (the scope's trailing range does too, but is not a collapse).
        if (r.start >= body.len or body[r.start] != '\n') continue;
        if (!folds.isCollapsed(structure.lineAt(body, r.start).start)) continue;
        const li = topRight.findLineForPos(vlines[0..n], n, r.start, body.len);
        if (li < editor.scroll_offset) continue;
        const rel = li - editor.scroll_offset;
        if (editor.viewport_rows > 0 and rel >= editor.viewport_rows) continue;
        const col = topRight.lineEdge(vlines[li], editor.config.right_col) + 1;
        if (col > screen.cols) continue;
        try screen.write("\x1b7"); // save cursor
        try screen.moveTo(body_start + @as(u16, @intCast(rel)), col);
        try screen.write("\u{2592}");
        try screen.write("\x1b8"); // restore cursor
    }
}

/// `::v`: the lines from the top level down to the cursor's line, indented
/// by level, and the entry path (`<gid>/<path>`) that names that line for
/// `am entry <entry-path>` (and, split into -g and -l, for `am entry append`
/// and `am entry rewrite`); shown when it is a valid path.
fn renderPathView(screen: *Screen, editor: *const TextEditor, gid: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body = editor.input_buf[0..editor.input_len];
    var chain_buf: [structure.max_depth]structure.Line = undefined;
    const chain = structure.ancestors(body, structure.lineAt(body, editor.cursor_pos).start, &chain_buf);

    var parts = std.ArrayList([]const u8).init(a);
    for (chain) |line| {
        const text = structure.lineText(body, line);
        if (text.len == 0) continue;
        var row = std.ArrayList(u8).init(a);
        try row.appendNTimes(' ', 4 * line.level);
        try row.appendSlice(text);
        try parts.append(row.items);
    }

    const path_buf = try a.alloc(u8, 2 * body.len + chain.len + 1);
    if (structure.formatPath(body, chain, path_buf)) |path| {
        const check = try a.alloc(u8, path.len);
        if (structure.parsePath(path, check)) |_| {
            try parts.append("");
            try parts.append(try std.fmt.allocPrint(a, "path: {s}/{s}", .{ gid, path }));
        } else |_| {}
    }
    try render.renderPathView(screen, parts.items);
}

fn cmdToEventId(cmd: Command) EventId {
    return switch (cmd) {
        .nn => .cmd_nn,
        .no => .cmd_no,
        .ni => .cmd_ni,
        .go => .cmd_go,
        .gi => .cmd_gi,
        .v => .cmd_v,
        .vv => .cmd_vv,
        .gg => .cmd_gg,
        // placeholder; help/invalid tracked elsewhere, ::correct and ::np not logged
        .help, .invalid, .correct, .np => .cmd_nn,
    };
}

test {
    _ = nodepad;
}
