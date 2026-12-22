//! Folding and scope for the gtext editor:
//!   - a collapsed line hides the lines under it (`::no`, `::ni`);
//!   - a truncated line shows only its first visual row (`::nn`), except
//!     while the cursor is on it;
//!   - the scope root shows only itself and the lines under it (`::gi`,
//!     `::go`).
//! All three are kept as offsets of line starts in the body and remapped
//! after every edit (`Folds.remap`), so they follow their lines as the text
//! changes. `Folds.computeView` turns them into the byte ranges the editor
//! leaves out of its layout.

const std = @import("std");
const parser = @import("gtext_parser");

const structure = parser.structure;
const Line = structure.Line;

/// Collapsed (or truncated) lines tracked at once.
pub const max_marks: usize = 256;

/// Byte range [start, end) of the body.
pub const Range = struct { start: usize, end: usize };

/// The region an edit changed: `old[start..old_end]` became
/// `new[start..new_end]` (the texts' common prefix and suffix excluded).
const Change = struct { start: usize, old_end: usize, new_end: usize };

fn changeBetween(old: []const u8, new: []const u8) ?Change {
    if (std.mem.eql(u8, old, new)) return null;
    const n = @min(old.len, new.len);
    var p: usize = 0;
    while (p < n and old[p] == new[p]) p += 1;
    var s: usize = 0;
    while (s < n - p and old[old.len - 1 - s] == new[new.len - 1 - s]) s += 1;
    return .{ .start = p, .old_end = old.len - s, .new_end = new.len - s };
}

/// Where the line that started at `o` in `old` starts in `new`, or null when
/// the edit removed it (or merged it into another line).
fn mapLineStart(o: usize, old: []const u8, new: []const u8, c: Change) ?usize {
    const mapped: usize = blk: {
        if (o < c.start) break :blk o;
        if (o > c.start) {
            if (o >= c.old_end) break :blk o - c.old_end + c.new_end;
            return null; // inside the changed text
        }
        // The change begins right at the start of this line.
        if (c.old_end == c.start) {
            // Pure insertion: ending in a line break, it pushed the line down.
            const inserted = new[c.start..c.new_end];
            break :blk if (inserted.len > 0 and inserted[inserted.len - 1] == '\n') c.new_end else o;
        }
        // Text removed from the start of the line: the line survives unless
        // its line break was removed too.
        const line_end = std.mem.indexOfScalarPos(u8, old, o, '\n') orelse old.len;
        if (c.old_end > line_end) return null;
        break :blk o;
    };
    if (mapped > new.len) return null;
    if (mapped > 0 and new[mapped - 1] != '\n') return null;
    return mapped;
}

/// A sorted set of line-start offsets.
const Marks = struct {
    items: [max_marks]usize = undefined,
    len: usize = 0,

    fn slice(self: *const Marks) []const usize {
        return self.items[0..self.len];
    }

    fn contains(self: *const Marks, off: usize) bool {
        return std.mem.indexOfScalar(usize, self.slice(), off) != null;
    }

    /// False when the set is full.
    fn add(self: *Marks, off: usize) bool {
        if (self.contains(off)) return true;
        if (self.len == max_marks) return false;
        var i = self.len;
        while (i > 0 and self.items[i - 1] > off) : (i -= 1) self.items[i] = self.items[i - 1];
        self.items[i] = off;
        self.len += 1;
        return true;
    }

    fn removeAt(self: *Marks, i: usize) void {
        std.mem.copyForwards(usize, self.items[i .. self.len - 1], self.items[i + 1 .. self.len]);
        self.len -= 1;
    }

    fn remove(self: *Marks, off: usize) bool {
        const i = std.mem.indexOfScalar(usize, self.slice(), off) orelse return false;
        self.removeAt(i);
        return true;
    }

    fn remap(self: *Marks, old: []const u8, new: []const u8, c: Change) void {
        var n: usize = 0;
        for (self.items[0..self.len]) |o| {
            const m = mapLineStart(o, old, new, c) orelse continue;
            // Mapping keeps the order; two marks can only meet when a line
            // was merged, so drop the duplicate.
            if (n > 0 and self.items[n - 1] == m) continue;
            self.items[n] = m;
            n += 1;
        }
        self.len = n;
    }
};

fn hasChildren(body: []const u8, line: Line) bool {
    return structure.subtreeEnd(body, line) > line.end;
}

fn isLineStart(body: []const u8, off: usize) bool {
    return off <= body.len and (off == 0 or body[off - 1] == '\n');
}

