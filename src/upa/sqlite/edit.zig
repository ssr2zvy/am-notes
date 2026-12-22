//! Renaming projects and entries and moving entries between projects (the
//! TUI menus' `/rename` and `/move`).
//!
//! Lives apart from `g.zig` so it can be unit-tested against an in-memory
//! database (`g.zig` is in the sqlite <-> handleEvent module cycle and cannot
//! be its own test root). Shares the SQLite C types of `projects_schema.zig`.

const std = @import("std");
const projects_schema = @import("projects_schema.zig");
const c = projects_schema.c;

pub const Error = projects_schema.Error;

pub const RenameResult = union(enum) {
    renamed,
    /// The new name is the project's current name.
    unchanged,
    /// The new name breaks a project-name rule.
    refused: projects_schema.NameProblem,
};

/// Rename the active project `project_id` to `name`, under the same rules as
/// a new project's name; its own current name is accepted and changes
/// nothing. `error.ProjectNotFound` when no active project has that id.
pub fn renameProject(db: *c.sqlite3, project_id: i64, name: []const u8) Error!RenameResult {
    {
        const stmt = try prepare(db, "SELECT name FROM projects WHERE id = ? AND deleted_at IS NULL;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, project_id);
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => if (std.mem.eql(u8, columnText(stmt, 0), name)) return .unchanged,
            c.SQLITE_DONE => return error.ProjectNotFound,
            else => return error.SqliteStepFailed,
        }
    }
    if (try projects_schema.nameProblem(db, name)) |problem| return .{ .refused = problem };

    const stmt = try prepare(db, "UPDATE projects SET name = ? WHERE id = ? AND deleted_at IS NULL;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, name);
    _ = c.sqlite3_bind_int64(stmt, 2, project_id);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_DONE => .renamed,
        // Another `am` took the name since the check (active-name index).
        c.SQLITE_CONSTRAINT => .{ .refused = .active },
        else => error.SqliteStepFailed,
    };
}

/// Give the active entry `gid` the title `title` and set its updated time to
/// `now_ms`. Its gid and note stay. Checking the title against the project's
/// prefixes is the caller's part.
pub fn renameEntry(db: *c.sqlite3, gid: []const u8, title: []const u8, now_ms: i64) Error!void {
    const stmt = try prepare(db, "UPDATE gentries SET text = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, title);
    _ = c.sqlite3_bind_int64(stmt, 2, now_ms);
    bindText(stmt, 3, gid);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
}

/// Put the active entry `gid` in project `project_id` and set its updated
/// time to `now_ms`. Checking the title against the target project's
/// prefixes is the caller's part.
pub fn moveEntry(db: *c.sqlite3, gid: []const u8, project_id: i64, now_ms: i64) Error!void {
    const stmt = try prepare(db, "UPDATE gentries SET project_id = ?, updated_at = ? WHERE id = ? AND deleted_at IS NULL;");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, project_id);
    _ = c.sqlite3_bind_int64(stmt, 2, now_ms);
    bindText(stmt, 3, gid);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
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

/// Text of a column; valid until the statement is stepped or finalized.
fn columnText(stmt: *c.sqlite3_stmt, col: c_int) []const u8 {
    const ptr: [*c]const u8 = c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    if (ptr == null or len == 0) return "";
    return ptr[0..len];
}

// ============================================================================
// Tests (in-memory databases; no am.db, config or filesystem involved)
// ============================================================================

const testing = std.testing;

fn openWith(sql: [*:0]const u8) !*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(":memory:", &db) != c.SQLITE_OK or db == null) {
        if (db) |d| _ = c.sqlite3_close(d);
        return error.TestOpenFailed;
    }
    errdefer _ = c.sqlite3_close(db.?);
    const schema = "CREATE TABLE projects (" ++ projects_schema.PROJECTS_TABLE_COLUMNS ++ ");" ++
        "CREATE TABLE gentries (id TEXT PRIMARY KEY, text TEXT NOT NULL, created_at INTEGER NOT NULL, " ++
        "updated_at INTEGER NOT NULL, deleted_at INTEGER, project_id INTEGER);";
    if (c.sqlite3_exec(db.?, schema, null, null, null) != c.SQLITE_OK) return error.TestSqlFailed;
    try projects_schema.ensureActiveNameScope(db.?);
    if (c.sqlite3_exec(db.?, sql, null, null, null) != c.SQLITE_OK) return error.TestSqlFailed;
    return db.?;
}

