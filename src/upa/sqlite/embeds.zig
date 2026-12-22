//! The embed log: every embed run (`am embed`, the embed `am find` does
//! first, and `am embed reset`), with what it changed.
//!
//!   embeds          one row per run: when, which process, what started it
//!                   (embed, find or reset; the find's id for find), the
//!                   project (null: every project), the embedding model, how
//!                   far it got, why it failed, and its totals
//!   embed_projects  per run, each project it changed: embedded, removed,
//!                   truncated (`(deleted projects)` for the embeddings of
//!                   projects that are gone)
//!   embed_topics    per run, every topic it embedded or removed: the
//!                   project, the entry, the topic's place among the entry's
//!                   topics, its path (null for a removed topic: it is gone)
//!                   and whether only its start was embedded
//!
//! Lives apart from `g.zig` so it can be unit-tested against an in-memory
//! database. Shares the SQLite C types of `projects_schema.zig`.

const std = @import("std");
const projects_schema = @import("projects_schema.zig");
const c = projects_schema.c;

pub const Error = projects_schema.Error || error{OutOfMemory};

pub const TABLES_SQL =
    "CREATE TABLE IF NOT EXISTS embeds (" ++
    "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
    "started_at INTEGER NOT NULL, " ++
    "ended_at INTEGER, " ++
    "pid INTEGER NOT NULL, " ++
    "kind TEXT NOT NULL, " ++
    "find_id INTEGER, " ++
    "project_id INTEGER, " ++
    "model_id TEXT, " ++
    "status TEXT NOT NULL, " ++
    "error TEXT, " ++
    "embedded INTEGER NOT NULL DEFAULT 0, " ++
    "unchanged INTEGER NOT NULL DEFAULT 0, " ++
    "removed INTEGER NOT NULL DEFAULT 0, " ++
    "truncated INTEGER NOT NULL DEFAULT 0" ++
    ");" ++
    "CREATE TABLE IF NOT EXISTS embed_projects (" ++
    "embed_id INTEGER NOT NULL, " ++
    "place INTEGER NOT NULL, " ++
    "project_name TEXT NOT NULL, " ++
    "embedded INTEGER NOT NULL, " ++
    "removed INTEGER NOT NULL, " ++
    "truncated INTEGER NOT NULL, " ++
    "PRIMARY KEY (embed_id, place)" ++
    ");" ++
    "CREATE TABLE IF NOT EXISTS embed_topics (" ++
    "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
    "embed_id INTEGER NOT NULL, " ++
    "action TEXT NOT NULL, " ++
    "project_name TEXT NOT NULL, " ++
    "gid TEXT NOT NULL, " ++
    "node_index INTEGER NOT NULL, " ++
    "path TEXT, " ++
    "truncated INTEGER NOT NULL" ++
    ");" ++
    "CREATE INDEX IF NOT EXISTS idx_embed_topics_embed ON embed_topics(embed_id, id);";

/// Create the embed log tables when they are missing. Idempotent.
pub fn ensureTables(db: *c.sqlite3) Error!void {
    try exec(db, TABLES_SQL);
}

/// What started a run. The names are what the `kind` column holds.
pub const Kind = enum {
    embed,
    find,
    reset,

    fn parse(text: []const u8) Kind {
        return parseEnum(Kind, text) orelse .embed;
    }
};

/// How far a run got. The names are what the `status` column holds.
pub const Status = enum {
    running,
    done,
    stopped,
    failed,

    fn parse(text: []const u8) Status {
        // A status this version does not know is not running.
        return parseEnum(Status, text) orelse .failed;
    }
};

/// What a run did to a topic. The names are what the `action` column holds.
pub const Action = enum {
    embedded,
    removed,

    fn parse(text: []const u8) Action {
        return parseEnum(Action, text) orelse .embedded;
    }
};

fn parseEnum(comptime T: type, text: []const u8) ?T {
    inline for (@typeInfo(T).@"enum".fields) |field| {
        if (std.mem.eql(u8, text, field.name)) return @enumFromInt(field.value);
    }
    return null;
}

pub const Totals = struct {
    embedded: u64 = 0,
    unchanged: u64 = 0,
    removed: u64 = 0,
    truncated: u64 = 0,
};

/// What a run changed in one project.
pub const ProjectChange = struct {
    project_name: []const u8,
    embedded: u64 = 0,
    removed: u64 = 0,
    truncated: u64 = 0,
};

/// A topic a run embedded or removed.
pub const Topic = struct {
    action: Action,
    project_name: []const u8,
    gid: []const u8,
    /// Its place among the entry's topics, counted from 0.
    node_index: u32,
    /// Its path in the entry; null for a removed topic.
    path: ?[]const u8,
    /// Only its start was embedded.
    truncated: bool = false,
};

