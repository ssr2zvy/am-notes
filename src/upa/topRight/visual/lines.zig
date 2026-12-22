const std = @import("std");
const types = @import("../types.zig");
const chars = @import("../utils/chars.zig");
const VisualLine = types.VisualLine;
const isLetter = chars.isLetter;

const TAB_WIDTH: usize = 8;

/// Compute the visual width of a buffer range (tabs count as 8 columns)
fn computeVisualWidth(buf: []const u8, start: usize, len: usize) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (start + i < buf.len and buf[start + i] == '\t') {
            width += TAB_WIDTH;
        } else {
            width += 1;
        }
    }
    return width;
}

/// Find how many buffer characters fit in a given visual width
/// Returns (buffer_chars, visual_width_used)
fn fitToVisualWidth(buf: []const u8, start: usize, max_chars: usize, max_visual: usize) struct { chars: usize, visual: usize } {
    var chars_used: usize = 0;
    var visual_used: usize = 0;
    while (chars_used < max_chars) : (chars_used += 1) {
        const ch_width: usize = if (start + chars_used < buf.len and buf[start + chars_used] == '\t') TAB_WIDTH else 1;
        if (visual_used + ch_width > max_visual) break;
        visual_used += ch_width;
    }
    return .{ .chars = chars_used, .visual = visual_used };
}

/// Build array of all visual lines from buffer content.
/// Newlines ('\n') are treated as hard line breaks: wrapping never crosses
/// a '\n', and each logical line is wrapped independently into visual lines.
/// Returns the number of lines written to `lines` array.
pub fn buildVisualLines(input_buf: []const u8, input_len: usize, line_width: u16, lines: []VisualLine) usize {
    return buildVisualLinesEx(input_buf, input_len, line_width, false, lines);
}

/// Byte range [start, end) of the buffer.
pub const Range = struct { start: usize, end: usize };

/// Parts of the buffer to leave out of the layout, for folded views.
pub const LayoutOptions = struct {
    /// Byte ranges that are not laid out at all, sorted by start and not
    /// overlapping. A range ends on a line boundary (a '\n' or the buffer
    /// end) and starts at a line start, or at the '\n' that ends a line (the
    /// lines after it then fold onto that line).
    hidden: []const Range = &.{},
    /// Starts of logical lines shown as their first visual piece only; when
    /// more of the line follows, that piece is marked `truncated`.
    truncated: []const usize = &.{},
};

/// `buildVisualLines`, optionally laying out leading indentation as distance
/// from the right edge: each logical line's leading tabs/spaces are not drawn
/// (`indent_chars`) and their width is kept free on the right of every piece
/// of that line (`indent_width`). Trailing-tab handling is off in that mode.
pub fn buildVisualLinesEx(input_buf: []const u8, input_len: usize, line_width: u16, indent_from_right: bool, lines: []VisualLine) usize {
    return buildVisualLinesOpts(input_buf, input_len, line_width, indent_from_right, .{}, lines);
}

