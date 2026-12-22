const std = @import("std");
const topRight = @import("topRight");
const parser = @import("gtext_parser");
const autofix = @import("../autofix.zig");
const state_mod = @import("../state.zig");

const Screen = topRight.Screen;
const TextEditor = topRight.TextEditor;
const VisualLine = topRight.VisualLine;
const Node = parser.Node;
const GtextState = state_mod.GtextState;

/// ANSI color codes for vv mode
const COLOR_UPA = "\x1b[34m"; // Dark blue for upa ':'
const COLOR_SENTENCE = "\x1b[32m"; // Green for sentence '[]'
const COLOR_CONNECTION = "\x1b[35m"; // Purple/magenta for connection '||'
const COLOR_INVALID = "\x1b[31m"; // Red for whole invalid lines
const COLOR_STATUS = "\x1b[90m"; // Grey status text
const COLOR_RESET = "\x1b[0m";

/// Where the editor drew each buffer offset (same layout as the editor).
const Layout = struct {
    screen: *Screen,
    editor: *const TextEditor,
    vlines: []const VisualLine,
    content: []const u8,
    body_start: u16,

    /// Re-draw the character at buffer offset `off` in `color`, if visible.
    fn paint(self: *const Layout, off: usize, color: []const u8) !void {
        if (off >= self.content.len) return;
        const ch = self.content[off];
        if (ch < 32 or ch > 126) return;
        const li = topRight.findLineForPos(self.vlines, self.vlines.len, off, self.content.len);
        if (li < self.editor.scroll_offset) return;
        const rel = li - self.editor.scroll_offset;
        if (self.editor.viewport_rows > 0 and rel >= self.editor.viewport_rows) return;
        const vl = self.vlines[li];
        // Undrawn indentation, or a hidden wrap space: nothing on screen.
        if (off < vl.start_offset + vl.indent_chars or off >= vl.start_offset + vl.visible_len) return;
        const col = topRight.computeScreenCol(vl, off - vl.start_offset, self.editor.config.right_col, self.content);
        const row = self.body_start + @as(u16, @intCast(rel));
        try self.screen.write("\x1b7"); // Save cursor
        try self.screen.moveTo(row, col);
        try self.screen.write(color);
        try self.screen.write(&[_]u8{ch});
        try self.screen.write(COLOR_RESET);
        try self.screen.write("\x1b8"); // Restore cursor
    }
};

/// Apply vv mode colouring after the normal editor render: structural
/// delimiters of valid lines by type, and every invalid line in red.
pub fn applyDelimiterColors(screen: *Screen, editor: *const TextEditor, tree: *Node, body_start: u16) !void {
    var vlines: [256]VisualLine = undefined;
    const n = editor.visualLines(&vlines);
    const layout = Layout{
        .screen = screen,
        .editor = editor,
        .vlines = vlines[0..n],
        .content = editor.input_buf[0..editor.input_len],
        .body_start = body_start,
    };
    try paintNode(&layout, tree);
}

fn paintNode(layout: *const Layout, node: *Node) !void {
    const content = layout.content;
    switch (node.node_type) {
        .upa => {
            if (node.end_offset > node.start_offset and content[node.end_offset - 1] == ':') {
                try layout.paint(node.end_offset - 1, COLOR_UPA);
            }
        },
        .sentence => {
            try layout.paint(node.start_offset, COLOR_SENTENCE);
            if (node.end_offset > 0) try layout.paint(node.end_offset - 1, COLOR_SENTENCE);
        },
        .connection => {
            try layout.paint(node.start_offset, COLOR_CONNECTION);
            if (node.end_offset > 0) try layout.paint(node.end_offset - 1, COLOR_CONNECTION);
        },
        .invalid => {
            var off = node.start_offset;
            while (off < node.end_offset) : (off += 1) try layout.paint(off, COLOR_INVALID);
        },
        .root => {},
    }
    for (node.children.items) |child| try paintNode(layout, child);
}

/// Auto-fix status for vv mode, e.g. "[vv] 2 invalid, next fix in 4:12 | last
/// fix: line 7", written at the left of `row` (the blank row between the
/// header and the body, so it never covers body text).
pub fn renderStatus(screen: *Screen, row: u16, tracker: *const autofix.Tracker, state: *const GtextState, now_ms: i64) !void {
    var buf: [128]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();
    if (tracker.nextFixInMs(now_ms)) |ms| {
        const secs: u64 = @intCast(@divFloor(ms + 999, 1000));
        w.print("[vv] {d} invalid, next fix in {d}:{d:0>2}", .{ tracker.count, secs / 60, secs % 60 }) catch {};
    } else {
        w.writeAll("[vv] structure ok") catch {};
    }
    if (state.last_fix_line != 0) {
        w.print(" | last fix: line {d}", .{state.last_fix_line}) catch {};
    }
    try screen.write("\x1b7");
    try screen.moveTo(row, 1);
    try screen.clearLine();
    try screen.write(COLOR_STATUS);
    try screen.write(fbs.getWritten());
    try screen.write(COLOR_RESET);
    try screen.write("\x1b8");
}

/// Clear the vv status row (when vv mode is off).
pub fn clearStatus(screen: *Screen, row: u16) !void {
    try screen.write("\x1b7");
    try screen.moveTo(row, 1);
    try screen.clearLine();
    try screen.write("\x1b8");
}
