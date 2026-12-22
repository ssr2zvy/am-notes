const std = @import("std");
const time_state = @import("time/state.zig");
const types = @import("types.zig");
const sqlite = @import("sqlite");
const config = @import("config");
pub const keys = @import("keys.zig");

// Toggle to enable/disable cursor move event logging.
// When true, every cursor position change is logged as a separate event.
// This generates many events but allows precise replay of cursor movement.
pub const ENABLE_CURSOR_MOVE_LOGGING = true;

/// Read event logging toggle from effective file config. Falls back to true.
fn isEventLoggingEnabled() bool {
    return config.loggingIsEnabled("log_event", true);
}

// Re-exports for callers (gstage, gtext, etc.)
pub const StageId = types.StageId;
pub const ModeId = types.ModeId;
pub const EventId = types.EventId;
pub const EventContext = types.EventContext;
pub const Stage = types.Stage;
pub const Event = types.Event;
pub const EventRecord = types.EventRecord;

pub const TimeState = time_state.TimeState;
pub const HINT_TIME_THRESHOLD_MS = time_state.HINT_TIME_THRESHOLD_MS;
pub const HINT_SESSION_TIMEOUT_MS = time_state.HINT_SESSION_TIMEOUT_MS;

pub const EventTracker = struct {
    time: TimeState,
    session_id: ?i64 = null,

    /// Initialize tracker. Event DB is created lazily by sqlite as needed.
    pub fn init(info_dir: []const u8, session_id: ?i64) EventTracker {
        const t = TimeState.init(info_dir);
        return .{ .time = t, .session_id = session_id };
    }

    pub fn tick(self: *EventTracker) void { self.time.tick(); }
    pub fn resetScreenTime(self: *EventTracker) void { self.time.reset(); }
    pub fn shouldShowHint(self: *const EventTracker, has_entries: bool, showiam_help: bool) bool {
        return self.time.shouldShowHint(has_entries, showiam_help);
    }

    /// Log a fully-specified event. Best-effort: failures are ignored.
    /// Reads the `log_event` toggle from metadata on each call.
    pub fn log(self: *EventTracker, stage: Stage, event: Event) void {
        if (!isEventLoggingEnabled()) {
            return;
        }

        const ts = std.time.milliTimestamp();
        const record = types.EventRecord{
            .timestamp = ts,
            .session_id = self.session_id,
            .stage = stage,
            .event = event,
        };

        self.writeEvent(record) catch {
            // Logging must never break UI flows; ignore errors.
        };
    }

    fn writeEvent(self: *EventTracker, record: types.EventRecord) !void {
        _ = self; // currently unused; kept for API symmetry
        try sqlite.insertEvent(record);
    }
};

test "EventTracker time state initializes" {
    const t = EventTracker{ .time = .{ .info_dir = "/tmp", .session_start_ms = 1000, .last_tick_ms = 1000 } };
    try std.testing.expectEqual(@as(i64, 0), t.time.screen_time_ms);
}
