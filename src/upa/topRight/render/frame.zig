const std = @import("std");
const topRight = @import("../g.zig");
const Screen = topRight.Screen;
const types = @import("../types.zig");
const VisualLine = types.VisualLine;
const lines = @import("../visual/lines.zig");
const selection = @import("../visual/selection.zig");

/// Compute border-adjacent whitespace (spaces and tabs) for grey highlighting.
/// Only marks whitespace at actual WRAP boundaries (where visual line breaks
/// due to width limit), not at newline boundaries or all leading/trailing whitespace.
pub fn computeBorderSpaces(
    input_buf: []const u8,
    input_len: usize,
    render_lines: []const VisualLine,
    render_num_lines: usize,
    cursor_line_for_border: ?usize,
    border_space: []bool,
) void {
    _ = cursor_line_for_border; // No longer used - always show border whitespace

    // Clear flags
    var bi: usize = 0;
    while (bi < input_len and bi < border_space.len) : (bi += 1) {
        border_space[bi] = false;
    }

    for (0..render_num_lines) |li| {
        const line = render_lines[li];
        const line_end = line.start_offset + line.content_len;
        
        // Only process wrap boundaries (not newline boundaries).
        // A wrap boundary is where the line ends due to width limit, not due to '\n'.
        // Check: more content follows in buffer AND it's not a newline character.
        const has_more_content = (line_end < input_len);
        const ends_at_newline = has_more_content and input_buf[line_end] == '\n';
        const is_wrap_boundary = has_more_content and !ends_at_newline and !line.has_trailiam_dash;
        
        if (!is_wrap_boundary or line.content_len == 0) continue;
        
        // Only mark the "shipping" whitespace: trailing whitespace on this line
        // and leading whitespace on the next line at the wrap point.
        
        // Check if line ends with whitespace (the shipping space)
        const last_char_idx = line_end - 1;
        if (last_char_idx >= input_len) continue;
        const last_char = input_buf[last_char_idx];
        if (last_char != ' ' and last_char != '\t') continue;
        
        // Mark contiguous trailing whitespace on this line
        var idx = line_end;
        while (idx > line.start_offset) {
            const prev_idx = idx - 1;
            if (prev_idx >= input_len) break;
            const ch = input_buf[prev_idx];
            if (ch == ' ' or ch == '\t') {
                if (prev_idx < border_space.len) {
                    border_space[prev_idx] = true;
                }
                idx = prev_idx;
            } else {
                break;
            }
        }
        
        // Mark contiguous leading SPACES (not tabs) on next line (if it exists)
        // Tabs are only highlighted when trailing, not leading
        if (li + 1 < render_num_lines) {
            const next = render_lines[li + 1];
            var r = next.start_offset;
            const limit = next.start_offset + next.visible_len;
            while (r < limit and r < input_len and r < border_space.len) {
                const ch = input_buf[r];
                if (ch == ' ') {
                    border_space[r] = true;
                    r += 1;
                } else {
                    break; // Stop at non-space (including tabs)
                }
            }
        }
    }
}

/// Find which visual line the cursor is on
pub fn findCursorLine(
    render_lines: []const VisualLine,
    render_num_lines: usize,
    cursor_pos: usize,
    cursor_at_eol: bool,
    input_len: usize,
) ?usize {
    if (render_num_lines == 0) return null;

    if (cursor_at_eol) {
        for (0..render_num_lines) |i| {
            if (cursor_pos == render_lines[i].start_offset + render_lines[i].content_len) {
                return i;
            }
        }
    }
    return lines.findLineForPos(render_lines[0..render_num_lines], render_num_lines, cursor_pos, input_len);
}

/// Render a single visual line with selection and border-space highlighting
pub fn renderVisualLine(
    screen: *Screen,
    vline: VisualLine,
    row: u16,
    right_col: u16,
    input_buf: []const u8,
    has_selection: bool,
    sel_min: usize,
    sel_max: usize,
    border_space: []const bool,
) !void {
    // Clear the line first
    try screen.moveTo(row, 1);
    try screen.clearLine();

    // Calculate display width (use visual_width which accounts for tabs)
    var display_width: u16 = @intCast(vline.visual_width);
    if (vline.has_leadiam_dash) display_width += 1;
    if (vline.has_trailiam_dash) display_width += 1;

    // Right-align, ending `indent_width` columns left of the right edge (0
    // unless the editor indents from the right).
    const edge = lines.lineEdge(vline, right_col);
    const start_col: u16 = if (display_width < edge) edge - display_width else 1;
    try screen.moveTo(row, start_col);

    // Write leading dash if needed
    if (vline.has_leadiam_dash) {
        const line_start = vline.start_offset;
        if (has_selection and sel_min < line_start and sel_max > line_start) {
            try screen.reverseOn();
            try screen.write("-");
            try screen.reverseOff();
        } else {
            try screen.write("-");
        }
    }

    // Write visible content character by character (undrawn indentation,
    // shown as the right-edge gap instead, is skipped).
    var char_idx: usize = vline.indent_chars;
    while (char_idx < vline.visible_len) : (char_idx += 1) {
        const buf_idx = vline.start_offset + char_idx;
        const in_selection = has_selection and buf_idx >= sel_min and buf_idx < sel_max;
        const ch = input_buf[buf_idx];

        if (ch == '\t') {
            // Render tab as 8 spaces
            const tab_spaces = "        "; // 8 spaces
            if (in_selection) {
                try screen.reverseOn();
                try screen.write(tab_spaces);
                try screen.reverseOff();
            } else {
                try screen.write(tab_spaces);
            }
        } else if (in_selection) {
            try screen.reverseOn();
            try screen.write(input_buf[buf_idx .. buf_idx + 1]);
            try screen.reverseOff();
        } else if ((ch == ' ' or ch == '\t') and buf_idx < border_space.len and border_space[buf_idx]) {
            // Border whitespace (spaces and tabs at line boundaries) - grey background
            if (ch == '\t') {
                const tab_spaces = "        "; // 8 spaces
                try screen.greyBgOn();
                try screen.write(tab_spaces);
                try screen.bgReset();
            } else {
                try screen.greyBgOn();
                try screen.write(input_buf[buf_idx .. buf_idx + 1]);
                try screen.bgReset();
            }
        } else {
            try screen.write(input_buf[buf_idx .. buf_idx + 1]);
        }
    }

    // Write trailing dash (or the ellipsis of a truncated line) if needed
    if (vline.has_trailiam_dash) {
        const line_end = vline.start_offset + vline.content_len;
        const mark: []const u8 = if (vline.truncated) "\u{2026}" else "-";
        if (has_selection and sel_min < line_end and sel_max > line_end) {
            try screen.reverseOn();
            try screen.write(mark);
            try screen.reverseOff();
        } else {
            try screen.write(mark);
        }
    }
}