/// `buildVisualLinesEx` with parts of the buffer hidden or truncated (see
/// `LayoutOptions`).
pub fn buildVisualLinesOpts(
    input_buf: []const u8,
    input_len: usize,
    line_width: u16,
    indent_from_right: bool,
    opts: LayoutOptions,
    lines: []VisualLine,
) usize {
    if (input_len == 0) {
        lines[0] = VisualLine{
            .start_offset = 0,
            .content_len = 0,
            .visible_len = 0,
            .visual_width = 0,
            .has_leadiam_dash = false,
            .has_trailiam_dash = false,
        };
        return 1;
    }

    const lw: usize = @intCast(line_width);
    var offset: usize = 0;
    var line_num: usize = 0;
    var prev_dash: bool = false;
    // Right-edge gap of the logical line being laid out (indent_from_right).
    var cur_indent_width: usize = 0;
    // Next hidden range not yet reached.
    var hidden_idx: usize = 0;

    while (offset < input_len and line_num < lines.len) {
        // Skip a hidden range that starts here (or one already passed).
        if (hidden_idx < opts.hidden.len and opts.hidden[hidden_idx].start <= offset) {
            const r = opts.hidden[hidden_idx];
            hidden_idx += 1;
            if (r.end > offset) {
                offset = @min(r.end, input_len);
                prev_dash = false;
                cur_indent_width = 0;
            }
            continue;
        }

        // Handle newlines: each newline ends a logical line. If followed by another
        // newline (empty line) or end-of-buffer, we need an empty visual line.
        if (input_buf[offset] == '\n') {
            // Check if this newline is followed by another newline or end-of-buffer.
            // If so, create an empty visual line for the cursor to sit on.
            const next_offset = offset + 1;
            if (next_offset >= input_len or input_buf[next_offset] == '\n') {
                lines[line_num] = VisualLine{
                    .start_offset = next_offset,
                    .content_len = 0,
                    .visible_len = 0,
                    .visual_width = 0,
                    .has_leadiam_dash = false,
                    .has_trailiam_dash = false,
                };
                line_num += 1;
            }
            offset += 1;
            prev_dash = false;
            cur_indent_width = 0;
            continue;
        }

        // Find end of the current logical segment (up to next '\n' or end).
        var seg_end = offset;
        while (seg_end < input_len and input_buf[seg_end] != '\n') : (seg_end += 1) {}
        const remainiam_in_segment = seg_end - offset;
        if (remainiam_in_segment == 0) {
            // Should not happen because we skip '\n' above, but guard anyway.
            offset = seg_end;
            prev_dash = false;
            continue;
        }

        const first_piece = offset == 0 or input_buf[offset - 1] == '\n';
        const truncate = first_piece and std.mem.indexOfScalar(usize, opts.truncated, offset) != null;

        // Leading indentation of a logical line (indent_from_right): measured
        // on its first piece, not drawn, and kept as a right-edge gap on
        // every piece of the line.
        var indent_chars: usize = 0;
        if (indent_from_right and first_piece) {
            var w: usize = 0;
            while (offset + indent_chars < seg_end and
                (input_buf[offset + indent_chars] == '\t' or input_buf[offset + indent_chars] == ' ')) : (indent_chars += 1)
            {
                w += if (input_buf[offset + indent_chars] == '\t') TAB_WIDTH else 1;
            }
            cur_indent_width = w;
        }
        
        // Check if this logical segment has trailing tabs.
        // Count trailing tabs at end of segment (not in indent_from_right mode).
        var trailiam_tab_count: usize = 0;
        var check_idx = seg_end;
        while (!indent_from_right and check_idx > offset and input_buf[check_idx - 1] == '\t') {
            trailiam_tab_count += 1;
            check_idx -= 1;
        }
        const segment_trailiam_tab_width: usize = trailiam_tab_count * TAB_WIDTH;
        
        const needs_lead = prev_dash;
        const full_avail: usize = if (needs_lead) lw - 1 else lw;
        const gap: usize = if (indent_from_right) cur_indent_width else 0;
        const base_avail: usize = if (gap < full_avail) full_avail - gap else 1;
        
        // When there are trailing tabs, ALWAYS reserve space for them.
        // This ensures wrapping happens at the right point (text + tab = line width),
        // not 8 characters later (when text alone fills the line).
        const avail_text: usize = if (segment_trailiam_tab_width > 0 and segment_trailiam_tab_width < base_avail)
            base_avail - segment_trailiam_tab_width  // Reserve space for tab indent
        else if (segment_trailiam_tab_width >= base_avail)
            1  // Edge case: tabs wider than available space
        else
            base_avail;  // No trailing tabs, use full width
        // A truncated line keeps one cell for its ellipsis.
        const avail: usize = if (truncate and avail_text > 1) avail_text - 1 else avail_text;
        
        // Use visual width to determine how many buffer chars fit (after the
        // undrawn indentation, if any).
        const fit = fitToVisualWidth(input_buf, offset + indent_chars, remainiam_in_segment - indent_chars, avail);
        var content_len = indent_chars + fit.chars;
        var visual_width = fit.visual;
        if (content_len == 0) {
            // A character wider than the space left (a tab in a narrow gap):
            // take it anyway so layout always advances.
            content_len = 1;
            visual_width = computeVisualWidth(input_buf, offset, 1);
        }

        // Check for trailing dash (mid-word break) within this logical line.
        // Only if this isn't the last chunk of the segment AND we're breaking
        // between two letters.
        var needs_trail = false;
        if (content_len < remainiam_in_segment and content_len > 0) {
            const last_idx = offset + content_len - 1;
            const next_idx = offset + content_len;

            // Only consider a dash if:
            // 1. The character BEFORE the break is a letter
            // 2. The character AFTER the break is a letter
            // 3. There is no space at or near the break point that should act as a word boundary
            // Note: tabs are not letters, so they act as word boundaries

            // Check if there are any spaces/tabs at the end of the current chunk
            // If so, the break is at a word boundary, not mid-word
            var has_trailiam_space = false;
            var check_pos = content_len;
            while (check_pos > 0) {
                const ch = input_buf[offset + check_pos - 1];
                if (ch == ' ' or ch == '\t') {
                    has_trailiam_space = true;
                    break;
                } else if (isLetter(ch)) {
                    break; // Found a letter, stop checking
                }
                check_pos -= 1;
            }

            if (!has_trailiam_space and isLetter(input_buf[last_idx]) and isLetter(input_buf[next_idx])) {
                // Need to fit one less char to make room for dash
                if (content_len > 1) {
                    content_len -= 1;
                    // Re-check with the new boundary
                    const new_last_idx = offset + content_len - 1;
                    const new_next_idx = offset + content_len;
                    // Only add dash if the NEW boundary is still mid-word (both letters, no space)
                    if (isLetter(input_buf[new_last_idx]) and isLetter(input_buf[new_next_idx])) {
                        needs_trail = true;
                    }
                } else {
                    needs_trail = true;
                }
                // Recalculate visual width after adjusting content_len
                // (the undrawn indentation is not part of it).
                visual_width = computeVisualWidth(input_buf, offset + indent_chars, content_len -| indent_chars);
            }
        }

        const truncated = truncate and content_len < remainiam_in_segment;

        // Calculate visible length.
        // Only hide a single trailing space if this visual line is at max
        // capacity *within the logical line* ("shipping" space). Any additional
        // trailing spaces stay visible so they can be rendered (with grey highlight).
        var visible_len = content_len;
        const at_max_capacity = (content_len < remainiam_in_segment); // more content in this logical line follows
        if (at_max_capacity and !needs_trail and visible_len > indent_chars) {
            if (input_buf[offset + visible_len - 1] == ' ') {
                // Hide exactly one border space
                visible_len -= 1;
                visual_width -|= 1;
            }
        }

        // For consistent right-alignment:
        // - If there are trailing tabs: all lines use base_avail (full line width)
        // - If no trailing tabs: use natural visual_width
        const effective_visual_width = if (segment_trailiam_tab_width > 0)
            base_avail
        else
            visual_width;
        
        lines[line_num] = VisualLine{
            .start_offset = offset,
            .content_len = content_len,
            .visible_len = visible_len,
            .visual_width = effective_visual_width,
            .has_leadiam_dash = needs_lead,
            .has_trailiam_dash = needs_trail or truncated,
            .indent_width = gap,
            .indent_chars = indent_chars,
            .truncated = truncated,
        };

        // The rest of a truncated line is not laid out.
        prev_dash = needs_trail and !truncated;
        offset = if (truncated) seg_end else offset + content_len;
        line_num += 1;
    }

    return line_num;
}

