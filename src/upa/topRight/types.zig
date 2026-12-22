const std = @import("std");

/// Represents one visual line's layout info
pub const VisualLine = struct {
    start_offset: usize,      // buffer index where this line's content starts
    content_len: usize,       // number of buffer chars on this line (including hidden trailing spaces)
    visible_len: usize,       // number of buffer chars to actually render (excludes trailing spaces)
    visual_width: usize,      // actual display width in columns (tabs count as 8)
    has_leadiam_dash: bool,   // visual dash at start (mid-word wrap from previous)
    has_trailiam_dash: bool,  // visual dash at end (mid-word wrap to next)
    /// Columns kept free between this line and the right edge: the width of
    /// the logical line's leading indentation, when the editor indents from
    /// the right (`TextEditorConfig.indent_from_right`). Kept on every
    /// wrapped piece of the line. Always 0 otherwise.
    indent_width: usize = 0,
    /// Leading indentation bytes at the start of this piece that are not
    /// drawn (only the first piece of an indented line has any).
    indent_chars: usize = 0,
    /// The logical line goes on but only this first piece is shown
    /// (`LayoutOptions.truncated`). `has_trailiam_dash` is set as well so
    /// widths count the marker cell, which is drawn as an ellipsis.
    truncated: bool = false,
};

/// Selection range in buffer coordinates: [start, end)
pub const SelectionRange = struct {
    start: usize,
    end: usize,
};

/// Result from handling a key in the text editor
pub const HandleResult = enum {
    consumed,
    enter_pressed,
    exit_requested,
    not_handled,
    clear_pressed,
    copy_pressed,
    paste_pressed,
    select_mark_pressed,
    cut_pressed,
    undo_pressed,
    redo_pressed,
};

/// Configuration for TextEditor
pub const TextEditorConfig = struct {
    right_col: u16,
    left_col: u16 = 5,
    /// When true, Enter inserts a literal '\n' into the buffer instead of
    /// returning .enter_pressed. This is intended for editors like gtext
    /// that want real newlines while still using the shared topRight engine.
    enter_creates_newline: bool = false,
    /// Show leading indentation as distance from the right edge (a line at
    /// level N ends 8*N columns left of `right_col`) instead of as blank space
    /// on the left, which right alignment would hide. Used by gtext.
    indent_from_right: bool = false,
    /// Turn eight typed spaces into one tab. gtext turns this off: there
    /// indentation is managed structurally and typed spaces are text.
    tabs_from_spaces: bool = true,

    pub fn lineWidth(self: TextEditorConfig) u16 {
        return if (self.right_col > self.left_col) self.right_col - self.left_col else 40;
    }
};

/// Options for renderLine
pub const RenderLineOptions = struct {
    bold: bool = false,
    from_top: ?u16 = null,
    from_previous: ?u16 = null,
    mode: enum { display, input } = .display,
};

// Tests
// ============================================================================

test "VisualLine struct fields" {
    const line = VisualLine{
        .start_offset = 0,
        .content_len = 10,
        .visible_len = 9,
        .visual_width = 9,
        .has_leadiam_dash = false,
        .has_trailiam_dash = true,
    };
    try std.testing.expectEqual(@as(usize, 0), line.start_offset);
    try std.testing.expectEqual(@as(usize, 10), line.content_len);
    try std.testing.expectEqual(@as(usize, 9), line.visible_len);
    try std.testing.expectEqual(@as(usize, 9), line.visual_width);
    try std.testing.expect(!line.has_leadiam_dash);
    try std.testing.expect(line.has_trailiam_dash);
}

test "SelectionRange struct" {
    const range = SelectionRange{ .start = 5, .end = 10 };
    try std.testing.expectEqual(@as(usize, 5), range.start);
    try std.testing.expectEqual(@as(usize, 10), range.end);
}

test "HandleResult value can be used" {
    const r: HandleResult = .consumed;
    // Basic sanity: enum value round-trips
    try std.testing.expect(r == .consumed);
}
