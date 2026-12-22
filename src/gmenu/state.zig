//! What a menu shows and what keys do to it. No terminal access, so all of
//! it is tested here; `render.zig` draws it and `g.zig` feeds it keys.
//!
//! A menu is in one mode at a time:
//!   browse   Up/Down move the highlight, Enter chooses, Ctrl+G goes back,
//!            `/` starts a command
//!   command  typing after `/`; Enter hands it over, Ctrl+G clears it
//!   field    a text field replaces one line; Enter hands it over, Ctrl+G
//!            closes it
//!   confirm  a question waits for `g` (yes) or `n` / Ctrl+G (no)

const std = @import("std");
const types = @import("types.zig");

const Input = types.Input;
const Result = types.Result;

/// Most text a field can hold (an entry title).
pub const FIELD_MAX = 4096;
/// What the field that replaces the first line takes (a project name).
pub const FIRST_LINE_FIELD_MAX = 64;
/// Longest command.
pub const COMMAND_MAX = 32;

pub const Mode = enum { browse, command, field, confirm };

pub const Menu = struct {
    /// Shown in the header line.
    header: []const u8,
    /// One line each, top to bottom. Borrowed; must outlive the menu.
    lines: []const []const u8,
    /// Enter on the first line opens a text field there instead of
    /// choosing it.
    first_line_is_field: bool = false,
    /// A line that only separates two parts of the list: Up and Down step
    /// over it and Enter does nothing on it.
    separator: ?usize = null,
    /// The highlighted line.
    highlight: usize = 0,
    /// The first line on screen.
    top: usize = 0,
    mode: Mode = .browse,
    /// Shown on the shared message line until the next key.
    notice: ?[]const u8 = null,

    // field
    field_line: usize = 0,
    field_buf: [FIELD_MAX]u8 = undefined,
    field_len: usize = 0,
    field_limit: usize = FIRST_LINE_FIELD_MAX,
    /// Shown in an empty field; the first key typed replaces it.
    placeholder: []const u8 = "",

    // command
    command_buf: [COMMAND_MAX]u8 = undefined,
    command_len: usize = 0,

    // confirm
    question: []const u8 = "",

    /// What has been typed into the text field.
    pub fn field(self: *const Menu) []const u8 {
        return self.field_buf[0..self.field_len];
    }

    /// What has been typed as a command, `/` included.
    pub fn command(self: *const Menu) []const u8 {
        return self.command_buf[0..self.command_len];
    }

    /// What the shared message line shows: the command being typed, the
    /// question waiting for an answer, or the notice. Null leaves the line
    /// to general errors.
    pub fn message(self: *const Menu) ?[]const u8 {
        return switch (self.mode) {
            .command => self.command(),
            .confirm => self.question,
            .browse, .field => self.notice,
        };
    }

    /// Open an empty text field in place of `line` (and highlight it), for
    /// up to `limit` characters, showing `placeholder` until a key is typed.
    pub fn openField(self: *Menu, line: usize, placeholder: []const u8, limit: usize) void {
        self.mode = .field;
        self.field_line = line;
        self.field_len = 0;
        self.field_limit = @min(limit, FIELD_MAX);
        self.placeholder = placeholder;
        self.highlight = line;
    }

    /// Close the text field (after the caller accepted what was typed).
    pub fn closeField(self: *Menu) void {
        self.mode = .browse;
        self.field_len = 0;
    }

    /// Ask `question` on the message line; the next `g`, `n` or Ctrl+G
    /// answers it. `question` is borrowed until then.
    pub fn askConfirm(self: *Menu, question: []const u8) void {
        self.mode = .confirm;
        self.question = question;
    }

    /// Apply one key with `rows` lines fitting on screen. Returns a result
    /// for the caller to act on, or null while the menu goes on. A notice
    /// lasts until this call.
    pub fn handle(self: *Menu, input: Input, rows: usize) ?Result {
        self.notice = null;
        return switch (self.mode) {
            .browse => self.handleBrowse(input, rows),
            .command => self.handleCommand(input),
            .field => self.handleField(input),
            .confirm => self.handleConfirm(input),
        };
    }

    /// True when `line` is the separator.
    pub fn isSeparator(self: *const Menu, line: usize) bool {
        return if (self.separator) |s| s == line else false;
    }

    fn handleBrowse(self: *Menu, input: Input, rows: usize) ?Result {
        switch (input) {
            .up => {
                var next = self.highlight -| 1;
                if (self.isSeparator(next)) next -|= 1;
                // Nothing to step to above the separator: stay.
                if (!self.isSeparator(next)) self.highlight = next;
            },
            .down => {
                var next = self.highlight + 1;
                if (self.isSeparator(next)) next += 1;
                if (next < self.lines.len) self.highlight = next;
            },
            .enter => {
                if (self.lines.len == 0 or self.isSeparator(self.highlight)) return null;
                if (self.highlight == 0 and self.first_line_is_field) {
                    self.openField(0, "", FIRST_LINE_FIELD_MAX);
                    return null;
                }
                return .{ .chosen = self.highlight };
            },
            .back => return .back,
            .char => |ch| if (ch == '/') {
                self.mode = .command;
                self.command_buf[0] = '/';
                self.command_len = 1;
            },
            .backspace => {},
        }
        self.keepVisible(rows);
        return null;
    }

    /// Enter hands the command over and returns to browsing; Backspace past
    /// the `/` or Ctrl+G drops it.
    fn handleCommand(self: *Menu, input: Input) ?Result {
        switch (input) {
            .enter => {
                self.mode = .browse;
                return .{ .command = .{ .line = self.highlight, .text = self.command() } };
            },
            .back => {
                self.mode = .browse;
                self.command_len = 0;
            },
            .backspace => {
                self.command_len -|= 1;
                if (self.command_len == 0) self.mode = .browse;
            },
            .char => |ch| {
                if (self.command_len < COMMAND_MAX) {
                    self.command_buf[self.command_len] = ch;
                    self.command_len += 1;
                }
            },
            .up, .down => {},
        }
        return null;
    }

    /// Enter hands the text over (the field stays open, so the caller can
    /// refuse it and show the menu again); Ctrl+G closes the field.
    fn handleField(self: *Menu, input: Input) ?Result {
        switch (input) {
            .enter => return .{ .typed = .{ .line = self.field_line, .text = self.field() } },
            .back => self.closeField(),
            .backspace => self.field_len -|= 1,
            .char => |ch| {
                if (ch >= ' ' and ch <= '~' and self.field_len < self.field_limit) {
                    self.field_buf[self.field_len] = ch;
                    self.field_len += 1;
                }
            },
            .up, .down => {},
        }
        return null;
    }

    fn handleConfirm(self: *Menu, input: Input) ?Result {
        const yes = switch (input) {
            .char => |ch| switch (ch) {
                'g', 'G' => true,
                'n', 'N' => false,
                else => return null,
            },
            .back => false,
            .up, .down, .enter, .backspace => return null,
        };
        self.mode = .browse;
        return .{ .answer = yes };
    }

    /// Scroll as Neovim does: the view moves only when the highlight would
    /// leave it, and then just far enough to show it at the edge.
    pub fn keepVisible(self: *Menu, rows: usize) void {
        const shown = @max(rows, 1);
        if (self.highlight < self.top) self.top = self.highlight;
        if (self.highlight >= self.top + shown) self.top = self.highlight + 1 - shown;
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const FIVE = [_][]const u8{ "new", "a", "b", "c", "d" };

fn press(menu: *Menu, input: Input, times: usize, rows: usize) void {
    for (0..times) |_| _ = menu.handle(input, rows);
}

fn typeText(menu: *Menu, text: []const u8) void {
    for (text) |ch| _ = menu.handle(.{ .char = ch }, 10);
}

test "the highlight starts on the first line and stops at both ends" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    try testing.expectEqual(@as(usize, 0), menu.highlight);
    press(&menu, .up, 3, 10);
    try testing.expectEqual(@as(usize, 0), menu.highlight);
    press(&menu, .down, 9, 10);
    try testing.expectEqual(@as(usize, 4), menu.highlight);
}

test "the view moves only when the highlight passes an edge, one line at a time" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    // Three rows fit: lines 0..2 are shown.
    press(&menu, .down, 2, 3);
    try testing.expectEqual(@as(usize, 0), menu.top);
    press(&menu, .down, 1, 3);
    try testing.expectEqual(@as(usize, 1), menu.top);
    press(&menu, .down, 1, 3);
    try testing.expectEqual(@as(usize, 2), menu.top);
    // Going back up keeps the view until the highlight reaches its top.
    press(&menu, .up, 2, 3);
    try testing.expectEqual(@as(usize, 2), menu.top);
    press(&menu, .up, 1, 3);
    try testing.expectEqual(@as(usize, 1), menu.top);
    try testing.expectEqual(@as(usize, 1), menu.highlight);
}

