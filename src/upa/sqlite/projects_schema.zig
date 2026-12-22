//! Project-name scoping for the `projects` table.
//!
//! Rule: a project name is unique among *active* projects only. A
//! soft-deleted project keeps its row (and its entries) so it can be
//! restored, and its name may be taken by a new project in the meantime.
//!
//! This lives apart from `g.zig` so it can be unit-tested against an
//! in-memory database: `g.zig` is part of the sqlite <-> handleEvent module
//! cycle and cannot be its own test root. `g.zig` re-uses `c` from here so
//! both files share one set of SQLite C types.

const std = @import("std");
const config = @import("config");

pub const c = @cImport({
    @cInclude("sqlite3.h");
});

pub const Error = error{
    SqlitePrepareFailed,
    SqliteStepFailed,
    ProjectExists,
    ProjectNotFound,
};

/// Column layout of `projects`. Deliberately has no table-level UNIQUE on
/// `name`; uniqueness is the partial index below.
pub const PROJECTS_TABLE_COLUMNS =
    "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
    "name TEXT NOT NULL, " ++
    "created_at INTEGER NOT NULL, " ++
    "deleted_at INTEGER";

const ACTIVE_NAME_INDEX_SQL =
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_projects_active_name " ++
    "ON projects(name) WHERE deleted_at IS NULL;";

fn exec(db: *c.sqlite3, sql: [*:0]const u8) Error!void {
    if (c.sqlite3_exec(db, sql, null, null, null) != c.SQLITE_OK) return error.SqliteStepFailed;
}

fn rollback(db: *c.sqlite3) void {
    _ = c.sqlite3_exec(db, "ROLLBACK;", null, null, null);
}

fn prepare(db: *c.sqlite3, sql: [*:0]const u8) Error!*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        if (stmt) |s| _ = c.sqlite3_finalize(s);
        return error.SqlitePrepareFailed;
    }
    return stmt.?;
}

fn bindText(stmt: *c.sqlite3_stmt, index: c_int, text: []const u8) void {
    _ = c.sqlite3_bind_text(stmt, index, text.ptr, @intCast(text.len), null);
}

/// True while `projects` still carries the legacy table-level UNIQUE(name)
/// constraint (an automatic index whose origin is 'u').
fn hasLegacyNameConstraint(db: *c.sqlite3) Error!bool {
    const stmt = try prepare(db, "SELECT 1 FROM pragma_index_list('projects') WHERE origin = 'u' LIMIT 1;");
    defer _ = c.sqlite3_finalize(stmt);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => error.SqliteStepFailed,
    };
}

fn readProjectsSequence(db: *c.sqlite3) Error!?i64 {
    const stmt = try prepare(db, "SELECT seq FROM sqlite_sequence WHERE name = 'projects';");
    defer _ = c.sqlite3_finalize(stmt);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => c.sqlite3_column_int64(stmt, 0),
        c.SQLITE_DONE => null,
        else => error.SqliteStepFailed,
    };
}

/// Keep the AUTOINCREMENT high-water mark across the rebuild so ids of
/// projects that ever existed are never handed out again.
fn restoreProjectsSequence(db: *c.sqlite3, seq: i64) Error!void {
    {
        const stmt = try prepare(db, "UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = 'projects';");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, seq);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    if (c.sqlite3_changes(db) > 0) return;
    const stmt = try prepare(db, "INSERT INTO sqlite_sequence (name, seq) VALUES ('projects', ?);");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, seq);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
}

/// SQLite cannot drop a column constraint in place, so copy the rows into
/// a table without it. Ids, names and timestamps are preserved verbatim.
fn rebuildWithoutNameConstraint(db: *c.sqlite3) Error!void {
    const old_seq = try readProjectsSequence(db);
    try exec(db, "CREATE TABLE projects_new (" ++ PROJECTS_TABLE_COLUMNS ++ ");" ++
        "INSERT INTO projects_new (id, name, created_at, deleted_at) " ++
        "SELECT id, name, created_at, deleted_at FROM projects;" ++
        "DROP TABLE projects;" ++
        "ALTER TABLE projects_new RENAME TO projects;" ++
        "CREATE INDEX IF NOT EXISTS idx_projects_name ON projects(name);");
    if (old_seq) |seq| try restoreProjectsSequence(db, seq);
}