/// Write the row of a run that starts now in process `pid`; returns its id.
pub fn startEmbed(
    db: *c.sqlite3,
    pid: i64,
    kind: Kind,
    find_id: ?i64,
    project_id: ?i64,
    model_id: ?[]const u8,
    now_ms: i64,
) Error!i64 {
    const stmt = try prepare(db, "INSERT INTO embeds (started_at, pid, kind, find_id, project_id, model_id, status) " ++
        "VALUES (?, ?, ?, ?, ?, ?, 'running');");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, now_ms);
    _ = c.sqlite3_bind_int64(stmt, 2, pid);
    bindText(stmt, 3, @tagName(kind));
    bindOptionalInt(stmt, 4, find_id);
    bindOptionalInt(stmt, 5, project_id);
    if (model_id) |id| bindText(stmt, 6, id) else _ = c.sqlite3_bind_null(stmt, 6);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    return c.sqlite3_last_insert_rowid(db);
}

/// Add one topic the run embedded or removed.
pub fn addTopic(db: *c.sqlite3, embed_id: i64, topic: Topic) Error!void {
    const stmt = try prepare(db, "INSERT INTO embed_topics (embed_id, action, project_name, gid, node_index, path, truncated) " ++
        "VALUES (?, ?, ?, ?, ?, ?, ?);");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, embed_id);
    bindText(stmt, 2, @tagName(topic.action));
    bindText(stmt, 3, topic.project_name);
    bindText(stmt, 4, topic.gid);
    _ = c.sqlite3_bind_int64(stmt, 5, topic.node_index);
    if (topic.path) |path| bindText(stmt, 6, path) else _ = c.sqlite3_bind_null(stmt, 6);
    _ = c.sqlite3_bind_int(stmt, 7, @intFromBool(topic.truncated));
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
}

/// Add what the run changed in one project, after those added before.
pub fn addProject(db: *c.sqlite3, embed_id: i64, change: ProjectChange) Error!void {
    const stmt = try prepare(db, "INSERT INTO embed_projects (embed_id, place, project_name, embedded, removed, truncated) " ++
        "VALUES (?, (SELECT COUNT(*) FROM embed_projects WHERE embed_id = ?), ?, ?, ?, ?);");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, embed_id);
    _ = c.sqlite3_bind_int64(stmt, 2, embed_id);
    bindText(stmt, 3, change.project_name);
    _ = c.sqlite3_bind_int64(stmt, 4, @intCast(change.embedded));
    _ = c.sqlite3_bind_int64(stmt, 5, @intCast(change.removed));
    _ = c.sqlite3_bind_int64(stmt, 6, @intCast(change.truncated));
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
}

