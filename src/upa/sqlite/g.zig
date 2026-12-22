const std = @import("std");
const handleEvent = @import("handleEvent");
const getLocation = @import("getLocation");
const config = @import("config");
const projects_schema = @import("projects_schema.zig");
const recent = @import("recent.zig");
const edit = @import("edit.zig");
const finds = @import("finds.zig");
const embeds = @import("embeds.zig");
const c = projects_schema.c;

const EventRecord = handleEvent.EventRecord;

// ============================================================================
// am.db - the single SQLite database (WAL mode).
// Tables: events, gentries, gtexts, metadata, trace_sessions, screen_trace,
// key_trace, screen_snapshots, projects, allowed_prefixes, and the find log
// (finds, find_nodes, find_results, find_corrections, find_learned,
// find_learned_topics; see finds.zig) and the embed log (embeds,
// embed_projects, embed_topics; see embeds.zig).
// ============================================================================

/// Gentry record for gentries table
pub const Gentry = struct {
    id: []const u8,
    text: []const u8,
    created_at: i64,
    updated_at: i64,
    project_id: ?i64 = null,
};

/// Project record for projects table
pub const Project = struct {
    id: i64,
    name: []const u8,
    created_at: i64,
    deleted_at: ?i64 = null,
};

/// Name of the migration-sink project. `am` requires every command to name a
/// project explicitly; this project is only auto-created when an upgrade
/// finds legacy gentries with `project_id IS NULL` that need a home. Brand
/// new databases stay empty until the user runs `am project create <name>`.
pub const DEFAULT_PROJECT_NAME: []const u8 = "upa";

/// Built-in title-prefix phrases seeded into every newly created project.
/// Order is preserved when seeding so `prefix list` is deterministic.
pub const DEFAULT_PREFIXES = [_][]const u8{
    "explain",
    "explaining",
    "describe",
    "describing",
    "what is",
    "how is",
    "why is",
    "how to",
    "decision:",
    "change:",
    "fix:",
    "investigate:",
};

// Persistent database connection (opened once, kept for app lifetime)
var persistent_db: ?*c.sqlite3 = null;
var db_initialized: bool = false;

// Track our session ID for instance number calculation
var our_session_id: ?i64 = null;

// Corruption state tracking
var corruption_detected: bool = false;
var corruption_marker_written: bool = false;

// Heartbeat interval for stale session detection (5 seconds in milliseconds)
const HEARTBEAT_STALE_MS: i64 = 5000;

// Static buffers for JSON serialization of events.
// Module-level to avoid stack overflow — gtext content can be up to 65536 bytes,
// and JSON-escaping can double that (e.g. all backslashes/quotes → 2 bytes each).
// ctx_json_buf: context JSON (one large field like new_content + 9 smaller fields + structure)
// event_json_buf: full event JSON wrapping eid_json (~768 bytes) + ctx_json
var ctx_json_buf: [140000]u8 = undefined;
var event_json_buf: [145000]u8 = undefined;

/// Longest time committed data stays only in am.db-wal while the TUI runs.
/// The viewer and the host sync read am.db; a merge copies the WAL into it.
const CHECKPOINT_INTERVAL_MS: i64 = 60_000;
var last_checkpoint_ms: i64 = 0;

/// Initialize database connection for multi-session support.
/// Returns false on open/path/schema failure (never reports misleading success).
pub fn initDb() bool {
    // Open the database
    var path_buf: [512]u8 = undefined;
    const db_path_z = getLocation.dbPathZ(&path_buf) catch return false;

    var db: ?*c.sqlite3 = null;
    const open_rc = c.sqlite3_open(db_path_z, &db);
    if (open_rc != c.SQLITE_OK or db == null) {
        if (db) |d| _ = c.sqlite3_close(d);
        return false;
    }

    // WAL mode for concurrent access (multiple readers/writers)
    _ = c.sqlite3_exec(db.?, "PRAGMA journal_mode=WAL;", null, null, null);

    // Busy timeout + durability from effective config (defaults if config not init).
    var pragma_buf: [128]u8 = undefined;
    const busy_ms = config.databaseBusyTimeoutMs();
    const busy_sql: [:0]const u8 = std.fmt.bufPrintZ(&pragma_buf, "PRAGMA busy_timeout = {d};", .{busy_ms}) catch "PRAGMA busy_timeout = 1000;";
    _ = c.sqlite3_exec(db.?, busy_sql.ptr, null, null, null);

    var sync_buf: [64]u8 = undefined;
    const sync = config.databaseSynchronousPragma();
    const sync_sql: [:0]const u8 = std.fmt.bufPrintZ(&sync_buf, "PRAGMA synchronous={s};", .{sync}) catch "PRAGMA synchronous=NORMAL;";
    _ = c.sqlite3_exec(db.?, sync_sql.ptr, null, null, null);

    // Merge WAL data left by a previous process that did not close cleanly.
    _ = c.sqlite3_exec(db.?, "PRAGMA wal_checkpoint(PASSIVE);", null, null, null);
    last_checkpoint_ms = std.time.milliTimestamp();

    // Create all tables
    const schema =
        // events table (spec line 17)
        "CREATE TABLE IF NOT EXISTS events (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
        "session_id INTEGER, " ++
        "timestamp INTEGER NOT NULL, " ++
        "stage TEXT NOT NULL, " ++
        "event TEXT NOT NULL" ++
        ");" ++
        "CREATE INDEX IF NOT EXISTS idx_events_session ON events(session_id, timestamp);" ++
        // gentries table (spec line 18)
        // deleted_at is NULL for active entries, timestamp for soft-deleted entries
        "CREATE TABLE IF NOT EXISTS gentries (" ++
        "id TEXT PRIMARY KEY, " ++
        "text TEXT NOT NULL, " ++
        "created_at INTEGER NOT NULL, " ++
        "updated_at INTEGER NOT NULL, " ++
        "deleted_at INTEGER" ++
        ");" ++
        "CREATE INDEX IF NOT EXISTS idx_gentries_created ON gentries(created_at);" ++
        // gtexts table (spec line 19)
        "CREATE TABLE IF NOT EXISTS gtexts (" ++
        "gid TEXT PRIMARY KEY, " ++
        "content TEXT NOT NULL, " ++
        "updated_at INTEGER NOT NULL" ++
        ");" ++
        // metadata table (screen_time)
        "CREATE TABLE IF NOT EXISTS metadata (" ++
        "key TEXT PRIMARY KEY, " ++
        "value TEXT NOT NULL" ++
        ");" ++
        // trace_sessions table (for Backup Trace Mode session tracking)
        // last_heartbeat is used to detect stale sessions (crashed without end_time)
        "CREATE TABLE IF NOT EXISTS trace_sessions (" ++
        "session_id INTEGER PRIMARY KEY, " ++
        "start_time INTEGER NOT NULL, " ++
        "end_time INTEGER, " ++
        "last_heartbeat INTEGER, " ++
        "initial_rows INTEGER, " ++
        "initial_cols INTEGER" ++
        ");" ++
        // screen_trace table (raw ANSI output logging)
        "CREATE TABLE IF NOT EXISTS screen_trace (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
        "session_id INTEGER NOT NULL, " ++
        "timestamp INTEGER NOT NULL, " ++
        "raw_bytes BLOB NOT NULL, " ++
        "screen_rows INTEGER, " ++
        "screen_cols INTEGER" ++
        ");" ++
        "CREATE INDEX IF NOT EXISTS idx_screen_trace_session ON screen_trace(session_id, timestamp);" ++
        // key_trace table (raw stdin + decoded key logging)
        "CREATE TABLE IF NOT EXISTS key_trace (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
        "session_id INTEGER NOT NULL, " ++
        "timestamp INTEGER NOT NULL, " ++
        "raw_bytes BLOB NOT NULL, " ++
        "decoded_key TEXT, " ++
        "key_code INTEGER" ++
        ");" ++
        "CREATE INDEX IF NOT EXISTS idx_key_trace_session ON key_trace(session_id, timestamp);" ++
        // screen_snapshots table (cell grid snapshots for Snapshot mode)
        "CREATE TABLE IF NOT EXISTS screen_snapshots (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
        "session_id INTEGER NOT NULL, " ++
        "timestamp INTEGER NOT NULL, " ++
        "cell_data BLOB NOT NULL, " ++
        "screen_rows INTEGER NOT NULL, " ++
        "screen_cols INTEGER NOT NULL" ++
        ");" ++
        "CREATE INDEX IF NOT EXISTS idx_screen_snapshots_session ON screen_snapshots(session_id, timestamp);" ++
        // projects table (scopes gentries; soft-delete via deleted_at). Names are
        // unique among active projects only: see projects_schema.ensureActiveNameScope.
        "CREATE TABLE IF NOT EXISTS projects (" ++
        projects_schema.PROJECTS_TABLE_COLUMNS ++
        ");" ++
        "CREATE INDEX IF NOT EXISTS idx_projects_name ON projects(name);" ++
        // allowed_prefixes table (per-project title-prefix allowlist)
        "CREATE TABLE IF NOT EXISTS allowed_prefixes (" ++
        "project_id INTEGER NOT NULL, " ++
        "phrase TEXT NOT NULL, " ++
        "added_at INTEGER NOT NULL, " ++
        "is_default INTEGER NOT NULL DEFAULT 0, " ++
        "PRIMARY KEY (project_id, phrase)" ++
        ");";

    const schema_rc = c.sqlite3_exec(db.?, schema, null, null, null);
    if (schema_rc != c.SQLITE_OK) {
        _ = c.sqlite3_close(db.?);
        return false;
    }

    // Migration: older databases carry tables and keys nothing reads any more:
    // two tables that were never written by this version and the logging
    // switches that lived here before vin/am.json. Errors go to vin/errors.log.
    _ = c.sqlite3_exec(
        db.?,
        "DROP TABLE IF EXISTS undo_history;" ++
            "DROP TABLE IF EXISTS errors;" ++
            "DELETE FROM metadata WHERE key IN " ++
            "('log_event', 'log_trace', 'log_snapshot', 'logging_migrated_to_file');",
        null,
        null,
        null,
    );

    // Migration: Add deleted_at column if it doesn't exist (for existing databases)
    _ = c.sqlite3_exec(db.?, "ALTER TABLE gentries ADD COLUMN deleted_at INTEGER;", null, null, null);
    
    // Migration: Add last_heartbeat column to trace_sessions if it doesn't exist
    _ = c.sqlite3_exec(db.?, "ALTER TABLE trace_sessions ADD COLUMN last_heartbeat INTEGER;", null, null, null);

    // Migration: Add session_id column to events if it doesn't exist
    _ = c.sqlite3_exec(db.?, "ALTER TABLE events ADD COLUMN session_id INTEGER;", null, null, null);

    // Migration: Add project_id column to gentries if it doesn't exist (projects feature)
    _ = c.sqlite3_exec(db.?, "ALTER TABLE gentries ADD COLUMN project_id INTEGER;", null, null, null);
    _ = c.sqlite3_exec(db.?, "CREATE INDEX IF NOT EXISTS idx_gentries_project ON gentries(project_id, created_at DESC);", null, null, null);

    // Migration: project names are unique among active projects only, so a
    // deleted project's name can be reused and the deleted project restored.
    // Fail closed: never run against a projects table in an unknown state.
    projects_schema.ensureActiveNameScope(db.?) catch {
        _ = c.sqlite3_close(db.?);
        return false;
    };

    // The find log (every `am find` and the TUI's corrections).
    finds.ensureTables(db.?) catch {
        _ = c.sqlite3_close(db.?);
        return false;
    };

    // The embed log (every embed run and what it changed).
    embeds.ensureTables(db.?) catch {
        _ = c.sqlite3_close(db.?);
        return false;
    };

    persistent_db = db.?;
    db_initialized = true;

    // Seed the default project and prefix list. Idempotent: each step is a
    // no-op when the rows already exist.
    bootstrapProjectsAndPrefixes(db.?) catch {};

    return true;
}

