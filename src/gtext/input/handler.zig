const std = @import("std");
const detect = @import("detect.zig");
const state_mod = @import("../state.zig");
const topRight = @import("topRight");
const parser = @import("gtext_parser");

const structure = parser.structure;
const GtextState = state_mod.GtextState;
const TextEditor = topRight.TextEditor;
const HandleResult = topRight.HandleResult;
const Key = topRight.Key;

pub const InputResult = enum {
    consumed,
    text_changed,
    exit,
    enter_command_mode,
    /// The line structure changed (new line, level change): rebuild the tree.
    trigger_parse,
    show_help,
    // Control key events for logging
    copy_pressed,
    paste_pressed,
    cut_pressed,
    undo_pressed,
    redo_pressed,
    mark_selection_pressed,
};

/// Handle a key while in gtext editing mode.
/// `content` and `content_len` represent the underlying text buffer shared with the TextEditor.
///
/// Structure rules (see `gtext_parser.structure`):
///   - Enter checks the whole current line and, when it is complete and valid,
///     opens a new line below it at the next allowed level; otherwise nothing.
///   - On an empty line only a valid first character is accepted: a topic may
///     not start with '[' or '|'; a sentence/connection line must.
///   - Left/Right on an empty indented line move it one level up/down.
///   - Tab is ignored; Backspace on an empty indented line removes it.
///   - Backspace on the first character of an indented line joins it to the
///     line above; Delete at the end of a line joins the next line to it
///     (the joined line's indentation is dropped).
///   - Pasting several lines keeps their nesting, moved to the cursor's level.
///   - The cursor never rests inside a line's indentation.
pub fn handleEditingKey(
    state: *GtextState,
    editor: *TextEditor,
    key: u21,
    content: []u8,
    content_len: *usize,
) InputResult {
    _ = content; // same memory as editor.input_buf; edits go through the editor

    // Ctrl+G → exit to gstage
    if (key == 0x07) return .exit;

    // Detect :: to enter command mode. The editor inserts ':' first; when the
    // two characters before the cursor are then '::', both are removed so they
    // never persist in the text. On a line where ':' may not start the text
    // (a sentence/connection line) the first ':' is held back instead.
    if (key == ':') {
        if (state.pending_colon) {
            state.pending_colon = false;
            state.enterCommandMode(editor.getCursorPos());
            return .enter_command_mode;
        }
        if (firstCharRejected(editor, ':')) {
            state.pending_colon = true;
            return .consumed;
        }
        const hr = editor.handleKey(key);
        syncLengthFromEditor(editor, content_len);
        if (hr == .consumed and colonPairBeforeCursor(editor)) {
            editor.takeSnapshot();
            _ = replaceRange(editor, editor.cursor_pos - 2, editor.cursor_pos, "");
            editor.cursor_pos -= 2;
            editor.cursor_at_eol = false;
            editor.pushUndoFromSnapshot();
            syncLengthFromEditor(editor, content_len);
            state.enterCommandMode(editor.getCursorPos());
            return .enter_command_mode;
        }
        return .text_changed;
    }
    state.pending_colon = false;

    // A first character that the line's level does not allow types nothing.
    if (key >= 32 and key <= 126 and firstCharRejected(editor, @intCast(key))) return .consumed;

    // Check for /g + Enter to show help.
    if (key == '\r' or key == '\n') {
        if (editor.hasSlashGAtCursor()) {
            _ = editor.stripSlashGAtCursor();
            syncLengthFromEditor(editor, content_len);
            return .show_help;
        }
        const changed = structuredEnter(editor);
        syncLengthFromEditor(editor, content_len);
        return if (changed) .trigger_parse else .consumed;
    }

    // Levels change only through Enter and Left/Right on an empty line.
    if (key == Key.TAB) return .consumed;

    if (key == Key.LEFT or key == Key.RIGHT) {
        if (shiftEmptyLineLevel(editor, key == Key.RIGHT)) {
            syncLengthFromEditor(editor, content_len);
            return .trigger_parse;
        }
        if (key == Key.LEFT and leftFromFirstChar(editor)) return .consumed;
    }

    if ((key == 127 or key == 8) and (removeEmptyIndentedLine(editor) or joinWithPreviousLine(editor))) {
        syncLengthFromEditor(editor, content_len);
        return .trigger_parse;
    }

    if (key == Key.DELETE and joinNextLine(editor)) {
        syncLengthFromEditor(editor, content_len);
        return .trigger_parse;
    }

    if (key == Key.PASTE and pasteLines(editor)) {
        syncLengthFromEditor(editor, content_len);
        return .paste_pressed;
    }

    // Delegate everything else to the shared TextEditor.
    const hr = editor.handleKey(key);
    syncLengthFromEditor(editor, content_len);
    keepCursorOutOfIndent(editor);

    return switch (hr) {
        .consumed, .clear_pressed => .text_changed,
        .copy_pressed => .copy_pressed,
        .paste_pressed => .paste_pressed,
        .cut_pressed => .cut_pressed,
        .undo_pressed => .undo_pressed,
        .redo_pressed => .redo_pressed,
        .select_mark_pressed => .mark_selection_pressed,
        .enter_pressed => .trigger_parse,
        .exit_requested => .exit,
        .not_handled => .consumed,
    };
}