/// End a run: `status` (done, stopped or failed), its totals and, when it
/// did not finish, why.
pub fn finishEmbed(db: *c.sqlite3, embed_id: i64, status: Status, totals: Totals, message: ?[]const u8, now_ms: i64) Error!void {
    const stmt = try prepare(db, "UPDATE embeds SET status = ?, error = ?, ended_at = ?, embedded = ?, unchanged = ?, " ++
        "removed = ?, truncated = ? WHERE id = ?;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, @tagName(status));
    if (message) |text| bindText(stmt, 2, text) else _ = c.sqlite3_bind_null(stmt, 2);
    _ = c.sqlite3_bind_int64(stmt, 3, now_ms);
    _ = c.sqlite3_bind_int64(stmt, 4, @intCast(totals.embedded));
    _ = c.sqlite3_bind_int64(stmt, 5, @intCast(totals.unchanged));
    _ = c.sqlite3_bind_int64(stmt, 6, @intCast(totals.removed));
    _ = c.sqlite3_bind_int64(stmt, 7, @intCast(totals.truncated));
    _ = c.sqlite3_bind_int64(stmt, 8, embed_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
}

/// One run as `am log -y embed` lists it.
pub const Recent = struct {
    id: i64,
    started_at: i64,
    /// Null while it runs (or when its process ended without saying).
    ended_at: ?i64,
    kind: Kind,
    /// The find it embedded for (kind find).
    find_id: ?i64,
    /// The project's name (also when it was deleted since); null: every project.
    project: ?[]const u8,
    model_id: ?[]const u8,
    status: Status,
    error_text: ?[]const u8,
    totals: Totals,
};

/// A run in full: what `recent` lists of it, each project it changed and
/// every topic it embedded or removed, in the order they happened.
pub const Detail = struct {
    summary: Recent,
    projects: []ProjectChange,
    topics: []Topic,
};

const RECENT_SELECT = "SELECT e.id, e.started_at, e.ended_at, e.kind, e.find_id, p.name, e.model_id, e.status, e.error, " ++
    "e.embedded, e.unchanged, e.removed, e.truncated FROM embeds e LEFT JOIN projects p ON p.id = e.project_id ";

fn readRecent(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt) Error!Recent {
    return .{
        .id = c.sqlite3_column_int64(stmt, 0),
        .started_at = c.sqlite3_column_int64(stmt, 1),
        .ended_at = optionalInt(stmt, 2),
        .kind = Kind.parse(columnText(stmt, 3)),
        .find_id = optionalInt(stmt, 4),
        .project = try optionalText(allocator, stmt, 5),
        .model_id = try optionalText(allocator, stmt, 6),
        .status = Status.parse(columnText(stmt, 7)),
        .error_text = try optionalText(allocator, stmt, 8),
        .totals = .{
            .embedded = @intCast(c.sqlite3_column_int64(stmt, 9)),
            .unchanged = @intCast(c.sqlite3_column_int64(stmt, 10)),
            .removed = @intCast(c.sqlite3_column_int64(stmt, 11)),
            .truncated = @intCast(c.sqlite3_column_int64(stmt, 12)),
        },
    };
}

/// The `limit` latest runs, newest first. Everything returned belongs to
/// `allocator` (use an arena).
pub fn recent(allocator: std.mem.Allocator, db: *c.sqlite3, limit: usize) Error![]Recent {
    const stmt = try prepare(db, RECENT_SELECT ++ "ORDER BY e.id DESC LIMIT ?;");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, @intCast(@min(limit, std.math.maxInt(i64))));
    var items = std.ArrayList(Recent).init(allocator);
    while (try nextRow(stmt)) try items.append(try readRecent(allocator, stmt));
    return items.items;
}

/// Run `embed_id` in full; null when there is no such run. Everything
/// returned belongs to `allocator` (use an arena).
pub fn loadEmbed(allocator: std.mem.Allocator, db: *c.sqlite3, embed_id: i64) Error!?Detail {
    var detail: Detail = undefined;
    {
        const stmt = try prepare(db, RECENT_SELECT ++ "WHERE e.id = ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, embed_id);
        if (!try nextRow(stmt)) return null;
        detail.summary = try readRecent(allocator, stmt);
    }
    var projects = std.ArrayList(ProjectChange).init(allocator);
    {
        const stmt = try prepare(db, "SELECT project_name, embedded, removed, truncated FROM embed_projects " ++
            "WHERE embed_id = ? ORDER BY place;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, embed_id);
        while (try nextRow(stmt)) {
            try projects.append(.{
                .project_name = try allocator.dupe(u8, columnText(stmt, 0)),
                .embedded = @intCast(c.sqlite3_column_int64(stmt, 1)),
                .removed = @intCast(c.sqlite3_column_int64(stmt, 2)),
                .truncated = @intCast(c.sqlite3_column_int64(stmt, 3)),
            });
        }
    }
    detail.projects = projects.items;
    var topics = std.ArrayList(Topic).init(allocator);
    {
        const stmt = try prepare(db, "SELECT action, project_name, gid, node_index, path, truncated FROM embed_topics " ++
            "WHERE embed_id = ? ORDER BY id;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, embed_id);
        while (try nextRow(stmt)) {
            try topics.append(.{
                .action = Action.parse(columnText(stmt, 0)),
                .project_name = try allocator.dupe(u8, columnText(stmt, 1)),
                .gid = try allocator.dupe(u8, columnText(stmt, 2)),
                .node_index = @intCast(c.sqlite3_column_int64(stmt, 3)),
                .path = try optionalText(allocator, stmt, 4),
                .truncated = c.sqlite3_column_int(stmt, 5) != 0,
            });
        }
    }
    detail.topics = topics.items;
    return detail;
}

// ---- SQLite helpers ---------------------------------------------------------

fn optionalInt(stmt: *c.sqlite3_stmt, col: c_int) ?i64 {
    if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) return null;
    return c.sqlite3_column_int64(stmt, col);
}

fn optionalText(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) Error!?[]const u8 {
    if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) return null;
    return try allocator.dupe(u8, columnText(stmt, col));
}

fn bindOptionalInt(stmt: *c.sqlite3_stmt, index: c_int, value: ?i64) void {
    if (value) |v| _ = c.sqlite3_bind_int64(stmt, index, v) else _ = c.sqlite3_bind_null(stmt, index);
}

fn exec(db: *c.sqlite3, sql: [*:0]const u8) Error!void {
    if (c.sqlite3_exec(db, sql, null, null, null) != c.SQLITE_OK) return error.SqliteStepFailed;
}

fn prepare(db: *c.sqlite3, sql: [*:0]const u8) Error!*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        if (stmt) |s| _ = c.sqlite3_finalize(s);
        return error.SqlitePrepareFailed;
    }
    return stmt.?;
}