fn queryText(db: *c.sqlite3, sql: [*:0]const u8, buf: []u8) ![]const u8 {
    const stmt = try prepare(db, sql);
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.TestNoRow;
    const text = columnText(stmt, 0);
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

fn queryInt(db: *c.sqlite3, sql: [*:0]const u8) !i64 {
    const stmt = try prepare(db, sql);
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.TestNoRow;
    return c.sqlite3_column_int64(stmt, 0);
}

test "a project is renamed under the project-name rules; its own name changes nothing" {
    const db = try openWith("INSERT INTO projects (id, name, created_at) VALUES (1, 'notes', 1), (2, 'work', 1);" ++
        "INSERT INTO projects (id, name, created_at, deleted_at) VALUES (3, 'old', 1, 2);");
    defer _ = c.sqlite3_close(db);
    var buf: [64]u8 = undefined;

    try testing.expectEqual(RenameResult.unchanged, try renameProject(db, 1, "notes"));
    try testing.expectEqual(RenameResult{ .refused = .active }, try renameProject(db, 1, "work"));
    try testing.expectEqual(RenameResult{ .refused = .reserved }, try renameProject(db, 1, "embed"));
    try testing.expectEqual(RenameResult{ .refused = .invalid }, try renameProject(db, 1, "Bad Name"));
    try testing.expectEqualStrings("notes", try queryText(db, "SELECT name FROM projects WHERE id = 1;", &buf));

    // A deleted project's name is free.
    try testing.expectEqual(RenameResult.renamed, try renameProject(db, 1, "old"));
    try testing.expectEqualStrings("old", try queryText(db, "SELECT name FROM projects WHERE id = 1;", &buf));

    try testing.expectError(error.ProjectNotFound, renameProject(db, 3, "x"));
    try testing.expectError(error.ProjectNotFound, renameProject(db, 99, "x"));
}

test "an entry is renamed in place and counts as modified" {
    const db = try openWith("INSERT INTO gentries VALUES ('g1', 'old title', 10, 10, NULL, 1);" ++
        "INSERT INTO gentries VALUES ('g2', 'gone', 10, 10, 20, 1);");
    defer _ = c.sqlite3_close(db);
    var buf: [64]u8 = undefined;

    try renameEntry(db, "g1", "fix: new title", 50);
    try testing.expectEqualStrings("fix: new title", try queryText(db, "SELECT text FROM gentries WHERE id = 'g1';", &buf));
    try testing.expectEqual(@as(i64, 50), try queryInt(db, "SELECT updated_at FROM gentries WHERE id = 'g1';"));
    try testing.expectEqual(@as(i64, 10), try queryInt(db, "SELECT created_at FROM gentries WHERE id = 'g1';"));

    // A deleted entry is left alone.
    try renameEntry(db, "g2", "x", 60);
    try testing.expectEqualStrings("gone", try queryText(db, "SELECT text FROM gentries WHERE id = 'g2';", &buf));
}

test "an entry is moved to another project and counts as modified" {
    const db = try openWith("INSERT INTO gentries VALUES ('g1', 't', 10, 10, NULL, 1);" ++
        "INSERT INTO gentries VALUES ('g2', 't', 10, 10, 20, 1);");
    defer _ = c.sqlite3_close(db);

    try moveEntry(db, "g1", 2, 70);
    try testing.expectEqual(@as(i64, 2), try queryInt(db, "SELECT project_id FROM gentries WHERE id = 'g1';"));
    try testing.expectEqual(@as(i64, 70), try queryInt(db, "SELECT updated_at FROM gentries WHERE id = 'g1';"));

    try moveEntry(db, "g2", 2, 80);
    try testing.expectEqual(@as(i64, 1), try queryInt(db, "SELECT project_id FROM gentries WHERE id = 'g2';"));
}
