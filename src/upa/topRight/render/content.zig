const std = @import("std");

/// A single help menu item with title and description
pub const HelpItem = struct {
    title: []const u8,
    desc: []const u8,
    /// If true, desc is a format string expecting prompt to be appended
    append_prompt: bool = false,
};

/// Help items for begin text (gstage) /g menu
pub const GSTAGE_HELP_ITEMS = [_]HelpItem{
    .{ .title = "Begin text", .desc = "Quick entry screen. Press Enter to save and open detailed text." },
    .{ .title = "Text entry", .desc = "Type or paste to insert text at cursor." },
    .{ .title = "Navigation", .desc = "Arrow keys move cursor. Shift+Arrow moves by word." },
    .{ .title = "Select text", .desc = "Alt+K to start selection, navigate, Alt+K again to complete." },
    .{ .title = "Copy/Paste/Cut", .desc = "Ctrl+C copies, Ctrl+V pastes, Ctrl+X cuts." },
    .{ .title = "Undo/Redo", .desc = "Ctrl+Z undoes, Ctrl+Y redoes." },
    .{ .title = "Clear", .desc = "Alt+G clears the current text entry." },
    .{ .title = "Prefixes", .desc = "Type /gprefix and Enter to view/manage title prefixes." },
    .{ .title = "Exit", .desc = "Ctrl+G returns to the entry menu. From help, returns to ", .append_prompt = true },
};

/// Help items for detailed text (gtext) /g menu
pub const GTEXT_HELP_ITEMS = [_]HelpItem{
    .{ .title = "Detailed text", .desc = "Lines: topic (upa) name:, [sentence], |connection|. No empty names." },
    .{ .title = "Enter", .desc = "Opens next line when complete: topic :, sentence ], link |." },
    .{ .title = "Levels", .desc = "Deeper levels sit further left. Left/Right on an empty line." },
    .{ .title = "Join lines", .desc = "Backspace at a line's first char or Delete at its end joins lines." },
    .{ .title = "Auto-fix", .desc = "Invalid lines self-fix after 5 idle minutes. ::vv shows them." },
    .{ .title = "Navigation", .desc = "Arrow keys move cursor. Shift+Arrow moves by word." },
    .{ .title = "Select text", .desc = "Alt+K to start selection, navigate, Alt+K again to complete." },
    .{ .title = "Copy/Paste/Cut", .desc = "Ctrl+C, Ctrl+V, Ctrl+X. Pasted lines move to the cursor's level." },
    .{ .title = "Undo/Redo", .desc = "Ctrl+Z undoes, Ctrl+Y redoes." },
    .{ .title = "Fold", .desc = "::no collapses (block mark at right), ::ni expands, ::nn shortens." },
    .{ .title = "Scope", .desc = "::gi shows only the topic at the cursor, ::go goes back out." },
    .{ .title = "More commands", .desc = "::v path to the line, ::vv structure colours, ::gg delete block." },
    .{ .title = "Nodepad", .desc = "::np adds the cursor's node path to the nodepad (am upaupa nodepad)." },
    .{ .title = "Exit", .desc = "Ctrl+G quits am." },
};

// ============================================================================
// Tests
// ============================================================================

test "HelpItem struct size" {
    try std.testing.expect(@sizeOf(HelpItem) > 0);
}

test "GSTAGE_HELP_ITEMS has items" {
    try std.testing.expect(GSTAGE_HELP_ITEMS.len > 0);
}

test "GTEXT_HELP_ITEMS has items" {
    try std.testing.expect(GTEXT_HELP_ITEMS.len > 0);
}