test "a smaller screen brings the highlight back into view" {
    var menu = Menu{ .header = "h", .lines = &FIVE, .highlight = 4 };
    menu.keepVisible(2);
    try testing.expectEqual(@as(usize, 3), menu.top);
    menu.keepVisible(0); // at least one row is assumed
    try testing.expectEqual(@as(usize, 4), menu.top);
}

test "Enter chooses the highlighted line and Ctrl+G goes back" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    try testing.expectEqual(Result{ .chosen = 0 }, menu.handle(.enter, 10).?);
    press(&menu, .down, 2, 10);
    try testing.expectEqual(Result{ .chosen = 2 }, menu.handle(.enter, 10).?);
    try testing.expectEqual(Result.back, menu.handle(.back, 10).?);
    // Typing other than `/` does nothing while browsing.
    try testing.expect(menu.handle(.{ .char = 'x' }, 10) == null);
    try testing.expect(menu.handle(.backspace, 10) == null);
    try testing.expectEqual(Mode.browse, menu.mode);
}

test "an empty menu chooses nothing" {
    var menu = Menu{ .header = "h", .lines = &.{} };
    try testing.expect(menu.handle(.enter, 10) == null);
    try testing.expect(menu.handle(.down, 10) == null);
    try testing.expectEqual(Result.back, menu.handle(.back, 10).?);
}

