const std = @import("std");

pub const TokenType = enum {
    upa_header,
    sentence,
    connection,
    invalid,
    empty,
};

pub const Token = struct {
    token_type: TokenType,
    start: usize,
    end: usize,
    indent: usize, // indentation level: one tab, or eight spaces, per level
    name: []const u8,
};

/// Indentation level of a line: one leading tab, or a group of eight leading
/// spaces, is one level. Spaces left over before a tab or the text (fewer than
/// eight) do not count. Returns the level and the index of the first byte
/// after the indentation.
pub fn leadingIndent(line: []const u8) struct { level: usize, end: usize } {
    var idx: usize = 0;
    var level: usize = 0;
    var spaces: usize = 0;
    while (idx < line.len and (line[idx] == ' ' or line[idx] == '\t')) : (idx += 1) {
        if (line[idx] == '\t') {
            level += 1;
            spaces = 0;
        } else {
            spaces += 1;
            if (spaces == 8) {
                level += 1;
                spaces = 0;
            }
        }
    }
    return .{ .level = level, .end = idx };
}

/// Tokenize a single logical line of gtext.
/// `line` is the slice for this line (without trailing \n).
/// `line_start_offset` is the buffer offset where this line begins.
pub fn tokenizeLine(line: []const u8, line_start_offset: usize) Token {
    const lead = leadingIndent(line);
    const idx = lead.end;
    const indent = lead.level;

    // Trim trailing whitespace (spaces, tabs, and a CR from CRLF input) for
    // structural detection.
    var end_idx: usize = line.len;
    while (end_idx > idx and (line[end_idx - 1] == ' ' or line[end_idx - 1] == '\t' or line[end_idx - 1] == '\r')) : (end_idx -= 1) {}

    // Empty / whitespace-only
    if (idx == end_idx) {
        return .{
            .token_type = .empty,
            .start = line_start_offset,
            .end = line_start_offset + line.len,
            .indent = indent,
            .name = "",
        };
    }

    const content = line[idx..end_idx];
    const kind = classifyText(content);
    return .{
        .token_type = kind.token_type,
        .start = line_start_offset + idx,
        .end = line_start_offset + end_idx,
        .indent = indent,
        .name = kind.name,
    };
}

/// Line type of a line's text (indentation and trailing whitespace already
/// removed; `content` is non-empty). The single definition of the line rules,
/// shared by the CLI, the TUI and automatic repair:
///   - `[text]` sentence and `|text|` connection: the text inside the
///     delimiters must not be blank;
///   - `text:` topic (upa): the name before the ':' must not be blank, and a
///     line starting with '[' or '|' is never a topic;
///   - anything else is invalid.
pub fn classifyText(content: []const u8) struct { token_type: TokenType, name: []const u8 } {
    if (content.len == 0) return .{ .token_type = .empty, .name = "" };
    const first = content[0];
    const last = content[content.len - 1];
    if (first == '[' or first == '|') {
        const close: u8 = if (first == '[') ']' else '|';
        if (content.len >= 2 and last == close and !isBlank(content[1 .. content.len - 1])) {
            return .{
                .token_type = if (first == '[') .sentence else .connection,
                .name = content[1 .. content.len - 1],
            };
        }
        return .{ .token_type = .invalid, .name = content };
    }
    if (last == ':' and !isBlank(content[0 .. content.len - 1])) {
        return .{ .token_type = .upa_header, .name = content[0 .. content.len - 1] };
    }
    return .{ .token_type = .invalid, .name = content };
}

fn isBlank(s: []const u8) bool {
    for (s) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

// ============================================================================
// Tests
// ============================================================================

test "tokenize empty line" {
    const t = tokenizeLine("    ", 0);
    try std.testing.expect(t.token_type == .empty);
}

test "tokenize upa header" {
    const t = tokenizeLine("upa:root:", 0);
    try std.testing.expect(t.token_type == .upa_header);
    try std.testing.expectEqualStrings("upa:root", t.name);
}

test "tokenize sentence" {
    const t = tokenizeLine("        [do something]   ", 0);
    try std.testing.expect(t.token_type == .sentence);
    try std.testing.expectEqualStrings("do something", t.name);
    try std.testing.expectEqual(@as(usize, 1), t.indent); // 8 spaces / 8
}

test "tokenize connection" {
    const t = tokenizeLine("        |relates to|", 0);
    try std.testing.expect(t.token_type == .connection);
    try std.testing.expectEqualStrings("relates to", t.name);
}

test "tokenize invalid" {
    const t = tokenizeLine("not wrapped properly", 10);
    try std.testing.expect(t.token_type == .invalid);
    try std.testing.expectEqual(@as(usize, 10), t.start);
}

test "a tab is one indentation level" {
    const t = tokenizeLine("\t\t[deep]", 0);
    try std.testing.expect(t.token_type == .sentence);
    try std.testing.expectEqual(@as(usize, 2), t.indent);
}

test "tabs and eight-space groups mix" {
    const t = tokenizeLine("\t        |link|", 0);
    try std.testing.expect(t.token_type == .connection);
    try std.testing.expectEqual(@as(usize, 2), t.indent);
}

test "fewer than eight spaces are not a level" {
    const t = tokenizeLine("   topic:", 0);
    try std.testing.expect(t.token_type == .upa_header);
    try std.testing.expectEqual(@as(usize, 0), t.indent);
}

test "trailing tab and CR are ignored" {
    const t = tokenizeLine("topic:\t\r", 0);
    try std.testing.expect(t.token_type == .upa_header);
    try std.testing.expectEqualStrings("topic", t.name);
}

test "empty names are invalid" {
    try std.testing.expect(tokenizeLine(":", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("   :", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("[]", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("[  ]", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("||", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("|", 0).token_type == .invalid);
}

test "a line starting with [ or | is never a topic" {
    try std.testing.expect(tokenizeLine("[note]:", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("|link|:", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("[open:", 0).token_type == .invalid);
    try std.testing.expect(tokenizeLine("a [b]:", 0).token_type == .upa_header);
}