/// Migration entry point called once per `initDb`.
///
/// `am` is explicit-only: it does NOT auto-create a project on a fresh
/// database. The sole purpose of this function is to give legacy entries
/// (gentries with `project_id IS NULL`, from databases predating the
/// projects feature) a home so they don't become invisible.
///
/// Behaviour:
///   1. If any gentry has `project_id IS NULL`, ensure the configured
///      default project (`project.default_name`, `upa` unless changed)
///      exists and reparent those gentries to it.
///   2. For every active project, seed its `allowed_prefixes` rows if it
///      has none (covers both legacy-created and user-created projects).
///
/// Safe to call repeatedly: every step short-circuits when its invariant
/// already holds.
fn bootstrapProjectsAndPrefixes(db: *c.sqlite3) !void {
    const now = std.time.milliTimestamp();

    // 1. Detect legacy gentries that predate the projects feature.
    var has_legacy = false;
    {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, "SELECT 1 FROM gentries WHERE project_id IS NULL LIMIT 1;", -1, &stmt, null) == c.SQLITE_OK and stmt != null) {
            defer _ = c.sqlite3_finalize(stmt.?);
            has_legacy = (c.sqlite3_step(stmt.?) == c.SQLITE_ROW);
        }
    }

    // 2. Only when there are legacy gentries, create the default-project
    //    migration sink (if it doesn't exist) and reparent them. Fresh DBs
    //    skip this entirely.
    if (has_legacy) {
        // 2a. Insert the default project if missing.
        {
            var ins_stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(
                db,
                "INSERT OR IGNORE INTO projects (name, created_at) VALUES (?, ?);",
                -1,
                &ins_stmt,
                null,
            ) == c.SQLITE_OK and ins_stmt != null) {
                defer _ = c.sqlite3_finalize(ins_stmt.?);
                const sink_name = config.defaultProjectName();
                _ = c.sqlite3_bind_text(ins_stmt.?, 1, sink_name.ptr, @intCast(sink_name.len), null);
                _ = c.sqlite3_bind_int64(ins_stmt.?, 2, now);
                _ = c.sqlite3_step(ins_stmt.?);
            }
        }

        // 2b. Resolve its id.
        var default_id: i64 = 0;
        {
            var lookup_stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(db, "SELECT id FROM projects WHERE name = ? AND deleted_at IS NULL;", -1, &lookup_stmt, null) == c.SQLITE_OK and lookup_stmt != null) {
                defer _ = c.sqlite3_finalize(lookup_stmt.?);
                const sink_name = config.defaultProjectName();
                _ = c.sqlite3_bind_text(lookup_stmt.?, 1, sink_name.ptr, @intCast(sink_name.len), null);
                if (c.sqlite3_step(lookup_stmt.?) == c.SQLITE_ROW) {
                    default_id = c.sqlite3_column_int64(lookup_stmt.?, 0);
                }
            }
        }

        // 2c. Reparent NULL-project gentries.
        if (default_id != 0) {
            var back_stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(db, "UPDATE gentries SET project_id = ? WHERE project_id IS NULL;", -1, &back_stmt, null) == c.SQLITE_OK and back_stmt != null) {
                defer _ = c.sqlite3_finalize(back_stmt.?);
                _ = c.sqlite3_bind_int64(back_stmt.?, 1, default_id);
                _ = c.sqlite3_step(back_stmt.?);
            }
        }
    }

    // 3. Seed default prefixes for every active project that has none. This
    //    covers both legacy-created `default` (above) and user-created
    //    projects whose insertProject() path also calls this helper.
    var seed_stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, "SELECT id FROM projects WHERE deleted_at IS NULL;", -1, &seed_stmt, null) == c.SQLITE_OK and seed_stmt != null) {
        defer _ = c.sqlite3_finalize(seed_stmt.?);
        while (c.sqlite3_step(seed_stmt.?) == c.SQLITE_ROW) {
            const pid = c.sqlite3_column_int64(seed_stmt.?, 0);
            seedDefaultPrefixesIfMissing(db, pid, now) catch {};
        }
    }
}

/// If the given project has no rows in allowed_prefixes, insert the
/// DEFAULT_PREFIXES list (marked is_default=1). No-op otherwise.
fn seedDefaultPrefixesIfMissing(db: *c.sqlite3, project_id: i64, now: i64) !void {
    var count_stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM allowed_prefixes WHERE project_id = ?;", -1, &count_stmt, null) != c.SQLITE_OK or count_stmt == null) return;
    defer _ = c.sqlite3_finalize(count_stmt.?);
    _ = c.sqlite3_bind_int64(count_stmt.?, 1, project_id);
    if (c.sqlite3_step(count_stmt.?) != c.SQLITE_ROW) return;
    if (c.sqlite3_column_int(count_stmt.?, 0) != 0) return;

    const prefixes = config.defaultPrefixes();
    const list = if (prefixes.len > 0) prefixes else DEFAULT_PREFIXES[0..];
    for (list) |phrase| {
        var ins_stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(
            db,
            "INSERT OR IGNORE INTO allowed_prefixes (project_id, phrase, added_at, is_default) VALUES (?, ?, ?, 1);",
            -1,
            &ins_stmt,
            null,
        ) != c.SQLITE_OK or ins_stmt == null) continue;
        defer _ = c.sqlite3_finalize(ins_stmt.?);
        _ = c.sqlite3_bind_int64(ins_stmt.?, 1, project_id);
        _ = c.sqlite3_bind_text(ins_stmt.?, 2, phrase.ptr, @intCast(phrase.len), null);
        _ = c.sqlite3_bind_int64(ins_stmt.?, 3, now);
        _ = c.sqlite3_step(ins_stmt.?);
    }
}

// ============================================================================
// Corruption detection and handling
// ============================================================================

/// Check if a SQLite error code indicates database corruption
fn isCorruptionError(rc: c_int) bool {
    return rc == c.SQLITE_CORRUPT or rc == c.SQLITE_NOTADB or rc == c.SQLITE_CORRUPT_VTAB;
}

/// Handle corruption by setting state and writing marker file
fn handleCorruption(context: []const u8) void {
    if (corruption_detected) return; // Already handled
    
    corruption_detected = true;
    
    // Write .am_corrupt marker file
    if (!corruption_marker_written) {
        const root = getLocation.amRoot();
        var marker_path_buf: [512]u8 = undefined;
        const marker_path = std.fmt.bufPrint(&marker_path_buf, "{s}/vin/.am_corrupt", .{root}) catch return;
        
        if (std.fs.cwd().createFile(marker_path, .{})) |file| {
            defer file.close();
            const now = std.time.timestamp();
            var content_buf: [256]u8 = undefined;
            const content = std.fmt.bufPrint(&content_buf, "timestamp={d}\ncontext={s}\n", .{ now, context }) catch return;
            file.writeAll(content) catch {};
            corruption_marker_written = true;
        } else |_| {}
    }
}

/// Check if corruption has been detected
pub fn isCorrupted() bool {
    return corruption_detected;
}

/// Check if corruption marker file exists (for recovery detection)
pub fn checkCorruptionMarker() bool {
    const root = getLocation.amRoot();
    var marker_path_buf: [512]u8 = undefined;
    const marker_path = std.fmt.bufPrint(&marker_path_buf, "{s}/vin/.am_corrupt", .{root}) catch return false;
    
    std.fs.cwd().access(marker_path, .{}) catch return false;
    return true;
}

/// Clear corruption state (called after successful recovery)
pub fn clearCorruption() void {
    corruption_detected = false;
    corruption_marker_written = false;
    
    // Remove marker file if it exists
    const root = getLocation.amRoot();
    var marker_path_buf: [512]u8 = undefined;
    const marker_path = std.fmt.bufPrint(&marker_path_buf, "{s}/vin/.am_corrupt", .{root}) catch return;
    std.fs.cwd().deleteFile(marker_path) catch {};
}

/// Get or create the persistent database connection
fn getDb() !*c.sqlite3 {
    // If corruption was detected, refuse to provide db handle
    if (corruption_detected) {
        return error.DatabaseCorrupted;
    }
    
    if (persistent_db) |db| {
        return db;
    }

    // Initialize database if not already done
    if (!initDb()) {
        return error.SqliteOpenFailed;
    }
    
    if (persistent_db) |db| {
        return db;
    }
    
    return error.SqliteOpenFailed;
}

/// Merge the WAL into am.db. PASSIVE never waits for other connections, so
/// it cannot stall the editor; whatever it cannot merge now, a later call
/// (or the TRUNCATE in `closeDb`) does.
pub fn checkpointDb() void {
    if (persistent_db) |db| {
        _ = c.sqlite3_exec(db, "PRAGMA wal_checkpoint(PASSIVE);", null, null, null);
        last_checkpoint_ms = std.time.milliTimestamp();
    }
}

/// Merge the WAL when `CHECKPOINT_INTERVAL_MS` has passed since the last
/// merge. Called on every redraw (via the session heartbeat), so a
/// long-running TUI keeps am.db at most about a minute behind.
pub fn checkpointIfDue() void {
    if (std.time.milliTimestamp() - last_checkpoint_ms < CHECKPOINT_INTERVAL_MS) return;
    checkpointDb();
}