pub const Folds = struct {
    collapsed: Marks = .{},
    truncated: Marks = .{},
    /// Start of the line whose subtree is the whole view, or null.
    scope_root: ?usize = null,

    /// Follow an edit from `old` to `new`.
    pub fn remap(self: *Folds, old: []const u8, new: []const u8) void {
        const c = changeBetween(old, new) orelse return;
        self.collapsed.remap(old, new, c);
        self.truncated.remap(old, new, c);
        if (self.scope_root) |r| self.scope_root = mapLineStart(r, old, new, c);
    }

    pub fn isCollapsed(self: *const Folds, line_start: usize) bool {
        return self.collapsed.contains(line_start);
    }

    /// `::no`: collapse the cursor's line, or its parent when the cursor's
    /// line has nothing under it or is collapsed already. Returns the line
    /// collapsed, or null when there is nothing to collapse.
    pub fn collapseAt(self: *Folds, body: []const u8, cursor: usize) ?Line {
        const line = structure.lineAt(body, cursor);
        const target = if (hasChildren(body, line) and !self.collapsed.contains(line.start))
            line
        else
            structure.parentLine(body, line) orelse return null;
        if (self.collapsed.contains(target.start)) return null;
        // Lines above the scope root are not in view.
        if (self.scope_root) |r| if (target.start < r) return null;
        if (!self.collapsed.add(target.start)) return null;
        return target;
    }

    /// `::ni`: expand the cursor's line. False when it is not collapsed.
    pub fn expandAt(self: *Folds, body: []const u8, cursor: usize) bool {
        return self.collapsed.remove(structure.lineAt(body, cursor).start);
    }

    /// Expand any collapsed line whose hidden lines the cursor is right next
    /// to: at the end of the collapsed line, or on the line just after its
    /// hidden lines. An edit there (Enter, Delete, Backspace, paste) would
    /// otherwise reach into lines the user cannot see.
    pub fn expandAround(self: *Folds, body: []const u8, cursor: usize) void {
        const cursor_line = structure.lineAt(body, cursor).start;
        var i: usize = 0;
        while (i < self.collapsed.len) {
            const line = structure.lineAt(body, self.collapsed.items[i]);
            const sub = structure.subtreeEnd(body, line);
            if (cursor == line.end or (sub < body.len and cursor_line == sub + 1)) {
                self.collapsed.removeAt(i);
            } else {
                i += 1;
            }
        }
    }

    /// `::nn`: toggle truncation of the cursor's line. False on a blank line.
    pub fn toggleTruncatedAt(self: *Folds, body: []const u8, cursor: usize) bool {
        const line = structure.lineAt(body, cursor);
        if (line.line_type == .empty) return false;
        if (self.truncated.remove(line.start)) return true;
        return self.truncated.add(line.start);
    }

    /// `::gi`: scope one level deeper, toward the cursor's line. The new
    /// root must have lines under it. False when there is no deeper level.
    pub fn scopeIn(self: *Folds, body: []const u8, cursor: usize) bool {
        var buf: [structure.max_depth]Line = undefined;
        const chain = structure.ancestors(body, structure.lineAt(body, cursor).start, &buf);
        var next: usize = 0;
        if (self.scope_root) |r| {
            const root_index = for (chain, 0..) |l, idx| {
                if (l.start == r) break idx;
            } else return false;
            next = root_index + 1;
        }
        if (next >= chain.len or !hasChildren(body, chain[next])) return false;
        self.scope_root = chain[next].start;
        return true;
    }

    /// `::go`: scope to the root's parent, or to the whole body. False when
    /// there is no scope.
    pub fn scopeOut(self: *Folds, body: []const u8) bool {
        const r = self.scope_root orelse return false;
        const parent = structure.parentLine(body, structure.lineAt(body, r));
        self.scope_root = if (parent) |p| p.start else null;
        return true;
    }

    /// The scope root's line, when the scope is set and still valid.
    pub fn scopeLine(self: *const Folds, body: []const u8) ?Line {
        const r = self.scope_root orelse return null;
        if (!isLineStart(body, r)) return null;
        return structure.lineAt(body, r);
    }

    /// What to leave out of the layout with the cursor at `cursor`.
    pub fn computeView(self: *const Folds, body: []const u8, cursor: usize, view: *View) void {
        view.hidden_len = 0;
        view.truncated_len = 0;

        var lo: usize = 0;
        var hi: usize = body.len;
        var suffix: ?Range = null;
        if (self.scopeLine(body)) |root| {
            const end = structure.subtreeEnd(body, root);
            if (root.start > 0) view.pushHidden(.{ .start = 0, .end = root.start });
            if (end < body.len) suffix = .{ .start = end, .end = body.len };
            lo = root.start;
            hi = end;
        }
        for (self.collapsed.slice()) |c| {
            if (c < lo or c > hi or !isLineStart(body, c)) continue;
            const line = structure.lineAt(body, c);
            const end = structure.subtreeEnd(body, line);
            if (end <= line.end) continue; // nothing under it
            // Inside lines another collapsed line already hides.
            if (view.hidden_len > 0 and line.start < view.hidden[view.hidden_len - 1].end) continue;
            view.pushHidden(.{ .start = line.end, .end = end });
        }
        if (suffix) |s| view.pushHidden(s);

        const cursor_line = structure.lineAt(body, cursor).start;
        for (self.truncated.slice()) |t| {
            if (t == cursor_line or !isLineStart(body, t) or view.isHidden(body, t)) continue;
            view.truncated[view.truncated_len] = t;
            view.truncated_len += 1;
        }
    }
};