/// Find which visual line contains a given buffer position
/// Returns line index (0-based).
/// Key rule: cursor_pos belongs to the line where start_offset <= cursor_pos < start_offset + content_len,
/// OR if cursor_pos == input_len, it's the "empty block" at end of last line.
/// Cursor positions on newline characters (gaps between lines) belong to the preceding line.
pub fn findLineForPos(lines: []const VisualLine, num_lines: usize, cursor_pos: usize, input_len: usize) usize {
    if (num_lines == 0) return 0;
    
    // Special case: cursor at very end of input = empty block on last line
    if (cursor_pos == input_len) {
        return num_lines - 1;
    }
    
    // Find which line contains this buffer position
    for (0..num_lines) |i| {
        const line = lines[i];
        const line_end = line.start_offset + line.content_len;
        
        // Empty line (content_len=0): cursor matches if at start_offset
        if (line.content_len == 0 and cursor_pos == line.start_offset) {
            return i;
        }
        
        // cursor_pos is on this line if: start <= cursor_pos < end
        if (cursor_pos >= line.start_offset and cursor_pos < line_end) {
            return i;
        }
        
        // Cursor is in a "gap" (on a newline character) between this line and the next.
        // Treat it as belonging to this line (end of line position).
        if (i + 1 < num_lines) {
            const next_line = lines[i + 1];
            if (cursor_pos >= line_end and cursor_pos < next_line.start_offset) {
                return i;
            }
        }
    }
    
    // Fallback to last line
    return num_lines - 1;
}

/// Get cursor's position within a line (0 = first char, content_len = empty block at end)
/// For empty lines or the last line, cursor is at content_len (the empty block).
/// For other lines, cursor is always 0..content_len-1.
pub fn getPosInLine(line: VisualLine, cursor_pos: usize, is_last_line: bool, input_len: usize) usize {
    // Empty line: cursor is always at position 0 (which equals content_len)
    if (line.content_len == 0) return 0;
    
    if (cursor_pos <= line.start_offset) return 0;
    const pos = cursor_pos - line.start_offset;
    // Only the last line has an "empty block" at content_len
    // Non-last lines: cursor at content_len means it's actually on the next line
    if (is_last_line and cursor_pos == input_len) {
        return line.content_len; // empty block
    }
    return @min(pos, line.content_len -| 1);
}