/// Close the persistent database connection
pub fn closeDb() void {
    if (persistent_db) |db| {
        // TRUNCATE checkpoint on close - consolidates WAL fully and removes WAL/SHM files
        _ = c.sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", null, null, null);
        _ = c.sqlite3_close(db);
        persistent_db = null;
        db_initialized = false;
        our_session_id = null;
    }
}

// ============================================================================
// Events table operations
// ============================================================================

pub fn insertEvent(record: EventRecord) !void {
    const db = try getDb();

    const insert_sql = "INSERT INTO events (session_id, timestamp, stage, event) VALUES (?, ?, ?, ?);";

    var stmt: ?*c.sqlite3_stmt = null;
    const prep_rc = c.sqlite3_prepare_v2(db, insert_sql, -1, &stmt, null);
    if (prep_rc != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    var stage_buf: [256]u8 = undefined;

    const stage_json = try buildStageJson(&stage_buf, record.stage);
    const event_json = try buildEventJson(&event_json_buf, record.event);

    // Bind session_id (nullable)
    if (record.session_id) |sid| {
        _ = c.sqlite3_bind_int64(stmt.?, 1, sid);
    } else {
        _ = c.sqlite3_bind_null(stmt.?, 1);
    }
    _ = c.sqlite3_bind_int64(stmt.?, 2, record.timestamp);
    _ = c.sqlite3_bind_text(stmt.?, 3, stage_json.ptr, @intCast(stage_json.len), null);
    _ = c.sqlite3_bind_text(stmt.?, 4, event_json.ptr, @intCast(event_json.len), null);

    const step_rc = c.sqlite3_step(stmt.?);
    if (step_rc != c.SQLITE_DONE) {
        if (isCorruptionError(step_rc)) {
            handleCorruption("insertEvent");
            return error.DatabaseCorrupted;
        }
        return error.SqliteStepFailed;
    }
}

/// Get the last event from the events table
/// Returns null if no events exist
pub fn getLastEvent(allocator: std.mem.Allocator) !?struct {
    timestamp: i64,
    stage: ?[]const u8,
    event: ?[]const u8,
} {
    const db = try getDb();

    const sql = "SELECT timestamp, stage, event FROM events ORDER BY id DESC LIMIT 1;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) {
        return null; // No events in database
    }

    const timestamp = c.sqlite3_column_int64(stmt.?, 0);
    
    // Get stage JSON (nullable)
    const stage_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 1);
    const stage_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 1));
    const stage = if (stage_len > 0) try allocator.dupe(u8, stage_ptr[0..stage_len]) else null;
    
    // Get event JSON (nullable)
    const event_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 2);
    const event_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 2));
    const event = if (event_len > 0) try allocator.dupe(u8, event_ptr[0..event_len]) else null;

    return .{
        .timestamp = timestamp,
        .stage = stage,
        .event = event,
    };
}

// ============================================================================
// Trace table operations (Backup Trace Mode)
// ============================================================================

/// Start a new trace session
/// Returns the session_id for use in subsequent trace inserts
/// Also sets initial heartbeat and stores session_id for instance tracking
pub fn startTraceSession(initial_rows: u16, initial_cols: u16) !i64 {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    
    // Clean up stale sessions first (crashed instances that never set end_time)
    cleanStaleSessions() catch {};
    
    const sql = "INSERT INTO trace_sessions (start_time, last_heartbeat, initial_rows, initial_cols) VALUES (?, ?, ?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, now);
    _ = c.sqlite3_bind_int64(stmt.?, 2, now); // Initial heartbeat = start time
    _ = c.sqlite3_bind_int(stmt.?, 3, @intCast(initial_rows));
    _ = c.sqlite3_bind_int(stmt.?, 4, @intCast(initial_cols));
    
    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
    
    const session_id = c.sqlite3_last_insert_rowid(db);
    our_session_id = session_id;
    return session_id;
}

/// End a trace session (set end_time)
pub fn endTraceSession(session_id: i64) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    
    const sql = "UPDATE trace_sessions SET end_time = ? WHERE session_id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, now);
    _ = c.sqlite3_bind_int64(stmt.?, 2, session_id);
    
    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
    
    our_session_id = null;
}

/// Update heartbeat for current session (call periodically to prove we're alive)
pub fn updateSessionHeartbeat(session_id: i64) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    
    const sql = "UPDATE trace_sessions SET last_heartbeat = ? WHERE session_id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, now);
    _ = c.sqlite3_bind_int64(stmt.?, 2, session_id);
    
    _ = c.sqlite3_step(stmt.?); // Ignore errors - heartbeat is best-effort
}

/// Clean up stale sessions (crashed instances with old heartbeat and no end_time)
fn cleanStaleSessions() !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    const stale_threshold = now - HEARTBEAT_STALE_MS;
    
    // Mark stale sessions as ended (set end_time to their last_heartbeat)
    const sql = "UPDATE trace_sessions SET end_time = last_heartbeat WHERE end_time IS NULL AND last_heartbeat < ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, stale_threshold);
    _ = c.sqlite3_step(stmt.?);
}

/// Get the instance number for a session (1 = first/only instance, 2+ = concurrent)
/// Counts active sessions (end_time IS NULL and heartbeat recent) ordered by start_time
pub fn getInstanceNumber(session_id: i64) !u32 {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    const stale_threshold = now - HEARTBEAT_STALE_MS;
    
    // Count sessions started before this one that are still active
    const sql = 
        "SELECT COUNT(*) + 1 FROM trace_sessions " ++
        "WHERE end_time IS NULL " ++
        "AND last_heartbeat >= ? " ++
        "AND start_time < (SELECT start_time FROM trace_sessions WHERE session_id = ?);";
    
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return 1; // Default to instance 1 on error
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, stale_threshold);
    _ = c.sqlite3_bind_int64(stmt.?, 2, session_id);
    
    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) {
        return 1;
    }
    
    const count = c.sqlite3_column_int(stmt.?, 0);
    return if (count > 0) @intCast(count) else 1;
}

/// Get the current session ID (if any)
pub fn getOurSessionId() ?i64 {
    return our_session_id;
}

/// Insert screen trace (raw ANSI bytes from flush)
pub fn insertScreenTrace(
    session_id: i64,
    raw_bytes: []const u8,
    screen_rows: u16,
    screen_cols: u16,
) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    
    const sql = "INSERT INTO screen_trace (session_id, timestamp, raw_bytes, screen_rows, screen_cols) VALUES (?, ?, ?, ?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);
    _ = c.sqlite3_bind_int64(stmt.?, 2, now);
    _ = c.sqlite3_bind_blob(stmt.?, 3, raw_bytes.ptr, @intCast(raw_bytes.len), null);
    _ = c.sqlite3_bind_int(stmt.?, 4, @intCast(screen_rows));
    _ = c.sqlite3_bind_int(stmt.?, 5, @intCast(screen_cols));
    
    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

/// Insert screen snapshot (cell grid from Snapshot mode)
pub fn insertScreenSnapshot(
    session_id: i64,
    cell_data: []const u8,
    screen_rows: u16,
    screen_cols: u16,
) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    
    const sql = "INSERT INTO screen_snapshots (session_id, timestamp, cell_data, screen_rows, screen_cols) VALUES (?, ?, ?, ?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);
    _ = c.sqlite3_bind_int64(stmt.?, 2, now);
    _ = c.sqlite3_bind_blob(stmt.?, 3, cell_data.ptr, @intCast(cell_data.len), null);
    _ = c.sqlite3_bind_int(stmt.?, 4, @intCast(screen_rows));
    _ = c.sqlite3_bind_int(stmt.?, 5, @intCast(screen_cols));
    
    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

/// Insert key trace (raw stdin bytes + decoded key)
pub fn insertKeyTrace(
    session_id: i64,
    raw_bytes: []const u8,
    decoded_key: ?[]const u8,
    key_code: ?u8,
) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    
    const sql = "INSERT INTO key_trace (session_id, timestamp, raw_bytes, decoded_key, key_code) VALUES (?, ?, ?, ?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    
    _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);
    _ = c.sqlite3_bind_int64(stmt.?, 2, now);
    _ = c.sqlite3_bind_blob(stmt.?, 3, raw_bytes.ptr, @intCast(raw_bytes.len), null);
    if (decoded_key) |dk| {
        _ = c.sqlite3_bind_text(stmt.?, 4, dk.ptr, @intCast(dk.len), null);
    } else {
        _ = c.sqlite3_bind_null(stmt.?, 4);
    }
    if (key_code) |kc| {
        _ = c.sqlite3_bind_int(stmt.?, 5, @intCast(kc));
    } else {
        _ = c.sqlite3_bind_null(stmt.?, 5);
    }
    
    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

// ============================================================================
// Gentries table operations
// ============================================================================

/// Insert a new gentry into the given project. Use `getDefaultProjectId()` if
/// you don't have a specific project context.
pub fn insertGentry(id: []const u8, text: []const u8, created_at: i64, updated_at: i64, project_id: i64) !void {
    const db = try getDb();

    const sql = "INSERT INTO gentries (id, text, created_at, updated_at, project_id) VALUES (?, ?, ?, ?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    _ = c.sqlite3_bind_text(stmt.?, 1, id.ptr, @intCast(id.len), null);
    _ = c.sqlite3_bind_text(stmt.?, 2, text.ptr, @intCast(text.len), null);
    _ = c.sqlite3_bind_int64(stmt.?, 3, created_at);
    _ = c.sqlite3_bind_int64(stmt.?, 4, updated_at);
    _ = c.sqlite3_bind_int64(stmt.?, 5, project_id);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

pub fn getGentry(allocator: std.mem.Allocator, id: []const u8) !?Gentry {
    const db = try getDb();


    const sql = "SELECT id, text, created_at, updated_at, project_id FROM gentries WHERE id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    _ = c.sqlite3_bind_text(stmt.?, 1, id.ptr, @intCast(id.len), null);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) {
        return null;
    }

    const id_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 0);
    const id_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 0));
    const text_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 1);
    const text_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 1));
    const project_id: ?i64 = if (c.sqlite3_column_type(stmt.?, 4) == c.SQLITE_NULL)
        null
    else
        c.sqlite3_column_int64(stmt.?, 4);

    return Gentry{
        .id = try allocator.dupe(u8, id_ptr[0..id_len]),
        .text = try allocator.dupe(u8, text_ptr[0..text_len]),
        .created_at = c.sqlite3_column_int64(stmt.?, 2),
        .updated_at = c.sqlite3_column_int64(stmt.?, 3),
        .project_id = project_id,
    };
}