test "Enter on the first line opens the text field, which takes text and hands it over" {
    var menu = Menu{ .header = "h", .lines = &FIVE, .first_line_is_field = true };
    try testing.expect(menu.handle(.enter, 10) == null);
    try testing.expectEqual(Mode.field, menu.mode);
    typeText(&menu, "ab-1");
    _ = menu.handle(.backspace, 10);
    _ = menu.handle(.{ .char = '2' }, 10);
    // Arrows and control characters do nothing in the field.
    _ = menu.handle(.down, 10);
    _ = menu.handle(.{ .char = 0x01 }, 10);
    try testing.expectEqualStrings("ab-2", menu.field());
    try testing.expectEqual(@as(usize, 0), menu.highlight);

    const result = menu.handle(.enter, 10).?;
    try testing.expectEqual(@as(usize, 0), result.typed.line);
    try testing.expectEqualStrings("ab-2", result.typed.text);
    // The field stays open so a refused text can be fixed.
    try testing.expectEqual(Mode.field, menu.mode);
}

test "Ctrl+G in the text field closes and empties it; it does not leave the menu" {
    var menu = Menu{ .header = "h", .lines = &FIVE, .first_line_is_field = true };
    _ = menu.handle(.enter, 10);
    _ = menu.handle(.{ .char = 'x' }, 10);
    try testing.expect(menu.handle(.back, 10) == null);
    try testing.expectEqual(Mode.browse, menu.mode);
    try testing.expectEqualStrings("", menu.field());
    try testing.expectEqual(Result.back, menu.handle(.back, 10).?);
}

test "the first-line field stops at a project name's length; Backspace stops at empty" {
    var menu = Menu{ .header = "h", .lines = &FIVE, .first_line_is_field = true };
    _ = menu.handle(.enter, 10);
    press(&menu, .{ .char = 'a' }, FIRST_LINE_FIELD_MAX + 5, 10);
    try testing.expectEqual(@as(usize, FIRST_LINE_FIELD_MAX), menu.field().len);
    press(&menu, .backspace, FIRST_LINE_FIELD_MAX + 5, 10);
    try testing.expectEqual(@as(usize, 0), menu.field().len);
}

test "a field opened on any line shows its placeholder until the first key and has its own limit" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    menu.openField(3, "...", 5);
    try testing.expectEqual(Mode.field, menu.mode);
    try testing.expectEqual(@as(usize, 3), menu.highlight);
    try testing.expectEqualStrings("...", menu.placeholder);
    try testing.expectEqualStrings("", menu.field());
    typeText(&menu, "abcdefg");
    try testing.expectEqualStrings("abcde", menu.field());
    const result = menu.handle(.enter, 10).?;
    try testing.expectEqual(@as(usize, 3), result.typed.line);
    menu.closeField();
    try testing.expectEqual(Mode.browse, menu.mode);
    try testing.expectEqualStrings("", menu.field());
}

