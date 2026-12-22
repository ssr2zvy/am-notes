const std = @import("std");
const screen = @import("screen.zig");
const raw = @import("raw_mode.zig");
const keys = @import("keys.zig");

// Re-exports - single entry point for all gterminal functionality
pub const Screen = screen.Screen;
pub const Terminal = raw.Terminal;
pub const Key = keys.Key;

test "gterminal API re-exports" {
    try std.testing.expect(@typeInfo(Screen) == .Struct);
    try std.testing.expect(@typeInfo(Terminal) == .Struct);
    try std.testing.expect(@typeInfo(Key) == .Struct);
}
