const std = @import("std");
const gterminal = @import("gterminal");
const types = @import("types.zig");
const editor = @import("input/editor.zig");
const render_helpers = @import("render/helpers.zig");
const render_frame = @import("render/frame.zig");
const diff = @import("diff.zig");
const track = @import("track.zig");
const overlay = @import("render/overlay.zig");
const lines = @import("visual/lines.zig");

// Re-exports from gterminal
pub const Screen = gterminal.Screen;
pub const Key = gterminal.Key;
pub const VisualLine = types.VisualLine;
pub const SelectionRange = types.SelectionRange;
pub const HandleResult = types.HandleResult;
pub const TextEditorConfig = types.TextEditorConfig;
pub const RenderLineOptions = types.RenderLineOptions;
pub const TextEditor = editor.TextEditor;
pub const renderHelpMenu = render_helpers.renderHelpMenu;
pub const renderHeaderWithPipe = render_helpers.renderHeaderWithPipe;
pub const renderHint = render_frame.renderHint;
pub const renderErrorStatus = render_frame.renderErrorStatus;
pub const computeDiff = diff.computeDiff;
pub const TextTracker = track.TextTracker;
pub const renderOverlay = overlay.renderOverlay;
pub const clearOverlay = overlay.clearOverlay;
pub const renderRightAlignedLine = render_helpers.renderRightAlignedLine;

// Visual layout, for overlays that must match the editor's columns (gtext vv)
// and for folding (`TextEditor.layout`).
pub const LayoutOptions = lines.LayoutOptions;
pub const LayoutRange = lines.Range;
pub const findLineForPos = lines.findLineForPos;
pub const getPosInLine = lines.getPosInLine;
pub const computeScreenCol = lines.computeScreenCol;
pub const lineEdge = lines.lineEdge;

/// Render a line of text with options
pub fn renderLine(screen: *Screen, right_col: u16, text: []const u8, options: RenderLineOptions) !void {
    const row = options.from_top orelse 1;
    try screen.moveTo(row, 1);
    try screen.clearLine();
    if (options.bold) try screen.boldOn();
    try renderRightAlignedLine(screen, row, right_col, text);
    if (options.bold) try screen.boldOff();
}

test "re-exports" {
    try std.testing.expect(@typeInfo(TextEditorConfig) == .Struct);
    try std.testing.expect(@typeInfo(HandleResult) == .Enum);
}
