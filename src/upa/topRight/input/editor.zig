const std = @import("std");
const topRight = @import("../g.zig");
const types = @import("../types.zig");
const lines_mod = @import("../visual/lines.zig");
const selection = @import("../visual/selection.zig");
const render_frame = @import("../render/frame.zig");
const undo = @import("undo.zig");

const Screen = topRight.Screen;
const Key = topRight.Key;
const VisualLine = types.VisualLine;
const HandleResult = types.HandleResult;
const TextEditorConfig = types.TextEditorConfig;
const UndoStack = undo.UndoStack;
const LayoutOptions = lines_mod.LayoutOptions;
const buildVisualLinesOpts = lines_mod.buildVisualLinesOpts;
const lineEdge = lines_mod.lineEdge;
const findLineForPos = lines_mod.findLineForPos;
const getPosInLine = lines_mod.getPosInLine;
const computeScreenCol = lines_mod.computeScreenCol;
const moveCursorToLine = lines_mod.moveCursorToLine;
const computeSelectionRange = selection.computeSelectionRange;

/// Largest text the undo snapshot holds (the largest gtext body, config
/// `Bound.gtext_content_bytes`). A longer buffer is edited without undo.
const SNAPSHOT_BYTES: usize = 65536;

pub const TextEditor = struct {
    input_buf: []u8,
    input_len: usize = 0,
    cursor_pos: usize = 0,
    cursor_at_eol: bool = false,
    selection_start: ?usize = null,
    selection_end: ?usize = null,
    clipboard: [4096]u8 = undefined,
    clipboard_len: usize = 0,
    prev_num_lines: u16 = 1,
    border_space: [1024]bool = [_]bool{false} ** 1024,
    config: TextEditorConfig,
    screen: *Screen,
    undo_stack: UndoStack = UndoStack.init(),
    /// The text as of the last undo step (or the last `resetHistory`), and
    /// the cursor before the edit in progress. Any difference between it and
    /// the buffer that was not pushed as a step is recorded as its own step
    /// before the next edit or undo, so steps always line up with the text.
    snapshot_buf: [SNAPSHOT_BYTES]u8 = undefined,
    snapshot_len: usize = 0,
    snapshot_cursor: usize = 0,
    /// False when the text outgrew `snapshot_buf`; undo is then unavailable.
    snapshot_complete: bool = true,
    /// Parts of the text left out of the layout (gtext folding).
    layout: LayoutOptions = .{},
    /// Scrolling: first visual line index to render (0-based)
    scroll_offset: usize = 0,
    /// Number of rows available for rendering (0 = unlimited)
    viewport_rows: u16 = 0,

    pub fn init(screen: *Screen, config: TextEditorConfig, input_buf: []u8) TextEditor {
        return .{ .screen = screen, .config = config, .input_buf = input_buf };
    }

    pub fn setText(self: *TextEditor, text: []const u8) void {
        const len = @min(text.len, self.input_buf.len);
        @memcpy(self.input_buf[0..len], text[0..len]);
        self.input_len = len;
        self.cursor_pos = len;
        self.cursor_at_eol = (len > 0);
        self.clearSelection();
    }

    pub fn getText(self: *const TextEditor) []const u8 {
        return self.input_buf[0..self.input_len];
    }

    pub fn getLength(self: *const TextEditor) usize {
        return self.input_len;
    }

    /// Raw-text cursor position within the input buffer.
    pub fn getCursorPos(self: *const TextEditor) usize {
        return self.cursor_pos;
    }

    /// Set cursor position, clamping to valid range.
    pub fn setCursorPos(self: *TextEditor, pos: usize) void {
        self.cursor_pos = @min(pos, self.input_len);
        self.cursor_at_eol = false;
    }

    pub fn clear(self: *TextEditor) void {
        self.input_len = 0;
        self.cursor_pos = 0;
        self.cursor_at_eol = false;
        self.clearSelection();
        self.undo_stack.clear();
        self.snapshot_len = 0;
        self.snapshot_cursor = 0;
    }

    pub fn clearSelection(self: *TextEditor) void {
        self.selection_start = null;
        self.selection_end = null;
    }

    /// Get clipboard content as a slice
    pub fn getClipboard(self: *const TextEditor) []const u8 {
        return self.clipboard[0..self.clipboard_len];
    }

    /// Get selected text content (if selection exists)
    pub fn getSelection(self: *const TextEditor) ?[]const u8 {
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            return self.input_buf[r.start..r.end];
        }
        return null;
    }

    pub fn resetRenderState(self: *TextEditor) void {
        self.prev_num_lines = 1;
        self.scroll_offset = 0;
    }

    /// Set the number of rows available for rendering.
    /// When viewport_rows > 0, scrolling is enabled.
    pub fn setViewportRows(self: *TextEditor, rows: u16) void {
        self.viewport_rows = rows;
    }

    /// Visual lines of the current buffer, laid out per the editor config
    /// and `layout`.
    pub fn visualLines(self: *const TextEditor, out: []VisualLine) usize {
        return buildVisualLinesOpts(self.input_buf, self.input_len, self.config.lineWidth(), self.config.indent_from_right, self.layout, out);
    }

    pub fn getLineCount(self: *const TextEditor) u16 {
        var lines: [256]VisualLine = undefined;
        const n = self.visualLines(&lines);
        return @intCast(if (n == 0) 1 else n);
    }

    pub fn clearRows(self: *TextEditor, start: u16, end: u16) !void {
        var row = start;
        while (row <= end) : (row += 1) {
            try self.screen.moveTo(row, 1);
            try self.screen.clearLine();
        }
    }

    pub fn isInMarkingMode(self: *const TextEditor) bool {
        return self.selection_start != null and self.selection_end == null;
    }

    /// Check if selection is fully established (both start and end set)
    pub fn hasCompleteSelection(self: *const TextEditor) bool {
        return self.selection_start != null and self.selection_end != null;
    }

    pub fn getLineIndex(self: *const TextEditor) usize {
        var lines: [256]VisualLine = undefined;
        const n = self.visualLines(&lines);
        if (self.cursor_at_eol and n > 0) {
            for (0..n) |i| {
                if (self.cursor_pos == lines[i].start_offset + lines[i].content_len) return i;
            }
        }
        return findLineForPos(&lines, n, self.cursor_pos, self.input_len);
    }

    pub fn isOnFirstLine(self: *const TextEditor) bool {
        return self.getLineIndex() == 0;
    }

    pub fn isOnLastLine(self: *const TextEditor) bool {
        var lines: [256]VisualLine = undefined;
        const n = self.visualLines(&lines);
        return self.getLineIndex() >= n -| 1;
    }

    pub fn hasSlashGPrefixAtCursor(self: *const TextEditor) bool {
        return self.cursor_pos >= 8 and
            std.mem.eql(u8, self.input_buf[self.cursor_pos - 8 .. self.cursor_pos], "/gprefix");
    }

    pub fn stripSlashGPrefixAtCursor(self: *TextEditor) bool {
        if (!self.hasSlashGPrefixAtCursor()) return false;
        var del_start = self.cursor_pos - 8;
        if (del_start > 0 and self.input_buf[del_start - 1] == ' ') del_start -= 1;
        self.deleteRange(del_start, self.cursor_pos);
        return true;
    }

    pub fn hasSlashGAtCursor(self: *const TextEditor) bool {
        return self.cursor_pos >= 2 and
            self.input_buf[self.cursor_pos - 2] == '/' and
            self.input_buf[self.cursor_pos - 1] == 'g';
    }

    pub fn detectDoubleColon(self: *const TextEditor) bool {
        return self.input_len >= 2 and
            self.input_buf[self.input_len - 2] == ':' and
            self.input_buf[self.input_len - 1] == ':';
    }

    pub fn handleResize(self: *TextEditor, new_cols: u16, new_rows: u16) void {
        _ = new_rows; // reserved for future use
        // Update config if needed (currently TextEditorConfig doesn't dynamically change)
        // This hook allows gtext to recompute visual lines after terminal resize
        _ = new_cols;
        // Visual lines will be recomputed on next render automatically
        // For now, just reset render state to force fresh rendering
        self.resetRenderState();
    }

    pub fn stripSlashGAtCursor(self: *TextEditor) bool {
        if (!self.hasSlashGAtCursor()) return false;
        var del_start = self.cursor_pos - 2;
        if (del_start > 0 and self.input_buf[del_start - 1] == ' ') del_start -= 1;
        self.deleteRange(del_start, self.cursor_pos);
        return true;
    }

    pub fn handleKey(self: *TextEditor, key: u21) HandleResult {
        var vlines: [256]VisualLine = undefined;
        const n = self.visualLines(&vlines);

        var idx: usize = 0;
        var line = vlines[0];
        var pos: usize = 0;

        if (n > 0) {
            if (self.cursor_at_eol) {
                for (0..n) |i| {
                    if (self.cursor_pos == vlines[i].start_offset + vlines[i].content_len) {
                        idx = i;
                        line = vlines[i];
                        pos = line.content_len;
                        break;
                    }
                } else {
                    idx = findLineForPos(&vlines, n, self.cursor_pos, self.input_len);
                    line = vlines[idx];
                    pos = getPosInLine(line, self.cursor_pos, idx >= n -| 1, self.input_len);
                }
            } else {
                idx = findLineForPos(&vlines, n, self.cursor_pos, self.input_len);
                line = vlines[idx];
                pos = getPosInLine(line, self.cursor_pos, idx >= n -| 1, self.input_len);
            }
        }

        const on_first = (idx == 0);
        const on_last = (idx >= n -| 1);

        // Enter key: either signal to caller (.enter_pressed) or, if configured,
        // insert a real newline character into the buffer, followed by auto-indent.
        if (key == '\r' or key == '\n') {
            if (self.config.enter_creates_newline) {
                self.handleNewlineWithAutoIndent();
                return .consumed;
            }
            return .enter_pressed;
        }
        if (key == 0x07) return .exit_requested;

        if (key == Key.UP) {
            if (on_first) return .not_handled;
            const r = moveCursorToLine(&vlines, idx, idx - 1, pos, line.content_len);
            self.cursor_pos = r.pos;
            self.cursor_at_eol = r.at_eol;
            return .consumed;
        }
        if (key == Key.DOWN) {
            if (on_last) return .not_handled;
            const r = moveCursorToLine(&vlines, idx, idx + 1, pos, line.content_len);
            self.cursor_pos = r.pos;
            self.cursor_at_eol = r.at_eol;
            return .consumed;
        }
        if (key == Key.LEFT) { self.handleLeftArrow(&vlines, idx, line); return .consumed; }
        if (key == Key.RIGHT) { self.handleRightArrow(&vlines, n, idx, line, on_last); return .consumed; }
        if (key == Key.SHIFT_RIGHT) { self.handleWordRight(); return .consumed; }
        if (key == Key.SHIFT_LEFT) { self.handleWordLeft(); return .consumed; }
        if (key == Key.CLEAR_ENTRY) { self.clear(); return .clear_pressed; }
        if (key == Key.COPY) { self.handleCopy(); return .copy_pressed; }
        if (key == Key.PASTE) { self.handlePaste(); return .paste_pressed; }
        if (key == Key.CUT) { self.handleCut(); return .cut_pressed; }
        if (key == Key.UNDO) { self.handleUndo(); return .undo_pressed; }
        if (key == Key.REDO) { self.handleRedo(); return .redo_pressed; }
        if (key == Key.SELECT_MARK) { self.handleSelectionMark(); return .select_mark_pressed; }
        if (key == Key.TAB) { self.handleTab(); return .consumed; }
        if (key == Key.GOTO_END) { self.handleGotoEnd(); return .consumed; }
        if (key == 127 or key == 8) { self.handleBackspace(line); return .consumed; }
        if (key == Key.DELETE) { self.handleDelete(); return .consumed; }
        if (key >= 32 and key <= 126) {
            if (self.handlePrintable(@intCast(key))) return .consumed;
            return .not_handled;
        }
        return .not_handled;
    }

    /// Insert a character at the current cursor position, handling selection
    /// replacement and marking mode. Returns true if the character was
    /// inserted (buffer changed).
    fn handlePrintable(self: *TextEditor, char: u8) bool {
        if (self.isInMarkingMode()) return false;
        self.takeSnapshot();
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            self.deleteRange(r.start, r.end);
            self.clearSelection();
        }
        if (self.input_len < self.input_buf.len) {
            if (self.cursor_pos < self.input_len) {
                var i = self.input_len;
                while (i > self.cursor_pos) : (i -= 1) self.input_buf[i] = self.input_buf[i - 1];
            }
            self.input_buf[self.cursor_pos] = char;
            self.input_len += 1;
            self.cursor_pos += 1;
            self.cursor_at_eol = false;
            
            // Auto-convert 8 consecutive spaces to a tab character
            if (char == ' ' and self.config.tabs_from_spaces) {
                self.tryConvertSpacesToTab();
            }
            
            self.pushUndoFromSnapshot();
        }
        return true;
    }
    
    /// Check if the 8 characters before cursor are all spaces, and if so,
    /// convert them to a single tab character.
    fn tryConvertSpacesToTab(self: *TextEditor) void {
        const TAB_SIZE: usize = 8;
        if (self.cursor_pos < TAB_SIZE) return;
        
        // Check if previous 8 characters are all spaces
        const start = self.cursor_pos - TAB_SIZE;
        for (0..TAB_SIZE) |i| {
            if (self.input_buf[start + i] != ' ') return;
        }
        
        // Replace 8 spaces with 1 tab: shift content left by 7
        const shift = TAB_SIZE - 1; // 7 positions
        self.input_buf[start] = '\t';
        
        // Move everything after the 8 spaces left by 7 positions
        var i = start + 1;
        while (i + shift < self.input_len) : (i += 1) {
            self.input_buf[i] = self.input_buf[i + shift];
        }
        
        self.input_len -= shift;
        self.cursor_pos -= shift; // Cursor was at end of 8 spaces, now at position after tab
    }

    fn handleLeftArrow(self: *TextEditor, vlines: []const VisualLine, idx: usize, line: VisualLine) void {
        if (self.cursor_at_eol) {
            self.cursor_at_eol = false;
            if (line.visible_len > 0) self.cursor_pos = line.start_offset + line.visible_len - 1
            else if (line.content_len > 0) self.cursor_pos = line.start_offset + line.content_len - 1
            else if (idx > 0) {
                const prev = vlines[idx - 1];
                self.cursor_pos = prev.start_offset + prev.content_len;
                self.cursor_at_eol = true;
            }
        } else if (self.cursor_pos > 0) {
            if (self.cursor_pos == line.start_offset and idx > 0) {
                const prev = vlines[idx - 1];
                self.cursor_pos = prev.start_offset + prev.content_len;
                self.cursor_at_eol = true;
            } else {
                self.cursor_pos -= 1;
                self.cursor_at_eol = false;
            }
        }
    }

    fn handleRightArrow(self: *TextEditor, _: []const VisualLine, _: usize, _: usize, line: VisualLine, on_last: bool) void {
        if (self.cursor_at_eol) {
            self.cursor_at_eol = false;
        } else if (self.cursor_pos < self.input_len) {
            const line_end = line.start_offset + line.content_len;
            const is_ship = (!line.has_trailiam_dash) and (line_end < self.input_len) and
                (line.visible_len > 0) and (line.visible_len + 1 == line.content_len) and
                (self.input_buf[line_end - 1] == ' ');
            if (is_ship) {
                const last_vis = line.start_offset + line.visible_len - 1;
                if (self.cursor_pos == last_vis) {
                    self.cursor_pos = line_end;
                    self.cursor_at_eol = true;
                } else {
                    self.cursor_pos += 1;
                }
            } else {
                if (self.cursor_pos + 1 == line_end and !on_last) {
                    self.cursor_pos += 1;
                    self.cursor_at_eol = true;
                } else {
                    self.cursor_pos += 1;
                }
            }
        }
    }

    fn handleWordLeft(self: *TextEditor) void {
        self.cursor_at_eol = false;
        // Skip whitespace (spaces and newlines)
        while (self.cursor_pos > 0 and isWhitespace(self.input_buf[self.cursor_pos - 1])) self.cursor_pos -= 1;
        // Skip non-whitespace (the word)
        while (self.cursor_pos > 0 and !isWhitespace(self.input_buf[self.cursor_pos - 1])) self.cursor_pos -= 1;
    }

    fn handleWordRight(self: *TextEditor) void {
        self.cursor_at_eol = false;
        // Skip non-whitespace (current word)
        while (self.cursor_pos < self.input_len and !isWhitespace(self.input_buf[self.cursor_pos])) self.cursor_pos += 1;
        // Skip whitespace (spaces and newlines)
        while (self.cursor_pos < self.input_len and isWhitespace(self.input_buf[self.cursor_pos])) self.cursor_pos += 1;
    }

    /// Jump to end of file (Alt+E)
    fn handleGotoEnd(self: *TextEditor) void {
        self.cursor_pos = self.input_len;
        self.cursor_at_eol = (self.input_len > 0);
        self.clearSelection();
    }

    /// Handle newline with auto-indent:
    /// If there are only tabs after cursor (trailing tabs), insert newline AFTER them
    /// and add the same number of tabs on the new line. This preserves trailing tabs
    /// on the original line.
    fn handleNewlineWithAutoIndent(self: *TextEditor) void {
        if (self.isInMarkingMode()) return;
        
        // Count trailing tabs immediately after cursor
        const trailiam_tabs = self.countTrailingTabsAfterCursor();
        
        // Take snapshot for undo
        self.takeSnapshot();
        
        // Delete selection if any
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            self.deleteRange(r.start, r.end);
            self.clearSelection();
        }
        
        // Determine where to insert the newline:
        // If there are trailing tabs, insert AFTER them to preserve them on the original line
        const newline_insert_pos = self.cursor_pos + trailiam_tabs;
        
        // We insert: 1 newline + trailiam_tabs tabs (for the new line's indent)
        const insert_len = 1 + trailiam_tabs;
        if (self.input_len + insert_len > self.input_buf.len) return; // Buffer full
        
        // Shift everything from newline_insert_pos onwards right by insert_len
        if (newline_insert_pos < self.input_len) {
            var i = self.input_len;
            while (i > newline_insert_pos) {
                i -= 1;
                self.input_buf[i + insert_len] = self.input_buf[i];
            }
        }
        
        // Insert newline at newline_insert_pos (after the trailing tabs)
        self.input_buf[newline_insert_pos] = '\n';
        
        // Insert tabs after newline (for the new line's indent)
        var t: usize = 0;
        while (t < trailiam_tabs) : (t += 1) {
            self.input_buf[newline_insert_pos + 1 + t] = '\t';
        }
        
        self.input_len += insert_len;
        // Cursor ends up at the start of the new line (before the tabs)
        self.cursor_pos = newline_insert_pos + 1;
        self.cursor_at_eol = false;
        
        // Push undo as single operation
        self.pushUndoFromSnapshot();
    }

    /// Count contiguous tabs immediately after cursor position.
    /// Used by handleNewlineWithAutoIndent to determine indent level.
    fn countTrailingTabsAfterCursor(self: *const TextEditor) usize {
        if (self.input_len == 0) return 0;

        var count: usize = 0;
        var pos = self.cursor_pos;
        while (pos < self.input_len) {
            if (self.input_buf[pos] == '\t') {
                count += 1;
                pos += 1;
            } else {
                // Any non-tab character stops counting
                break;
            }
        }
        return count;
    }

    /// Check if character is whitespace (space, newline, or tab)
    fn isWhitespace(c: u8) bool {
        return c == ' ' or c == '\n' or c == '\t';
    }

    fn handleSelectionMark(self: *TextEditor) void {
        if (self.selection_start == null) {
            self.selection_start = self.cursor_pos;
        } else if (self.selection_end == null) {
            if (self.cursor_pos == self.selection_start.?) self.selection_start = null
            else self.selection_end = self.cursor_pos;
        } else {
            self.selection_start = null;
            self.selection_end = null;
        }
    }

    fn handleCopy(self: *TextEditor) void {
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            const len = @min(r.end - r.start, self.clipboard.len);
            @memcpy(self.clipboard[0..len], self.input_buf[r.start .. r.start + len]);
            self.clipboard_len = len;
            self.clearSelection();
        }
    }

    fn handleCut(self: *TextEditor) void {
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            // Take snapshot before cut
            self.takeSnapshot();
            // Copy to clipboard
            const len = @min(r.end - r.start, self.clipboard.len);
            @memcpy(self.clipboard[0..len], self.input_buf[r.start .. r.start + len]);
            self.clipboard_len = len;
            // Delete the selection
            self.deleteRange(r.start, r.end);
            self.clearSelection();
            // Push undo entry
            self.pushUndoFromSnapshot();
        }
    }

    fn handleUndo(self: *TextEditor) void {
        self.syncHistory();
        if (self.undo_stack.undo()) |e| self.applyHistoryEdit(e);
    }

    fn handleRedo(self: *TextEditor) void {
        self.syncHistory();
        if (self.undo_stack.redo()) |e| self.applyHistoryEdit(e);
    }

    /// Apply an undo/redo edit in place. An edit that does not fit the text
    /// (which `syncHistory` rules out) clears the history instead of
    /// corrupting the text.
    fn applyHistoryEdit(self: *TextEditor, e: undo.Edit) void {
        const end = e.start + e.remove_len;
        if (end > self.input_len or self.input_len - e.remove_len + e.insert.len > self.input_buf.len) {
            self.undo_stack.clear();
            return;
        }
        const tail = self.input_len - end;
        const new_end = e.start + e.insert.len;
        if (new_end > end) {
            std.mem.copyBackwards(u8, self.input_buf[new_end .. new_end + tail], self.input_buf[end .. end + tail]);
        } else if (new_end < end) {
            std.mem.copyForwards(u8, self.input_buf[new_end .. new_end + tail], self.input_buf[end .. end + tail]);
        }
        @memcpy(self.input_buf[e.start..new_end], e.insert);
        self.input_len = new_end + tail;
        self.cursor_pos = @min(e.cursor, self.input_len);
        self.cursor_at_eol = false;
        self.clearSelection();
        self.updateSnapshot();
    }

    /// Start the undo history over from the current text (after loading a
    /// body into the buffer directly).
    pub fn resetHistory(self: *TextEditor) void {
        self.undo_stack.clear();
        self.updateSnapshot();
    }

    /// Record a change made to the buffer without an undo step (for example
    /// by a caller writing to `input_buf` directly) as its own step.
    fn syncHistory(self: *TextEditor) void {
        if (!self.snapshot_complete) {
            self.resetHistory();
            return;
        }
        if (std.mem.eql(u8, self.snapshot_buf[0..self.snapshot_len], self.input_buf[0..self.input_len])) return;
        self.pushUndoFromSnapshot();
    }

    /// Mark the start of an edit: earlier unrecorded changes become their
    /// own step, and the cursor is remembered for the step this edit pushes.
    pub fn takeSnapshot(self: *TextEditor) void {
        self.syncHistory();
        self.snapshot_cursor = self.cursor_pos;
    }

    /// Make the snapshot match the current text and cursor.
    fn updateSnapshot(self: *TextEditor) void {
        self.snapshot_complete = self.input_len <= self.snapshot_buf.len;
        if (!self.snapshot_complete) {
            self.undo_stack.clear();
            self.snapshot_len = 0;
            return;
        }
        @memcpy(self.snapshot_buf[0..self.input_len], self.input_buf[0..self.input_len]);
        self.snapshot_len = self.input_len;
        self.snapshot_cursor = self.cursor_pos;
    }

    /// Push the change from the snapshot to the current text as one step.
    pub fn pushUndoFromSnapshot(self: *TextEditor) void {
        if (self.snapshot_complete) {
            self.undo_stack.pushUndo(
                self.snapshot_buf[0..self.snapshot_len],
                self.input_buf[0..self.input_len],
                self.snapshot_cursor,
                self.cursor_pos,
            );
        }
        self.updateSnapshot();
    }

    fn handlePaste(self: *TextEditor) void {
        if (self.clipboard_len == 0 or self.isInMarkingMode()) return;
        self.takeSnapshot();
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            self.deleteRange(r.start, r.end);
            self.clearSelection();
        }
        if (self.input_len < self.input_buf.len) {
            const max = self.input_buf.len - self.input_len;
            const len = @min(self.clipboard_len, max);
            if (self.cursor_pos < self.input_len) {
                var i = self.input_len;
                while (i > self.cursor_pos) : (i -= 1) self.input_buf[i + len - 1] = self.input_buf[i - 1];
            }
            @memcpy(self.input_buf[self.cursor_pos .. self.cursor_pos + len], self.clipboard[0..len]);
            self.input_len += len;
            self.cursor_pos += len;
            self.cursor_at_eol = false;
            self.pushUndoFromSnapshot();
        }
    }

    fn handleTab(self: *TextEditor) void {
        if (self.isInMarkingMode()) return;
        self.takeSnapshot();
        var changed = false;
        // Replace selection with tab if selection exists
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            self.deleteRange(r.start, r.end);
            self.clearSelection();
            changed = true;
        }
        // Insert a tab character to the *right* of the cursor, keeping the cursor
        // before the new tab.
        // Example: "upa|upa" -> "upa|\tupa" (cursor stays before tab)
        if (self.input_len < self.input_buf.len) {
            // Shift everything from cursor onwards right by 1 to make room for tab
            var i = self.input_len;
            while (i > self.cursor_pos) : (i -= 1) {
                self.input_buf[i] = self.input_buf[i - 1];
            }
            self.input_buf[self.cursor_pos] = '\t';
            self.input_len += 1;
            // Leave cursor_pos unchanged so it remains before the tab
            self.cursor_at_eol = false;
            changed = true;
        }
        if (changed) self.pushUndoFromSnapshot();
    }

    fn handleDelete(self: *TextEditor) void {
        self.takeSnapshot();
        var changed = false;
        // If selection exists, delete it
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            self.deleteRange(r.start, r.end);
            self.clearSelection();
            changed = true;
        } else if (self.selection_start != null) {
            // Exit marking mode without deleting
            self.selection_start = null;
        } else if (!self.cursor_at_eol and self.cursor_pos < self.input_len) {
            // Delete single character at cursor (forward delete)
            // Tab characters are just single chars in buffer, deleted normally
            if (self.cursor_pos < self.input_len - 1) {
                var i = self.cursor_pos;
                while (i < self.input_len - 1) : (i += 1) {
                    self.input_buf[i] = self.input_buf[i + 1];
                }
            }
            self.input_len -= 1;
            changed = true;
        }
        if (changed) self.pushUndoFromSnapshot();
    }

    fn handleBackspace(self: *TextEditor, _: VisualLine) void {
        self.takeSnapshot();
        var changed = false;
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            self.deleteRange(r.start, r.end);
            self.clearSelection();
            changed = true;
        } else if (self.selection_start != null) {
            self.selection_start = null;
        } else if (self.cursor_pos > 0) {
            // Check if we should undo a newline+tabs operation:
            // Cursor is right after a newline, and there are only tabs between cursor and
            // the next non-tab (or end of buffer). This happens after Enter with auto-indent.
            if (self.shouldUndoNewlineTabs()) {
                self.undoNewlineTabs();
                changed = true;
            } else {
                // Normal backspace: delete one character
                self.deleteCharAt(self.cursor_pos - 1);
                changed = true;
            }
        }
        if (changed) self.pushUndoFromSnapshot();
    }

    /// Check if cursor is positioned right after a newline with only tabs following.
    /// This indicates we just did Enter with auto-indent and backspace should undo it.
    fn shouldUndoNewlineTabs(self: *const TextEditor) bool {
        if (self.cursor_pos == 0) return false;
        
        // Character before cursor must be a newline
        if (self.input_buf[self.cursor_pos - 1] != '\n') return false;
        
        // Count tabs after cursor (these are the auto-indent tabs)
        var tabs_after: usize = 0;
        var pos = self.cursor_pos;
        while (pos < self.input_len and self.input_buf[pos] == '\t') {
            tabs_after += 1;
            pos += 1;
        }
        
        // Must have at least one tab after cursor to be an auto-indent situation
        // (or cursor could be at end of buffer right after newline)
        return tabs_after > 0 or pos == self.input_len;
    }

    /// Undo a newline+tabs operation: delete the newline and all following tabs.
    /// Cursor returns to before the trailing tabs on the original line.
    fn undoNewlineTabs(self: *TextEditor) void {
        // Count tabs after cursor (these are the auto-indent tabs on new line)
        var tabs_after: usize = 0;
        var pos = self.cursor_pos;
        while (pos < self.input_len and self.input_buf[pos] == '\t') {
            tabs_after += 1;
            pos += 1;
        }
        
        // Count tabs before the newline (trailing tabs on original line)
        // These were preserved when Enter was pressed
        var tabs_before_newline: usize = 0;
        const newline_pos = self.cursor_pos - 1;
        var check_pos = newline_pos;
        while (check_pos > 0 and self.input_buf[check_pos - 1] == '\t') {
            tabs_before_newline += 1;
            check_pos -= 1;
        }
        
        // Delete: the newline (at cursor_pos - 1) + all tabs after cursor
        const delete_start = newline_pos;
        const delete_len = 1 + tabs_after; // newline + tabs
        
        // Shift content left
        var i = delete_start;
        while (i + delete_len < self.input_len) : (i += 1) {
            self.input_buf[i] = self.input_buf[i + delete_len];
        }
        
        self.input_len -= delete_len;
        // Cursor goes back to before the trailing tabs on original line
        self.cursor_pos = newline_pos - tabs_before_newline;
        self.cursor_at_eol = false;
    }

    pub fn deleteRange(self: *TextEditor, start: usize, end: usize) void {
        const len = end - start;
        if (len > 0 and start < self.input_len) {
            var i = start;
            while (i < self.input_len - len) : (i += 1) self.input_buf[i] = self.input_buf[i + len];
            self.input_len -= len;
            self.cursor_pos = start;
            self.cursor_at_eol = false;
        }
    }

    fn deleteCharAt(self: *TextEditor, pos: usize) void {
        if (pos < self.input_len) {
            if (pos < self.input_len - 1) {
                var i = pos;
                while (i < self.input_len - 1) : (i += 1) self.input_buf[i] = self.input_buf[i + 1];
            }
            self.input_len -= 1;
            self.cursor_pos = pos;
            self.cursor_at_eol = false;
        }
    }

    pub fn render(self: *TextEditor, start_row: u16) !struct { cursor_row: u16, cursor_col: u16, last_row: u16 } {
        const right_col = self.config.right_col;
        try self.screen.cursorHide();

        var rlines: [256]VisualLine = undefined;
        const rn = self.visualLines(&rlines);

        var has_sel = false;
        var sel_min: usize = 0;
        var sel_max: usize = 0;
        if (computeSelectionRange(self.selection_start, self.selection_end, self.input_len)) |r| {
            has_sel = true;
            sel_min = r.start;
            sel_max = r.end;
        }

        // Find cursor line
        var cursor_line: usize = 0;
        if (rn > 0) {
            if (self.cursor_at_eol) {
                for (0..rn) |i| {
                    if (self.cursor_pos == rlines[i].start_offset + rlines[i].content_len) {
                        cursor_line = i;
                        break;
                    }
                }
            } else {
                cursor_line = findLineForPos(&rlines, rn, self.cursor_pos, self.input_len);
            }
        }

        // Determine viewport size (0 = unlimited, render all lines)
        const viewport: u16 = if (self.viewport_rows > 0) self.viewport_rows else @intCast(rn);

        // Auto-scroll to keep cursor visible
        if (rn > 0 and viewport > 0) {
            // If cursor is above visible area, scroll up
            if (cursor_line < self.scroll_offset) {
                self.scroll_offset = cursor_line;
            }
            // If cursor is below visible area, scroll down
            if (cursor_line >= self.scroll_offset + viewport) {
                self.scroll_offset = cursor_line - viewport + 1;
            }
            // Clamp scroll_offset to valid range
            const max_scroll = if (rn > viewport) rn - viewport else 0;
            if (self.scroll_offset > max_scroll) {
                self.scroll_offset = max_scroll;
            }
        }

        render_frame.computeBorderSpaces(self.input_buf, self.input_len, &rlines, rn, if (rn > 0) cursor_line else null, &self.border_space);

        var crow: u16 = start_row;
        var ccol: u16 = right_col;

        if (self.input_len > 0 and rn > 0) {
            // Calculate visible line range
            const visible_start = self.scroll_offset;
            const visible_end = @min(self.scroll_offset + viewport, rn);
            const visible_count: u16 = @intCast(visible_end - visible_start);

            // Render only visible lines
            for (visible_start..visible_end) |i| {
                const screen_row = start_row + @as(u16, @intCast(i - visible_start));
                try render_frame.renderVisualLine(self.screen, rlines[i], screen_row, right_col, self.input_buf, has_sel, sel_min, sel_max, &self.border_space);
            }

            // Clear any leftover lines from previous render
            if (visible_count < self.prev_num_lines) {
                var cr = visible_count + start_row;
                while (cr <= self.prev_num_lines + start_row - 1) : (cr += 1) {
                    try self.screen.moveTo(cr, 1);
                    try self.screen.clearLine();
                }
            }
            self.prev_num_lines = visible_count;

            // Calculate cursor screen position
            if (cursor_line >= visible_start and cursor_line < visible_end) {
                const screen_line_idx = cursor_line - visible_start;
                crow = start_row + @as(u16, @intCast(screen_line_idx));
                if (self.cursor_at_eol) {
                    ccol = lineEdge(rlines[cursor_line], right_col);
                } else {
                    const cl = rlines[cursor_line];
                    const cp = getPosInLine(cl, self.cursor_pos, cursor_line >= rn -| 1, self.input_len);
                    ccol = computeScreenCol(cl, cp, right_col, self.input_buf);
                }
            }
        } else {
            // Empty buffer
            if (self.prev_num_lines > 0) {
                var cr = start_row;
                while (cr <= self.prev_num_lines + start_row - 1) : (cr += 1) {
                    try self.screen.moveTo(cr, 1);
                    try self.screen.clearLine();
                }
            }
            self.prev_num_lines = 1;
        }

        try self.screen.moveTo(crow, ccol);
        try self.screen.cursorShow();
        return .{ .cursor_row = crow, .cursor_col = ccol, .last_row = start_row + self.prev_num_lines - 1 };
    }
};

test "TextEditor config" {
    const c = TextEditorConfig{ .right_col = 70 };
    try std.testing.expectEqual(@as(u16, 65), c.lineWidth());
}
