const std = @import("std");
const sqlite = @import("sqlite");
const config = @import("config");

/// Defaults match historical constants; effective config overrides at runtime.
pub const HINT_TIME_THRESHOLD_MS: i64 = 600_000; // 10 min cumulative
pub const HINT_SESSION_TIMEOUT_MS: i64 = 14_000; // 14 sec per session

/// TimeState: tracks cumulative screen time across sessions.
/// Now persisted to SQLite metadata table in am.db.
pub const TimeState = struct {
    screen_time_ms: i64 = 0,
    session_start_ms: i64 = 0,
    last_tick_ms: i64 = 0,

    pub fn init(info_dir: []const u8) TimeState {
        _ = info_dir; // No longer needed - SQLite handles path via getLocation
        const now = std.time.milliTimestamp();
        var s = TimeState{ .session_start_ms = now, .last_tick_ms = now };
        s.load();
        return s;
    }

    pub fn load(self: *TimeState) void {
        self.screen_time_ms = sqlite.getScreenTime() catch 0;
    }

    pub fn persist(self: *const TimeState) void {
        sqlite.setScreenTime(self.screen_time_ms) catch {};
    }

    pub fn tick(self: *TimeState) void {
        const now = std.time.milliTimestamp();
        const delta = now - self.last_tick_ms;
        if (delta > 0) {
            self.screen_time_ms += delta;
            self.last_tick_ms = now;
            // Persist every second
            if (@mod(self.screen_time_ms, 1000) < delta) self.persist();
        }
    }

    pub fn reset(self: *TimeState) void {
        self.screen_time_ms = 0;
        self.persist();
    }

    pub fn sessionDuration(self: *const TimeState) i64 {
        return std.time.milliTimestamp() - self.session_start_ms;
    }

    pub fn shouldShowHint(self: *const TimeState, has_gentry_entries: bool, showiam_help: bool) bool {
        if (showiam_help) return false;
        if (!config.showHints()) return false;
        const session_timeout = config.hintSessionTimeoutMs();
        const idle_threshold = config.hintIdleMs();
        if (self.sessionDuration() > session_timeout) return false;
        return !has_gentry_entries or self.screen_time_ms >= idle_threshold;
    }
};

test "TimeState" {
    const s = TimeState{ .session_start_ms = 1000, .last_tick_ms = 1000 };
    try std.testing.expectEqual(@as(i64, 0), s.screen_time_ms);
}
