const topRight = @import("topRight");

const Screen = topRight.Screen;

/// Render gentry text at top-right as header (spec line 155).
pub fn render(screen: *Screen, gentry_text: []const u8) !void {
    try screen.moveTo(1, 1);
    try screen.clearLine();

    if (gentry_text.len == 0) return;

    // Right-align the header text
    const text_len: u16 = @intCast(@min(gentry_text.len, screen.cols));
    const start_col: u16 = if (screen.cols > text_len) screen.cols - text_len + 1 else 1;

    try screen.moveTo(1, start_col);
    try screen.boldOn();
    try screen.write(gentry_text[0..text_len]);
    try screen.boldOff();
}
