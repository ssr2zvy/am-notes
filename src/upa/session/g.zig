const std = @import("std");
const sqlite = @import("sqlite");
const errors = @import("errors");

// ============================================================================
// Session Module
//
// Manages the trace session lifecycle. A session is the anchor for all three
// logging modes (event, trace, snapshot). Session creation is independent
// of which modes are enabled — it always creates a session.
//
// API:
//   init(rows, cols)     — create session, initialize error reporting
//   deinit()             — end session, cleanup
//   getSessionId()       — get current session ID (or null)
//   updateHeartbeat()    — call on every redraw (also merges the WAL once a minute)
//   getInstanceNumber()  — get instance number (1 = first, 2+ = concurrent)
//   isEnabled()          — check if session was created successfully
//   hasErrors()          — check if any errors occurred
// ============================================================================

/// Global state
var session_id: ?i64 = null;
var initialized: bool = false;
var instance_number: u32 = 1;

/// Initialize session. Call once at app startup, after sqlite.initDb().
/// Returns session_id if successful, null otherwise.
pub fn init(initial_rows: u16, initial_cols: u16) ?i64 {
    if (initialized) {
        return session_id;
    }
    initialized = true;
    
    // Initialize centralized error reporting (separate log file)
    errors.init();
    
    // Always create a session — it's the anchor for all three modes (event/trace/snapshot).
    // Session creation is independent of which modes are enabled.
    session_id = sqlite.startTraceSession(initial_rows, initial_cols) catch {
        errors.report(.AM_TRACE_003, null);
        return null;
    };
    
    // Calculate instance number (1 = first, 2+ = concurrent)
    instance_number = sqlite.getInstanceNumber(session_id.?) catch 1;
    
    return session_id;
}

/// End the session (call at app exit)
pub fn deinit() void {
    if (session_id) |sid| {
        sqlite.endTraceSession(sid) catch {
            errors.report(.AM_TRACE_004, null);
        };
    }
    session_id = null;
    initialized = false;
    instance_number = 1;
    // Clean up error log file
    errors.deinit();
}

/// Check if session is active
pub fn isEnabled() bool {
    return session_id != null;
}

/// Get the current session ID (or null if not active)
pub fn getSessionId() ?i64 {
    return session_id;
}

/// Update heartbeat (call on every redraw). Also merges the WAL into am.db
/// when a minute has passed, so a long-running TUI keeps am.db current.
pub fn updateHeartbeat() void {
    if (session_id) |sid| {
        sqlite.updateSessionHeartbeat(sid) catch {};
        // Recalculate instance number in case other instances started/stopped
        instance_number = sqlite.getInstanceNumber(sid) catch instance_number;
    }
    sqlite.checkpointIfDue();
}

/// Get the current instance number (1 = first/only, 2+ = concurrent instance)
pub fn getInstanceNumber() u32 {
    return instance_number;
}

/// Check if there are any errors
pub fn hasErrors() bool {
    return errors.hasError();
}

// ============================================================================
// Tests
// ============================================================================

test "session module compiles" {
    try std.testing.expect(@sizeOf(@This()) >= 0);
}

test "hasErrors delegates to errors module" {
    try std.testing.expect(!hasErrors());
}