/// Count non-deleted gentries that belong to a specific project.
pub fn countGentriesInProject(project_id: i64) !usize {
    const db = try getDb();

    const sql = "SELECT COUNT(*) FROM gentries WHERE deleted_at IS NULL AND project_id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);
    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) return 0;
    return @intCast(c.sqlite3_column_int64(stmt.?, 0));
}

/// Count non-deleted gentries of a project created or edited at or after
/// `since_ms`. Title changes and body saves both move `updated_at`, so this
/// is how `am find` knows which entries the last `am embed` missed.
pub fn countGentriesChangedSince(project_id: i64, since_ms: i64) !usize {
    const db = try getDb();

    const sql = "SELECT COUNT(*) FROM gentries WHERE deleted_at IS NULL AND project_id = ? AND updated_at >= ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);
    _ = c.sqlite3_bind_int64(stmt.?, 2, since_ms);
    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) return error.SqliteStepFailed;
    return @intCast(c.sqlite3_column_int64(stmt.?, 0));
}

/// Soft-delete a gentry by id (sets deleted_at timestamp)
/// The gentry data is preserved for event log reconstruction
pub fn deleteGentry(id: []const u8) !void {
    const db = try getDb();

    const now = std.time.milliTimestamp();
    const sql = "UPDATE gentries SET deleted_at = ? WHERE id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    _ = c.sqlite3_bind_int64(stmt.?, 1, now);
    _ = c.sqlite3_bind_text(stmt.?, 2, id.ptr, @intCast(id.len), null);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

/// Delete gtext content by gid
pub fn deleteGtext(gid: []const u8) !void {
    const db = try getDb();

    const sql = "DELETE FROM gtexts WHERE gid = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    _ = c.sqlite3_bind_text(stmt.?, 1, gid.ptr, @intCast(gid.len), null);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

/// Get the next gid number (max id number + 1)
pub fn getNextGidNumber() !u64 {
    const db = try getDb();


    // Extract numeric part from gid (e.g., "g00000005" -> 5)
    const sql = "SELECT MAX(CAST(SUBSTR(id, 2) AS INTEGER)) FROM gentries;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) {
        return 1;
    }
    const max_val = c.sqlite3_column_int64(stmt.?, 0);
    if (max_val <= 0) return 1;
    return @intCast(max_val + 1);
}

// ============================================================================
// Gtexts table operations
// ============================================================================

/// Save an entry body stamped with the current time. See `saveGtextAt`.
pub fn saveGtext(gid: []const u8, content: []const u8) !void {
    return saveGtextAt(gid, content, std.time.milliTimestamp());
}

/// Save an entry body. When the body actually changes, both
/// `gtexts.updated_at` and the owning entry's `gentries.updated_at` are set
/// to `now` in one step, so append, rewrite and TUI edits all show up as
/// the entry's "updated" time. Saving an identical body (e.g. leaving the
/// TUI without edits) writes nothing. Uses a SAVEPOINT so it nests inside a
/// caller's transaction as well as running on its own.
pub fn saveGtextAt(gid: []const u8, content: []const u8, now: i64) !void {
    const db = try getDb();

    if (c.sqlite3_exec(db, "SAVEPOINT save_gtext;", null, null, null) != c.SQLITE_OK) {
        return error.SqliteStepFailed;
    }
    errdefer {
        _ = c.sqlite3_exec(db, "ROLLBACK TO save_gtext;", null, null, null);
        _ = c.sqlite3_exec(db, "RELEASE save_gtext;", null, null, null);
    }

    {
        const sql = "INSERT INTO gtexts (gid, content, updated_at) VALUES (?, ?, ?) " ++
            "ON CONFLICT(gid) DO UPDATE SET content = excluded.content, updated_at = excluded.updated_at " ++
            "WHERE gtexts.content IS NOT excluded.content;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_text(stmt.?, 1, gid.ptr, @intCast(gid.len), null);
        _ = c.sqlite3_bind_text(stmt.?, 2, content.ptr, @intCast(content.len), null);
        _ = c.sqlite3_bind_int64(stmt.?, 3, now);
        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    if (c.sqlite3_changes(db) > 0) {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, "UPDATE gentries SET updated_at = ? WHERE id = ?;", -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_int64(stmt.?, 1, now);
        _ = c.sqlite3_bind_text(stmt.?, 2, gid.ptr, @intCast(gid.len), null);
        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    if (c.sqlite3_exec(db, "RELEASE save_gtext;", null, null, null) != c.SQLITE_OK) {
        return error.SqliteStepFailed;
    }
}

pub fn loadGtext(allocator: std.mem.Allocator, gid: []const u8) !?[]const u8 {
    const db = try getDb();


    const sql = "SELECT content FROM gtexts WHERE gid = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    _ = c.sqlite3_bind_text(stmt.?, 1, gid.ptr, @intCast(gid.len), null);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) {
        return null;
    }

    const ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 0);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 0));
    return try allocator.dupe(u8, ptr[0..len]);
}

// ============================================================================
// Metadata table operations (for screen_time, settings, etc.)
// ============================================================================

pub fn getMetadata(allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
    const db = try getDb();


    const sql = "SELECT value FROM metadata WHERE key = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    _ = c.sqlite3_bind_text(stmt.?, 1, key.ptr, @intCast(key.len), null);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) {
        return null;
    }

    const ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 0);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 0));
    return try allocator.dupe(u8, ptr[0..len]);
}

pub fn setMetadata(key: []const u8, value: []const u8) !void {
    const db = try getDb();


    const sql = "INSERT OR REPLACE INTO metadata (key, value) VALUES (?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    _ = c.sqlite3_bind_text(stmt.?, 1, key.ptr, @intCast(key.len), null);
    _ = c.sqlite3_bind_text(stmt.?, 2, value.ptr, @intCast(value.len), null);

    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
        return error.SqliteStepFailed;
    }
}

/// Convenience: get screen_time as i64
pub fn getScreenTime() !i64 {
    var buf: [32]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const val = try getMetadata(fba.allocator(), "screen_time") orelse return 0;
    return std.fmt.parseInt(i64, val, 10) catch 0;
}

/// Convenience: set screen_time from i64
pub fn setScreenTime(ms: i64) !void {
    var buf: [32]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, "{d}", .{ms}) catch return error.FormatFailed;
    try setMetadata("screen_time", str);
}

// ============================================================================
// Projects table operations
// ============================================================================

pub const ProjectNameProblem = projects_schema.NameProblem;

/// Why a new project cannot be called `name` (characters, reserved word,
/// already active), or null when it can. The one check behind both
/// `am project create <name>` and the TUI project menu.
pub fn projectNameProblem(name: []const u8) !?ProjectNameProblem {
    return projects_schema.nameProblem(try getDb(), name);
}

pub const RecentProject = recent.ProjectRow;
pub const RecentEntry = recent.EntryRow;

/// Active projects, most recently modified first (see `recent.listProjects`).
pub fn listProjectsByRecent(allocator: std.mem.Allocator) ![]RecentProject {
    return recent.listProjects(allocator, try getDb());
}

/// A project's active entries, most recently modified first (see
/// `recent.listEntries`).
pub fn listEntriesByRecent(allocator: std.mem.Allocator, project_id: i64) ![]RecentEntry {
    return recent.listEntries(allocator, try getDb(), project_id);
}

pub const ProjectRename = edit.RenameResult;

/// Rename an active project under the project-name rules (see
/// `edit.renameProject`).
pub fn renameProject(project_id: i64, name: []const u8) !ProjectRename {
    return edit.renameProject(try getDb(), project_id, name);
}

/// Give an active entry a new title, now (see `edit.renameEntry`). Check the
/// title against the project's prefixes first.
pub fn renameEntry(gid: []const u8, title: []const u8) !void {
    return edit.renameEntry(try getDb(), gid, title, std.time.milliTimestamp());
}

/// Move an active entry to another project, now (see `edit.moveEntry`).
/// Check the title against the target project's prefixes first.
pub fn moveEntry(gid: []const u8, project_id: i64) !void {
    return edit.moveEntry(try getDb(), gid, project_id, std.time.milliTimestamp());
}

// ============================================================================
// Find log (see finds.zig)
// ============================================================================

pub const FindStatus = finds.Status;
pub const FindNode = finds.Node;
pub const FindResult = finds.Result;
pub const FindCorrection = finds.Correction;
pub const FindState = finds.State;
pub const Find = finds.Find;

/// Write the row of a find that starts now in process `pid`; returns its id.
pub fn startFind(pid: i64, query: []const u8, project_id: ?i64, status: FindStatus) !i64 {
    return finds.startFind(try getDb(), pid, query, project_id, status, std.time.milliTimestamp());
}

pub fn setFindStatus(find_id: i64, status: FindStatus) !void {
    return finds.setStatus(try getDb(), find_id, status);
}

/// Save a find's results with a copy of each node and mark it done.
pub fn finishFind(find_id: i64, results: []const FindResult) !void {
    return finds.finishFind(try getDb(), find_id, results, std.time.milliTimestamp());
}

/// Mark a find failed or stopped, with why.
pub fn failFind(find_id: i64, status: FindStatus, message: []const u8) !void {
    return finds.failFind(try getDb(), find_id, status, message, std.time.milliTimestamp());
}

/// The find process `pid` started at or after `since_ms`, if any yet.
pub fn findOfProcess(pid: i64, since_ms: i64) !?i64 {
    return finds.findOfProcess(try getDb(), pid, since_ms);
}

pub fn findState(allocator: std.mem.Allocator, find_id: i64) !?FindState {
    return finds.state(allocator, try getDb(), find_id);
}

/// A find with its results and corrections (use an arena).
pub fn loadFind(allocator: std.mem.Allocator, find_id: i64) !?Find {
    return finds.loadFind(allocator, try getDb(), find_id);
}

/// Save a find's confirmed corrections; saved again, they replace the old
/// ones and what was learned from them is learned again.
pub fn saveFindCorrections(find_id: i64, items: []const FindCorrection) !void {
    return finds.saveCorrections(try getDb(), find_id, items, std.time.milliTimestamp());
}

pub const FindLearnedModel = finds.LearnedModel;
pub const FindLearnedRole = finds.LearnedRole;
pub const FindLearnedTopic = finds.LearnedTopic;
pub const FindLearned = finds.Learned;

/// The finds whose corrections were confirmed and that `am find` has
/// not learned from yet with `model`, in the order they were confirmed.
pub fn unlearnedFinds(allocator: std.mem.Allocator, model: FindLearnedModel) ![]i64 {
    return finds.unlearned(allocator, try getDb(), model);
}

