//! Structural rules for gtext bodies, used by the TUI editor to decide what
//! may be typed, what Enter does, and how an invalid line is repaired.
//! Pure functions over the body text; only the repair functions allocate.
//!
//! A body is a list of lines. Leading indentation gives the level (one tab,
//! or eight spaces, per level; see `lexer.leadingIndent`). The parent of a
//! line at level L is the nearest earlier non-empty line at level L-1, as
//! long as no shallower line comes in between. The parent decides what the
//! line may be:
//!   level 0, or parent is a connection -> topic   `name:`
//!   parent is a topic                  -> item    `[sentence]` or `|connection|`
//!   parent is a sentence or invalid    -> nothing
//! These are the same rules `tree.buildTree` applies, so a line is valid here
//! exactly when the parser does not mark it invalid.

const std = @import("std");
const lexer = @import("lexer.zig");

/// What a line at some level may be.
pub const Kind = enum { topic, item, none };

pub const LineType = enum { empty, topic, sentence, connection, invalid };

pub const Line = struct {
    /// Offset of the first byte of the line.
    start: usize,
    /// Offset of the '\n' that ends the line, or the body length.
    end: usize,
    /// Offset of the first byte after the indentation.
    text_start: usize,
    level: usize,
    line_type: LineType,

    /// True when the line holds nothing but indentation (or nothing at all).
    pub fn isBlank(self: Line) bool {
        return self.line_type == .empty;
    }
};

pub const ValidatedLine = struct {
    line: Line,
    valid: bool,
};

/// Deepest level tracked. Lines nested deeper than this are treated as
/// invalid (far beyond anything written by hand).
pub const max_depth: usize = 64;

/// Line containing `offset` (an offset on a '\n' belongs to the line it ends).
pub fn lineAt(body: []const u8, offset: usize) Line {
    const off = @min(offset, body.len);
    var start = off;
    while (start > 0 and body[start - 1] != '\n') start -= 1;
    var end = off;
    while (end < body.len and body[end] != '\n') end += 1;
    return describe(body, start, end);
}

fn describe(body: []const u8, start: usize, end: usize) Line {
    const tok = lexer.tokenizeLine(body[start..end], start);
    const lead = lexer.leadingIndent(body[start..end]);
    return .{
        .start = start,
        .end = end,
        .text_start = start + lead.end,
        .level = tok.indent,
        .line_type = switch (tok.token_type) {
            .empty => .empty,
            .upa_header => .topic,
            .sentence => .sentence,
            .connection => .connection,
            .invalid => .invalid,
        },
    };
}

fn kindUnder(parent: LineType) Kind {
    return switch (parent) {
        .topic => .item,
        .connection => .topic,
        else => .none,
    };
}

/// Single pass over a body, line by line, reporting whether each line is
/// valid in its position. Also used to get the structure in force just
/// before a given line (see `contextBefore`).
pub const Scanner = struct {
    body: []const u8,
    pos: usize = 0,
    finished: bool = false,
    /// Type of the last non-empty line seen at each level (`.invalid` for
    /// invalid lines and for skipped levels).
    types: [max_depth]LineType = undefined,
    /// Levels 0..depth-1 of `types` are in force.
    depth: usize = 0,

    pub fn init(body: []const u8) Scanner {
        return .{ .body = body };
    }

    pub fn next(self: *Scanner) ?ValidatedLine {
        if (self.finished) return null;
        var end = self.pos;
        while (end < self.body.len and self.body[end] != '\n') end += 1;
        const line = describe(self.body, self.pos, end);
        if (end >= self.body.len) self.finished = true else self.pos = end + 1;

        if (line.line_type == .empty) return .{ .line = line, .valid = true };
        const kind = self.kindFor(line.level);
        const valid = switch (line.line_type) {
            .topic => kind == .topic,
            .sentence, .connection => kind == .item,
            .empty, .invalid => false,
        };
        self.push(line.level, if (valid) line.line_type else .invalid);
        return .{ .line = line, .valid = valid };
    }

    /// What a line at `level` may be, given the lines seen so far.
    pub fn kindFor(self: *const Scanner, level: usize) Kind {
        if (level == 0) return .topic;
        if (level - 1 >= self.depth) return .none;
        return kindUnder(self.types[level - 1]);
    }

    /// Deepest level a new line may take after the lines seen so far: one
    /// below the last topic or connection, else the last line's own level.
    pub fn maxLevel(self: *const Scanner) usize {
        if (self.depth == 0) return 0;
        return switch (self.types[self.depth - 1]) {
            .topic, .connection => self.depth,
            else => self.depth - 1,
        };
    }

    fn push(self: *Scanner, level: usize, line_type: LineType) void {
        if (level >= max_depth) return;
        var i = self.depth;
        while (i < level) : (i += 1) self.types[i] = .invalid;
        self.types[level] = line_type;
        self.depth = level + 1;
    }
};

/// Structure in force just before the line starting at `line_start`.
pub fn contextBefore(body: []const u8, line_start: usize) Scanner {
    var s = Scanner.init(body);
    while (!s.finished and s.pos < line_start) _ = s.next();
    return s;
}

/// What a line at `level`, starting at `line_start`, may be.
pub fn kindForLevel(body: []const u8, line_start: usize, level: usize) Kind {
    return contextBefore(body, line_start).kindFor(level);
}

pub fn lineIsValid(body: []const u8, line: Line) bool {
    return switch (line.line_type) {
        .empty => true,
        .invalid => false,
        .topic => kindForLevel(body, line.start, line.level) == .topic,
        .sentence, .connection => kindForLevel(body, line.start, line.level) == .item,
    };
}

pub const Enter = struct {
    /// Where the new line goes: the end of the current line (before its '\n').
    insert_at: usize,
    /// Level of the new line.
    level: usize,
};

/// What Enter does with the cursor anywhere on a line. Null when Enter is not
/// allowed: the line is empty, invalid where it stands, or not yet complete
/// (a topic without its ':', a sentence without ']', a connection without its
/// closing '|'). A topic or connection opens a line one level deeper; a
/// sentence opens a sibling line at its own level. Enter never splits a line.
pub fn enterAction(body: []const u8, cursor: usize) ?Enter {
    const line = lineAt(body, cursor);
    if (line.line_type == .empty or !lineIsValid(body, line)) return null;
    const level = switch (line.line_type) {
        .topic, .connection => line.level + 1,
        .sentence => line.level,
        .empty, .invalid => unreachable,
    };
    return .{ .insert_at = line.end, .level = level };
}