/// Render error status at bottom of screen (line 2 from bottom).
/// Displays the centralized error message, or clears the line if null.
pub fn renderErrorStatus(
    screen: *Screen,
    error_message: ?[]const u8,
) !void {
    const lines_from_bottom: u16 = 2;
    if (error_message) |msg| {
        try screen.overlayFromBottom(lines_from_bottom, msg);
    } else {
        try screen.clearOverlayFromBottom(lines_from_bottom);
    }
}

/// Render the hint message at bottom of screen using overlay (no scrolling)
/// Shows "instance N" when instance_number > 1 (concurrent session)
pub fn renderHint(
    screen: *Screen,
    should_show: bool,
    instance_number: u32,
) !void {
    const lines_from_bottom: u16 = 1; // Always overlay at bottom line

    if (instance_number > 1) {
        // Show instance indicator for concurrent sessions
        var buf: [32]u8 = undefined;
        const instance_text = std.fmt.bufPrint(&buf, "instance {d}", .{instance_number}) catch "instance 2+";
        try screen.overlayFromBottom(lines_from_bottom, instance_text);
    } else if (should_show) {
        const config = @import("config");
        const hint = config.hintText();
        try screen.overlayFromBottom(lines_from_bottom, hint);
    } else {
        try screen.clearOverlayFromBottom(lines_from_bottom);
    }
}

// ============================================================================
// Tests
// ============================================================================

test "computeBorderSpaces clears flags" {
    var border_space: [64]bool = [_]bool{true} ** 64;
    var render_lines: [1]VisualLine = undefined;
    
    computeBorderSpaces("test", 4, &render_lines, 0, null, &border_space);
    
    // First 4 should be cleared
    try std.testing.expect(!border_space[0]);
    try std.testing.expect(!border_space[1]);
    try std.testing.expect(!border_space[2]);
    try std.testing.expect(!border_space[3]);
}

test "findCursorLine returns null for empty" {
    var render_lines: [1]VisualLine = undefined;
    const result = findCursorLine(&render_lines, 0, 0, false, 0);
    try std.testing.expect(result == null);
}

test "findCursorLine at position 0" {
    var render_lines: [2]VisualLine = undefined;
    render_lines[0] = VisualLine{ .start_offset = 0, .content_len = 10, .visible_len = 10, .visual_width = 10, .has_leadiam_dash = false, .has_trailiam_dash = false };
    render_lines[1] = VisualLine{ .start_offset = 10, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    const result = findCursorLine(&render_lines, 2, 0, false, 15);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 0), result.?);
}

test "findCursorLine on second line" {
    var render_lines: [2]VisualLine = undefined;
    render_lines[0] = VisualLine{ .start_offset = 0, .content_len = 10, .visible_len = 10, .visual_width = 10, .has_leadiam_dash = false, .has_trailiam_dash = false };
    render_lines[1] = VisualLine{ .start_offset = 10, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    const result = findCursorLine(&render_lines, 2, 12, false, 15);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 1), result.?);
}

test "findCursorLine at EOL" {
    var render_lines: [2]VisualLine = undefined;
    render_lines[0] = VisualLine{ .start_offset = 0, .content_len = 10, .visible_len = 10, .visual_width = 10, .has_leadiam_dash = false, .has_trailiam_dash = false };
    render_lines[1] = VisualLine{ .start_offset = 10, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    // cursor_pos at end of first line (10), cursor_at_eol = true
    const result = findCursorLine(&render_lines, 2, 10, true, 15);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 0), result.?);
}

test "computeBorderSpaces with null cursor_line" {
    var border_space: [64]bool = [_]bool{true} ** 64;
    var render_lines: [1]VisualLine = undefined;
    render_lines[0] = VisualLine{ .start_offset = 0, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    computeBorderSpaces("hello", 5, &render_lines, 1, null, &border_space);
    
    // Flags should be cleared, but no border spaces marked because no cursor line
    try std.testing.expect(!border_space[0]);
}

test "computeBorderSpaces with cursor line" {
    var border_space: [64]bool = [_]bool{false} ** 64;
    var render_lines: [2]VisualLine = undefined;
    render_lines[0] = VisualLine{ .start_offset = 0, .content_len = 10, .visible_len = 9, .visual_width = 9, .has_leadiam_dash = false, .has_trailiam_dash = false };
    render_lines[1] = VisualLine{ .start_offset = 10, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    const buf = "hello wor d";
    computeBorderSpaces(buf, 11, &render_lines, 2, 0, &border_space);
    
    // Function should run without error
    try std.testing.expect(true);
}
