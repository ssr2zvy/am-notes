const std = @import("std");
const topRight = @import("topRight");

const Screen = topRight.Screen;

const COLOR_STATUS = "\x1b[90m"; // grey, like the vv status
const COLOR_RESET = "\x1b[0m";

/// Write `text` (e.g. "scope: a:/|c|") right-aligned on `row`, ending at
/// `right_col`, cutting it from the left when it does not fit. Leaves the
/// cursor where it was.
pub fn renderBreadcrumb(screen: *Screen, row: u16, right_col: u16, text: []const u8) !void {
    if (text.len == 0 or right_col < 2) return;
    const room: usize = right_col - 1;
    const shown = if (text.len > room) text[text.len - room ..] else text;
    const col: u16 = right_col - @as(u16, @intCast(shown.len)) + 1;
    try screen.write("\x1b7");
    try screen.moveTo(row, col);
    try screen.write(COLOR_STATUS);
    try screen.write(shown);
    try screen.write(COLOR_RESET);
    try screen.write("\x1b8");
}

/// Render the lines from the top level down to the cursor's line, one per
/// row (`::v`). Caller is responsible for switching mode back with Ctrl+G.
pub fn render(screen: *Screen, path: []const []const u8) !void {
    try screen.clear();

    var row: u16 = 1;
    for (path) |part| {
        if (row > screen.rows) break;
        try screen.moveTo(row, 1);
        try screen.clearLine();
        try screen.write(part);
        row += 1;
    }

    // Hint at bottom: "Ctrl+G to return"
    const hint = "Ctrl+G to return";
    if (screen.rows >= 2 and hint.len > 0) {
        const hint_row: u16 = screen.rows;
        const hint_len: u16 = @intCast(@min(hint.len, screen.cols));
        const start_col: u16 = if (screen.cols > hint_len) screen.cols - hint_len + 1 else 1;
        try screen.moveTo(hint_row, start_col);
        try screen.clearLine();
        try screen.write(hint[0..hint_len]);
    }
}