/// Bring `projects` to the active-only name rule. Idempotent. The check and
/// the rebuild share one `BEGIN IMMEDIATE` transaction, so concurrent `am`
/// processes migrate at most once and a failure leaves the table untouched.
pub fn ensureActiveNameScope(db: *c.sqlite3) Error!void {
    try exec(db, "BEGIN IMMEDIATE TRANSACTION;");
    errdefer rollback(db);
    if (try hasLegacyNameConstraint(db)) try rebuildWithoutNameConstraint(db);
    try exec(db, ACTIVE_NAME_INDEX_SQL);
    try exec(db, "COMMIT;");
}

/// True when `name` collides with a CLI command word (the one list is
/// `config.isReservedProjectName`, shared with `project.default_name`).
pub fn isReservedName(name: []const u8) bool {
    return config.isReservedProjectName(name);
}

/// Why a new project cannot be called `name`.
pub const NameProblem = enum {
    /// Not 1..64 of a-z, 0-9, '_' and '-', or starts with '-'
    /// (`config.isValidProjectName`).
    invalid,
    /// A CLI command word.
    reserved,
    /// An active project already has the name.
    active,
};

/// The one set of rules a new project name must pass, checked in this
/// order; null when the name can be used. `am project create <name>` and the TUI
/// project menu both call this.
pub fn nameProblem(db: *c.sqlite3, name: []const u8) Error!?NameProblem {
    if (!config.isValidProjectName(name)) return .invalid;
    if (isReservedName(name)) return .reserved;
    if (try isNameActive(db, name)) return .active;
    return null;
}

/// True when an active (not soft-deleted) project already uses `name`.
pub fn isNameActive(db: *c.sqlite3, name: []const u8) Error!bool {
    const stmt = try prepare(db, "SELECT 1 FROM projects WHERE name = ? AND deleted_at IS NULL LIMIT 1;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, name);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => error.SqliteStepFailed,
    };
}

pub const Restored = struct {
    project_id: i64,
    entries_restored: u64,
};

/// Restore the most recently deleted project called `name`, together with
/// the entries its delete cascaded to. The cascade stamps those entries with
/// the project's own `deleted_at`, so entries deleted individually before
/// the project was deleted stay deleted.
///
/// `error.ProjectExists`: an active project already holds the name.
/// `error.ProjectNotFound`: no deleted project has the name.
pub fn restoreProject(db: *c.sqlite3, name: []const u8) Error!Restored {
    try exec(db, "BEGIN IMMEDIATE TRANSACTION;");
    errdefer rollback(db);

    if (try isNameActive(db, name)) return error.ProjectExists;

    var project_id: i64 = undefined;
    var deleted_at: i64 = undefined;
    {
        const stmt = try prepare(db, "SELECT id, deleted_at FROM projects " ++
            "WHERE name = ? AND deleted_at IS NOT NULL " ++
            "ORDER BY deleted_at DESC, id DESC LIMIT 1;");
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, name);
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {
                project_id = c.sqlite3_column_int64(stmt, 0);
                deleted_at = c.sqlite3_column_int64(stmt, 1);
            },
            c.SQLITE_DONE => return error.ProjectNotFound,
            else => return error.SqliteStepFailed,
        }
    }

    var entries_restored: u64 = 0;
    {
        const stmt = try prepare(db, "UPDATE gentries SET deleted_at = NULL WHERE project_id = ? AND deleted_at = ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, project_id);
        _ = c.sqlite3_bind_int64(stmt, 2, deleted_at);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
        entries_restored = @intCast(c.sqlite3_changes(db));
    }
    {
        const stmt = try prepare(db, "UPDATE projects SET deleted_at = NULL WHERE id = ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, project_id);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    try exec(db, "COMMIT;");
    return .{ .project_id = project_id, .entries_restored = entries_restored };
}

// ============================================================================
// Tests (in-memory databases; no am.db, config or filesystem involved)
// ============================================================================

const testing = std.testing;

const LEGACY_PROJECTS_SQL =
    "CREATE TABLE projects (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE NOT NULL, " ++
    "created_at INTEGER NOT NULL, deleted_at INTEGER);" ++
    "CREATE INDEX idx_projects_name ON projects(name);";

const CURRENT_PROJECTS_SQL =
    "CREATE TABLE projects (" ++ PROJECTS_TABLE_COLUMNS ++ ");" ++
    "CREATE INDEX idx_projects_name ON projects(name);";

const GENTRIES_SQL =
    "CREATE TABLE gentries (id TEXT PRIMARY KEY, text TEXT NOT NULL, created_at INTEGER NOT NULL, " ++
    "updated_at INTEGER NOT NULL, deleted_at INTEGER, project_id INTEGER);";

fn openMemory() !*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(":memory:", &db) != c.SQLITE_OK or db == null) {
        if (db) |d| _ = c.sqlite3_close(d);
        return error.TestOpenFailed;
    }
    return db.?;
}