/// Compute screen column for cursor on a given line
/// Empty block (pos_in_line == content_len) goes to right_col
/// Cursor on hidden trailing space also goes to right_col (treated as empty block)
/// Note: pos_in_line is in buffer chars, but we need to compute visual column
pub fn computeScreenCol(line: VisualLine, pos_in_line: usize, right_col: u16, input_buf: []const u8) u16 {
    // Display width = visual width + dashes
    var disp_width: u16 = @intCast(line.visual_width);
    if (line.has_leadiam_dash) disp_width += 1;
    if (line.has_trailiam_dash) disp_width += 1;

    // The line ends `indent_width` columns left of the right edge.
    const edge = lineEdge(line, right_col);
    
    // Empty block at end of line, or cursor on hidden trailing space
    if (pos_in_line >= line.visible_len) {
        return edge;
    }
    
    // Compute visual offset for cursor position (accounting for tabs). A
    // position inside the undrawn indentation shows on the first character.
    var visual_offset: usize = 0;
    var i: usize = line.indent_chars;
    while (i < pos_in_line) : (i += 1) {
        const buf_idx = line.start_offset + i;
        if (buf_idx < input_buf.len and input_buf[buf_idx] == '\t') {
            visual_offset += TAB_WIDTH;
        } else {
            visual_offset += 1;
        }
    }
    
    const line_start_col: u16 = if (disp_width < edge) edge - disp_width else 1;
    const lead_offset: u16 = if (line.has_leadiam_dash) 1 else 0;
    return line_start_col + lead_offset + @as(u16, @intCast(visual_offset));
}

/// Column of the empty block at the end of `line`: the right edge, moved left
/// by the line's indentation gap.
pub fn lineEdge(line: VisualLine, right_col: u16) u16 {
    if (line.indent_width == 0) return right_col;
    const gap: u16 = @intCast(@min(line.indent_width, @as(usize, right_col) - 1));
    return right_col - gap;
}

/// Move cursor to target line, preserving visual distance from right edge.
/// Returns (new_buffer_position, at_empty_block).
/// Distance from right counts trailing dash as a visual cell (it's on the right side),
/// but the cursor will never land on the dash cell itself.
pub fn moveCursorToLine(lines: []const VisualLine, current_line: usize, target_line: usize, current_pos_in_line: usize, current_line_content_len: usize) struct { pos: usize, at_eol: bool } {
    const cur = lines[current_line];
    const target = lines[target_line];

    // Special case: if at empty block (pos == content_len), go to empty block of target
    if (current_pos_in_line >= current_line_content_len) {
        return .{ .pos = target.start_offset + target.content_len, .at_eol = true };
    }

    // Only the drawn text counts; undrawn indentation (indent_chars) is
    // represented by the line's right-edge gap (indent_width) instead.
    const cur_text_len = cur.visible_len -| cur.indent_chars;
    const cur_pos_text = current_pos_in_line -| cur.indent_chars;

    // Width from right = visible chars + trailing dash (trailing dash is on the right)
    var cur_width_from_right: usize = cur_text_len;
    if (cur.has_trailiam_dash) cur_width_from_right += 1;

    // Distance from the right edge = cells to the right of the cursor on its
    // line, plus that line's gap.
    const dist_from_right: usize = (if (cur_width_from_right > cur_pos_text)
        cur_width_from_right - cur_pos_text - 1
    else
        0) + cur.indent_width;

    // Empty target line: go to its empty block
    if (target.content_len == 0) {
        return .{ .pos = target.start_offset, .at_eol = true };
    }

    const target_text_len = target.visible_len -| target.indent_chars;
    const target_text_start = target.start_offset + target.indent_chars;

    // The column falls in the target's gap (right of its text): take its
    // last character, or its empty block when it has no text.
    if (dist_from_right < target.indent_width) {
        if (target_text_len == 0) return .{ .pos = target.start_offset + target.content_len, .at_eol = true };
        return .{ .pos = target_text_start + target_text_len - 1, .at_eol = false };
    }
    const dist_in_target = dist_from_right - target.indent_width;

    // Width from right for target line
    var target_width_from_right: usize = target_text_len;
    if (target.has_trailiam_dash) target_width_from_right += 1;

    // If distance from right exceeds target width, go to leftmost char
    if (dist_in_target >= target_width_from_right) {
        return .{ .pos = target_text_start, .at_eol = false };
    }

    // Calculate position in line from the right, then convert to buffer index
    var target_pos_in_line = target_width_from_right - dist_in_target - 1;

    // Clamp to visible content (never land on trailing dash)
    if (target_pos_in_line >= target_text_len) {
        target_pos_in_line = if (target_text_len > 0) target_text_len - 1 else 0;
    }

    return .{ .pos = target_text_start + target_pos_in_line, .at_eol = false };
}

// ============================================================================
// Tests
// ============================================================================

