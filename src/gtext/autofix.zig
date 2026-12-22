//! Automatic repair of invalid lines in the gtext editor.
//!
//! Every invalid line gets a timer measured from the last change to that line
//! (a change to its text, or the moment it became invalid). A line that stays
//! invalid and untouched for `fix_after_ms` is repaired with
//! `structure.repairLineInBody` by the editor loop.

const std = @import("std");
const parser = @import("gtext_parser");
const structure = parser.structure;

pub const fix_after_ms: i64 = 5 * 60 * 1000;

/// Invalid lines tracked at once. Lines beyond this wait until earlier ones
/// are fixed.
pub const max_tracked: usize = 256;

pub const Entry = struct {
    /// Hash of the line's bytes (indentation included).
    hash: u64,
    /// When the line last changed or became invalid.
    since_ms: i64,
    /// Line number, 0-based.
    line_index: usize,
    /// Offset of the line's first byte in the body at the last refresh.
    line_start: usize,
};

pub const Tracker = struct {
    entries: [max_tracked]Entry = undefined,
    count: usize = 0,

    /// Re-scan after the body changed. An invalid line whose bytes are
    /// unchanged keeps its timer (matched to the nearest identical invalid
    /// line from before); every other invalid line starts its timer now.
    pub fn refresh(self: *Tracker, body: []const u8, now_ms: i64) void {
        var next: [max_tracked]Entry = undefined;
        var used = [_]bool{false} ** max_tracked;
        var n: usize = 0;
        var s = structure.Scanner.init(body);
        var index: usize = 0;
        while (s.next()) |vl| : (index += 1) {
            if (vl.valid) continue;
            if (n == max_tracked) break;
            const h = std.hash.Wyhash.hash(0, body[vl.line.start..vl.line.end]);
            var since = now_ms;
            var best: ?usize = null;
            var best_dist: usize = std.math.maxInt(usize);
            for (self.entries[0..self.count], 0..) |e, j| {
                if (used[j] or e.hash != h) continue;
                const dist = if (e.line_index > index) e.line_index - index else index - e.line_index;
                if (dist < best_dist) {
                    best = j;
                    best_dist = dist;
                }
            }
            if (best) |j| {
                used[j] = true;
                since = self.entries[j].since_ms;
            }
            next[n] = .{ .hash = h, .since_ms = since, .line_index = index, .line_start = vl.line.start };
            n += 1;
        }
        @memcpy(self.entries[0..n], next[0..n]);
        self.count = n;
    }

    /// The line that has waited longest, if its 5 minutes are up.
    pub fn due(self: *const Tracker, now_ms: i64) ?Entry {
        const e = self.oldest() orelse return null;
        return if (now_ms - e.since_ms >= fix_after_ms) e else null;
    }

    /// Milliseconds until the next repair (0 when one is due), or null when
    /// there are no invalid lines.
    pub fn nextFixInMs(self: *const Tracker, now_ms: i64) ?i64 {
        const e = self.oldest() orelse return null;
        return @max(0, fix_after_ms - (now_ms - e.since_ms));
    }

    /// Restart the timer of the line at `line_start` (a repair that could not
    /// be applied is retried after another full wait, not on every tick).
    pub fn postpone(self: *Tracker, line_start: usize, now_ms: i64) void {
        for (self.entries[0..self.count]) |*e| {
            if (e.line_start == line_start) e.since_ms = now_ms;
        }
    }

    fn oldest(self: *const Tracker) ?Entry {
        if (self.count == 0) return null;
        var best = self.entries[0];
        for (self.entries[1..self.count]) |e| {
            if (e.since_ms < best.since_ms) best = e;
        }
        return best;
    }
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "invalid lines are tracked from the moment they appear" {
    var t = Tracker{};
    t.refresh("t:\n\tplain\n\t[ok]", 1000);
    try testing.expectEqual(@as(usize, 1), t.count);
    try testing.expectEqual(@as(usize, 1), t.entries[0].line_index);
    try testing.expectEqual(@as(i64, 1000), t.entries[0].since_ms);
    try testing.expect(t.due(1000 + fix_after_ms - 1) == null);
    try testing.expect(t.due(1000 + fix_after_ms) != null);
}

test "an untouched invalid line keeps its timer when other lines change" {
    var t = Tracker{};
    t.refresh("t:\n\tplain", 1000);
    // A line is added above it; the invalid line's bytes are unchanged.
    t.refresh("t:\n\t[new]\n\tplain", 5000);
    try testing.expectEqual(@as(usize, 1), t.count);
    try testing.expectEqual(@as(i64, 1000), t.entries[0].since_ms);
    try testing.expectEqual(@as(usize, 2), t.entries[0].line_index);
}

test "editing an invalid line restarts its timer; fixing it clears it" {
    var t = Tracker{};
    t.refresh("t:\n\tplain", 1000);
    t.refresh("t:\n\tplainer", 2000);
    try testing.expectEqual(@as(i64, 2000), t.entries[0].since_ms);
    t.refresh("t:\n\t[plainer]", 3000);
    try testing.expectEqual(@as(usize, 0), t.count);
    try testing.expect(t.nextFixInMs(3000) == null);
}

test "countdown and postpone" {
    var t = Tracker{};
    t.refresh("loose words", 0);
    try testing.expectEqual(@as(?i64, fix_after_ms - 60_000), t.nextFixInMs(60_000));
    t.postpone(0, 60_000);
    try testing.expectEqual(@as(?i64, fix_after_ms), t.nextFixInMs(60_000));
}