test "`/` starts a command on the message line; Enter hands it over with the highlighted line" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    press(&menu, .down, 2, 10);
    typeText(&menu, "/renamx");
    try testing.expectEqual(Mode.command, menu.mode);
    _ = menu.handle(.backspace, 10);
    typeText(&menu, "e");
    // Arrows do nothing while typing a command; the highlight stays.
    press(&menu, .down, 2, 10);
    try testing.expectEqualStrings("/rename", menu.message().?);

    const result = menu.handle(.enter, 10).?;
    try testing.expectEqual(@as(usize, 2), result.command.line);
    try testing.expectEqualStrings("/rename", result.command.text);
    try testing.expectEqual(Mode.browse, menu.mode);
}

test "Ctrl+G clears a command, and so does Backspace past the slash; neither leaves the menu" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    typeText(&menu, "/del");
    try testing.expect(menu.handle(.back, 10) == null);
    try testing.expectEqual(Mode.browse, menu.mode);
    try testing.expect(menu.message() == null);

    typeText(&menu, "/d");
    press(&menu, .backspace, 2, 10);
    try testing.expectEqual(Mode.browse, menu.mode);
}

test "a command stops at its length" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    typeText(&menu, "/");
    press(&menu, .{ .char = 'x' }, COMMAND_MAX + 5, 10);
    try testing.expectEqual(@as(usize, COMMAND_MAX), menu.command().len);
}

test "a question is answered by g (yes), n or Ctrl+G (no); other keys wait" {
    var menu = Menu{ .header = "h", .lines = &FIVE };
    menu.askConfirm("delete a? g/n");
    try testing.expectEqualStrings("delete a? g/n", menu.message().?);
    try testing.expect(menu.handle(.{ .char = 'x' }, 10) == null);
    try testing.expect(menu.handle(.enter, 10) == null);
    try testing.expect(menu.handle(.down, 10) == null);
    try testing.expectEqual(Result{ .answer = true }, menu.handle(.{ .char = 'g' }, 10).?);
    try testing.expectEqual(Mode.browse, menu.mode);

    menu.askConfirm("q");
    try testing.expectEqual(Result{ .answer = false }, menu.handle(.{ .char = 'n' }, 10).?);
    menu.askConfirm("q");
    try testing.expectEqual(Result{ .answer = false }, menu.handle(.back, 10).?);
}

test "Up and Down step over the separator; Enter on it does nothing" {
    const lines = [_][]const u8{ "a", "b", "===", "c" };
    var menu = Menu{ .header = "h", .lines = &lines, .separator = 2 };
    press(&menu, .down, 2, 10);
    try testing.expectEqual(@as(usize, 3), menu.highlight);
    press(&menu, .down, 1, 10);
    try testing.expectEqual(@as(usize, 3), menu.highlight);
    press(&menu, .up, 1, 10);
    try testing.expectEqual(@as(usize, 1), menu.highlight);

    // A separator on the first line: Up from below it stays put.
    const top = [_][]const u8{ "===", "c" };
    var first = Menu{ .header = "h", .lines = &top, .separator = 0, .highlight = 1 };
    press(&first, .up, 1, 10);
    try testing.expectEqual(@as(usize, 1), first.highlight);

    // A separator on the last line: Down from above it stays put.
    const bottom = [_][]const u8{ "a", "===" };
    var last = Menu{ .header = "h", .lines = &bottom, .separator = 1 };
    press(&last, .down, 1, 10);
    try testing.expectEqual(@as(usize, 0), last.highlight);

    // A list that is only the separator chooses nothing.
    const only = [_][]const u8{"==="};
    var alone = Menu{ .header = "h", .lines = &only, .separator = 0 };
    try testing.expect(alone.handle(.enter, 10) == null);
    try testing.expect(alone.isSeparator(0));
}

test "a notice shows until the next key" {
    var menu = Menu{ .header = "h", .lines = &FIVE, .notice = "refused" };
    try testing.expectEqualStrings("refused", menu.message().?);
    _ = menu.handle(.down, 10);
    try testing.expect(menu.message() == null);
}