fn syncLengthFromEditor(editor: *TextEditor, content_len: *usize) void {
    // Keep the external content length in sync with editor's input_len.
    content_len.* = editor.input_len;
}

fn body(editor: *const TextEditor) []const u8 {
    return editor.input_buf[0..editor.input_len];
}

fn hasSelection(editor: *const TextEditor) bool {
    return editor.selection_start != null;
}

fn colonPairBeforeCursor(editor: *const TextEditor) bool {
    const c = editor.cursor_pos;
    return c >= 2 and c <= editor.input_len and
        editor.input_buf[c - 2] == ':' and editor.input_buf[c - 1] == ':';
}

/// True when `ch` would start an empty line but its level does not allow it.
fn firstCharRejected(editor: *const TextEditor, ch: u8) bool {
    if (hasSelection(editor)) return false;
    const b = body(editor);
    const line = structure.lineAt(b, editor.cursor_pos);
    if (line.line_type != .empty) return false;
    const kind = structure.kindForLevel(b, line.start, line.level);
    return !structure.acceptsFirstChar(kind, ch);
}

/// Replace `buf[start..end]` with `replacement`. False if it does not fit.
fn replaceRange(editor: *TextEditor, start: usize, end: usize, replacement: []const u8) bool {
    const old_len = end - start;
    const new_total = editor.input_len - old_len + replacement.len;
    if (new_total > editor.input_buf.len) return false;
    const tail_len = editor.input_len - end;
    const new_end = start + replacement.len;
    if (new_end > end) {
        std.mem.copyBackwards(u8, editor.input_buf[new_end .. new_end + tail_len], editor.input_buf[end .. end + tail_len]);
    } else if (new_end < end) {
        std.mem.copyForwards(u8, editor.input_buf[new_end .. new_end + tail_len], editor.input_buf[end .. end + tail_len]);
    }
    @memcpy(editor.input_buf[start..new_end], replacement);
    editor.input_len = new_total;
    return true;
}

const tabs = "\t" ** structure.max_depth;

/// Enter: open a new line below the current one when the current line is
/// complete and valid. Returns whether the buffer changed.
fn structuredEnter(editor: *TextEditor) bool {
    if (editor.isInMarkingMode()) return false;
    const action = structure.enterAction(body(editor), editor.cursor_pos) orelse return false;
    const level = @min(action.level, structure.max_depth - 1);
    var insert: [1 + structure.max_depth]u8 = undefined;
    insert[0] = '\n';
    @memcpy(insert[1 .. 1 + level], tabs[0..level]);

    editor.takeSnapshot();
    editor.clearSelection();
    if (!replaceRange(editor, action.insert_at, action.insert_at, insert[0 .. 1 + level])) return false;
    editor.cursor_pos = action.insert_at + 1 + level;
    editor.cursor_at_eol = false;
    editor.pushUndoFromSnapshot();
    return true;
}

/// Left/Right with the cursor on an empty line: move it to the next valid
/// level up (Left) or down (Right). Returns whether the level changed.
fn shiftEmptyLineLevel(editor: *TextEditor, deeper: bool) bool {
    if (hasSelection(editor)) return false;
    const b = body(editor);
    const line = structure.lineAt(b, editor.cursor_pos);
    if (line.line_type != .empty) return false;
    const new_level = (if (deeper)
        structure.deeperLevel(b, line.start, line.level)
    else
        structure.shallowerLevel(b, line.start, line.level)) orelse return false;
    const level = @min(new_level, structure.max_depth - 1);

    editor.takeSnapshot();
    if (!replaceRange(editor, line.start, line.end, tabs[0..level])) return false;
    editor.cursor_pos = line.start + level;
    editor.cursor_at_eol = false;
    editor.pushUndoFromSnapshot();
    return true;
}

/// Left on the first character of an indented line goes to the end of the
/// previous line instead of into the indentation.
fn leftFromFirstChar(editor: *TextEditor) bool {
    if (hasSelection(editor)) return false;
    const line = structure.lineAt(body(editor), editor.cursor_pos);
    if (line.text_start == line.start or editor.cursor_pos != line.text_start) return false;
    if (line.start == 0) return true; // nothing before; stay
    editor.cursor_pos = line.start - 1;
    editor.cursor_at_eol = true;
    return true;
}

