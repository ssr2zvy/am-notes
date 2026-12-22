//! A node shown read-only: the entry's title in the header, then the lines
//! leading to the node and the node's own lines, laid out as the editor
//! lays out a body. The arrow keys move the cursor; every other key is
//! ignored except Ctrl+G, which closes. Nothing is written: no `::`
//! commands, no repair, no save, no events.

const root = @import("root");
const gterminal = @import("gterminal");
const topRight = @import("topRight");
const am_errors = @import("errors");
const session = @import("session");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;
const Key = gterminal.Key;
const TextEditor = topRight.TextEditor;

/// Largest excerpt shown (an excerpt is part of a body, which is no longer).
const content_max = 65536;

/// Show `excerpt` (gtext lines) under the header `title` until Ctrl+G.
pub fn viewNode(screen: *Screen, term: *Terminal, title: []const u8, excerpt: []const u8) !void {
    var buf: [content_max]u8 = undefined;
    // The editor's own margins and layout, so the lines look as they do there.
    const right_col: u16 = if (screen.cols > 15) screen.cols - 10 else 70;
    var editor = TextEditor.init(screen, .{
        .right_col = right_col,
        .left_col = 5,
        .indent_from_right = true,
        .tabs_from_spaces = false,
    }, &buf);
    editor.setText(excerpt);
    editor.setCursorPos(0);

    try draw(screen, &editor, right_col, title);
    while (true) {
        if (root.checkResizeRequested()) {
            screen.refreshSize();
            editor.resetRenderState();
            try draw(screen, &editor, right_col, title);
        }
        const key = (try term.readKeyEx()) orelse continue;
        // Proves this session is alive, as every other screen does per key.
        session.updateHeartbeat();
        if (key == 0x07) return;
        if (key == Key.UP or key == Key.DOWN or key == Key.LEFT or key == Key.RIGHT) {
            _ = editor.handleKey(key);
            try draw(screen, &editor, right_col, title);
        }
    }
}

fn draw(screen: *Screen, editor: *TextEditor, right_col: u16, title: []const u8) !void {
    try screen.clear();
    const header_rows = try topRight.renderHeaderWithPipe(screen, 1, right_col, title, true);
    // One empty row between the header and the lines, as in the editor.
    const body_start: u16 = 1 + header_rows + 1;
    editor.setViewportRows(if (screen.rows > body_start) screen.rows - body_start else 10);
    _ = try editor.render(body_start);
    try topRight.renderErrorStatus(screen, am_errors.getMessage());
    try screen.flush();
}