/// Keep what was learned from a confirmed find with `model` (once per find
/// and model).
pub fn saveLearnedFind(model: FindLearnedModel, item: FindLearned) !void {
    return finds.saveLearned(try getDb(), model, item, std.time.milliTimestamp());
}

/// Everything learned with `model` (use an arena).
pub fn loadLearnedFinds(allocator: std.mem.Allocator, model: FindLearnedModel) ![]FindLearned {
    return finds.loadLearned(allocator, try getDb(), model);
}

pub const RecentFind = finds.Recent;

/// The `limit` latest finds, newest first (use an arena).
pub fn recentFinds(allocator: std.mem.Allocator, limit: usize) ![]RecentFind {
    return finds.recent(allocator, try getDb(), limit);
}

/// One find as `recentFinds` lists it; null when there is none (use an arena).
pub fn findSummary(allocator: std.mem.Allocator, find_id: i64) !?RecentFind {
    return finds.summary(allocator, try getDb(), find_id);
}

// ============================================================================
// Embed log (see embeds.zig)
// ============================================================================

pub const EmbedKind = embeds.Kind;
pub const EmbedStatus = embeds.Status;
pub const EmbedAction = embeds.Action;
pub const EmbedTotals = embeds.Totals;
pub const EmbedProjectChange = embeds.ProjectChange;
pub const EmbedTopic = embeds.Topic;
pub const RecentEmbed = embeds.Recent;
pub const EmbedDetail = embeds.Detail;

/// Write the row of an embed run that starts now in process `pid`; returns its id.
pub fn startEmbed(pid: i64, kind: EmbedKind, find_id: ?i64, project_id: ?i64, model_id: ?[]const u8) !i64 {
    return embeds.startEmbed(try getDb(), pid, kind, find_id, project_id, model_id, std.time.milliTimestamp());
}

pub fn addEmbedTopic(embed_id: i64, topic: EmbedTopic) !void {
    return embeds.addTopic(try getDb(), embed_id, topic);
}

pub fn addEmbedProject(embed_id: i64, change: EmbedProjectChange) !void {
    return embeds.addProject(try getDb(), embed_id, change);
}

/// End an embed run with its totals and, when it did not finish, why.
pub fn finishEmbed(embed_id: i64, status: EmbedStatus, totals: EmbedTotals, message: ?[]const u8) !void {
    return embeds.finishEmbed(try getDb(), embed_id, status, totals, message, std.time.milliTimestamp());
}

/// The `limit` latest embed runs, newest first (use an arena).
pub fn recentEmbeds(allocator: std.mem.Allocator, limit: usize) ![]RecentEmbed {
    return embeds.recent(allocator, try getDb(), limit);
}

/// One embed run in full; null when there is none (use an arena).
pub fn loadEmbed(allocator: std.mem.Allocator, embed_id: i64) !?EmbedDetail {
    return embeds.loadEmbed(allocator, try getDb(), embed_id);
}

/// Create a new project and seed its default prefixes. Returns the new id.
/// Returns `error.ProjectExists` if an *active* project already has that
/// name. Names of soft-deleted projects are free to reuse; the deleted
/// project stays restorable via `restoreProject` once the name is free
/// again. Caller should check the name first with `projectNameProblem`.
pub fn insertProject(name: []const u8) !i64 {
    const db = try getDb();
    const now = std.time.milliTimestamp();

    if (try projects_schema.isNameActive(db, name)) return error.ProjectExists;

    const sql = "INSERT INTO projects (name, created_at) VALUES (?, ?);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_text(stmt.?, 1, name.ptr, @intCast(name.len), null);
    _ = c.sqlite3_bind_int64(stmt.?, 2, now);
    switch (c.sqlite3_step(stmt.?)) {
        c.SQLITE_DONE => {},
        // Another process created the same active name between the check and
        // the insert; the partial unique index rejected ours.
        c.SQLITE_CONSTRAINT => return error.ProjectExists,
        else => return error.SqliteStepFailed,
    }

    const new_id = c.sqlite3_last_insert_rowid(db);
    // Seed default prefixes for the new project
    seedDefaultPrefixesIfMissing(db, new_id, now) catch {};
    return new_id;
}

pub const RestoredProject = projects_schema.Restored;

/// Restore the most recently deleted project called `name` and the entries
/// its delete cascaded to. `error.ProjectExists` if an active project holds
/// the name; `error.ProjectNotFound` if no deleted project has it.
pub fn restoreProject(name: []const u8) !RestoredProject {
    const db = try getDb();
    return projects_schema.restoreProject(db, name);
}

/// Look up an active project by name. Returns null if it doesn't exist or
/// is soft-deleted (deleted projects are reached via `restoreProject`).
pub fn getProjectByName(name: []const u8) !?i64 {
    const db = try getDb();
    const sql = "SELECT id FROM projects WHERE name = ? AND deleted_at IS NULL;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_text(stmt.?, 1, name.ptr, @intCast(name.len), null);
    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) return null;
    return c.sqlite3_column_int64(stmt.?, 0);
}

/// Resolve the `default` migration-sink project id, if it exists. Brand-new
/// databases (no legacy gentries) won't have one. Callers should NOT use
/// this as an implicit fallback for missing `<project>` CLI args — the CLI
/// requires explicit project names.
pub fn getDefaultProjectId() !?i64 {
    return try getProjectByName(config.defaultProjectName());
}

/// Fetch a project record by id. Includes soft-deleted rows.
pub fn getProjectById(allocator: std.mem.Allocator, id: i64) !?Project {
    const db = try getDb();
    const sql = "SELECT id, name, created_at, deleted_at FROM projects WHERE id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, id);
    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) return null;

    const name_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 1);
    const name_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 1));
    const deleted_at: ?i64 = if (c.sqlite3_column_type(stmt.?, 3) == c.SQLITE_NULL)
        null
    else
        c.sqlite3_column_int64(stmt.?, 3);

    return Project{
        .id = c.sqlite3_column_int64(stmt.?, 0),
        .name = try allocator.dupe(u8, name_ptr[0..name_len]),
        .created_at = c.sqlite3_column_int64(stmt.?, 2),
        .deleted_at = deleted_at,
    };
}

/// List projects sorted by name. Caller owns the returned slice and the
/// `name` string of each item.
pub fn listProjects(allocator: std.mem.Allocator, include_deleted: bool) ![]Project {
    const db = try getDb();
    const sql = if (include_deleted)
        "SELECT id, name, created_at, deleted_at FROM projects ORDER BY name ASC;"
    else
        "SELECT id, name, created_at, deleted_at FROM projects WHERE deleted_at IS NULL ORDER BY name ASC;";

    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);

    var out = std.ArrayList(Project).init(allocator);
    errdefer {
        for (out.items) |p| allocator.free(p.name);
        out.deinit();
    }

    while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
        const name_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 1);
        const name_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 1));
        const deleted_at: ?i64 = if (c.sqlite3_column_type(stmt.?, 3) == c.SQLITE_NULL)
            null
        else
            c.sqlite3_column_int64(stmt.?, 3);
        try out.append(.{
            .id = c.sqlite3_column_int64(stmt.?, 0),
            .name = try allocator.dupe(u8, name_ptr[0..name_len]),
            .created_at = c.sqlite3_column_int64(stmt.?, 2),
            .deleted_at = deleted_at,
        });
    }
    return out.toOwnedSlice();
}

/// Atomic implementation of `am entry combine`. Inside a single
/// transaction, this:
///   1. inserts a new gentry (`new_gid`, `title`, timestamps, `project_id`),
///   2. writes its gtext body, and
///   3. soft-deletes each `source_gids` entry.
///
/// Any failure rolls the whole thing back so a crash mid-flight cannot leave
/// the new entry without sources or sources without their replacement.
/// Caller is responsible for validating gids, project membership, body shape,
/// title prefix, and computing `new_gid` / `combined_body` prior to calling.
pub fn combineGentriesAtomic(
    new_gid: []const u8,
    title: []const u8,
    combined_body: []const u8,
    project_id: i64,
    source_gids: []const []const u8,
) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();

    if (c.sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", null, null, null) != c.SQLITE_OK) {
        return error.SqliteStepFailed;
    }
    errdefer _ = c.sqlite3_exec(db, "ROLLBACK;", null, null, null);

    // 1. Insert the new gentry row.
    {
        const sql = "INSERT INTO gentries (id, text, created_at, updated_at, project_id) VALUES (?, ?, ?, ?, ?);";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_text(stmt.?, 1, new_gid.ptr, @intCast(new_gid.len), null);
        _ = c.sqlite3_bind_text(stmt.?, 2, title.ptr, @intCast(title.len), null);
        _ = c.sqlite3_bind_int64(stmt.?, 3, now);
        _ = c.sqlite3_bind_int64(stmt.?, 4, now);
        _ = c.sqlite3_bind_int64(stmt.?, 5, project_id);
        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    // 2. Write the combined gtext body (INSERT OR REPLACE matches `saveGtext`).
    {
        const sql = "INSERT OR REPLACE INTO gtexts (gid, content, updated_at) VALUES (?, ?, ?);";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_text(stmt.?, 1, new_gid.ptr, @intCast(new_gid.len), null);
        _ = c.sqlite3_bind_text(stmt.?, 2, combined_body.ptr, @intCast(combined_body.len), null);
        _ = c.sqlite3_bind_int64(stmt.?, 3, now);
        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    // 3. Soft-delete each source. Reuse a single prepared statement and rebind.
    {
        const sql = "UPDATE gentries SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        for (source_gids) |sid| {
            _ = c.sqlite3_reset(stmt.?);
            _ = c.sqlite3_bind_int64(stmt.?, 1, now);
            _ = c.sqlite3_bind_text(stmt.?, 2, sid.ptr, @intCast(sid.len), null);
            if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
        }
    }

    if (c.sqlite3_exec(db, "COMMIT;", null, null, null) != c.SQLITE_OK) {
        return error.SqliteStepFailed;
    }
}