test "buildVisualLines empty" {
    var lines: [256]VisualLine = undefined;
    const buf: []const u8 = "";
    const count = buildVisualLines(buf, 0, 40, &lines);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 0), lines[0].content_len);
}

test "buildVisualLines single line" {
    var lines: [256]VisualLine = undefined;
    const buf = "hello";
    const count = buildVisualLines(buf, 5, 40, &lines);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 5), lines[0].content_len);
    try std.testing.expectEqual(@as(usize, 5), lines[0].visible_len);
}

test "buildVisualLines wrapping" {
    var lines: [256]VisualLine = undefined;
    const buf = "hello world this is a test";
    const count = buildVisualLines(buf, 26, 10, &lines);
    try std.testing.expect(count > 1);
}

test "findLineForPos single line" {
    var lines: [256]VisualLine = undefined;
    const buf = "hello world";
    const count = buildVisualLines(buf, 11, 40, &lines);
    const line_idx = findLineForPos(&lines, count, 6, 11);
    try std.testing.expectEqual(@as(usize, 0), line_idx);
}

test "findLineForPos at end" {
    var lines: [256]VisualLine = undefined;
    const buf = "hello";
    const count = buildVisualLines(buf, 5, 40, &lines);
    const line_idx = findLineForPos(&lines, count, 5, 5);
    try std.testing.expectEqual(@as(usize, 0), line_idx);
}

test "getPosInLine basic" {
    const line = VisualLine{
        .start_offset = 0,
        .content_len = 10,
        .visible_len = 10,
        .visual_width = 10,
        .has_leadiam_dash = false,
        .has_trailiam_dash = false,
    };
    try std.testing.expectEqual(@as(usize, 5), getPosInLine(line, 5, true, 10));
}

test "computeScreenCol basic" {
    const line = VisualLine{
        .start_offset = 0,
        .content_len = 5,
        .visible_len = 5,
        .visual_width = 5,
        .has_leadiam_dash = false,
        .has_trailiam_dash = false,
    };
    const buf = "hello";
    const col = computeScreenCol(line, 0, 80, buf);
    try std.testing.expectEqual(@as(u16, 75), col);
}

test "moveCursorToLine at empty block" {
    var lines: [2]VisualLine = undefined;
    lines[0] = VisualLine{ .start_offset = 0, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    lines[1] = VisualLine{ .start_offset = 5, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    const result = moveCursorToLine(&lines, 0, 1, 5, 5);
    try std.testing.expectEqual(@as(usize, 10), result.pos);
    try std.testing.expect(result.at_eol);
}

// ============================================================================
// Additional Edge Case Tests
// ============================================================================

test "buildVisualLines with trailing spaces" {
    var lines: [256]VisualLine = undefined;
    const buf = "hello   ";  // 3 trailing spaces
    const count = buildVisualLines(buf, 8, 40, &lines);
    try std.testing.expectEqual(@as(usize, 1), count);
    // Content includes spaces, but visible_len excludes trailing spaces
    try std.testing.expectEqual(@as(usize, 8), lines[0].content_len);
    try std.testing.expect(lines[0].visible_len <= lines[0].content_len);
}

test "buildVisualLines exact line width" {
    var lines: [256]VisualLine = undefined;
    const buf = "1234567890";  // Exactly 10 chars
    const count = buildVisualLines(buf, 10, 10, &lines);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 10), lines[0].content_len);
}

test "buildVisualLines one char over line width" {
    var lines: [256]VisualLine = undefined;
    const buf = "12345678901";  // 11 chars, line width 10
    const count = buildVisualLines(buf, 11, 10, &lines);
    try std.testing.expect(count >= 2);
}

test "findLineForPos position 0" {
    var lines: [256]VisualLine = undefined;
    const buf = "hello world";
    const count = buildVisualLines(buf, 11, 40, &lines);
    const line_idx = findLineForPos(&lines, count, 0, 11);
    try std.testing.expectEqual(@as(usize, 0), line_idx);
}

test "findLineForPos empty input" {
    var lines: [256]VisualLine = undefined;
    const buf: []const u8 = "";
    const count = buildVisualLines(buf, 0, 40, &lines);
    const line_idx = findLineForPos(&lines, count, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), line_idx);
}

test "getPosInLine at line start" {
    const line = VisualLine{
        .start_offset = 10,
        .content_len = 5,
        .visible_len = 5,
        .visual_width = 5,
        .has_leadiam_dash = false,
        .has_trailiam_dash = false,
    };
    try std.testing.expectEqual(@as(usize, 0), getPosInLine(line, 10, false, 15));
}