/// Whether `ch` may start a line of the given kind. A topic may start with
/// anything except '[', '|' or whitespace; an item must start with '[' or '|'.
pub fn acceptsFirstChar(kind: Kind, ch: u8) bool {
    if (ch == ' ' or ch == '\t') return false;
    return switch (kind) {
        .topic => ch != '[' and ch != '|',
        .item => ch == '[' or ch == '|',
        .none => false,
    };
}

/// Next shallower level, below `level`, that a line at `line_start` may take.
pub fn shallowerLevel(body: []const u8, line_start: usize, level: usize) ?usize {
    const ctx = contextBefore(body, line_start);
    var l = level;
    while (l > 0) {
        l -= 1;
        if (ctx.kindFor(l) != .none) return l;
    }
    return null;
}

/// Next deeper level, above `level`, that a line at `line_start` may take.
pub fn deeperLevel(body: []const u8, line_start: usize, level: usize) ?usize {
    const ctx = contextBefore(body, line_start);
    const max = ctx.maxLevel();
    var l = level;
    while (l < max) {
        l += 1;
        if (ctx.kindFor(l) != .none) return l;
    }
    return null;
}

fn trimRight(s: []const u8) []const u8 {
    var e = s.len;
    while (e > 0 and (s[e - 1] == ' ' or s[e - 1] == '\t' or s[e - 1] == '\r')) e -= 1;
    return s[0..e];
}

fn trim(s: []const u8) []const u8 {
    var b: usize = 0;
    while (b < s.len and (s[b] == ' ' or s[b] == '\t')) b += 1;
    return trimRight(s[b..]);
}

/// Text of a line without its indentation and trailing whitespace. This is
/// what a path step is compared against.
pub fn lineText(body: []const u8, line: Line) []const u8 {
    return trimRight(body[line.text_start..line.end]);
}

// ----------------------------------------------------------------------------
// Canonical form
// ----------------------------------------------------------------------------

/// Canonical form of a body, written by every CLI write and by the editor on
/// exit:
///   - indentation is one tab per level (eight spaces count as one level;
///     fewer than eight leftover spaces are dropped);
///   - trailing spaces, tabs and CR are removed from every line;
///   - blank lines hold nothing; leading and trailing blank lines are
///     removed, interior ones are kept;
///   - no trailing newline.
/// The text of each line is otherwise unchanged. Caller owns the result.
pub fn canonicalize(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    var blanks: usize = 0;
    var any = false;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |raw| {
        const lead = lexer.leadingIndent(raw);
        const text = trimRight(raw[lead.end..]);
        if (text.len == 0) {
            if (any) blanks += 1;
            continue;
        }
        if (any) try out.appendNTimes('\n', blanks + 1);
        blanks = 0;
        try out.appendNTimes('\t', lead.level);
        try out.appendSlice(text);
        any = true;
    }
    return out.toOwnedSlice();
}

/// First line that is invalid where it stands, with its 1-based number.
pub const Invalid = struct { line: Line, number: usize };

pub fn firstInvalid(body: []const u8) ?Invalid {
    var s = Scanner.init(body);
    var number: usize = 1;
    while (s.next()) |vl| : (number += 1) {
        if (!vl.valid) return .{ .line = vl.line, .number = number };
    }
    return null;
}

/// The 1-based numbers of the lines that are invalid where they stand,
/// written to `buf` as "3,7,12" (for diagnostics). Empty when every line is
/// valid. When the numbers do not all fit, the list ends in "...".
pub fn invalidLineNumbers(body: []const u8, buf: []u8) []const u8 {
    const more = "...";
    var w: usize = 0;
    var s = Scanner.init(body);
    var number: usize = 1;
    while (s.next()) |vl| : (number += 1) {
        if (vl.valid) continue;
        var digits: [20]u8 = undefined;
        const text = std.fmt.bufPrint(&digits, "{d}", .{number}) catch unreachable;
        const comma: usize = if (w == 0) 0 else 1;
        // Room is kept for the mark that says the list was cut.
        if (w + comma + text.len + more.len > buf.len) {
            if (w + more.len <= buf.len) {
                @memcpy(buf[w..][0..more.len], more);
                w += more.len;
            }
            break;
        }
        if (comma == 1) {
            buf[w] = ',';
            w += 1;
        }
        @memcpy(buf[w..][0..text.len], text);
        w += text.len;
    }
    return buf[0..w];
}

/// Byte range that removes `line` from the body together with one newline:
/// the one after it, or the one before it when it is the last line.
fn lineRemovalRange(line: Line, body_len: usize) struct { start: usize, end: usize } {
    if (line.end < body_len) return .{ .start = line.start, .end = line.end + 1 };
    if (line.start > 0) return .{ .start = line.start - 1, .end = line.end };
    return .{ .start = line.start, .end = line.end };
}

pub const Pruned = struct {
    /// The new body, canonical. Caller owns it.
    body: []u8,
    /// Number of lines removed.
    removed: usize,
};

/// Why a line that is invalid where it stands is rejected, in words.
pub fn invalidReason(body: []const u8, line: Line) []const u8 {
    const kind = kindForLevel(body, line.start, line.level);
    if (kind == .none) return "nothing may be at this level here (only under a topic (upa) or a |connection|, one level deeper)";
    if (line.line_type == .invalid) {
        return if (kind == .topic)
            "a topic (upa) is expected here: a non-empty name ending in ':' that does not start with '[' or '|'"
        else
            "a [sentence] or |connection| with a non-empty name is expected here";
    }
    return if (kind == .topic)
        "a topic (upa) 'name:' is expected here, not a sentence or connection"
    else
        "a [sentence] or |connection| is expected here, not a topic (upa)";
}

/// Body with invalid lines removed, one at a time from the top, until none
/// remain (removing a line can leave the lines under it without a parent),
/// then canonicalized. When `removed_log` is given, the text of every removed
/// line is appended to it, one per line.
pub fn pruneInvalid(allocator: std.mem.Allocator, body: []const u8, removed_log: ?*std.ArrayList(u8)) !Pruned {
    var current = try allocator.dupe(u8, body);
    defer allocator.free(current);
    var removed: usize = 0;
    while (firstInvalid(current)) |bad| {
        if (removed_log) |log| {
            try log.appendSlice(lineText(current, bad.line));
            try log.append('\n');
        }
        const r = lineRemovalRange(bad.line, current.len);
        const next = try std.mem.concat(allocator, u8, &.{ current[0..r.start], current[r.end..] });
        allocator.free(current);
        current = next;
        removed += 1;
    }
    return .{ .body = try canonicalize(allocator, current), .removed = removed };
}

