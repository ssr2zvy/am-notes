const topRight = @import("topRight");

const Screen = topRight.Screen;

/// Render the current command buffer using the overlay system.
/// Positioned at 1 line from the bottom, right-aligned.
pub fn render(screen: *Screen, command_buf: []const u8) !void {
    try topRight.renderOverlay(screen, command_buf, 1);
}

pub fn clear(screen: *Screen) !void {
    try topRight.clearOverlay(screen, 1);
}
