const std = @import("std");
const topRight = @import("topRight");

const Screen = topRight.Screen;

/// Render a brief error message in the top-right corner.
pub fn render(screen: *Screen, message: []const u8) !void {
    if (message.len == 0) return;
    const msg_len: u16 = @intCast(@min(message.len, screen.cols));
    const col: u16 = if (screen.cols > msg_len) screen.cols - msg_len + 1 else 1;
    try screen.moveTo(1, col);
    try screen.clearLine();
    try screen.write(message[0..msg_len]);
}

/// Clear the top-right error area.
pub fn clear(screen: *Screen) !void {
    try screen.moveTo(1, 1);
    try screen.clearLine();
}
