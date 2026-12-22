//! The lines of the find screens. Pure, so it is tested here.
//!
//! A result (or a correct-list item) is one line: the project, the entry's
//! title and the node's path, two spaces apart. The menu cuts a line that
//! is too long with "…".
//!
//! The corrections page and the findings view after `/confirm` show the
//! findings, then a separator line, then the correct list:
//!
//!   line 0 .. f-1      the f findings
//!   line f             the separator
//!   line f+1 ..        the correct list

const std = @import("std");
const labels = @import("labels.zig");

/// "project  title  path". Belongs to `allocator`.
pub fn nodeLine(allocator: std.mem.Allocator, project: []const u8, title: []const u8, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}  {s}  {s}", .{ project, title, path });
}

/// One find of the `/corrections` list: `id  "string"  project  when`, then
/// `failed`, `stopped` or `running` for a find that did not finish, and
/// `corrected` for one whose corrections were confirmed. `project` null is
/// every project; `started_ms` is written as UTC date and time. Belongs to
/// `allocator`.
pub fn findLine(
    allocator: std.mem.Allocator,
    id: i64,
    query: []const u8,
    project: ?[]const u8,
    started_ms: i64,
    status: []const u8,
    corrected: bool,
) ![]const u8 {
    var when_buf: [32]u8 = undefined;
    const when = utcMinute(&when_buf, started_ms);
    const state: []const u8 = if (std.mem.eql(u8, status, "done"))
        ""
    else if (std.mem.eql(u8, status, "embedding") or std.mem.eql(u8, status, "searching"))
        "  running"
    else if (std.mem.eql(u8, status, "stopped")) "  stopped" else "  failed";
    const mark: []const u8 = if (corrected) "  corrected" else "";
    return std.fmt.allocPrint(allocator, "{d}  \"{s}\"  {s}  {s}{s}{s}", .{
        id, query, project orelse "(every project)", when, state, mark,
    });
}

/// `ms` (Unix milliseconds) as "YYYY-MM-DD HH:MM UTC", written into `buf`.
fn utcMinute(buf: []u8, ms: i64) []const u8 {
    const secs: u64 = @intCast(@divFloor(@max(ms, 0), 1000));
    const epoch = std.time.epoch.EpochSeconds{ .secs = secs };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
    }) catch "";
}

/// The findings, the separator, the correct list. Belongs to `allocator`.
pub fn withSeparator(
    allocator: std.mem.Allocator,
    findings: []const []const u8,
    items: []const []const u8,
) ![]const []const u8 {
    const lines = try allocator.alloc([]const u8, findings.len + 1 + items.len);
    @memcpy(lines[0..findings.len], findings);
    lines[findings.len] = labels.SEPARATOR;
    @memcpy(lines[findings.len + 1 ..], items);
    return lines;
}

/// What a line of the corrections page is.
pub const Line = union(enum) {
    finding: usize,
    separator,
    item: usize,
};

/// Line `line` of a page with `findings` findings.
pub fn kindOf(line: usize, findings: usize) Line {
    if (line < findings) return .{ .finding = line };
    if (line == findings) return .separator;
    return .{ .item = line - findings - 1 };
}

/// The page line of correct-list item `item`.
pub fn lineOfItem(item: usize, findings: usize) usize {
    return findings + 1 + item;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "a node line is the project, the title and the path, two spaces apart" {
    const line = try nodeLine(testing.allocator, "docs", "fix: chain", "cause:/|see|/cassette:");
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("docs  fix: chain  cause:/|see|/cassette:", line);
}

test "a find line: id, string, project, when, and how it ended" {
    // 2026-11-30 03:45 UTC.
    const ms: i64 = 1_796_010_300_000;
    const done = try findLine(testing.allocator, 17, "worn chain", "docs", ms, "done", false);
    defer testing.allocator.free(done);
    try testing.expectEqualStrings("17  \"worn chain\"  docs  2026-11-30 03:45 UTC", done);

    const every = try findLine(testing.allocator, 3, "x", null, ms, "done", true);
    defer testing.allocator.free(every);
    try testing.expect(std.mem.endsWith(u8, every, "(every project)  2026-11-30 03:45 UTC  corrected"));

    const failed = try findLine(testing.allocator, 4, "x", null, ms, "failed", false);
    defer testing.allocator.free(failed);
    try testing.expect(std.mem.endsWith(u8, failed, "  failed"));
    const running = try findLine(testing.allocator, 5, "x", null, ms, "searching", false);
    defer testing.allocator.free(running);
    try testing.expect(std.mem.endsWith(u8, running, "  running"));
}

test "the findings, the separator, then the correct list" {
    const lines = try withSeparator(testing.allocator, &.{ "f1", "f2" }, &.{"c1"});
    defer testing.allocator.free(lines);
    try testing.expectEqual(@as(usize, 4), lines.len);
    try testing.expectEqualStrings("f1", lines[0]);
    try testing.expectEqualStrings("f2", lines[1]);
    try testing.expectEqualStrings(labels.SEPARATOR, lines[2]);
    try testing.expectEqualStrings("c1", lines[3]);

    // No findings and an empty list: the separator alone.
    const alone = try withSeparator(testing.allocator, &.{}, &.{});
    defer testing.allocator.free(alone);
    try testing.expectEqual(@as(usize, 1), alone.len);
}

test "each line of the page is a finding, the separator or an item" {
    try testing.expectEqual(Line{ .finding = 1 }, kindOf(1, 2));
    try testing.expectEqual(Line.separator, kindOf(2, 2));
    try testing.expectEqual(Line{ .item = 0 }, kindOf(3, 2));
    try testing.expectEqual(Line.separator, kindOf(0, 0));
    try testing.expectEqual(Line{ .item = 1 }, kindOf(2, 0));
    try testing.expectEqual(@as(usize, 3), lineOfItem(0, 2));
    try testing.expectEqual(kindOf(lineOfItem(4, 3), 3), Line{ .item = 4 });
}