test "getPosInLine at line end" {
    const line = VisualLine{
        .start_offset = 0,
        .content_len = 10,
        .visible_len = 10,
        .visual_width = 10,
        .has_leadiam_dash = false,
        .has_trailiam_dash = false,
    };
    // Position at end of line
    try std.testing.expectEqual(@as(usize, 10), getPosInLine(line, 10, true, 10));
}

test "computeScreenCol with leading dash" {
    const line = VisualLine{
        .start_offset = 0,
        .content_len = 5,
        .visible_len = 5,
        .visual_width = 5,
        .has_leadiam_dash = true,
        .has_trailiam_dash = false,
    };
    // With leading dash, display width is visual_width + 1
    const buf = "hello";
    const col = computeScreenCol(line, 0, 80, buf);
    // Should account for the extra dash
    try std.testing.expect(col <= 80);
}

test "computeScreenCol with trailing dash" {
    const line = VisualLine{
        .start_offset = 0,
        .content_len = 5,
        .visible_len = 5,
        .visual_width = 5,
        .has_leadiam_dash = false,
        .has_trailiam_dash = true,
    };
    const buf = "hello";
    const col = computeScreenCol(line, 0, 80, buf);
    try std.testing.expect(col <= 80);
}

test "moveCursorToLine to shorter line" {
    var lines: [2]VisualLine = undefined;
    // Line 0: 10 chars, Line 1: 3 chars
    lines[0] = VisualLine{ .start_offset = 0, .content_len = 10, .visible_len = 10, .visual_width = 10, .has_leadiam_dash = false, .has_trailiam_dash = false };
    lines[1] = VisualLine{ .start_offset = 10, .content_len = 3, .visible_len = 3, .visual_width = 3, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    // From middle of line 0 to line 1 (which is shorter)
    const result = moveCursorToLine(&lines, 0, 1, 5, 10);
    // Should go to leftmost position on shorter line
    try std.testing.expect(result.pos >= 10 and result.pos <= 13);
}

test "moveCursorToLine to empty line" {
    var lines: [2]VisualLine = undefined;
    lines[0] = VisualLine{ .start_offset = 0, .content_len = 5, .visible_len = 5, .visual_width = 5, .has_leadiam_dash = false, .has_trailiam_dash = false };
    lines[1] = VisualLine{ .start_offset = 5, .content_len = 0, .visible_len = 0, .visual_width = 0, .has_leadiam_dash = false, .has_trailiam_dash = false };
    
    const result = moveCursorToLine(&lines, 0, 1, 2, 5);
    // Empty line should result in empty block
    try std.testing.expect(result.at_eol);
}

test "VisualLine default values" {
    const line = VisualLine{
        .start_offset = 0,
        .content_len = 0,
        .visible_len = 0,
        .visual_width = 0,
        .has_leadiam_dash = false,
        .has_trailiam_dash = false,
    };
    try std.testing.expect(!line.has_leadiam_dash);
    try std.testing.expect(!line.has_trailiam_dash);
}

test "buildVisualLines tab at start with wrap" {
    var lines: [256]VisualLine = undefined;
    // Tab (8 cols) + 12 chars = 20 visual columns
    // Line width = 20, so this exactly fills line 1
    const buf = "\tabcdefghijkl"; // 1 tab + 12 chars
    const count = buildVisualLines(buf, 13, 20, &lines);
    
    // Should be 1 line that fits exactly
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 0), lines[0].start_offset);
    try std.testing.expectEqual(@as(usize, 13), lines[0].content_len);
    try std.testing.expectEqual(@as(usize, 20), lines[0].visual_width); // 8 + 12
}

test "buildVisualLines tab at start with wrap overflow" {
    var lines: [256]VisualLine = undefined;
    // Tab (8 cols) + 13 chars = 21 visual columns
    // Line width = 20, so this should wrap
    const buf = "\tabcdefghijklm"; // 1 tab + 13 chars
    const count = buildVisualLines(buf, 14, 20, &lines);
    
    // Should be 2 lines
    try std.testing.expectEqual(@as(usize, 2), count);
    
    // Line 1 should START at offset 0 (where the tab is)
    try std.testing.expectEqual(@as(usize, 0), lines[0].start_offset);
    // Tab (8) + 12 chars would fill the line, but the break would fall between
    // two letters ('l'|'m'), so one letter moves down and a dash marks the
    // break: tab + 11 chars (19 cols) + dash.
    try std.testing.expectEqual(@as(usize, 12), lines[0].content_len);
    try std.testing.expectEqual(@as(usize, 19), lines[0].visual_width);
    try std.testing.expect(lines[0].has_trailiam_dash);
    
    // Line 2 continues with "lm" after a leading dash
    try std.testing.expectEqual(@as(usize, 12), lines[1].start_offset);
    try std.testing.expectEqual(@as(usize, 2), lines[1].content_len);
    try std.testing.expectEqual(@as(usize, 2), lines[1].visual_width);
    try std.testing.expect(lines[1].has_leadiam_dash);
}

