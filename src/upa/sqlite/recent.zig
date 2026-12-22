//! Projects and entries, most recently modified first, for the TUI menus.
//!
//! Lives apart from `g.zig` so it can be unit-tested against an in-memory
//! database (`g.zig` is in the sqlite <-> handleEvent module cycle and cannot
//! be its own test root). Shares the SQLite C types of `projects_schema.zig`.

const std = @import("std");
const projects_schema = @import("projects_schema.zig");
const c = projects_schema.c;

pub const Error = projects_schema.Error || error{OutOfMemory};

pub const ProjectRow = struct {
    id: i64,
    name: []const u8,
};

pub const EntryRow = struct {
    gid: []const u8,
    title: []const u8,
};

/// Active projects, most recently modified first: by the latest creation or
/// edit of one of their active entries, or by their own creation time when
/// they have none; ties by name. Everything returned belongs to `allocator`.
pub fn listProjects(allocator: std.mem.Allocator, db: *c.sqlite3) Error![]ProjectRow {
    const stmt = try prepare(db, "SELECT p.id, p.name FROM projects p " ++
        "LEFT JOIN gentries g ON g.project_id = p.id AND g.deleted_at IS NULL " ++
        "WHERE p.deleted_at IS NULL GROUP BY p.id " ++
        "ORDER BY COALESCE(MAX(g.updated_at), p.created_at) DESC, p.name ASC;");
    defer _ = c.sqlite3_finalize(stmt);

    var rows = std.ArrayList(ProjectRow).init(allocator);
    errdefer {
        for (rows.items) |row| allocator.free(row.name);
        rows.deinit();
    }
    while (try nextRow(stmt)) {
        const name = try allocator.dupe(u8, columnText(stmt, 1));
        errdefer allocator.free(name);
        try rows.append(.{ .id = c.sqlite3_column_int64(stmt, 0), .name = name });
    }
    return rows.toOwnedSlice();
}

/// The active entries of one project, most recently modified first (an
/// entry's `updated_at` moves when its title or body changes); ties by
/// creation time, then gid, newest first. Everything returned belongs to
/// `allocator`.
pub fn listEntries(allocator: std.mem.Allocator, db: *c.sqlite3, project_id: i64) Error![]EntryRow {
    const stmt = try prepare(db, "SELECT id, text FROM gentries " ++
        "WHERE deleted_at IS NULL AND project_id = ? " ++
        "ORDER BY updated_at DESC, created_at DESC, id DESC;");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, project_id);

    var rows = std.ArrayList(EntryRow).init(allocator);
    errdefer {
        for (rows.items) |row| {
            allocator.free(row.gid);
            allocator.free(row.title);
        }
        rows.deinit();
    }
    while (try nextRow(stmt)) {
        const gid = try allocator.dupe(u8, columnText(stmt, 0));
        errdefer allocator.free(gid);
        const title = try allocator.dupe(u8, columnText(stmt, 1));
        errdefer allocator.free(title);
        try rows.append(.{ .gid = gid, .title = title });
    }
    return rows.toOwnedSlice();
}

fn prepare(db: *c.sqlite3, sql: [*:0]const u8) Error!*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        if (stmt) |s| _ = c.sqlite3_finalize(s);
        return error.SqlitePrepareFailed;
    }
    return stmt.?;
}

/// True while `stmt` has a row to read; an SQLite error is an error, not
/// the end of the rows.
fn nextRow(stmt: *c.sqlite3_stmt) Error!bool {
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => error.SqliteStepFailed,
    };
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

const SCHEMA_SQL =
    "CREATE TABLE projects (" ++ projects_schema.PROJECTS_TABLE_COLUMNS ++ ");" ++
    "CREATE TABLE gentries (id TEXT PRIMARY KEY, text TEXT NOT NULL, created_at INTEGER NOT NULL, " ++
    "updated_at INTEGER NOT NULL, deleted_at INTEGER, project_id INTEGER);";