/// Soft-delete a project AND every active gentry that belongs to it. Both
/// updates run inside an explicit transaction so a crash mid-cascade leaves
/// the DB consistent.
pub fn softDeleteProjectCascade(project_id: i64) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();

    if (c.sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", null, null, null) != c.SQLITE_OK) {
        return error.SqliteStepFailed;
    }
    errdefer _ = c.sqlite3_exec(db, "ROLLBACK;", null, null, null);

    // 1. Soft-delete every active gentry in this project.
    {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, "UPDATE gentries SET deleted_at = ? WHERE project_id = ? AND deleted_at IS NULL;", -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_int64(stmt.?, 1, now);
        _ = c.sqlite3_bind_int64(stmt.?, 2, project_id);
        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    // 2. Soft-delete the project itself.
    {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, "UPDATE projects SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL;", -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_int64(stmt.?, 1, now);
        _ = c.sqlite3_bind_int64(stmt.?, 2, project_id);
        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    if (c.sqlite3_exec(db, "COMMIT;", null, null, null) != c.SQLITE_OK) {
        return error.SqliteStepFailed;
    }
}

// ============================================================================
// Project-scoped gentry listing/search/lookup
// ============================================================================

/// List active gentries in a project, newest first. Caller frees the slice
/// and every entry's `id` / `text`.
pub fn listGentriesByProject(allocator: std.mem.Allocator, project_id: i64) ![]Gentry {
    const db = try getDb();
    const sql = "SELECT id, text, created_at, updated_at, project_id FROM gentries WHERE deleted_at IS NULL AND project_id = ? ORDER BY created_at DESC;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);

    var out = std.ArrayList(Gentry).init(allocator);
    errdefer {
        for (out.items) |g| {
            allocator.free(g.id);
            allocator.free(g.text);
        }
        out.deinit();
    }

    while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
        const id_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 0);
        const id_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 0));
        const text_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 1);
        const text_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 1));
        try out.append(.{
            .id = try allocator.dupe(u8, id_ptr[0..id_len]),
            .text = try allocator.dupe(u8, text_ptr[0..text_len]),
            .created_at = c.sqlite3_column_int64(stmt.?, 2),
            .updated_at = c.sqlite3_column_int64(stmt.?, 3),
            .project_id = c.sqlite3_column_int64(stmt.?, 4),
        });
    }
    return out.toOwnedSlice();
}

/// What `exactFind` looks in.
pub const ExactFindKind = enum {
    /// The title only.
    title,
    /// The title and the body.
    content,
};

/// One entry `exactFind` found.
pub const ExactFindMatch = struct {
    project: []const u8,
    id: []const u8,
    title: []const u8,
    created_at: i64,
    updated_at: i64,
};

/// Active entries of active projects whose title (with `.content`, or body)
/// contains `text`, newest first; only in `project_id` when it is given.
/// Case-insensitive unless `case_sensitive` (ASCII letters only, as SQLite's
/// LOWER). `%`, `_` and `\` in `text` match themselves. Everything returned
/// belongs to `allocator` (use an arena).
pub fn exactFind(
    allocator: std.mem.Allocator,
    project_id: ?i64,
    text: []const u8,
    kind: ExactFindKind,
    case_sensitive: bool,
) ![]ExactFindMatch {
    const db = try getDb();

    // ?1 is the text as written for instr(), or a LIKE pattern `%<escaped>%`.
    var needle = std.ArrayList(u8).init(allocator);
    defer needle.deinit();
    if (case_sensitive) {
        try needle.appendSlice(text);
    } else {
        try needle.append('%');
        for (text) |ch| {
            if (ch == '%' or ch == '_' or ch == '\\') try needle.append('\\');
            try needle.append(ch);
        }
        try needle.append('%');
    }

    const title_match = if (case_sensitive)
        "instr(g.text, ?1) > 0"
    else
        "LOWER(g.text) LIKE LOWER(?1) ESCAPE '\\'";
    const body_match = switch (kind) {
        .title => "",
        .content => if (case_sensitive)
            " OR instr(IFNULL(t.content, ''), ?1) > 0"
        else
            " OR LOWER(IFNULL(t.content, '')) LIKE LOWER(?1) ESCAPE '\\'",
    };
    const in_project = if (project_id != null) " AND g.project_id = ?2" else "";
    const sql = try std.fmt.allocPrintZ(
        allocator,
        "SELECT g.id, g.text, g.created_at, g.updated_at, p.name FROM gentries g " ++
            "JOIN projects p ON p.id = g.project_id LEFT JOIN gtexts t ON t.gid = g.id " ++
            "WHERE g.deleted_at IS NULL AND p.deleted_at IS NULL AND ({s}{s}){s} " ++
            "ORDER BY g.created_at DESC, g.id DESC;",
        .{ title_match, body_match, in_project },
    );
    defer allocator.free(sql);

    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_text(stmt.?, 1, needle.items.ptr, @intCast(needle.items.len), null);
    if (project_id) |only| _ = c.sqlite3_bind_int64(stmt.?, 2, only);

    var out = std.ArrayList(ExactFindMatch).init(allocator);
    while (true) {
        switch (c.sqlite3_step(stmt.?)) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => break,
            else => return error.SqliteStepFailed,
        }
        try out.append(.{
            .id = try allocator.dupe(u8, columnTextOf(stmt.?, 0)),
            .title = try allocator.dupe(u8, columnTextOf(stmt.?, 1)),
            .created_at = c.sqlite3_column_int64(stmt.?, 2),
            .updated_at = c.sqlite3_column_int64(stmt.?, 3),
            .project = try allocator.dupe(u8, columnTextOf(stmt.?, 4)),
        });
    }
    return out.toOwnedSlice();
}

/// Text of a column; valid until the statement is stepped or finalized.
fn columnTextOf(stmt: *c.sqlite3_stmt, col: c_int) []const u8 {
    const ptr: [*c]const u8 = c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    if (ptr == null or len == 0) return "";
    return ptr[0..len];
}

/// Returns true if `gid` belongs to `project_id` (active or deleted).
pub fn gentryInProject(gid: []const u8, project_id: i64) !bool {
    const db = try getDb();
    const sql = "SELECT 1 FROM gentries WHERE id = ? AND project_id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_text(stmt.?, 1, gid.ptr, @intCast(gid.len), null);
    _ = c.sqlite3_bind_int64(stmt.?, 2, project_id);
    return c.sqlite3_step(stmt.?) == c.SQLITE_ROW;
}

/// Combined gentry + body fetch for `am entry <entry-path>`. Returns a struct with both
/// fields owned by the allocator. `content` is null when no gtext exists.
pub const GentryWithBody = struct {
    id: []const u8,
    text: []const u8,
    content: ?[]const u8,
    created_at: i64,
    updated_at: i64,
    project_id: ?i64,
};

pub fn getGentryWithBody(allocator: std.mem.Allocator, id: []const u8) !?GentryWithBody {
    const db = try getDb();
    const sql = "SELECT g.id, g.text, g.created_at, g.updated_at, g.project_id, t.content FROM gentries g LEFT JOIN gtexts t ON t.gid = g.id WHERE g.id = ? AND g.deleted_at IS NULL;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_text(stmt.?, 1, id.ptr, @intCast(id.len), null);
    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) return null;

    const id_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 0);
    const id_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 0));
    const text_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 1);
    const text_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 1));
    const project_id: ?i64 = if (c.sqlite3_column_type(stmt.?, 4) == c.SQLITE_NULL)
        null
    else
        c.sqlite3_column_int64(stmt.?, 4);

    const content: ?[]const u8 = blk: {
        if (c.sqlite3_column_type(stmt.?, 5) == c.SQLITE_NULL) break :blk null;
        const cp: [*c]const u8 = c.sqlite3_column_text(stmt.?, 5);
        const cl: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 5));
        break :blk try allocator.dupe(u8, cp[0..cl]);
    };

    return GentryWithBody{
        .id = try allocator.dupe(u8, id_ptr[0..id_len]),
        .text = try allocator.dupe(u8, text_ptr[0..text_len]),
        .content = content,
        .created_at = c.sqlite3_column_int64(stmt.?, 2),
        .updated_at = c.sqlite3_column_int64(stmt.?, 3),
        .project_id = project_id,
    };
}

// ============================================================================
// Allowed prefix operations (per-project)
// ============================================================================

/// Normalise a title for prefix matching: trim leading whitespace, then
/// compare case-insensitively against each phrase as a prefix.
pub fn isPrefixAllowed(project_id: i64, title: []const u8) !bool {
    const db = try getDb();

    // Trim leading whitespace; the prefix must appear at the first non-space char.
    var start: usize = 0;
    while (start < title.len and (title[start] == ' ' or title[start] == '\t')) : (start += 1) {}
    const trimmed = title[start..];
    if (trimmed.len == 0) return false;

    const sql = "SELECT phrase FROM allowed_prefixes WHERE project_id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);

    while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
        const p: [*c]const u8 = c.sqlite3_column_text(stmt.?, 0);
        const pl: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 0));
        const phrase = p[0..pl];
        if (titleStartsWithCaseInsensitive(trimmed, phrase)) return true;
    }
    return false;
}

/// Case-insensitive ASCII prefix test (the allowed-prefix list uses ASCII
/// phrases by convention; non-ASCII bytes are compared byte-for-byte).
fn titleStartsWithCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    for (needle, 0..) |nc, i| {
        const hc = haystack[i];
        const a = if (nc >= 'A' and nc <= 'Z') nc + 32 else nc;
        const b = if (hc >= 'A' and hc <= 'Z') hc + 32 else hc;
        if (a != b) return false;
    }
    return true;
}

/// Add a custom prefix to a project. Caller normalises the phrase (typically
/// trim + lowercase). Returns `error.PrefixExists` if it's already present.
pub fn insertPrefix(project_id: i64, phrase: []const u8) !void {
    const db = try getDb();
    const now = std.time.milliTimestamp();
    const sql = "INSERT INTO allowed_prefixes (project_id, phrase, added_at, is_default) VALUES (?, ?, ?, 0);";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);
    _ = c.sqlite3_bind_text(stmt.?, 2, phrase.ptr, @intCast(phrase.len), null);
    _ = c.sqlite3_bind_int64(stmt.?, 3, now);
    const rc = c.sqlite3_step(stmt.?);
    if (rc == c.SQLITE_DONE) return;
    if (rc == c.SQLITE_CONSTRAINT) return error.PrefixExists;
    return error.SqliteStepFailed;
}

/// Prefix record returned by `listPrefixes`.
pub const Prefix = struct {
    phrase: []const u8,
    added_at: i64,
    is_default: bool,
};

pub fn listPrefixes(allocator: std.mem.Allocator, project_id: i64) ![]Prefix {
    const db = try getDb();
    // is_default DESC so the seeded phrases come first, then by added_at ASC.
    const sql = "SELECT phrase, added_at, is_default FROM allowed_prefixes WHERE project_id = ? ORDER BY is_default DESC, added_at ASC, phrase ASC;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);

    var out = std.ArrayList(Prefix).init(allocator);
    errdefer {
        for (out.items) |p| allocator.free(p.phrase);
        out.deinit();
    }

    while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
        const p: [*c]const u8 = c.sqlite3_column_text(stmt.?, 0);
        const pl: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 0));
        try out.append(.{
            .phrase = try allocator.dupe(u8, p[0..pl]),
            .added_at = c.sqlite3_column_int64(stmt.?, 1),
            .is_default = c.sqlite3_column_int(stmt.?, 2) != 0,
        });
    }
    return out.toOwnedSlice();
}