// ----------------------------------------------------------------------------
// Repair
// ----------------------------------------------------------------------------

/// Repaired text (indentation + content, no '\n') for the line starting at
/// `line_start`, or null when the line has no usable name and should be
/// deleted:
///   1. a line too deep for its position moves up to the deepest valid level;
///   2. where a topic is expected, trailing ':' are removed first, then the
///      surrounding [ ] or | |, and one ':' is added;
///   3. where an item is expected, trailing ':' are removed, an open '[' or
///      '|' is closed, and text with neither is wrapped in [ ];
///   4. a name that is blank after this means the line is deleted;
///   5. indentation is written as tabs.
/// Caller owns the result.
pub fn repairLine(allocator: std.mem.Allocator, body: []const u8, line_start: usize) !?[]u8 {
    const line = lineAt(body, line_start);
    const ctx = contextBefore(body, line.start);
    var level = @min(line.level, max_depth - 1);
    while (level > 0 and ctx.kindFor(level) == .none) level -= 1;
    const kind = ctx.kindFor(level);
    const raw = std.mem.trimRight(u8, trim(body[line.text_start..line.end]), ": \t");

    var open: u8 = 0;
    var name: []const u8 = raw;
    if (raw.len > 0 and (raw[0] == '[' or raw[0] == '|')) {
        open = raw[0];
        const close: u8 = if (open == '[') ']' else '|';
        name = raw[1..];
        if (name.len > 0 and name[name.len - 1] == close) name = name[0 .. name.len - 1];
    }
    switch (kind) {
        // A topic name may not start with '[' or '|' nor end with ':'.
        .topic => name = std.mem.trimRight(u8, std.mem.trimLeft(u8, name, "[| \t"), ": \t"),
        .item => name = trim(name),
        // Level 0 always accepts a topic, so the loop above never ends here.
        .none => unreachable,
    }
    if (name.len == 0) return null;

    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.appendNTimes('\t', level);
    switch (kind) {
        .topic => {
            try out.appendSlice(name);
            try out.append(':');
        },
        .item => {
            try out.append(if (open == '|') '|' else '[');
            try out.appendSlice(name);
            try out.append(if (open == '|') '|' else ']');
        },
        .none => unreachable,
    }
    return try out.toOwnedSlice();
}

/// One repair applied to a body: the bytes `start..start+old_len` of the old
/// body became `start..start+new_len` of the new one (new_len is 0 when the
/// line was deleted).
pub const Repair = struct {
    /// The whole new body. Caller owns it.
    body: []u8,
    start: usize,
    old_len: usize,
    new_len: usize,
};

/// Body with the line starting at `line_start` repaired, or deleted when it
/// has no usable name (see `repairLine`).
pub fn repairLineInBody(allocator: std.mem.Allocator, body: []const u8, line_start: usize) !Repair {
    const line = lineAt(body, line_start);
    if (try repairLine(allocator, body, line.start)) |fixed| {
        defer allocator.free(fixed);
        return .{
            .body = try std.mem.concat(allocator, u8, &.{ body[0..line.start], fixed, body[line.end..] }),
            .start = line.start,
            .old_len = line.end - line.start,
            .new_len = fixed.len,
        };
    }
    const r = lineRemovalRange(line, body.len);
    return .{
        .body = try std.mem.concat(allocator, u8, &.{ body[0..r.start], body[r.end..] }),
        .start = r.start,
        .old_len = r.end - r.start,
        .new_len = 0,
    };
}

/// Body with every invalid line repaired or deleted, top to bottom. Caller
/// owns it.
pub fn repairAll(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    var current = try allocator.dupe(u8, body);
    errdefer allocator.free(current);
    while (firstInvalid(current)) |bad| {
        const r = try repairLineInBody(allocator, current, bad.line.start);
        allocator.free(current);
        current = r.body;
    }
    return current;
}

// ----------------------------------------------------------------------------
// Paths
// ----------------------------------------------------------------------------
//
// A path names one line by the chain of lines leading to it from level 0:
//
//   path  = step { "/" step }
//   step  = the exact text of a line, delimiters included, with "/" written
//           as "\/" and "\" as "\\"; spaces around a step are ignored
//
// The chain follows the nesting rules: the first step is a topic; after a
// topic comes a sentence or a connection; after a connection, a topic; a
// sentence can only be the last step. Example:
//
//   project ideas:/|related reading|/books to check:
//
// Each step must match exactly one valid line among the children of the
// previous step's line (or among the level-0 lines for the first step).

pub const PathError = error{ EmptyPath, EmptyStep, BadEscape, BadStep, BadChain, TooDeep, NoSpace };

pub const Path = struct {
    steps: [max_depth][]const u8 = undefined,
    kinds: [max_depth]LineType = undefined,
    len: usize = 0,

    /// Kind of the line the path names.
    pub fn targetKind(self: *const Path) LineType {
        return self.kinds[self.len - 1];
    }

    fn add(self: *Path, raw: []const u8) PathError!void {
        const step = trim(raw);
        if (step.len == 0) return error.EmptyStep;
        if (self.len == max_depth) return error.TooDeep;
        const kind: LineType = switch (lexer.classifyText(step).token_type) {
            .upa_header => .topic,
            .sentence => .sentence,
            .connection => .connection,
            .invalid, .empty => return error.BadStep,
        };
        const allowed = if (self.len == 0)
            kind == .topic
        else switch (self.kinds[self.len - 1]) {
            .topic => kind == .sentence or kind == .connection,
            .connection => kind == .topic,
            else => false,
        };
        if (!allowed) return error.BadChain;
        self.steps[self.len] = step;
        self.kinds[self.len] = kind;
        self.len += 1;
    }
};

