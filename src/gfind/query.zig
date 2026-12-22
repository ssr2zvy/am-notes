//! The `find|` page: the search string is typed on one line, as on the title
//! page, and Enter starts the search (see `search.zig`). While it runs the
//! page stays, the message line says `embedding…` or `searching…`, and keys
//! other than Ctrl+G are ignored. Ctrl+G during a search goes back to
//! typing, the text kept (the search still runs to the end and is
//! recorded); Ctrl+G while typing leaves the page. A failed search leaves
//! the text as it was and says why on the message line.

const std = @import("std");
const root = @import("root");
const gterminal = @import("gterminal");
const topRight = @import("topRight");
const am_errors = @import("errors");
const session = @import("session");
const search = @import("search.zig");
const labels = @import("labels.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;
const TextEditor = topRight.TextEditor;

/// Longest search string (the title page's limit).
pub const QUERY_MAX = 4096;

pub const Outcome = union(enum) {
    /// Ctrl+G while typing.
    back,
    /// The search this page started finished: its id in the find log.
    found: i64,
};

/// Show `find|` until a search started here finishes or Ctrl+G leaves.
pub fn run(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, scope: search.Scope) !Outcome {
    var input_buf: [QUERY_MAX]u8 = undefined;
    const right_col: u16 = if (screen.cols > 15) screen.cols - 10 else 70;
    var editor = TextEditor.init(screen, .{ .right_col = right_col, .left_col = 5 }, &input_buf);

    var page = Page{ .screen = screen, .editor = &editor, .right_col = right_col };
    try page.draw();

    while (true) {
        if (root.checkResizeRequested()) {
            screen.refreshSize();
            editor.resetRenderState();
            try page.draw();
        }
        const key = try term.readKeyEx();

        // The key read waits a tenth of a second at most, so a running
        // search is looked at about ten times a second.
        if (page.waiting) {
            switch (try search.poll(allocator)) {
                .embedding => try page.show(labels.EMBEDDING),
                .searching => try page.show(labels.SEARCHING),
                .done => |find_id| return .{ .found = find_id },
                .failed => |why| {
                    page.waiting = false;
                    try page.show(why);
                },
                .idle => {
                    page.waiting = false;
                    try page.show(null);
                },
            }
        }

        const pressed = key orelse continue;
        // Proves this session is alive, as every other screen does per key.
        session.updateHeartbeat();

        if (pressed == 0x07) {
            if (!page.waiting) return .back;
            // Back to typing; the search goes on unwatched.
            page.waiting = false;
            try page.show(null);
            continue;
        }
        if (page.waiting) continue;

        if (pressed == '\r' or pressed == '\n') {
            if (search.busy(allocator)) {
                try page.show(labels.WAIT);
                continue;
            }
            search.start(allocator, editor.getText(), scope) catch {
                try page.show(labels.SEARCH_NOT_STARTED);
                continue;
            };
            page.waiting = true;
            try page.show(labels.SEARCHING);
            continue;
        }

        // Everything else edits the line; a message lasts until the next key.
        page.message = null;
        _ = editor.handleKey(pressed);
        try page.draw();
    }
}

const Page = struct {
    screen: *Screen,
    editor: *TextEditor,
    right_col: u16,
    /// A search started here is running and watched.
    waiting: bool = false,
    /// On the message line; null leaves it to general errors.
    message: ?[]const u8 = null,

    /// Put `message` on the message line, redrawing only when it changed.
    fn show(self: *Page, message: ?[]const u8) !void {
        const same = if (self.message) |old| (if (message) |new| std.mem.eql(u8, old, new) else false) else message == null;
        if (same) return;
        self.message = message;
        try self.draw();
    }

    fn draw(self: *Page) !void {
        try self.screen.clear();
        _ = try topRight.renderHeaderWithPipe(self.screen, 1, self.right_col, labels.FIND_HEADER, true);
        _ = try self.editor.render(2);
        try topRight.renderErrorStatus(self.screen, self.message orelse am_errors.getMessage());
        try self.screen.flush();
    }
};
