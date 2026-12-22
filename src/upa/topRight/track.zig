const std = @import("std");
const diff = @import("diff.zig");

/// Tracks text buffer changes and computes diffs for event logging.
/// Shared by gstage and gtext.
pub const TextTracker = struct {
    last_buf: [4096]u8 = undefined,
    last_len: usize = 0,
    diff_buf: [2048]u8 = undefined,

    pub fn init() TextTracker {
        return .{};
    }

    /// Check if text changed from last snapshot. If so, returns diff info.
    /// Call update() after logging the event.
    pub fn check(self: *TextTracker, current: []const u8) ?ChangeInfo {
        if (current.len == self.last_len and std.mem.eql(u8, current, self.last_buf[0..self.last_len])) {
            return null;
        }
        const diff_len = diff.computeDiff(self.last_buf[0..self.last_len], current, &self.diff_buf);
        return .{
            .old_content = self.last_buf[0..self.last_len],
            .new_content = current,
            .diff = if (diff_len > 0) self.diff_buf[0..diff_len] else null,
        };
    }

    /// Update snapshot to current text. Call after logging.
    pub fn update(self: *TextTracker, current: []const u8) void {
        const len = @min(current.len, self.last_buf.len);
        if (len > 0) @memcpy(self.last_buf[0..len], current[0..len]);
        self.last_len = len;
    }

    pub const ChangeInfo = struct {
        old_content: []const u8,
        new_content: []const u8,
        diff: ?[]const u8,
    };
};
