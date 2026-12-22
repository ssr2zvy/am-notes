const std = @import("std");
const topRight = @import("../g.zig");
const content = @import("content.zig");
const Screen = topRight.Screen;

/// Render a single right-aligned text line at the given row using the common right_col
pub fn renderRightAlignedLine(screen: *Screen, row: u16, right_col: u16, text: []const u8) !void {
    const len: u16 = @intCast(text.len);
    const start_col: u16 = if (len < right_col) right_col - len + 1 else 1;
    try screen.moveTo(row, start_col);
    try screen.write(text);
}

/// Render a header that may wrap across multiple lines, with "|" at the end of each line.
/// The "|" aligns with right_col (the rightmost position of body text).
/// Returns the number of rows used.
pub fn renderHeaderWithPipe(screen: *Screen, start_row: u16, right_col: u16, text: []const u8, bold: bool) !u16 {
    if (text.len == 0) {
        // Empty header - just render "|"
        try screen.moveTo(start_row, 1);
        try screen.clearLine();
        if (bold) try screen.boldOn();
        try screen.moveTo(start_row, right_col);
        try screen.write("|");
        if (bold) try screen.boldOff();
        return 1;
    }

    // Calculate available width: same as body text width minus 1 for the "|"
    // Body uses right_col - left_col where left_col = 5
    const left_col: u16 = 5;
    const body_width: u16 = if (right_col > left_col) right_col - left_col else 40;
    const line_width: usize = if (body_width > 1) body_width - 1 else 39; // -1 for "|"
    
    var row = start_row;
    var offset: usize = 0;
    
    while (offset < text.len) {
        // Find how much text fits on this line
        const remaining = text.len - offset;
        const chunk_len = @min(remaining, line_width);
        const chunk = text[offset..offset + chunk_len];
        
        // Clear and position
        try screen.moveTo(row, 1);
        try screen.clearLine();
        
        if (bold) try screen.boldOn();
        
        // Position so that "|" lands at right_col
        // chunk goes from (right_col - chunk_len) to (right_col - 1), then "|" at right_col
        const chunk_len_u16: u16 = @intCast(chunk_len);
        const start_col: u16 = if (chunk_len_u16 < right_col) right_col - chunk_len_u16 else 1;
        
        try screen.moveTo(row, start_col);
        try screen.write(chunk);
        try screen.write("|");
        
        if (bold) try screen.boldOff();
        
        offset += chunk_len;
        row += 1;
    }
    
    return row - start_row;
}

/// Render the /g help menu, right-aligned to right_col and using the current prompt string
/// Uses GSTAGE_HELP_ITEMS for begin text, GTEXT_HELP_ITEMS for detailed text.
pub fn renderHelpMenu(screen: *Screen, right_col: u16, prompt: []const u8) !void {
    // Clear the top prompt row so only the help content is visible
    try screen.moveTo(1, 1);
    try screen.clearLine();

    // Select help items based on screen (gtext prompt means detailed text)
    const is_gtext = std.mem.eql(u8, prompt, "gtext");
    const items: []const content.HelpItem = if (is_gtext) &content.GTEXT_HELP_ITEMS else &content.GSTAGE_HELP_ITEMS;

    var row: u16 = 2;
    for (items) |item| {
        // Title
        try screen.moveTo(row, 1);
        try screen.clearLine();
        try renderRightAlignedLine(screen, row, right_col, item.title);
        row += 1;

        // Description
        try screen.moveTo(row, 1);
        try screen.clearLine();
        if (item.append_prompt) {
            var buf: [256]u8 = undefined;
            const written = try std.fmt.bufPrint(&buf, "{s}{s}", .{ item.desc, prompt });
            try renderRightAlignedLine(screen, row, right_col, written);
        } else {
            try renderRightAlignedLine(screen, row, right_col, item.desc);
        }
        row += 1;

        // Spacer
        try screen.moveTo(row, 1);
        try screen.clearLine();
        row += 1;
    }
}

// ============================================================================
// Tests
// ============================================================================

test "renderRightAlignedLine function exists" {
    const info = @typeInfo(@TypeOf(renderRightAlignedLine));
    try std.testing.expect(info == .Fn);
}

test "renderHelpMenu function exists" {
    const info = @typeInfo(@TypeOf(renderHelpMenu));
    try std.testing.expect(info == .Fn);
}