/// Parse a path. Unescaped step text is written to `buf` (the returned
/// steps point into it), so `buf` must outlive the path; `text.len` bytes
/// are always enough.
pub fn parsePath(text: []const u8, buf: []u8) PathError!Path {
    if (trim(text).len == 0) return error.EmptyPath;
    var path = Path{};
    var w: usize = 0;
    var step_start: usize = 0;
    var i: usize = 0;
    while (true) {
        if (i == text.len or text[i] == '/') {
            try path.add(buf[step_start..w]);
            if (i == text.len) return path;
            i += 1;
            step_start = w;
            continue;
        }
        var c = text[i];
        if (c == '\\') {
            if (i + 1 >= text.len or (text[i + 1] != '/' and text[i + 1] != '\\')) return error.BadEscape;
            i += 1;
            c = text[i];
        }
        if (w >= buf.len) return error.NoSpace;
        buf[w] = c;
        w += 1;
        i += 1;
    }
}

/// The line a path names and the end of its subtree.
pub const Target = struct {
    line: Line,
    /// End of the last line under `line` (offset of its '\n' or the body
    /// end), or `line.end` when nothing is under it. Blank lines after the
    /// last line under it are not part of the subtree.
    subtree_end: usize,
};

pub const ResolveError = error{ PathNotFound, PathAmbiguous };

/// End of the subtree of `line`: every following line deeper than it, up to
/// the first non-blank line at its level or shallower.
pub fn subtreeEnd(body: []const u8, line: Line) usize {
    var end = line.end;
    var pos = line.end;
    while (pos < body.len) {
        const start = pos + 1;
        var e = start;
        while (e < body.len and body[e] != '\n') e += 1;
        const l = describe(body, start, e);
        if (l.line_type != .empty) {
            if (l.level <= line.level) break;
            end = e;
        }
        pos = e;
    }
    return end;
}

/// Find the line a path names. Step N matches valid lines at level N; the
/// search for each step is limited to the subtree of the previous match.
pub fn resolvePath(body: []const u8, path: *const Path) ResolveError!Target {
    var failed_step: usize = 0;
    return resolvePathAt(body, path, &failed_step);
}

/// `resolvePath`, also reporting the index of the step that failed.
pub fn resolvePathAt(body: []const u8, path: *const Path, failed_step: *usize) ResolveError!Target {
    var lo: usize = 0;
    var hi: usize = body.len;
    var target: ?Target = null;
    for (path.steps[0..path.len], 0..) |step, depth| {
        failed_step.* = depth;
        var match: ?Line = null;
        var s = Scanner.init(body);
        while (s.next()) |vl| {
            const l = vl.line;
            if (l.start < lo) continue;
            if (l.end > hi) break;
            if (!vl.valid or l.line_type == .empty or l.level != depth) continue;
            if (!std.mem.eql(u8, lineText(body, l), step)) continue;
            if (match != null) return error.PathAmbiguous;
            match = l;
        }
        const m = match orelse return error.PathNotFound;
        target = .{ .line = m, .subtree_end = subtreeEnd(body, m) };
        lo = m.end + 1;
        hi = target.?.subtree_end;
    }
    return target orelse error.PathNotFound;
}

/// The nearest earlier non-blank line shallower than `line` (its parent when
/// the body is valid), or null for a top-level line.
pub fn parentLine(body: []const u8, line: Line) ?Line {
    var pos = line.start;
    while (line.level > 0 and pos > 0) {
        const prev = lineAt(body, pos - 1);
        if (prev.line_type != .empty and prev.level < line.level) return prev;
        pos = prev.start;
    }
    return null;
}

/// The line starting at `line_start` and the lines it is nested under, top
/// level first (see `parentLine`). When `out` is too short, the deepest
/// `out.len` lines are kept.
pub fn ancestors(body: []const u8, line_start: usize, out: []Line) []Line {
    if (out.len == 0) return out;
    var i = out.len - 1;
    out[i] = lineAt(body, line_start);
    while (i > 0) {
        const parent = parentLine(body, out[i]) orelse break;
        i -= 1;
        out[i] = parent;
    }
    const n = out.len - i;
    std.mem.copyForwards(Line, out[0..n], out[i..]);
    return out[0..n];
}

/// The path text naming `chain` (top level first, as from `ancestors`):
/// line texts joined by '/', with '/' and '\' escaped. Null when `buf` is
/// too small.
pub fn formatPath(body: []const u8, chain: []const Line, buf: []u8) ?[]const u8 {
    var w: usize = 0;
    for (chain, 0..) |line, i| {
        if (i > 0) {
            if (w >= buf.len) return null;
            buf[w] = '/';
            w += 1;
        }
        for (lineText(body, line)) |c| {
            if (c == '/' or c == '\\') {
                if (w >= buf.len) return null;
                buf[w] = '\\';
                w += 1;
            }
            if (w >= buf.len) return null;
            buf[w] = c;
            w += 1;
        }
    }
    return buf[0..w];
}

// ----------------------------------------------------------------------------
// Entry paths
// ----------------------------------------------------------------------------
//
// The CLI names an entry, or a line in its body, with an entry path: the
// entry's gid, optionally followed by '/' and a path as above:
//
//   g00000012                                  the whole entry
//   g00000012/project ideas:/|related reading|  one line and what is under it

pub const EntryPathError = error{ EmptyPath, BadGid, EmptyStep };

pub const EntryPath = struct {
    gid: []const u8,
    /// The path text after the gid (not yet parsed), or null for the whole
    /// entry.
    path: ?[]const u8,
};

/// Split an entry path into its gid and the path text after it. A gid is
/// 'g' followed by digits.
pub fn splitEntryPath(text: []const u8) EntryPathError!EntryPath {
    const t = trim(text);
    if (t.len == 0) return error.EmptyPath;
    const slash = std.mem.indexOfScalar(u8, t, '/');
    const gid = trim(if (slash) |i| t[0..i] else t);
    if (!isGid(gid)) return error.BadGid;
    const sep = slash orelse return .{ .gid = gid, .path = null };
    const rest = t[sep + 1 ..];
    if (trim(rest).len == 0) return error.EmptyStep;
    return .{ .gid = gid, .path = rest };
}