/// Backspace at the end of an empty indented line removes the whole line and
/// returns to the end of the previous one.
fn removeEmptyIndentedLine(editor: *TextEditor) bool {
    if (hasSelection(editor)) return false;
    const line = structure.lineAt(body(editor), editor.cursor_pos);
    if (line.line_type != .empty or line.start == 0 or line.end == line.start) return false;
    if (editor.cursor_pos != line.end) return false;

    editor.takeSnapshot();
    if (!replaceRange(editor, line.start - 1, line.end, "")) return false;
    editor.cursor_pos = line.start - 1;
    editor.cursor_at_eol = editor.cursor_pos < editor.input_len;
    editor.pushUndoFromSnapshot();
    return true;
}

/// Backspace on the first character of an indented, non-empty line joins
/// it to the end of the line above, dropping its line break and indentation.
fn joinWithPreviousLine(editor: *TextEditor) bool {
    if (hasSelection(editor)) return false;
    const line = structure.lineAt(body(editor), editor.cursor_pos);
    if (line.line_type == .empty or line.start == 0) return false;
    if (line.text_start == line.start or editor.cursor_pos != line.text_start) return false;

    editor.takeSnapshot();
    if (!replaceRange(editor, line.start - 1, line.text_start, "")) return false;
    editor.cursor_pos = line.start - 1;
    editor.cursor_at_eol = false;
    editor.pushUndoFromSnapshot();
    return true;
}

/// Delete at the end of a line joins the next line onto it, without the next
/// line's indentation.
fn joinNextLine(editor: *TextEditor) bool {
    if (hasSelection(editor)) return false;
    const b = body(editor);
    const line = structure.lineAt(b, editor.cursor_pos);
    if (editor.cursor_pos != line.end or line.end >= b.len) return false;
    const next = structure.lineAt(b, line.end + 1);

    editor.takeSnapshot();
    if (!replaceRange(editor, line.end, next.text_start, "")) return false;
    editor.cursor_pos = line.end;
    // Still at a line end when the joined line was blank.
    editor.cursor_at_eol = line.end == editor.input_len or editor.input_buf[line.end] == '\n';
    editor.pushUndoFromSnapshot();
    return true;
}

/// Paste of several lines. The pasted lines (in canonical form) keep their
/// nesting relative to each other and are moved so the shallowest of them
/// sits at the cursor line's level. On a blank line they replace it;
/// elsewhere the first pasted line's text goes in at the cursor and the
/// others follow below. Single-line text, pasting over a selection, and text
/// too large for the work buffer are left to the editor. Returns whether it
/// handled the paste.
fn pasteLines(editor: *TextEditor) bool {
    const clip = editor.getClipboard();
    if (std.mem.indexOfScalar(u8, clip, '\n') == null or editor.selection_start != null) return false;

    var mem: [32 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const alloc = fba.allocator();
    const canon = structure.canonicalize(alloc, clip) catch return false;
    if (canon.len == 0) return true; // only blank lines: nothing to paste

    var min_level: usize = std.math.maxInt(usize);
    var it = std.mem.splitScalar(u8, canon, '\n');
    while (it.next()) |l| {
        if (l.len > 0) min_level = @min(min_level, leadingTabs(l));
    }

    const b = body(editor);
    const line = structure.lineAt(b, editor.cursor_pos);
    const blank = line.line_type == .empty;
    var out = std.ArrayList(u8).init(alloc);
    it = std.mem.splitScalar(u8, canon, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) out.append('\n') catch return false;
        defer first = false;
        if (l.len == 0) continue;
        const tabs_in = leadingTabs(l);
        // The first line joins the text at the cursor, which already has
        // its indentation, unless it replaces a blank line.
        if (blank or !first) {
            const level = @min(line.level + (tabs_in - min_level), structure.max_depth - 1);
            out.appendNTimes('\t', level) catch return false;
        }
        out.appendSlice(l[tabs_in..]) catch return false;
    }

    const start = if (blank) line.start else editor.cursor_pos;
    const end = if (blank) line.end else editor.cursor_pos;
    editor.takeSnapshot();
    if (!replaceRange(editor, start, end, out.items)) return true;
    editor.cursor_pos = start + out.items.len;
    editor.cursor_at_eol = false;
    editor.pushUndoFromSnapshot();
    return true;
}

fn leadingTabs(l: []const u8) usize {
    var n: usize = 0;
    while (n < l.len and l[n] == '\t') n += 1;
    return n;
}

/// Move a cursor that ended up inside a line's indentation to the first
/// character after it.
fn keepCursorOutOfIndent(editor: *TextEditor) void {
    const line = structure.lineAt(body(editor), editor.cursor_pos);
    if (editor.cursor_pos >= line.start and editor.cursor_pos < line.text_start) {
        editor.cursor_pos = line.text_start;
        editor.cursor_at_eol = false;
    }
}

// ============================================================================
// Tests
// ============================================================================

test "handleEditingKey ctrl-g exit" {
    var state = GtextState.init("g00000001");
    var buf: [256]u8 = undefined;
    var editor = TextEditor.init(undefined, .{ .right_col = 70 }, buf[0..]);
    var len: usize = 0;
    const r = handleEditingKey(&state, &editor, 0x07, buf[0..], &len);
    try std.testing.expect(r == .exit);
}
