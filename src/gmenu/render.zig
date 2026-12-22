//! Drawing a menu, in the layout the other screens use: a bold header with
//! `|` at the right column on row 1, lines right-aligned under it, and the
//! shared message line second from the bottom.

const gterminal = @import("gterminal");
const topRight = @import("topRight");
const state = @import("state.zig");
const text = @import("text.zig");

const Screen = gterminal.Screen;
const Menu = state.Menu;

/// Where the menu goes on the current screen.
pub const Layout = struct {
    /// Column of the header's `|`; lines end just before it.
    right_col: u16,
    /// Leftmost column a line may use (same margin as the other screens).
    left_col: u16 = 5,
    /// Row of the first line.
    first_row: u16 = 2,
    /// Lines that fit: from `first_row` down to just above the message line.
    rows: usize,

    pub fn of(screen: *const Screen) Layout {
        const right_col: u16 = if (screen.cols > 15) screen.cols - 10 else 70;
        // The last two rows hold the message line and the hint line.
        return .{ .right_col = right_col, .rows = @max(@as(usize, screen.rows) -| 3, 1) };
    }

    fn width(self: Layout) usize {
        return self.right_col -| self.left_col;
    }
};

/// Draw the whole menu. `message` goes on the shared message line (null
/// clears it). The cursor is shown at the end of an open text field and
/// hidden otherwise.
pub fn draw(screen: *Screen, menu: *const Menu, layout: Layout, message: ?[]const u8) !void {
    try screen.clear();
    _ = try topRight.renderHeaderWithPipe(screen, 1, layout.right_col, menu.header, true);

    var field_row: ?u16 = null;
    var row = layout.first_row;
    var index = menu.top;
    while (index < menu.lines.len and index < menu.top + layout.rows) : (index += 1) {
        const in_field = menu.mode == .field and index == menu.field_line;
        var buf: [512]u8 = undefined;
        const line = if (!in_field)
            text.fit(menu.lines[index], layout.width(), &buf)
        else if (menu.field_len == 0)
            text.fit(menu.placeholder, layout.width(), &buf)
        else
            // Typing happens at the end, so a long field shows its end.
            text.fitTail(menu.field(), layout.width(), &buf);
        const cols: u16 = @intCast(line.cols);
        try screen.moveTo(row, layout.right_col -| cols);
        if (index == menu.highlight and !in_field and !menu.isSeparator(index)) {
            try screen.reverseOn();
            try screen.write(line.text);
            try screen.reverseOff();
        } else {
            try screen.write(line.text);
        }
        if (in_field) field_row = row;
        row += 1;
    }

    try topRight.renderErrorStatus(screen, message);

    if (field_row) |field_line| {
        // Typed text grows to the left; the cursor stays at the right column.
        try screen.moveTo(field_line, layout.right_col);
        try screen.cursorShow();
    } else {
        try screen.cursorHide();
    }
}