fn execOk(db: *c.sqlite3, sql: [*:0]const u8) !void {
    if (c.sqlite3_exec(db, sql, null, null, null) != c.SQLITE_OK) return error.TestSqlFailed;
}

fn queryInt(db: *c.sqlite3, sql: [*:0]const u8) !?i64 {
    const stmt = try prepare(db, sql);
    defer _ = c.sqlite3_finalize(stmt);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => if (c.sqlite3_column_type(stmt, 0) == c.SQLITE_NULL) null else c.sqlite3_column_int64(stmt, 0),
        c.SQLITE_DONE => error.TestNoRow,
        else => error.TestSqlFailed,
    };
}

test "legacy UNIQUE(name) is rebuilt to active-only uniqueness, preserving rows and ids" {
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try execOk(db, LEGACY_PROJECTS_SQL);
    try execOk(db, "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (1, 'old', 10, 20);" ++
        "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (5, 'live', 10, NULL);" ++
        "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (9, 'gone', 10, NULL);" ++
        "DELETE FROM projects WHERE id = 9;");

    try ensureActiveNameScope(db);

    try testing.expect(!(try hasLegacyNameConstraint(db)));
    try testing.expectEqual(@as(?i64, 2), try queryInt(db, "SELECT COUNT(*) FROM projects;"));
    try testing.expectEqual(@as(?i64, 5), try queryInt(db, "SELECT id FROM projects WHERE name = 'live';"));
    try testing.expectEqual(@as(?i64, 20), try queryInt(db, "SELECT deleted_at FROM projects WHERE id = 1;"));
    try testing.expectEqual(@as(?i64, 9), try queryInt(db, "SELECT seq FROM sqlite_sequence WHERE name = 'projects';"));

    // A deleted project's name can be reused; the new id continues past the old high-water mark.
    try execOk(db, "INSERT INTO projects (name, created_at) VALUES ('old', 30);");
    try testing.expectEqual(@as(i64, 10), c.sqlite3_last_insert_rowid(db));

    // Two active projects still cannot share a name.
    try testing.expectEqual(
        @as(c_int, c.SQLITE_CONSTRAINT),
        c.sqlite3_exec(db, "INSERT INTO projects (name, created_at) VALUES ('live', 30);", null, null, null),
    );

    // Idempotent: a second run changes nothing.
    try ensureActiveNameScope(db);
    try testing.expectEqual(@as(?i64, 3), try queryInt(db, "SELECT COUNT(*) FROM projects;"));
}

test "current schema gains the active-name index and allows reuse after delete" {
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try execOk(db, CURRENT_PROJECTS_SQL);
    try ensureActiveNameScope(db);

    try execOk(db, "INSERT INTO projects (name, created_at) VALUES ('a', 1);");
    try testing.expect(try isNameActive(db, "a"));
    try testing.expectEqual(
        @as(c_int, c.SQLITE_CONSTRAINT),
        c.sqlite3_exec(db, "INSERT INTO projects (name, created_at) VALUES ('a', 2);", null, null, null),
    );
    try execOk(db, "UPDATE projects SET deleted_at = 3 WHERE name = 'a';");
    try testing.expect(!(try isNameActive(db, "a")));
    try execOk(db, "INSERT INTO projects (name, created_at) VALUES ('a', 4);");
}