/// Remove a prefix from a project. Returns `error.PrefixNotFound` if the
/// phrase isn't in the project's list.
pub fn deletePrefix(project_id: i64, phrase: []const u8) !void {
    const db = try getDb();
    const sql = "DELETE FROM allowed_prefixes WHERE project_id = ? AND phrase = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);
    _ = c.sqlite3_bind_text(stmt.?, 2, phrase.ptr, @intCast(phrase.len), null);
    if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    if (c.sqlite3_changes(db) == 0) return error.PrefixNotFound;
}

/// Wipe the project's allowed-prefix rows and re-seed the defaults.
pub fn resetPrefixes(project_id: i64) !void {
    const db = try getDb();
    {
        const sql = "DELETE FROM allowed_prefixes WHERE project_id = ?;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_int64(stmt.?, 1, project_id);
        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    seedDefaultPrefixesIfMissing(db, project_id, std.time.milliTimestamp()) catch {};
}

// ============================================================================
// JSON builders for events (unchanged from before)
// ============================================================================

fn buildStageJson(buf: []u8, stage: handleEvent.Stage) ![]const u8 {
    const stage_id = @tagName(stage.stage_id);
    const mode_id = @tagName(stage.mode_id);
    return std.fmt.bufPrint(buf, "{{\"stage_id\":\"{s}\",\"mode_id\":\"{s}\"}}", .{ stage_id, mode_id }) catch return error.JsonBuildFailed;
}

fn buildEventJson(buf: []u8, event: handleEvent.Event) ![]const u8 {
    const eid = event.event_id;
    const ctx = event.context;

    const id_str = @tagName(eid);
    const is_cmd = if (eid.isCommand()) "true" else "false";
    const is_text = if (eid.isTextEntry()) "true" else "false";
    const is_key = if (eid.isKeystroke()) "true" else "false";
    const desc = eid.description();

    var eid_buf: [512]u8 = undefined;
    const gid_part = if (event.gid) |g|
        std.fmt.bufPrint(eid_buf[0..256], "\"{s}\"", .{g}) catch "null"
    else
        "null";

    var eid_json_buf: [768]u8 = undefined;
    const eid_json = std.fmt.bufPrint(&eid_json_buf, "{{\"id\":\"{s}\",\"is_command\":{s},\"is_text_entry\":{s},\"is_keystroke\":{s},\"gid\":{s},\"event_description\":\"{s}\"}}", .{ id_str, is_cmd, is_text, is_key, gid_part, desc }) catch return error.JsonBuildFailed;

    const ctx_json = buildContextJson(&ctx_json_buf, ctx) catch return error.JsonBuildFailed;

    return std.fmt.bufPrint(buf, "{{\"event_id\":{s},\"context\":{s}}}", .{ eid_json, ctx_json }) catch return error.JsonBuildFailed;
}

fn buildContextJson(buf: []u8, ctx: handleEvent.EventContext) ![]const u8 {
    var stream = std.io.fixedBufferStream(buf);
    const w = stream.writer();

    try w.writeAll("{");

    try w.writeAll("\"beginniam_cursor_position\":");
    if (ctx.beginniam_cursor_position) |pos| {
        try std.fmt.format(w, "{d}", .{pos});
    } else {
        try w.writeAll("null");
    }

    try w.writeAll(",\"endiam_cursor_position\":");
    if (ctx.endiam_cursor_position) |pos| {
        try std.fmt.format(w, "{d}", .{pos});
    } else {
        try w.writeAll("null");
    }

    try w.writeAll(",\"keys_typed\":");
    try writeJsonString(w, ctx.keys_typed);

    try w.writeAll(",\"old_content\":");
    try writeJsonString(w, ctx.old_content);

    try w.writeAll(",\"new_content\":");
    try writeJsonString(w, ctx.new_content);

    try w.writeAll(",\"content_diff\":");
    try writeJsonString(w, ctx.content_diff);

    try w.writeAll(",\"selected_text\":");
    try writeJsonString(w, ctx.selected_text);

    try w.writeAll(",\"clipboard_text\":");
    try writeJsonString(w, ctx.clipboard_text);

    try w.writeAll(",\"old_scope\":");
    try writeJsonString(w, ctx.old_scope);

    try w.writeAll(",\"new_scope\":");
    try writeJsonString(w, ctx.new_scope);

    try w.writeAll(",\"invalid_lines\":");
    try writeJsonString(w, ctx.invalid_lines);

    try w.writeAll("}");

    return stream.getWritten();
}

fn writeJsonString(w: anytype, val: ?[]const u8) !void {
    if (val) |s| {
        try w.writeByte('"');
        for (s) |ch| {
            switch (ch) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                else => {
                    if (ch < 0x20) {
                        try std.fmt.format(w, "\\u{x:0>4}", .{ch});
                    } else {
                        try w.writeByte(ch);
                    }
                },
            }
        }
        try w.writeByte('"');
    } else {
        try w.writeAll("null");
    }
}

// ============================================================================
// Read-only queries for `am log` and the --inspect options
// ============================================================================

/// A TUI session as `am log` lists it.
pub const SessionSummary = struct {
    session_id: i64,
    start_time: i64,
    /// Null while it runs, or when it ended without closing (crashed).
    end_time: ?i64,
    /// Still running: no end time and a heartbeat within `HEARTBEAT_STALE_MS`.
    open: bool,
    initial_rows: ?i32,
    initial_cols: ?i32,
    events: u64,
    screen_traces: u64,
    key_traces: u64,
    snapshots: u64,
};

/// SQL condition for a session that is still running (`?` = the stale cutoff).
const SESSION_OPEN_SQL = "(s.end_time IS NULL AND s.last_heartbeat IS NOT NULL AND s.last_heartbeat >= ?)";

/// The columns of `SessionSummary` (the first `?` is the stale cutoff).
const SESSION_SUMMARY_SELECT = "SELECT s.session_id, s.start_time, s.end_time, " ++ SESSION_OPEN_SQL ++ ", " ++
    "s.initial_rows, s.initial_cols, " ++
    "(SELECT COUNT(*) FROM events e WHERE e.session_id = s.session_id), " ++
    "(SELECT COUNT(*) FROM screen_trace t WHERE t.session_id = s.session_id), " ++
    "(SELECT COUNT(*) FROM key_trace k WHERE k.session_id = s.session_id), " ++
    "(SELECT COUNT(*) FROM screen_snapshots n WHERE n.session_id = s.session_id) " ++
    "FROM trace_sessions s ";

fn readSessionSummary(stmt: *c.sqlite3_stmt) SessionSummary {
    return .{
        .session_id = c.sqlite3_column_int64(stmt, 0),
        .start_time = c.sqlite3_column_int64(stmt, 1),
        .end_time = if (c.sqlite3_column_type(stmt, 2) == c.SQLITE_NULL) null else c.sqlite3_column_int64(stmt, 2),
        .open = c.sqlite3_column_int(stmt, 3) != 0,
        .initial_rows = if (c.sqlite3_column_type(stmt, 4) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt, 4),
        .initial_cols = if (c.sqlite3_column_type(stmt, 5) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt, 5),
        .events = @intCast(c.sqlite3_column_int64(stmt, 6)),
        .screen_traces = @intCast(c.sqlite3_column_int64(stmt, 7)),
        .key_traces = @intCast(c.sqlite3_column_int64(stmt, 8)),
        .snapshots = @intCast(c.sqlite3_column_int64(stmt, 9)),
    };
}

/// The `limit` latest sessions, newest first, with how many records of each
/// kind they hold. The result belongs to `allocator`.
pub fn listRecentSessions(allocator: std.mem.Allocator, limit: usize) ![]SessionSummary {
    const db = try getDb();
    const sql = SESSION_SUMMARY_SELECT ++ "ORDER BY s.start_time DESC, s.session_id DESC LIMIT ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, std.time.milliTimestamp() - HEARTBEAT_STALE_MS);
    _ = c.sqlite3_bind_int64(stmt.?, 2, @intCast(@min(limit, std.math.maxInt(i64))));

    var out = std.ArrayList(SessionSummary).init(allocator);
    errdefer out.deinit();
    while (true) {
        switch (c.sqlite3_step(stmt.?)) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => break,
            else => return error.SqliteStepFailed,
        }
        try out.append(readSessionSummary(stmt.?));
    }
    return out.toOwnedSlice();
}

/// One session as `listRecentSessions` lists it; null when there is none.
pub fn getSessionSummary(session_id: i64) !?SessionSummary {
    const db = try getDb();
    const sql = SESSION_SUMMARY_SELECT ++ "WHERE s.session_id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, std.time.milliTimestamp() - HEARTBEAT_STALE_MS);
    _ = c.sqlite3_bind_int64(stmt.?, 2, session_id);
    return switch (c.sqlite3_step(stmt.?)) {
        c.SQLITE_ROW => readSessionSummary(stmt.?),
        c.SQLITE_DONE => null,
        else => error.SqliteStepFailed,
    };
}

/// One logged record, in full, as `am log -y <type> <id>` shows it.
pub const LogRecord = struct {
    id: i64,
    /// Null for a record that belongs to no session.
    session_id: ?i64,
    timestamp: i64,
    /// Events: the screen they were logged on. Empty otherwise.
    stage: []const u8 = "",
    /// Events: the event as JSON. Traces: the bytes written or read.
    /// Snapshots: empty (the cells are binary; only their size is shown).
    data: []const u8 = "",
    /// Snapshots: the size of the cell data in bytes. Otherwise `data.len`.
    bytes: usize = 0,
    rows: ?i32 = null,
    cols: ?i32 = null,
    /// Key traces only.
    decoded_key: ?[]const u8 = null,
    key_code: ?i32 = null,
};

/// Which table a record id is in.
pub const LogRecordKind = enum { event, screen, key, snapshot };

