const topRight = @import("../g.zig");

const Screen = topRight.Screen;

/// Render a single-line overlay `text` at `lines_from_bottom` from the bottom.
/// Thin wrapper around gterminal's Screen.overlayFromBottom.
pub fn renderOverlay(screen: *Screen, text: []const u8, lines_from_bottom: u16) !void {
    try screen.overlayFromBottom(lines_from_bottom, text);
}

pub fn clearOverlay(screen: *Screen, lines_from_bottom: u16) !void {
    try screen.clearOverlayFromBottom(lines_from_bottom);
}