/// Hidden ranges and truncated lines for one layout (see `Folds.computeView`).
/// A range starting at a '\n' folds the lines after it onto the line that
/// '\n' ends: cursor positions (start, end] are hidden. Any other range
/// starts at a line start and hides positions [start, end).
pub const View = struct {
    hidden: [max_marks + 2]Range = undefined,
    hidden_len: usize = 0,
    truncated: [max_marks]usize = undefined,
    truncated_len: usize = 0,

    pub fn hiddenRanges(self: *const View) []const Range {
        return self.hidden[0..self.hidden_len];
    }

    pub fn truncatedStarts(self: *const View) []const usize {
        return self.truncated[0..self.truncated_len];
    }

    fn pushHidden(self: *View, r: Range) void {
        self.hidden[self.hidden_len] = r;
        self.hidden_len += 1;
    }

    fn foldsOntoLine(body: []const u8, r: Range) bool {
        return r.start < body.len and body[r.start] == '\n';
    }

    fn hides(body: []const u8, r: Range, pos: usize) bool {
        if (foldsOntoLine(body, r)) return pos > r.start and pos <= r.end;
        return pos >= r.start and pos < r.end;
    }

    fn rangeHiding(self: *const View, body: []const u8, pos: usize) ?Range {
        for (self.hiddenRanges()) |r| {
            if (hides(body, r, pos)) return r;
        }
        return null;
    }

    /// True when the cursor position `pos` is not shown.
    pub fn isHidden(self: *const View, body: []const u8, pos: usize) bool {
        return self.rangeHiding(body, pos) != null;
    }

    /// `pos` when it is shown; otherwise the nearest shown position after the
    /// hidden lines (`forward`) or before them.
    pub fn nearestShown(self: *const View, body: []const u8, pos: usize, forward: bool) usize {
        const r = self.rangeHiding(body, pos) orelse return pos;
        if (!foldsOntoLine(body, r)) return r.end;
        if (forward and r.end < body.len and !self.isHidden(body, r.end + 1)) return r.end + 1;
        return r.start;
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn mapAfterEdit(o: usize, old: []const u8, new: []const u8) ?usize {
    return mapLineStart(o, old, new, changeBetween(old, new).?);
}

test "line starts follow edits before, after and at the start of a line" {
    // Typing above the line moves it; typing below leaves it.
    try testing.expectEqual(@as(?usize, 4), mapAfterEdit(3, "a:\nb:", "ax:\nb:"));
    try testing.expectEqual(@as(?usize, 3), mapAfterEdit(3, "a:\nb:", "a:\nbx:"));
    // Typing at the start of the line keeps the mark on it.
    try testing.expectEqual(@as(?usize, 3), mapAfterEdit(3, "a:\nb:", "a:\nxb:"));
    // A new line inserted right above pushes it down.
    try testing.expectEqual(@as(?usize, 6), mapAfterEdit(3, "a:\nb:", "a:\nc:\nb:"));
    // Removing the line drops the mark; joining it to the line above too.
    try testing.expectEqual(@as(?usize, null), mapAfterEdit(3, "a:\nb:\nc:", "a:\nc:"));
    try testing.expectEqual(@as(?usize, null), mapAfterEdit(3, "a:\n\tb:", "a:b:"));
}

test "collapse hides the lines under a line; the cursor is kept out" {
    const body = "a:\n\t[x]\n\t[y]\nb:";
    var f = Folds{};
    const line = f.collapseAt(body, 0).?;
    try testing.expectEqual(@as(usize, 0), line.start);
    var v = View{};
    f.computeView(body, 0, &v);
    try testing.expectEqual(@as(usize, 1), v.hidden_len);
    try testing.expectEqual(Range{ .start = 2, .end = 12 }, v.hidden[0]);
    try testing.expect(!v.isHidden(body, 2)); // end of "a:"
    try testing.expect(v.isHidden(body, 5));
    try testing.expect(v.isHidden(body, 12));
    try testing.expect(!v.isHidden(body, 13)); // "b:"
    try testing.expectEqual(@as(usize, 13), v.nearestShown(body, 5, true));
    try testing.expectEqual(@as(usize, 2), v.nearestShown(body, 5, false));
}

test "collapse on a line with nothing under it collapses the parent" {
    const body = "a:\n\t[x]\nb:";
    var f = Folds{};
    try testing.expectEqual(@as(usize, 0), f.collapseAt(body, 5).?.start);
    try testing.expect(f.collapseAt(body, 9) == null); // top level, nothing under it
    try testing.expect(f.expandAt(body, 1));
    try testing.expect(!f.expandAt(body, 1));
}

test "a collapse follows its line and is dropped when the line goes" {
    var f = Folds{};
    _ = f.collapseAt("a:\n\t[x]", 0);
    f.remap("a:\n\t[x]", "z:\na:\n\t[x]");
    try testing.expect(f.isCollapsed(3));
    f.remap("z:\na:\n\t[x]", "z:\n\t[x]");
    try testing.expectEqual(@as(usize, 0), f.collapsed.len);
}

test "expandAround opens a fold the cursor is next to" {
    const body = "a:\n\t[x]\nb:\nc:";
    var f = Folds{};
    _ = f.collapseAt(body, 0);
    f.expandAround(body, 11); // on "c:", away from the fold
    try testing.expect(f.isCollapsed(0));
    var g = Folds{};
    _ = g.collapseAt(body, 0);
    g.expandAround(body, 2); // end of "a:"
    try testing.expect(!g.isCollapsed(0));
    var h = Folds{};
    _ = h.collapseAt(body, 0);
    h.expandAround(body, 8); // start of "b:", right after the hidden line
    try testing.expect(!h.isCollapsed(0));
}

test "scope shows one subtree; gi goes toward the cursor, go back out" {
    const body = "a:\n\t|c|\n\t\tb:\n\t\t\t[x]\nz:";
    var f = Folds{};
    const cursor = 16; // inside "[x]"
    try testing.expect(f.scopeIn(body, cursor));
    try testing.expectEqual(@as(?usize, 0), f.scope_root);
    try testing.expect(f.scopeIn(body, cursor));
    try testing.expectEqual(@as(?usize, 3), f.scope_root); // "|c|"
    try testing.expect(f.scopeIn(body, cursor));
    try testing.expectEqual(@as(?usize, 8), f.scope_root); // "b:"
    try testing.expect(!f.scopeIn(body, cursor)); // "[x]" has nothing under it

    var v = View{};
    f.computeView(body, cursor, &v);
    try testing.expectEqual(@as(usize, 2), v.hidden_len);
    try testing.expectEqual(Range{ .start = 0, .end = 8 }, v.hidden[0]);
    try testing.expectEqual(Range{ .start = 19, .end = body.len }, v.hidden[1]);
    try testing.expect(v.isHidden(body, 0));
    try testing.expect(!v.isHidden(body, 8));
    try testing.expect(!v.isHidden(body, 19)); // end of "[x]"
    try testing.expect(v.isHidden(body, 20));
    try testing.expectEqual(@as(usize, 8), v.nearestShown(body, 2, false));

    try testing.expect(f.scopeOut(body));
    try testing.expectEqual(@as(?usize, 3), f.scope_root);
    try testing.expect(f.scopeOut(body));
    try testing.expect(f.scopeOut(body));
    try testing.expectEqual(@as(?usize, null), f.scope_root);
    try testing.expect(!f.scopeOut(body));
}

test "truncation applies except on the cursor's line" {
    const body = "a:\n\t[a long sentence]";
    var f = Folds{};
    try testing.expect(f.toggleTruncatedAt(body, 5));
    var v = View{};
    f.computeView(body, 0, &v);
    try testing.expectEqual(@as(usize, 1), v.truncated_len);
    try testing.expectEqual(@as(usize, 3), v.truncated[0]);
    f.computeView(body, 6, &v);
    try testing.expectEqual(@as(usize, 0), v.truncated_len);
    try testing.expect(f.toggleTruncatedAt(body, 5));
    try testing.expectEqual(@as(usize, 0), f.truncated.len);
}