fn nextRow(stmt: *c.sqlite3_stmt) Error!bool {
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => error.SqliteStepFailed,
    };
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

fn openLog() !*c.sqlite3 {
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(":memory:", &db) != c.SQLITE_OK or db == null) {
        if (db) |d| _ = c.sqlite3_close(d);
        return error.TestOpenFailed;
    }
    errdefer _ = c.sqlite3_close(db.?);
    try ensureTables(db.?);
    // A second time changes nothing.
    try ensureTables(db.?);
    try exec(db.?, "CREATE TABLE projects (" ++ projects_schema.PROJECTS_TABLE_COLUMNS ++ ");" ++
        "INSERT INTO projects (id, name, created_at) VALUES (3, 'docs', 1);");
    return db.?;
}

test "a run is written when it starts, with its projects and topics, and its totals when it ends" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const id = try startEmbed(db, 42, .embed, null, 3, "embedder-a", 1000);
    try addTopic(db, id, .{ .action = .embedded, .project_name = "docs", .gid = "g1", .node_index = 0, .path = "fix:", .truncated = true });
    try addTopic(db, id, .{ .action = .removed, .project_name = "docs", .gid = "g2", .node_index = 1, .path = null });
    try addProject(db, id, .{ .project_name = "docs", .embedded = 1, .removed = 1, .truncated = 1 });
    try addProject(db, id, .{ .project_name = "(deleted projects)", .removed = 4 });

    const running = (try loadEmbed(a, db, id)).?;
    try testing.expectEqual(Status.running, running.summary.status);
    try testing.expect(running.summary.ended_at == null);

    try finishEmbed(db, id, .done, .{ .embedded = 1, .unchanged = 7, .removed = 5, .truncated = 1 }, null, 2000);
    const done = (try loadEmbed(a, db, id)).?;
    try testing.expectEqual(Status.done, done.summary.status);
    try testing.expectEqual(Kind.embed, done.summary.kind);
    try testing.expectEqualStrings("docs", done.summary.project.?);
    try testing.expectEqualStrings("embedder-a", done.summary.model_id.?);
    try testing.expectEqual(@as(?i64, 2000), done.summary.ended_at);
    try testing.expectEqual(@as(u64, 7), done.summary.totals.unchanged);
    try testing.expectEqual(@as(usize, 2), done.projects.len);
    try testing.expectEqualStrings("(deleted projects)", done.projects[1].project_name);
    try testing.expectEqual(@as(u64, 4), done.projects[1].removed);
    try testing.expectEqual(@as(usize, 2), done.topics.len);
    try testing.expectEqual(Action.embedded, done.topics[0].action);
    try testing.expectEqualStrings("fix:", done.topics[0].path.?);
    try testing.expect(done.topics[0].truncated);
    try testing.expectEqual(Action.removed, done.topics[1].action);
    try testing.expect(done.topics[1].path == null);
    try testing.expectEqual(@as(u32, 1), done.topics[1].node_index);

    try testing.expect((try loadEmbed(a, db, 999)) == null);
}

test "recent runs: newest first, with kind, find and why one failed" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const first = try startEmbed(db, 1, .find, 17, null, "embedder-a", 10);
    try finishEmbed(db, first, .done, .{ .embedded = 2 }, null, 11);
    const second = try startEmbed(db, 1, .reset, null, null, null, 20);
    try finishEmbed(db, second, .failed, .{}, "the store is not open", 21);

    const all = try recent(a, db, 10);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqual(second, all[0].id);
    try testing.expectEqual(Kind.reset, all[0].kind);
    try testing.expectEqual(Status.failed, all[0].status);
    try testing.expectEqualStrings("the store is not open", all[0].error_text.?);
    try testing.expect(all[0].model_id == null);
    try testing.expectEqual(Kind.find, all[1].kind);
    try testing.expectEqual(@as(?i64, 17), all[1].find_id);
    try testing.expect(all[1].project == null);
    try testing.expectEqual(@as(u64, 2), all[1].totals.embedded);
    try testing.expectEqual(@as(usize, 1), (try recent(a, db, 1)).len);
}
