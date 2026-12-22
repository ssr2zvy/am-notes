const std = @import("std");
const getLocation = @import("getLocation");

// ============================================================================
// Centralized Error Reporting
//
// Three-tier error handling:
//   Tier 1: Normal errors → append to vin/errors.log + display in bottom-right
//   Tier 2: DB/file errors → try append + display. If file write fails → Tier 3
//   Tier 3: Fundamental → hardcoded display only, nothing is writable
//
// The error log is a SEPARATE file from am.db. If we're reporting DB write
// failures, writing to the same DB that's failing would be circular.
// ============================================================================

/// Systematic error codes
pub const ErrorCode = enum {
    // Trace errors (AM_TRACE_xxx)
    AM_TRACE_001, // Screen trace write failed
    AM_TRACE_002, // Key trace write failed
    AM_TRACE_003, // Trace session start failed
    AM_TRACE_004, // Trace session end failed

    // DB write errors (AM_DB_xxx)
    AM_DB_001, // Event insert failed
    AM_DB_002, // Gentry write failed
    AM_DB_003, // Gtext save failed
    AM_DB_005, // Metadata write failed

    // Fundamental errors (AM_ERR_xxx)
    AM_ERR_001, // Error logging itself failed

    pub fn code(self: ErrorCode) []const u8 {
        return @tagName(self);
    }

    /// Brief user-facing message for bottom-right display
    pub fn message(self: ErrorCode) []const u8 {
        return switch (self) {
            .AM_TRACE_001 => "screen trace write failed",
            .AM_TRACE_002 => "key trace write failed",
            .AM_TRACE_003 => "trace session start failed",
            .AM_TRACE_004 => "trace session end failed",
            .AM_DB_001 => "event save failed",
            .AM_DB_002 => "gentry save failed",
            .AM_DB_003 => "gtext save failed",
            .AM_DB_005 => "metadata save failed",
            .AM_ERR_001 => "error logging failed",
        };
    }
};

// ---- In-memory display state (always works, no I/O dependency) ----
var last_error_buf: [128]u8 = undefined;
var last_error_len: usize = 0;
var has_error: bool = false;
var is_fundamental: bool = false;
var error_count: u32 = 0;

// ---- File-based persistence (separate from am.db) ----
var log_file: ?std.fs.File = null;
var log_path_buf: [std.fs.max_path_bytes]u8 = undefined;

const FUNDAMENTAL_MESSAGE = "trace error";
const LOG_FILENAME = "errors.log";

/// Initialize the error log file. Call once at app startup.
/// If the file can't be opened, errors still display in-memory (Tier 3 fallback).
pub fn init() void {
    const root = getLocation.amRoot();
    const written = std.fmt.bufPrint(&log_path_buf, "{s}/vin/{s}", .{ root, LOG_FILENAME }) catch {
        return; // Can't even format the path — stay in-memory only
    };
    // Null-terminate for std.fs
    if (written.len < log_path_buf.len) {
        log_path_buf[written.len] = 0;
    }
    const path_z: [:0]const u8 = log_path_buf[0..written.len :0];
    log_file = std.fs.cwd().openFileZ(path_z, .{ .mode = .write_only }) catch
        std.fs.cwd().createFileZ(path_z, .{ .truncate = false }) catch {
        return; // Can't open/create — stay in-memory only
    };
    // Seek to end for append behavior
    if (log_file) |f| {
        f.seekFromEnd(0) catch {
            f.close();
            log_file = null;
        };
    }
}

/// Append a line to vin/errors.log. Returns false if write failed.
fn appendToLog(code_str: []const u8, msg_str: []const u8, context: ?[]const u8) bool {
    const f = log_file orelse return false;
    var line_buf: [256]u8 = undefined;
    const ts = std.time.milliTimestamp();
    const line = if (context) |ctx|
        std.fmt.bufPrint(&line_buf, "{d} {s} {s} [{s}]\n", .{ ts, code_str, msg_str, ctx }) catch return false
    else
        std.fmt.bufPrint(&line_buf, "{d} {s} {s}\n", .{ ts, code_str, msg_str }) catch return false;
    _ = f.write(line) catch return false;
    return true;
}

/// Report an error (Tier 1/2).
/// Appends to vin/errors.log + sets display message.
/// If file write fails, falls through to Tier 3 (fundamental).
pub fn report(err_code: ErrorCode, context: ?[]const u8) void {
    error_count += 1;

    // Set display message: "AM_TRACE_001: screen trace write failed"
    const code_str = err_code.code();
    const msg_str = err_code.message();
    const written = std.fmt.bufPrint(&last_error_buf, "{s}: {s}", .{ code_str, msg_str }) catch {
        reportFundamental();
        return;
    };
    last_error_len = written.len;
    has_error = true;

    // Try to persist to file (Tier 1 → Tier 2 fallback)
    if (!appendToLog(code_str, msg_str, context)) {
        // File write failed — we're now in Tier 3
        is_fundamental = true;
    }
}

/// Report a fundamental error (Tier 3).
/// The error system itself is broken — only set hardcoded display.
pub fn reportFundamental() void {
    error_count += 1;
    is_fundamental = true;
    has_error = true;
    @memcpy(last_error_buf[0..FUNDAMENTAL_MESSAGE.len], FUNDAMENTAL_MESSAGE);
    last_error_len = FUNDAMENTAL_MESSAGE.len;
}

/// Get the current error message for rendering, or null if no error.
pub fn getMessage() ?[]const u8 {
    if (!has_error) return null;
    if (last_error_len == 0) return null;
    return last_error_buf[0..last_error_len];
}

/// Check if any error has occurred.
pub fn hasError() bool {
    return has_error;
}

/// Check if the error system itself is broken (Tier 3).
pub fn isFundamental() bool {
    return is_fundamental;
}

/// Get total error count.
pub fn getErrorCount() u32 {
    return error_count;
}

/// Clean up file handle at shutdown.
pub fn deinit() void {
    if (log_file) |f| {
        f.close();
    }
    log_file = null;
}

// ============================================================================
// Tests
// ============================================================================

test "ErrorCode has code and message" {
    const ec = ErrorCode.AM_TRACE_001;
    try std.testing.expect(ec.code().len > 0);
    try std.testing.expect(ec.message().len > 0);
}

test "report sets display state" {
    // Reset state
    has_error = false;
    last_error_len = 0;
    error_count = 0;
    is_fundamental = false;
    log_file = null; // No file in tests → will set is_fundamental

    report(.AM_TRACE_001, null);
    try std.testing.expect(has_error);
    try std.testing.expect(last_error_len > 0);
    try std.testing.expect(error_count == 1);
    // No log file → falls to fundamental
    try std.testing.expect(is_fundamental);
}

test "reportFundamental sets hardcoded message" {
    has_error = false;
    last_error_len = 0;
    is_fundamental = false;
    error_count = 0;

    reportFundamental();
    try std.testing.expect(has_error);
    try std.testing.expect(is_fundamental);
    try std.testing.expect(std.mem.eql(u8, getMessage().?, FUNDAMENTAL_MESSAGE));
}