fn isGid(s: []const u8) bool {
    if (s.len < 2 or s[0] != 'g') return false;
    for (s[1..]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// The target line and everything under it, moved to the top level: the
/// chunk shape `appendAt` and `rewriteAt` take, so it can be edited and
/// written back at the same path. `body` must be canonical (tab indentation).
/// Caller owns the result.
pub fn extractAt(allocator: std.mem.Allocator, body: []const u8, target: Target) ![]u8 {
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    const level = target.line.level;
    var it = std.mem.splitScalar(u8, body[target.line.start..target.subtree_end], '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try out.append('\n');
        first = false;
        var drop: usize = 0;
        while (drop < level and drop < l.len and l[drop] == '\t') drop += 1;
        try out.appendSlice(l[drop..]);
    }
    return out.toOwnedSlice();
}

// ----------------------------------------------------------------------------
// Editing at a path
// ----------------------------------------------------------------------------
//
// A chunk written at a path starts with the target line itself, at level 0,
// restated or renamed but of the same kind; every other line of the chunk is
// at level 1 or deeper and is placed under it. The chunk is moved to the
// target's level. Whatever level you write at, you rewrite that line.

pub const EditError = error{ OutOfMemory, EmptyChunk, ChunkRootMissing, ChunkHasSiblings, ChunkKindMismatch };

const Chunk = struct {
    /// Canonical chunk text; owned.
    text: []u8,
    /// The root line (level 0, no indentation).
    root: []const u8,
    /// Lines after the root (canonical, may be empty).
    rest: []const u8,
};

fn prepareChunk(allocator: std.mem.Allocator, chunk: []const u8, kind: LineType) EditError!Chunk {
    const text = try canonicalize(allocator, chunk);
    errdefer allocator.free(text);
    if (text.len == 0) return error.EmptyChunk;
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const root_line = describe(text, 0, nl);
    if (root_line.level != 0) return error.ChunkRootMissing;
    if (root_line.line_type != kind) return error.ChunkKindMismatch;
    const rest = if (nl < text.len) text[nl + 1 ..] else text[text.len..];
    var it = std.mem.splitScalar(u8, rest, '\n');
    while (it.next()) |l| {
        if (l.len > 0 and l[0] != '\t') return error.ChunkHasSiblings;
    }
    return .{ .text = text, .root = text[0..nl], .rest = rest };
}

/// Append `lines` (canonical) to `out`, each moved `level` levels deeper.
fn appendRebased(out: *std.ArrayList(u8), lines: []const u8, level: usize) !void {
    var it = std.mem.splitScalar(u8, lines, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try out.append('\n');
        first = false;
        if (l.len > 0) try out.appendNTimes('\t', level);
        try out.appendSlice(l);
    }
}

/// Append at a path: the target line becomes the chunk's root line and the
/// chunk's other lines are added after the target's existing children,
/// which are kept. Caller owns the result and validates it.
pub fn appendAt(allocator: std.mem.Allocator, body: []const u8, target: Target, chunk: []const u8) EditError![]u8 {
    const c = try prepareChunk(allocator, chunk, target.line.line_type);
    defer allocator.free(c.text);
    const level = target.line.level;
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.appendSlice(body[0..target.line.start]);
    try out.appendNTimes('\t', level);
    try out.appendSlice(c.root);
    try out.appendSlice(body[target.line.end..target.subtree_end]);
    if (c.rest.len > 0) {
        try out.append('\n');
        try appendRebased(&out, c.rest, level);
    }
    try out.appendSlice(body[target.subtree_end..]);
    return out.toOwnedSlice();
}

/// Rewrite at a path: the target line and everything under it are replaced
/// by the chunk. Caller owns the result and validates it.
pub fn rewriteAt(allocator: std.mem.Allocator, body: []const u8, target: Target, chunk: []const u8) EditError![]u8 {
    const c = try prepareChunk(allocator, chunk, target.line.line_type);
    defer allocator.free(c.text);
    var out = std.ArrayList(u8).init(allocator);
    errdefer out.deinit();
    try out.appendSlice(body[0..target.line.start]);
    try appendRebased(&out, c.text, target.line.level);
    try out.appendSlice(body[target.subtree_end..]);
    return out.toOwnedSlice();
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const tree = @import("tree.zig");
const Node = @import("types.zig").Node;

fn validity(body: []const u8, out: []bool) usize {
    var s = Scanner.init(body);
    var n: usize = 0;
    while (s.next()) |vl| : (n += 1) out[n] = vl.valid;
    return n;
}

/// The scanner agrees with the parser tree on which lines are invalid.
fn expectMatchesParser(body: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try tree.buildTree(arena.allocator(), body);
    var parser_invalid = std.ArrayList(usize).init(testing.allocator);
    defer parser_invalid.deinit();
    try collectInvalidLines(root, &parser_invalid);

    var s = Scanner.init(body);
    var line_no: usize = 1;
    while (s.next()) |vl| : (line_no += 1) {
        const parser_says_invalid = std.mem.indexOfScalar(usize, parser_invalid.items, line_no) != null;
        try testing.expectEqual(parser_says_invalid, !vl.valid);
    }
}

fn collectInvalidLines(node: *Node, out: *std.ArrayList(usize)) !void {
    if (node.node_type == .invalid) try out.append(node.line_number);
    for (node.children.items) |child| try collectInvalidLines(child, out);
}

test "valid nesting: topic > sentence/connection > topic" {
    const body = "project:\n\t[goal]\n\t|reading|\n\t\tbooks:\n\t\t\t[pragmatic]\n";
    var v: [8]bool = undefined;
    const n = validity(body, &v);
    try testing.expectEqual(@as(usize, 6), n); // last line is the empty one after '\n'
    for (v[0..n]) |ok| try testing.expect(ok);
    try expectMatchesParser(body);
}

test "eight spaces count like a tab" {
    const body = "project:\n        [goal]";
    var v: [4]bool = undefined;
    const n = validity(body, &v);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(v[0] and v[1]);
}

test "invalid placements match the parser" {
    try expectMatchesParser("[orphan sentence]\ntopic:\n\ttopic under topic:\n\t\t[under invalid]\n");
    try expectMatchesParser("topic:\n\t[s]\n\t\t[under sentence]\n");
    try expectMatchesParser("topic:\n\t\t\t[too deep]\n\t\t[still under skipped level]\n\t[fine]\n");
    try expectMatchesParser("topic:\n\n\t[blank lines are ignored]\nplain words\n");
}

test "kind at a level follows the parent" {
    const body = "t:\n\t|c|\n\t\tinner:\n";
    try testing.expectEqual(Kind.topic, kindForLevel(body, body.len, 0));
    try testing.expectEqual(Kind.item, kindForLevel(body, body.len, 1));
    try testing.expectEqual(Kind.topic, kindForLevel(body, body.len, 2));
    try testing.expectEqual(Kind.item, kindForLevel(body, body.len, 3));
    try testing.expectEqual(Kind.none, kindForLevel(body, body.len, 4));
}

test "enter: topic and connection go deeper, sentence opens a sibling" {
    const body = "t:\n\t[s]\n\t|c|";
    const on_topic = enterAction(body, 1).?;
    try testing.expectEqual(@as(usize, 2), on_topic.insert_at);
    try testing.expectEqual(@as(usize, 1), on_topic.level);
    const on_sentence = enterAction(body, 4).?;
    try testing.expectEqual(@as(usize, 1), on_sentence.level);
    const on_connection = enterAction(body, body.len).?;
    try testing.expectEqual(body.len, on_connection.insert_at);
    try testing.expectEqual(@as(usize, 2), on_connection.level);
}

test "enter is blocked on incomplete, empty or misplaced lines" {
    try testing.expect(enterAction("topic without colon", 3) == null);
    try testing.expect(enterAction("t:\n\t[open sentence", 6) == null);
    try testing.expect(enterAction("t:\n\t|open link", 6) == null);
    try testing.expect(enterAction("t:\n\t|", 4) == null);
    try testing.expect(enterAction("t:\n\t", 4) == null);
    try testing.expect(enterAction("[orphan]", 2) == null);
}

test "first character filter" {
    try testing.expect(acceptsFirstChar(.topic, 'p'));
    try testing.expect(!acceptsFirstChar(.topic, '['));
    try testing.expect(!acceptsFirstChar(.topic, '|'));
    try testing.expect(acceptsFirstChar(.item, '['));
    try testing.expect(acceptsFirstChar(.item, '|'));
    try testing.expect(!acceptsFirstChar(.item, 'x'));
    try testing.expect(!acceptsFirstChar(.item, ' '));
    try testing.expect(!acceptsFirstChar(.none, '['));
}

test "left/right level limits" {
    // New empty line under a connection under a topic.
    const body = "t:\n\t|c|\n\t\t";
    const line_start = body.len - 2;
    try testing.expectEqual(@as(?usize, 1), shallowerLevel(body, line_start, 2));
    try testing.expectEqual(@as(?usize, 0), shallowerLevel(body, line_start, 1));
    try testing.expectEqual(@as(?usize, null), shallowerLevel(body, line_start, 0));
    try testing.expectEqual(@as(?usize, 2), deeperLevel(body, line_start, 1));
    try testing.expectEqual(@as(?usize, null), deeperLevel(body, line_start, 2));
    // After a sentence, the deepest level is the sentence's own.
    const after_sentence = "t:\n\t[s]\n";
    try testing.expectEqual(@as(?usize, null), deeperLevel(after_sentence, after_sentence.len, 1));
}

fn expectRepair(body: []const u8, line_start: usize, expected: []const u8) !void {
    const fixed = (try repairLine(testing.allocator, body, line_start)) orelse return error.TestExpectedRepair;
    defer testing.allocator.free(fixed);
    try testing.expectEqualStrings(expected, fixed);
}

fn expectDeleted(body: []const u8, line_start: usize) !void {
    const fixed = try repairLine(testing.allocator, body, line_start);
    defer if (fixed) |f| testing.allocator.free(f);
    try testing.expect(fixed == null);
}

test "repair: topic expected" {
    try expectRepair("missing colon", 0, "missing colon:");
    try expectRepair("[was a sentence]", 0, "was a sentence:");
    try expectRepair("t:\n\t|c|\n\t\t|not a topic|", 8, "\t\tnot a topic:");
    try expectRepair("[note]:", 0, "note:");
    try expectRepair("|link|:", 0, "link:");
}

test "repair: item expected" {
    try expectRepair("t:\n\tplain words", 3, "\t[plain words]");
    try expectRepair("t:\n\t[open", 3, "\t[open]");
    try expectRepair("t:\n\t|open", 3, "\t|open|");
    try expectRepair("t:\n\twas a topic:", 3, "\t[was a topic]");
}

test "repair: a line with no name is deleted" {
    try expectDeleted(":", 0);
    try expectDeleted("  ::", 0);
    try expectDeleted("[ ]", 0);
    try expectDeleted("t:\n\t[", 3);
    try expectDeleted("t:\n\t[ ]", 3);
    try expectDeleted("t:\n\t||", 3);
    try expectDeleted("t:\n\t|", 3);
}

test "repair: too deep moves up, spaces become tabs" {
    try expectRepair("t:\n\t\t\t[too deep]", 3, "\t[too deep]");
    try expectRepair("t:\n\t[s]\n\t\t[under sentence]", 8, "\t[under sentence]");
    try expectRepair("t:\n        plain", 3, "\t[plain]");
}

test "repairAll leaves no invalid lines" {
    const body = "[orphan]\nt:\n\tplain\n\t\t\tdeep:\n\t[s]\n\t\tunder sentence\n|link\n";
    const fixed = try repairAll(testing.allocator, body);
    defer testing.allocator.free(fixed);
    var s = Scanner.init(fixed);
    while (s.next()) |vl| try testing.expect(vl.valid);
    try expectMatchesParser(fixed);
}

test "repairAll deletes lines with no name" {
    const fixed = try repairAll(testing.allocator, "t:\n\t[]\n:\n\t[x]");
    defer testing.allocator.free(fixed);
    try testing.expectEqualStrings("t:\n\t[x]", fixed);
}

test "repairLineInBody reports the changed range" {
    const body = "t:\n\tplain\nnext:";
    const r = try repairLineInBody(testing.allocator, body, 3);
    defer testing.allocator.free(r.body);
    try testing.expectEqualStrings("t:\n\t[plain]\nnext:", r.body);
    try testing.expectEqual(@as(usize, 3), r.start);
    try testing.expectEqual(@as(usize, 6), r.old_len);
    try testing.expectEqual(@as(usize, 8), r.new_len);
}

test "repairLineInBody deletes a line with its newline" {
    const middle = try repairLineInBody(testing.allocator, "t:\n\t[\nnext:", 3);
    defer testing.allocator.free(middle.body);
    try testing.expectEqualStrings("t:\nnext:", middle.body);
    try testing.expectEqual(@as(usize, 3), middle.start);
    try testing.expectEqual(@as(usize, 3), middle.old_len);
    try testing.expectEqual(@as(usize, 0), middle.new_len);

    const last = try repairLineInBody(testing.allocator, "t:\n\t[", 3);
    defer testing.allocator.free(last.body);
    try testing.expectEqualStrings("t:", last.body);
    try testing.expectEqual(@as(usize, 2), last.start);
    try testing.expectEqual(@as(usize, 3), last.old_len);
}

fn expectCanonical(body: []const u8, expected: []const u8) !void {
    const c = try canonicalize(testing.allocator, body);
    defer testing.allocator.free(c);
    try testing.expectEqualStrings(expected, c);
}

test "canonical form" {
    try expectCanonical("  \r\na:  \r\n        [x]\t\n\n\n", "a:\n\t[x]");
    try expectCanonical("a:\n   \n\t[x]", "a:\n\n\t[x]");
    try expectCanonical("a:\n   \t[x]", "a:\n\t[x]");
    try expectCanonical("a:\n\t|c|\n\t        b:", "a:\n\t|c|\n\t\tb:");
    try expectCanonical("", "");
    try expectCanonical(" \n\t\n", "");
}

test "prune removes invalid lines until none remain" {
    var log = std.ArrayList(u8).init(testing.allocator);
    defer log.deinit();
    const p = try pruneInvalid(testing.allocator, "[orphan]\n\t[x]\nt:\n\tplain\n\t[ok]\n|", &log);
    defer testing.allocator.free(p.body);
    try testing.expectEqualStrings("t:\n\t[ok]", p.body);
    try testing.expectEqual(@as(usize, 4), p.removed);
    try testing.expectEqualStrings("[orphan]\n[x]\nplain\n|\n", log.items);

    const q = try pruneInvalid(testing.allocator, "t:\n\tbad\n\t\tdeep:\n\t[ok]", null);
    defer testing.allocator.free(q.body);
    try testing.expectEqualStrings("t:\n\t[ok]", q.body);
    try testing.expectEqual(@as(usize, 2), q.removed);

    const clean = try pruneInvalid(testing.allocator, "t:\n        [ok]  \n", null);
    defer testing.allocator.free(clean.body);
    try testing.expectEqualStrings("t:\n\t[ok]", clean.body);
    try testing.expectEqual(@as(usize, 0), clean.removed);
}

test "firstInvalid reports the 1-based line number" {
    try testing.expect(firstInvalid("t:\n\t[ok]") == null);
    try testing.expectEqual(@as(usize, 3), firstInvalid("t:\n\t[ok]\n\tplain").?.number);
}

test "invalidLineNumbers lists the invalid lines and nothing for a valid body" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("", invalidLineNumbers("", &buf));
    try testing.expectEqualStrings("", invalidLineNumbers("t:\n\t[ok]\n\t|c|\n\t\tu:", &buf));
    // Line 2 is bare words under a topic; line 4 is a sentence at the top level.
    try testing.expectEqualStrings("2,4", invalidLineNumbers("t:\n\tplain\n\t[ok]\n[loose]", &buf));
    // Blank lines count, as in `firstInvalid`.
    try testing.expectEqualStrings("3", invalidLineNumbers("t:\n\nplain", &buf));
    // Four invalid lines, room for two numbers and the mark.
    var small: [6]u8 = undefined;
    try testing.expectEqualStrings("1,2...", invalidLineNumbers("a\nb\nc\nd", &small));
}

test "parsePath: steps, kinds, trimming and escapes" {
    var buf: [128]u8 = undefined;
    const p = try parsePath("project ideas:/|related reading|/books to check:", &buf);
    try testing.expectEqual(@as(usize, 3), p.len);
    try testing.expectEqualStrings("project ideas:", p.steps[0]);
    try testing.expectEqualStrings("|related reading|", p.steps[1]);
    try testing.expectEqualStrings("books to check:", p.steps[2]);
    try testing.expectEqual(LineType.connection, p.kinds[1]);
    try testing.expectEqual(LineType.topic, p.targetKind());

    const q = try parsePath(" a: / [s] ", &buf);
    try testing.expectEqualStrings("a:", q.steps[0]);
    try testing.expectEqualStrings("[s]", q.steps[1]);
    try testing.expectEqual(LineType.sentence, q.targetKind());

    const e = try parsePath("a\\/b:/[x\\\\y]", &buf);
    try testing.expectEqualStrings("a/b:", e.steps[0]);
    try testing.expectEqualStrings("[x\\y]", e.steps[1]);
}

test "parsePath: errors" {
    var buf: [64]u8 = undefined;
    try testing.expectError(error.EmptyPath, parsePath("  ", &buf));
    try testing.expectError(error.EmptyStep, parsePath("a://[s]", &buf));
    try testing.expectError(error.EmptyStep, parsePath("a:/", &buf));
    try testing.expectError(error.BadEscape, parsePath("a\\x:", &buf));
    try testing.expectError(error.BadEscape, parsePath("a:\\", &buf));
    try testing.expectError(error.BadStep, parsePath("plain", &buf));
    try testing.expectError(error.BadStep, parsePath("a:/[]", &buf));
    try testing.expectError(error.BadChain, parsePath("[s]", &buf));
    try testing.expectError(error.BadChain, parsePath("a:/b:", &buf));
    try testing.expectError(error.BadChain, parsePath("a:/[s]/b:", &buf));
    try testing.expectError(error.BadChain, parsePath("a:/|c|/[s]", &buf));
    try testing.expectError(error.NoSpace, parsePath("abc:", buf[0..2]));
}

fn resolveText(body: []const u8, text: []const u8) !Target {
    var buf: [256]u8 = undefined;
    const p = try parsePath(text, &buf);
    return resolvePath(body, &p);
}

const nested_body = "project:\n\t[goal]\n\t|reading|\n\t\tbooks:\n\t\t\t[pragmatic]\n\t\tpapers:\nother:\n\t|reading|\n\t\tbooks:";

test "resolvePath follows the chain inside each subtree" {
    const a = try resolveText(nested_body, "project:/|reading|/books:");
    try testing.expectEqualStrings("\t\tbooks:\n\t\t\t[pragmatic]", nested_body[a.line.start..a.subtree_end]);
    const b = try resolveText(nested_body, "other:/|reading|/books:");
    try testing.expectEqualStrings("\t\tbooks:", nested_body[b.line.start..b.subtree_end]);
    try testing.expectEqual(nested_body.len, b.subtree_end);
    const c = try resolveText(nested_body, "project:");
    try testing.expectEqualStrings("project:", lineText(nested_body, c.line));
    try testing.expect(std.mem.endsWith(u8, nested_body[c.line.start..c.subtree_end], "\t\tpapers:"));
}

test "resolvePath: not found and ambiguous" {
    try testing.expectError(error.PathNotFound, resolveText(nested_body, "books:"));
    try testing.expectError(error.PathNotFound, resolveText(nested_body, "project:/[missing]"));
    try testing.expectError(error.PathAmbiguous, resolveText("t:\n\t[s]\n\t[s]", "t:/[s]"));
    // Invalid lines never match.
    try testing.expectError(error.PathNotFound, resolveText("[s]\nt:", "t:/[s]"));
}

test "ancestors, parentLine and formatPath" {
    const body = "a/b:\n\t|c|\n\n\t\tb:\n\t\t\t[x\\y]";
    var buf: [8]Line = undefined;
    const chain = ancestors(body, body.len - 1, &buf);
    try testing.expectEqual(@as(usize, 4), chain.len);
    try testing.expectEqualStrings("a/b:", lineText(body, chain[0]));
    try testing.expectEqualStrings("[x\\y]", lineText(body, chain[3]));
    try testing.expect(parentLine(body, chain[0]) == null);
    try testing.expectEqual(chain[1].start, parentLine(body, chain[2]).?.start);

    var text: [64]u8 = undefined;
    const path_text = formatPath(body, chain, &text).?;
    try testing.expectEqualStrings("a\\/b:/|c|/b:/[x\\\\y]", path_text);
    // The formatted path names the same line again.
    const t = try resolveText(body, path_text);
    try testing.expectEqual(chain[3].start, t.line.start);
    try testing.expect(formatPath(body, chain, text[0..5]) == null);

    var short: [2]Line = undefined;
    const deepest = ancestors(body, body.len - 1, &short);
    try testing.expectEqualStrings("b:", lineText(body, deepest[0]));
}

test "entry paths: gid alone, gid with a path, errors" {
    const whole = try splitEntryPath(" g00000012 ");
    try testing.expectEqualStrings("g00000012", whole.gid);
    try testing.expect(whole.path == null);
    const at = try splitEntryPath("g00000012/a\\/b:/|c|");
    try testing.expectEqualStrings("g00000012", at.gid);
    try testing.expectEqualStrings("a\\/b:/|c|", at.path.?);
    try testing.expectError(error.EmptyPath, splitEntryPath("  "));
    try testing.expectError(error.BadGid, splitEntryPath("topic:/[s]"));
    try testing.expectError(error.BadGid, splitEntryPath("g/topic:"));
    try testing.expectError(error.BadGid, splitEntryPath("g12x"));
    try testing.expectError(error.EmptyStep, splitEntryPath("g00000012/"));
}

test "extractAt moves the subtree to the top level, ready for rewriteAt" {
    const t = try resolveText(edit_body, "a:/|c|");
    const chunk = try extractAt(testing.allocator, edit_body, t);
    defer testing.allocator.free(chunk);
    try testing.expectEqualStrings("|c|\n\tb:\n\t\t[x]", chunk);
    // Writing it back unchanged gives the same body.
    const back = try rewriteAt(testing.allocator, edit_body, t, chunk);
    defer testing.allocator.free(back);
    try testing.expectEqualStrings(edit_body, back);
}

fn expectEdit(comptime append: bool, body: []const u8, path: []const u8, chunk: []const u8, expected: []const u8) !void {
    const target = try resolveText(body, path);
    const out = if (append)
        try appendAt(testing.allocator, body, target, chunk)
    else
        try rewriteAt(testing.allocator, body, target, chunk);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

const edit_body = "a:\n\t|c|\n\t\tb:\n\t\t\t[x]\nz:";

test "appendAt keeps existing children and adds after them" {
    try expectEdit(true, "project:\n\t[goal]\nnext:", "project:", "project:\n\t[second]", "project:\n\t[goal]\n\t[second]\nnext:");
    try expectEdit(true, edit_body, "a:/|c|/b:", "b:\n\t[y]", "a:\n\t|c|\n\t\tb:\n\t\t\t[x]\n\t\t\t[y]\nz:");
    try expectEdit(true, edit_body, "a:/|c|", "|c|\n\tnew:", "a:\n\t|c|\n\t\tb:\n\t\t\t[x]\n\t\tnew:\nz:");
}

test "appendAt renames the target with the chunk's first line" {
    try expectEdit(true, "project:\n\t[goal]\nnext:", "project:", "renamed:\n\t|link|\n\t\tdeep:", "renamed:\n\t[goal]\n\t|link|\n\t\tdeep:\nnext:");
}

test "editing a sentence replaces just that line" {
    try expectEdit(true, "a:\n\t[old]\n\t[keep]", "a:/[old]", "[new]", "a:\n\t[new]\n\t[keep]");
    try expectEdit(false, "a:\n\t[old]\n\t[keep]", "a:/[old]", "  [new]  ", "a:\n\t[new]\n\t[keep]");
}

test "rewriteAt replaces the target and its subtree" {
    try expectEdit(false, edit_body, "a:/|c|", "|d|\n\tq:", "a:\n\t|d|\n\t\tq:\nz:");
    try expectEdit(false, edit_body, "z:", "z2:\n\t[new]", "a:\n\t|c|\n\t\tb:\n\t\t\t[x]\nz2:\n\t[new]");
}

test "chunk errors" {
    const t = try resolveText(edit_body, "a:");
    try testing.expectError(error.ChunkKindMismatch, appendAt(testing.allocator, edit_body, t, "[x]"));
    try testing.expectError(error.ChunkRootMissing, appendAt(testing.allocator, edit_body, t, "\ta:"));
    try testing.expectError(error.ChunkHasSiblings, rewriteAt(testing.allocator, edit_body, t, "a:\nother:"));
    try testing.expectError(error.EmptyChunk, rewriteAt(testing.allocator, edit_body, t, "  \n "));
}

test "an edit that breaks the structure is caught by firstInvalid" {
    const t = try resolveText(edit_body, "a:");
    const out = try rewriteAt(testing.allocator, edit_body, t, "a:\n\tplain");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("a:\n\tplain\nz:", out);
    try testing.expectEqual(@as(usize, 2), firstInvalid(out).?.number);
}