test "restore brings back the project and only the entries its delete cascaded to" {
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try execOk(db, CURRENT_PROJECTS_SQL ++ GENTRIES_SQL);
    try ensureActiveNameScope(db);
    try execOk(db, "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (1, 'p', 10, 100);" ++
        "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (2, 'q', 10, 100);" ++
        "INSERT INTO gentries VALUES ('g1', 't', 1, 1, 100, 1);" ++ // cascaded with p
        "INSERT INTO gentries VALUES ('g2', 't', 1, 1, 50, 1);" ++ // deleted on its own earlier
        "INSERT INTO gentries VALUES ('g3', 't', 1, 1, 100, 2);"); // other project, same instant

    const r = try restoreProject(db, "p");
    try testing.expectEqual(@as(i64, 1), r.project_id);
    try testing.expectEqual(@as(u64, 1), r.entries_restored);
    try testing.expectEqual(@as(?i64, null), try queryInt(db, "SELECT deleted_at FROM projects WHERE id = 1;"));
    try testing.expectEqual(@as(?i64, null), try queryInt(db, "SELECT deleted_at FROM gentries WHERE id = 'g1';"));
    try testing.expectEqual(@as(?i64, 50), try queryInt(db, "SELECT deleted_at FROM gentries WHERE id = 'g2';"));
    try testing.expectEqual(@as(?i64, 100), try queryInt(db, "SELECT deleted_at FROM gentries WHERE id = 'g3';"));

    // Refusals roll back their transaction, so later calls still work.
    try testing.expectError(error.ProjectExists, restoreProject(db, "p"));
    try testing.expectError(error.ProjectNotFound, restoreProject(db, "missing"));
    _ = try restoreProject(db, "q");
}

test "a new project name is checked for characters, then reserved words, then active names" {
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try execOk(db, CURRENT_PROJECTS_SQL);
    try ensureActiveNameScope(db);
    try execOk(db, "INSERT INTO projects (name, created_at) VALUES ('notes', 1);" ++
        "INSERT INTO projects (name, created_at, deleted_at) VALUES ('old', 1, 2);");

    try testing.expectEqual(@as(?NameProblem, .invalid), try nameProblem(db, ""));
    try testing.expectEqual(@as(?NameProblem, .invalid), try nameProblem(db, "-x"));
    try testing.expectEqual(@as(?NameProblem, .invalid), try nameProblem(db, "Notes"));
    try testing.expectEqual(@as(?NameProblem, .invalid), try nameProblem(db, "a b"));
    try testing.expectEqual(@as(?NameProblem, .invalid), try nameProblem(db, "a" ** 65));
    try testing.expectEqual(@as(?NameProblem, .reserved), try nameProblem(db, "embed"));
    try testing.expectEqual(@as(?NameProblem, .reserved), try nameProblem(db, "create"));
    try testing.expectEqual(@as(?NameProblem, .active), try nameProblem(db, "notes"));
    // A deleted project's name is free again.
    try testing.expectEqual(@as(?NameProblem, null), try nameProblem(db, "old"));
    try testing.expectEqual(@as(?NameProblem, null), try nameProblem(db, "new-1_x"));
}

test "restore picks the most recently deleted project of that name" {
    const db = try openMemory();
    defer _ = c.sqlite3_close(db);
    try execOk(db, CURRENT_PROJECTS_SQL ++ GENTRIES_SQL);
    try ensureActiveNameScope(db);
    try execOk(db, "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (1, 'p', 10, 100);" ++
        "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (2, 'p', 150, 200);");

    const r = try restoreProject(db, "p");
    try testing.expectEqual(@as(i64, 2), r.project_id);
    try testing.expectEqual(@as(?i64, 100), try queryInt(db, "SELECT deleted_at FROM projects WHERE id = 1;"));
    try testing.expectError(error.ProjectExists, restoreProject(db, "p"));
}