test "buildVisualLines multiple tabs with wrap" {
    var lines: [256]VisualLine = undefined;
    // 2 tabs (16 cols) + 5 chars = 21 visual columns
    // Line width = 20, so this should wrap
    const buf = "\t\tabcde"; // 2 tabs + 5 chars
    const count = buildVisualLines(buf, 7, 20, &lines);
    
    // Should be 2 lines
    try std.testing.expectEqual(@as(usize, 2), count);
    
    // Line 1: 2 tabs (16 cols) + 4 chars would fill it, but 'd'|'e' is a
    // mid-word break, so it holds 2 tabs + "abc" (19 cols) + dash.
    try std.testing.expectEqual(@as(usize, 0), lines[0].start_offset);
    try std.testing.expectEqual(@as(usize, 5), lines[0].content_len);
    try std.testing.expectEqual(@as(usize, 19), lines[0].visual_width);
    try std.testing.expect(lines[0].has_trailiam_dash);
    
    // Line 2: "de"
    try std.testing.expectEqual(@as(usize, 5), lines[1].start_offset);
    try std.testing.expectEqual(@as(usize, 2), lines[1].content_len);
}

test "buildVisualLines realistic line width with tab" {
    var lines: [256]VisualLine = undefined;
    // Simulating line width of 65 (typical right_col=70, left_col=5)
    // Tab (8 cols) + 57 chars = 65 cols (exactly full)
    // Tab + 58 chars = 66 cols (should wrap)
    const buf = "\tabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345X";
    // That's 1 tab + 57 chars = 58 buffer chars total
    const count = buildVisualLines(buf, 58, 65, &lines);
    
    // Should be 1 line (exactly 65 visual cols)
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 0), lines[0].start_offset);
    try std.testing.expectEqual(@as(usize, 58), lines[0].content_len);
    try std.testing.expectEqual(@as(usize, 65), lines[0].visual_width); // 8 + 57
}

test "buildVisualLines realistic line width with tab overflow" {
    var lines: [256]VisualLine = undefined;
    // Tab (8 cols) + 58 chars = 66 cols (should wrap at 65)
    const buf = "\tabcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ12345XY";
    // That's 1 tab + 58 chars = 59 buffer chars total
    const count = buildVisualLines(buf, 59, 65, &lines);
    
    // Should be 2 lines
    try std.testing.expectEqual(@as(usize, 2), count);
    
    // Line 1 should START at 0 and include tab + 57 chars
    try std.testing.expectEqual(@as(usize, 0), lines[0].start_offset);
    try std.testing.expectEqual(@as(usize, 58), lines[0].content_len); // tab + 57 chars
    try std.testing.expectEqual(@as(usize, 65), lines[0].visual_width); // 8 + 57
    
    // Line 2 should have just 'Y'
    try std.testing.expectEqual(@as(usize, 58), lines[1].start_offset);
    try std.testing.expectEqual(@as(usize, 1), lines[1].content_len);
}

// ============================================================================
// Indentation from the right edge (gtext)
// ============================================================================

test "indent_from_right: indentation is not drawn and becomes a right-edge gap" {
    var lines: [8]VisualLine = undefined;
    const buf = "t:\n\t[s]";
    const count = buildVisualLinesEx(buf, buf.len, 40, true, &lines);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 0), lines[0].indent_width);
    try std.testing.expectEqual(@as(usize, 3), lines[1].start_offset);
    try std.testing.expectEqual(@as(usize, 4), lines[1].content_len);
    try std.testing.expectEqual(@as(usize, 1), lines[1].indent_chars);
    try std.testing.expectEqual(@as(usize, 8), lines[1].indent_width);
    try std.testing.expectEqual(@as(usize, 3), lines[1].visual_width); // "[s]" only
}

test "indent_from_right: cursor columns on an indented line" {
    var lines: [8]VisualLine = undefined;
    const buf = "t:\n\t[s]";
    _ = buildVisualLinesEx(buf, buf.len, 40, true, &lines);
    // right edge 80, gap 8 -> the line ends at 72; "[s]" starts at 69
    try std.testing.expectEqual(@as(u16, 69), computeScreenCol(lines[1], 1, 80, buf));
    try std.testing.expectEqual(@as(u16, 69), computeScreenCol(lines[1], 0, 80, buf)); // inside the indentation
    try std.testing.expectEqual(@as(u16, 71), computeScreenCol(lines[1], 3, 80, buf));
    try std.testing.expectEqual(@as(u16, 72), computeScreenCol(lines[1], 4, 80, buf)); // empty block
    try std.testing.expectEqual(@as(u16, 72), lineEdge(lines[1], 80));
}

