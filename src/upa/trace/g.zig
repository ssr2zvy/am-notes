const std = @import("std");
const sqlite = @import("sqlite");
const errors = @import("errors");
const session = @import("session");
const config = @import("config");
const Key = @import("gterminal").Key;

// ============================================================================
// Trace Module
//
// Logs raw ANSI screen output and raw key input to screen_trace/key_trace.
// Controlled by `am upaupa log_trace on|off` (default ON).
//
// API:
//   init()                           — read config, wire up function pointers
//   deinit()                         — reset state
//   logScreen(raw_bytes, rows, cols) — log screen output (call from flush)
//   logKey(raw_bytes, decoded, code) — log key input (call from readKeyEx)
//   keyCodeToString(code)            — decode key code to human string
// ============================================================================

/// Function pointer types for trace hooks
const LogScreenFn = *const fn ([]const u8, u16, u16) void;
const LogKeyFn = *const fn ([]const u8, ?[]const u8, ?u8) void;

/// No-op implementations for when tracing is disabled
fn noopLogScreen(_: []const u8, _: u16, _: u16) void {}
fn noopLogKey(_: []const u8, _: ?[]const u8, _: ?u8) void {}

/// Real implementations that write to database
fn realLogScreen(raw_bytes: []const u8, screen_rows: u16, screen_cols: u16) void {
    const sid = session.getSessionId() orelse return;
    if (raw_bytes.len == 0) return;
    
    sqlite.insertScreenTrace(sid, raw_bytes, screen_rows, screen_cols) catch {
        errors.report(.AM_TRACE_001, null);
    };
}

fn realLogKey(raw_bytes: []const u8, decoded_key: ?[]const u8, key_code: ?u8) void {
    const sid = session.getSessionId() orelse return;
    if (raw_bytes.len == 0) return;
    
    sqlite.insertKeyTrace(sid, raw_bytes, decoded_key, key_code) catch {
        errors.report(.AM_TRACE_002, null);
    };
}

/// Module state
var initialized: bool = false;
var trace_enabled: bool = false;

/// Function pointers - set at init to real or no-op implementations
var log_screen_fn: LogScreenFn = noopLogScreen;
var log_key_fn: LogKeyFn = noopLogKey;

/// Initialize trace module. Call once at app startup, after session.init().
/// Reads `log_trace` from the effective config (default: on).
pub fn init() void {
    if (initialized) return;
    initialized = true;
    
    // Effective file config is authoritative; default on when unset.
    trace_enabled = config.loggingIsEnabled("log_trace", true);
    log_screen_fn = if (trace_enabled) realLogScreen else noopLogScreen;
    log_key_fn = if (trace_enabled) realLogKey else noopLogKey;
}

/// Reset trace module state (call at app exit)
pub fn deinit() void {
    initialized = false;
    trace_enabled = false;
    log_screen_fn = noopLogScreen;
    log_key_fn = noopLogKey;
}

/// Check if trace mode is enabled
pub fn isEnabled() bool {
    return trace_enabled;
}

/// Log screen output (call from Screen.flush)
/// Zero overhead when disabled - calls through function pointer
pub fn logScreen(raw_bytes: []const u8, screen_rows: u16, screen_cols: u16) void {
    log_screen_fn(raw_bytes, screen_rows, screen_cols);
}

/// Log key input (call from Terminal.readKeyEx)
/// Zero overhead when disabled - calls through function pointer
pub fn logKey(raw_bytes: []const u8, decoded_key: ?[]const u8, key_code: ?u8) void {
    log_key_fn(raw_bytes, decoded_key, key_code);
}

/// Convert a key code to human-readable string
/// Returns static string or null for regular printable chars
pub fn keyCodeToString(key_code: u8) ?[]const u8 {
    return switch (key_code) {
        0x03 => "Ctrl+C",
        0x07 => "Ctrl+G",
        0x0D, '\n' => "Enter",
        0x16 => "Ctrl+V",
        0x18 => "Ctrl+X",
        0x19 => "Ctrl+Y",
        0x1A => "Ctrl+Z",
        0x1B => "Escape",
        0x7F => "Backspace",
        Key.UP => "Up",
        Key.DOWN => "Down",
        Key.RIGHT => "Right",
        Key.LEFT => "Left",
        Key.SHIFT_RIGHT => "Shift+Right",
        Key.SHIFT_LEFT => "Shift+Left",
        Key.CLEAR_ENTRY => "Alt+G",
        Key.SELECT_MARK => "Alt+K",
        Key.DELETE => "Delete",
        Key.GOTO_END => "Alt+E",
        Key.COPY => "Ctrl+C",
        Key.PASTE => "Ctrl+V",
        Key.CUT => "Ctrl+X",
        Key.UNDO => "Ctrl+Z",
        Key.REDO => "Ctrl+Y",
        else => null, // Regular printable char or unknown
    };
}

// ============================================================================
// Tests
// ============================================================================

test "trace module compiles" {
    try std.testing.expect(@sizeOf(@This()) >= 0);
}

test "keyCodeToString returns expected values" {
    try std.testing.expectEqualStrings("Enter", keyCodeToString(0x0D).?);
    try std.testing.expectEqualStrings("Backspace", keyCodeToString(0x7F).?);
    try std.testing.expect(keyCodeToString('a') == null);
}
