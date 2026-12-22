//! The lines of a `gselect` menu: `new` first, then one label per row.
//! Both menus are the same `gmenu` menu; they differ only in their rows.

const std = @import("std");
const labels = @import("labels.zig");

/// `new`, then the `field` of each row (e.g. a project's `name`, an entry's
/// `title`). Line `i + 1` belongs to `rows[i]`. Belongs to `allocator`.
pub fn withNew(allocator: std.mem.Allocator, rows: anytype, comptime field: []const u8) ![]const []const u8 {
    const lines = try allocator.alloc([]const u8, rows.len + 1);
    lines[0] = labels.NEW;
    for (rows, lines[1..]) |row, *line| line.* = @field(row, field);
    return lines;
}

test "new comes first, then one line per row" {
    const Row = struct { name: []const u8 };
    const rows = [_]Row{ .{ .name = "b" }, .{ .name = "a" } };
    const lines = try withNew(std.testing.allocator, &rows, "name");
    defer std.testing.allocator.free(lines);
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings(labels.NEW, lines[0]);
    try std.testing.expectEqualStrings("b", lines[1]);
    try std.testing.expectEqualStrings("a", lines[2]);
}

test "no rows gives just new" {
    const Row = struct { title: []const u8 };
    const lines = try withNew(std.testing.allocator, &[_]Row{}, "title");
    defer std.testing.allocator.free(lines);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
}