test "indent_from_right: an empty indented line puts the cursor at its gap" {
    var lines: [8]VisualLine = undefined;
    const buf = "t:\n\t";
    const count = buildVisualLinesEx(buf, buf.len, 40, true, &lines);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 0), lines[1].visual_width);
    try std.testing.expectEqual(@as(u16, 72), computeScreenCol(lines[1], 1, 80, buf));
}

test "indent_from_right: wrapped pieces keep the gap" {
    var lines: [8]VisualLine = undefined;
    const buf = "\taa bb"; // width 12, gap 8 -> 4 columns of text per piece
    const count = buildVisualLinesEx(buf, buf.len, 12, true, &lines);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 1), lines[0].indent_chars);
    try std.testing.expectEqual(@as(usize, 8), lines[0].indent_width);
    try std.testing.expectEqual(@as(usize, 4), lines[1].start_offset); // "bb" after "\taa "
    try std.testing.expectEqual(@as(usize, 0), lines[1].indent_chars);
    try std.testing.expectEqual(@as(usize, 8), lines[1].indent_width);
}

test "indent_from_right off: layout is unchanged" {
    var lines: [8]VisualLine = undefined;
    const buf = "\t[s]";
    const count = buildVisualLines(buf, buf.len, 40, &lines);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 0), lines[0].indent_width);
    try std.testing.expectEqual(@as(usize, 0), lines[0].indent_chars);
    try std.testing.expectEqual(@as(usize, 11), lines[0].visual_width); // tab drawn as 8 columns
}

// ============================================================================
// Hidden ranges and truncated lines (gtext folding)
// ============================================================================

test "hidden: lines folded onto the line above are not laid out" {
    var lines: [8]VisualLine = undefined;
    const buf = "a:\n\t[x]\n\t[y]\nb:";
    // Fold the two lines under "a:": from the '\n' ending "a:" to the end of "\t[y]".
    const hidden = [_]Range{.{ .start = 2, .end = 12 }};
    const count = buildVisualLinesOpts(buf, buf.len, 40, true, .{ .hidden = &hidden }, &lines);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 0), lines[0].start_offset);
    try std.testing.expectEqual(@as(usize, 2), lines[0].content_len);
    try std.testing.expectEqual(@as(usize, 13), lines[1].start_offset); // "b:"
}

test "hidden: a range from the start and one to the end leave one subtree" {
    var lines: [8]VisualLine = undefined;
    const buf = "a:\nb:\n\t[x]\nc:";
    const hidden = [_]Range{ .{ .start = 0, .end = 3 }, .{ .start = 10, .end = buf.len } };
    const count = buildVisualLinesOpts(buf, buf.len, 40, true, .{ .hidden = &hidden }, &lines);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 3), lines[0].start_offset); // "b:"
    try std.testing.expectEqual(@as(usize, 6), lines[1].start_offset); // "\t[x]"
    try std.testing.expectEqual(@as(usize, 8), lines[1].indent_width);
}

test "truncated: only the first piece is shown, with a marker" {
    var lines: [8]VisualLine = undefined;
    const buf = "[one two three four]\nb:";
    const truncated = [_]usize{0};
    const count = buildVisualLinesOpts(buf, buf.len, 10, true, .{ .truncated = &truncated }, &lines);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(lines[0].truncated);
    try std.testing.expect(lines[0].has_trailiam_dash);
    try std.testing.expect(lines[0].visual_width + 1 <= 10);
    try std.testing.expectEqual(@as(usize, 21), lines[1].start_offset); // "b:"
}

test "truncated: a line that fits is not marked" {
    var lines: [8]VisualLine = undefined;
    const buf = "[short]";
    const truncated = [_]usize{0};
    const count = buildVisualLinesOpts(buf, buf.len, 40, true, .{ .truncated = &truncated }, &lines);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(!lines[0].truncated);
    try std.testing.expect(!lines[0].has_trailiam_dash);
}

test "indent_from_right: moving down from a top-level line lands in the indented line" {
    var lines: [8]VisualLine = undefined;
    const buf = "t:\n\t[s]";
    _ = buildVisualLinesEx(buf, buf.len, 40, true, &lines);
    // From 't' (one cell from the right edge, inside the next line's gap) to
    // the last character of "[s]".
    const down = moveCursorToLine(&lines, 0, 1, 0, lines[0].content_len);
    try std.testing.expectEqual(@as(usize, 6), down.pos);
    try std.testing.expect(!down.at_eol);
    // From '[' back up: 10 cells from the edge is past "t:", so the first char.
    const up = moveCursorToLine(&lines, 1, 0, 1, lines[1].content_len);
    try std.testing.expectEqual(@as(usize, 0), up.pos);
}