fn openWith(sql: [*:0]const u8) !*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(":memory:", &db) != c.SQLITE_OK or db == null) {
        if (db) |d| _ = c.sqlite3_close(d);
        return error.TestOpenFailed;
    }
    errdefer _ = c.sqlite3_close(db.?);
    if (c.sqlite3_exec(db.?, SCHEMA_SQL, null, null, null) != c.SQLITE_OK) return error.TestSqlFailed;
    if (c.sqlite3_exec(db.?, sql, null, null, null) != c.SQLITE_OK) return error.TestSqlFailed;
    return db.?;
}

test "projects come most recently modified first; one without entries counts from its creation" {
    const db = try openWith(
        "INSERT INTO projects (id, name, created_at) VALUES (1, 'old', 10), (2, 'busy', 20), (3, 'empty', 50), (4, 'gone', 90);" ++
            "UPDATE projects SET deleted_at = 95 WHERE id = 4;" ++
            // busy: latest active entry edited at 70; the deleted one at 99 does not count.
            "INSERT INTO gentries VALUES ('g1', 't', 21, 70, NULL, 2), ('g2', 't', 22, 99, 100, 2);" ++
            // old: entry edited at 40.
            "INSERT INTO gentries VALUES ('g3', 't', 11, 40, NULL, 1);",
    );
    defer _ = c.sqlite3_close(db);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try listProjects(arena.allocator(), db);
    try testing.expectEqual(@as(usize, 3), rows.len);
    try testing.expectEqualStrings("busy", rows[0].name); // 70
    try testing.expectEqualStrings("empty", rows[1].name); // 50, its creation
    try testing.expectEqualStrings("old", rows[2].name); // 40
    try testing.expectEqual(@as(i64, 2), rows[0].id);
}

test "projects modified at the same time are ordered by name" {
    const db = try openWith("INSERT INTO projects (name, created_at) VALUES ('b', 5), ('a', 5), ('c', 5);");
    defer _ = c.sqlite3_close(db);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try listProjects(arena.allocator(), db);
    try testing.expectEqualStrings("a", rows[0].name);
    try testing.expectEqualStrings("b", rows[1].name);
    try testing.expectEqualStrings("c", rows[2].name);
}

test "a project's entries come most recently modified first, deleted ones left out" {
    const db = try openWith(
        "INSERT INTO projects (id, name, created_at) VALUES (1, 'p', 1), (2, 'q', 1);" ++
            "INSERT INTO gentries VALUES ('g1', 'first', 10, 10, NULL, 1);" ++
            "INSERT INTO gentries VALUES ('g2', 'edited later', 20, 80, NULL, 1);" ++
            "INSERT INTO gentries VALUES ('g3', 'newest made', 30, 30, NULL, 1);" ++
            "INSERT INTO gentries VALUES ('g4', 'same time', 25, 30, NULL, 1);" ++
            "INSERT INTO gentries VALUES ('g5', 'deleted', 40, 90, 95, 1);" ++
            "INSERT INTO gentries VALUES ('g6', 'other project', 50, 99, NULL, 2);",
    );
    defer _ = c.sqlite3_close(db);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try listEntries(arena.allocator(), db, 1);
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("g2", rows[0].gid); // updated 80
    try testing.expectEqualStrings("g3", rows[1].gid); // updated 30, created 30
    try testing.expectEqualStrings("g4", rows[2].gid); // updated 30, created 25
    try testing.expectEqualStrings("g1", rows[3].gid); // updated 10
    try testing.expectEqualStrings("edited later", rows[0].title);
}

test "a project without entries has an empty list" {
    const db = try openWith("INSERT INTO projects (id, name, created_at) VALUES (1, 'p', 1);");
    defer _ = c.sqlite3_close(db);
    const rows = try listEntries(testing.allocator, db, 1);
    defer testing.allocator.free(rows);
    try testing.expectEqual(@as(usize, 0), rows.len);
}