/// The record `id` of `kind`, in full; null when there is none. Text and
/// bytes belong to `allocator` (use an arena).
pub fn getLogRecord(allocator: std.mem.Allocator, kind: LogRecordKind, id: i64) !?LogRecord {
    const db = try getDb();
    const sql: [*:0]const u8 = switch (kind) {
        .event => "SELECT id, session_id, timestamp, stage, event FROM events WHERE id = ?;",
        .screen => "SELECT id, session_id, timestamp, raw_bytes, screen_rows, screen_cols FROM screen_trace WHERE id = ?;",
        .key => "SELECT id, session_id, timestamp, raw_bytes, decoded_key, key_code FROM key_trace WHERE id = ?;",
        .snapshot => "SELECT id, session_id, timestamp, LENGTH(cell_data), screen_rows, screen_cols FROM screen_snapshots WHERE id = ?;",
    };
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    const s = stmt.?;
    _ = c.sqlite3_bind_int64(s, 1, id);
    switch (c.sqlite3_step(s)) {
        c.SQLITE_ROW => {},
        c.SQLITE_DONE => return null,
        else => return error.SqliteStepFailed,
    }
    var record = LogRecord{
        .id = c.sqlite3_column_int64(s, 0),
        .session_id = optionalInt64(s, 1),
        .timestamp = c.sqlite3_column_int64(s, 2),
    };
    switch (kind) {
        .event => {
            record.stage = try columnDupe(allocator, s, 3);
            record.data = try columnDupe(allocator, s, 4);
            record.bytes = record.data.len;
        },
        .screen, .key => {
            record.data = try blobDupe(allocator, s, 3);
            record.bytes = record.data.len;
            if (kind == .screen) {
                record.rows = optionalInt32(s, 4);
                record.cols = optionalInt32(s, 5);
            } else {
                const key = try columnDupe(allocator, s, 4);
                record.decoded_key = if (key.len > 0) key else null;
                record.key_code = optionalInt32(s, 5);
            }
        },
        .snapshot => {
            record.bytes = @intCast(c.sqlite3_column_int64(s, 3));
            record.rows = optionalInt32(s, 4);
            record.cols = optionalInt32(s, 5);
        },
    }
    return record;
}

fn optionalInt64(stmt: *c.sqlite3_stmt, col: c_int) ?i64 {
    return if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) null else c.sqlite3_column_int64(stmt, col);
}

fn optionalInt32(stmt: *c.sqlite3_stmt, col: c_int) ?i32 {
    return if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt, col);
}

fn columnDupe(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) ![]const u8 {
    const ptr: [*c]const u8 = c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    if (ptr == null or len == 0) return "";
    return allocator.dupe(u8, ptr[0..len]);
}

fn blobDupe(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) ![]const u8 {
    const raw = c.sqlite3_column_blob(stmt, col);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    if (raw == null or len == 0) return "";
    const ptr: [*]const u8 = @ptrCast(raw.?);
    return allocator.dupe(u8, ptr[0..len]);
}

/// The latest session that is not running any more (ended, or crashed
/// without ending); null when there is none.
pub fn latestClosedSessionId() !?i64 {
    const db = try getDb();
    const sql = "SELECT s.session_id FROM trace_sessions s WHERE NOT " ++ SESSION_OPEN_SQL ++
        " ORDER BY s.start_time DESC, s.session_id DESC LIMIT 1;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, std.time.milliTimestamp() - HEARTBEAT_STALE_MS);
    return switch (c.sqlite3_step(stmt.?)) {
        c.SQLITE_ROW => c.sqlite3_column_int64(stmt.?, 0),
        c.SQLITE_DONE => null,
        else => error.SqliteStepFailed,
    };
}

/// Trace session info for inspect output.
pub const TraceSessionInfo = struct {
    session_id: i64,
    start_time: i64,
    end_time: ?i64,
    initial_rows: ?i32,
    initial_cols: ?i32,
};

/// Get info for a single trace session by id.
pub fn getTraceSessionInfo(session_id: i64) !?TraceSessionInfo {
    const db = try getDb();
    const sql = "SELECT session_id, start_time, end_time, initial_rows, initial_cols FROM trace_sessions WHERE session_id = ?;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);
    if (c.sqlite3_step(stmt.?) != c.SQLITE_ROW) return null;
    return TraceSessionInfo{
        .session_id = c.sqlite3_column_int64(stmt.?, 0),
        .start_time = c.sqlite3_column_int64(stmt.?, 1),
        .end_time = if (c.sqlite3_column_type(stmt.?, 2) == c.SQLITE_NULL) null else c.sqlite3_column_int64(stmt.?, 2),
        .initial_rows = if (c.sqlite3_column_type(stmt.?, 3) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt.?, 3),
        .initial_cols = if (c.sqlite3_column_type(stmt.?, 4) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt.?, 4),
    };
}

/// Event row for inspect listing.
pub const EventRow = struct {
    id: i64,
    timestamp: i64,
    stage: []const u8,
    event: []const u8,
};

/// List all events for a session, ordered by id.
pub fn listEventsBySession(allocator: std.mem.Allocator, session_id: i64) ![]EventRow {
    const db = try getDb();
    const sql = "SELECT id, timestamp, stage, event FROM events WHERE session_id = ? ORDER BY id ASC;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);

    var out = std.ArrayList(EventRow).init(allocator);
    errdefer {
        for (out.items) |r| {
            allocator.free(r.stage);
            allocator.free(r.event);
        }
        out.deinit();
    }
    while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
        const sp: [*c]const u8 = c.sqlite3_column_text(stmt.?, 2);
        const sl: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 2));
        const ep: [*c]const u8 = c.sqlite3_column_text(stmt.?, 3);
        const el: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 3));
        try out.append(.{
            .id = c.sqlite3_column_int64(stmt.?, 0),
            .timestamp = c.sqlite3_column_int64(stmt.?, 1),
            .stage = try allocator.dupe(u8, sp[0..sl]),
            .event = try allocator.dupe(u8, ep[0..el]),
        });
    }
    return out.toOwnedSlice();
}

/// Trace summary row (screen or key).
pub const TraceSummaryRow = struct {
    id: i64,
    timestamp: i64,
    bytes_len: usize,
    rows: ?i32,
    cols: ?i32,
    trace_type: enum { screen, key },
    /// For key traces: decoded key string (caller-owned).
    decoded_key: ?[]const u8,
    key_code: ?i32,
};

/// List interleaved screen + key trace rows for a session.
pub fn listTraceBySession(allocator: std.mem.Allocator, session_id: i64) ![]TraceSummaryRow {
    const db = try getDb();
    var out = std.ArrayList(TraceSummaryRow).init(allocator);
    errdefer {
        for (out.items) |r| if (r.decoded_key) |dk| allocator.free(dk);
        out.deinit();
    }

    // Screen traces
    {
        const sql = "SELECT id, timestamp, LENGTH(raw_bytes), screen_rows, screen_cols FROM screen_trace WHERE session_id = ? ORDER BY id ASC;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);
        while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
            try out.append(.{
                .id = c.sqlite3_column_int64(stmt.?, 0),
                .timestamp = c.sqlite3_column_int64(stmt.?, 1),
                .bytes_len = @intCast(c.sqlite3_column_int64(stmt.?, 2)),
                .rows = if (c.sqlite3_column_type(stmt.?, 3) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt.?, 3),
                .cols = if (c.sqlite3_column_type(stmt.?, 4) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt.?, 4),
                .trace_type = .screen,
                .decoded_key = null,
                .key_code = null,
            });
        }
    }
    // Key traces
    {
        const sql = "SELECT id, timestamp, LENGTH(raw_bytes), decoded_key, key_code FROM key_trace WHERE session_id = ? ORDER BY id ASC;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);
        _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);
        while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
            const dk_ptr: [*c]const u8 = c.sqlite3_column_text(stmt.?, 3);
            const dk_len: usize = @intCast(c.sqlite3_column_bytes(stmt.?, 3));
            const dk: ?[]const u8 = if (dk_len > 0) try allocator.dupe(u8, dk_ptr[0..dk_len]) else null;
            try out.append(.{
                .id = c.sqlite3_column_int64(stmt.?, 0),
                .timestamp = c.sqlite3_column_int64(stmt.?, 1),
                .bytes_len = @intCast(c.sqlite3_column_int64(stmt.?, 2)),
                .rows = null,
                .cols = null,
                .trace_type = .key,
                .decoded_key = dk,
                .key_code = if (c.sqlite3_column_type(stmt.?, 4) == c.SQLITE_NULL) null else c.sqlite3_column_int(stmt.?, 4),
            });
        }
    }
    // Sort interleaved by timestamp, then key before screen (input → output)
    std.mem.sort(TraceSummaryRow, out.items, {}, struct {
        fn lessThan(_: void, a: TraceSummaryRow, b: TraceSummaryRow) bool {
            if (a.timestamp != b.timestamp) return a.timestamp < b.timestamp;
            if (a.trace_type != b.trace_type) return a.trace_type == .key;
            return a.id < b.id;
        }
    }.lessThan);
    return out.toOwnedSlice();
}

/// Snapshot summary row.
pub const SnapshotSummaryRow = struct {
    id: i64,
    timestamp: i64,
    data_len: usize,
    rows: i32,
    cols: i32,
};

/// List snapshot rows for a session.
pub fn listSnapshotsBySession(allocator: std.mem.Allocator, session_id: i64) ![]SnapshotSummaryRow {
    const db = try getDb();
    const sql = "SELECT id, timestamp, LENGTH(cell_data), screen_rows, screen_cols FROM screen_snapshots WHERE session_id = ? ORDER BY id ASC;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_int64(stmt.?, 1, session_id);

    var out = std.ArrayList(SnapshotSummaryRow).init(allocator);
    errdefer out.deinit();
    while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
        try out.append(.{
            .id = c.sqlite3_column_int64(stmt.?, 0),
            .timestamp = c.sqlite3_column_int64(stmt.?, 1),
            .data_len = @intCast(c.sqlite3_column_int64(stmt.?, 2)),
            .rows = c.sqlite3_column_int(stmt.?, 3),
            .cols = c.sqlite3_column_int(stmt.?, 4),
        });
    }
    return out.toOwnedSlice();
}

/// Find distinct session IDs that reference a given gid in their event JSON.
pub fn findSessionsForGid(allocator: std.mem.Allocator, gid: []const u8) ![]i64 {
    const db = try getDb();
    const sql = "SELECT DISTINCT session_id FROM events WHERE json_extract(event, '$.event_id.gid') = ? AND session_id IS NOT NULL ORDER BY session_id ASC;";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        return error.SqlitePrepareFailed;
    }
    defer _ = c.sqlite3_finalize(stmt.?);
    _ = c.sqlite3_bind_text(stmt.?, 1, gid.ptr, @intCast(gid.len), null);

    var out = std.ArrayList(i64).init(allocator);
    errdefer out.deinit();
    while (c.sqlite3_step(stmt.?) == c.SQLITE_ROW) {
        try out.append(c.sqlite3_column_int64(stmt.?, 0));
    }
    return out.toOwnedSlice();
}
