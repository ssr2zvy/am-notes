const std = @import("std");
const handleEvent = @import("handleEvent");

const ModeId = handleEvent.ModeId;

/// Structured error codes for gtext (spec 245-263).
pub const ErrorCode = enum {
    AM_GTEXT_001, // failed to save gtext
    AM_GTEXT_002, // failed to load gtext
    AM_GTEXT_003, // invalid command
    AM_GTEXT_004, // scope navigation failed
    AM_GTEXT_005, // parse error
    AM_GTEXT_006, // cursor out of bounds
    AM_GTEXT_007, // closing refused: the body has invalid lines
    AM_EVENT_001, // failed to record event
    AM_EVENT_002, // event log full

    /// Get human-readable message for error code.
    pub fn message(self: ErrorCode) []const u8 {
        return switch (self) {
            .AM_GTEXT_001 => "Save failed",
            .AM_GTEXT_002 => "Load failed",
            .AM_GTEXT_003 => "Command not found.",
            .AM_GTEXT_004 => "Cannot navigate scope",
            .AM_GTEXT_005 => "Parse error",
            .AM_GTEXT_006 => "Cursor position invalid",
            .AM_GTEXT_007 => "Cannot close: fix the invalid lines first (::vv shows them)",
            .AM_EVENT_001 => "Event logging failed",
            .AM_EVENT_002 => "Event log capacity reached",
        };
    }

    /// Get error code as string for logging.
    pub fn code(self: ErrorCode) []const u8 {
        return switch (self) {
            .AM_GTEXT_001 => "AM_GTEXT_001",
            .AM_GTEXT_002 => "AM_GTEXT_002",
            .AM_GTEXT_003 => "AM_GTEXT_003",
            .AM_GTEXT_004 => "AM_GTEXT_004",
            .AM_GTEXT_005 => "AM_GTEXT_005",
            .AM_GTEXT_006 => "AM_GTEXT_006",
            .AM_GTEXT_007 => "AM_GTEXT_007",
            .AM_EVENT_001 => "AM_EVENT_001",
            .AM_EVENT_002 => "AM_EVENT_002",
        };
    }
};

/// Structured error with full context for logging.
pub const GtextError = struct {
    code: ErrorCode,
    gid: ?[]const u8,
    scope_path: ?[]const u8,
    timestamp: i64,
    mode: ModeId,

    pub fn init(err_code: ErrorCode, gid: ?[]const u8, mode: ModeId) GtextError {
        return .{
            .code = err_code,
            .gid = gid,
            .scope_path = null,
            .timestamp = std.time.milliTimestamp(),
            .mode = mode,
        };
    }

    pub fn withScopePath(self: GtextError, path: []const u8) GtextError {
        var copy = self;
        copy.scope_path = path;
        return copy;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "ErrorCode message" {
    try std.testing.expectEqualStrings("Command not found.", ErrorCode.AM_GTEXT_003.message());
    try std.testing.expectEqualStrings("Save failed", ErrorCode.AM_GTEXT_001.message());
}

test "ErrorCode code string" {
    try std.testing.expectEqualStrings("AM_GTEXT_003", ErrorCode.AM_GTEXT_003.code());
}

test "GtextError init" {
    const err = GtextError.init(.AM_GTEXT_003, "g00000001", .gtext_editing);
    try std.testing.expectEqual(ErrorCode.AM_GTEXT_003, err.code);
    try std.testing.expectEqualStrings("g00000001", err.gid.?);
    try std.testing.expectEqual(ModeId.gtext_editing, err.mode);
    try std.testing.expect(err.timestamp > 0);
}
