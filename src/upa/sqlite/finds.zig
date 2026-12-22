//! The find log: every `am find`, from the command line or started by
//! the TUI, with the results it returned and, for each result, a copy of
//! the node as it was then. The TUI's corrections are saved here too.
//!
//!   finds             one row per find: when, which process, the string,
//!                     the project (null: every project), how far it got,
//!                     why it failed, when its corrections were saved
//!   find_nodes        a node as the models read it at one moment: the entry,
//!                     the node's place among the entry's topics, its path,
//!                     the entry's title, the gtext lines shown read-only and
//!                     the fingerprint (sha256 of the text the models read).
//!                     Each version of a node is stored once.
//!   find_results      the results of a find, best first, with their scores
//!   find_corrections  the nodes a find should have returned, as confirmed
//!   find_learned         what `am find` learned from a find whose
//!                        corrections were confirmed, once per embedding
//!                        model: the vector of the find's string
//!   find_learned_topics  the topics of what was learned: correct or wrong,
//!                        how far the topic's score is moved, its vector
//!
//! A vector is stored as its 32-bit floats, one after the other.
//!
//! Lives apart from `g.zig` so it can be unit-tested against an in-memory
//! database (`g.zig` is in the sqlite <-> handleEvent module cycle and cannot
//! be its own test root). Shares the SQLite C types of `projects_schema.zig`.

const std = @import("std");
const projects_schema = @import("projects_schema.zig");
const c = projects_schema.c;

pub const Error = projects_schema.Error || error{
    OutOfMemory,
    FindNotFound,
};

pub const FINGERPRINT_LEN = 32;

pub const TABLES_SQL =
    "CREATE TABLE IF NOT EXISTS finds (" ++
    "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
    "started_at INTEGER NOT NULL, " ++
    "ended_at INTEGER, " ++
    "pid INTEGER NOT NULL, " ++
    "query TEXT NOT NULL, " ++
    "project_id INTEGER, " ++
    "status TEXT NOT NULL, " ++
    "error TEXT, " ++
    "corrected_at INTEGER" ++
    ");" ++
    "CREATE INDEX IF NOT EXISTS idx_finds_pid ON finds(pid, started_at);" ++
    "CREATE TABLE IF NOT EXISTS find_nodes (" ++
    "id INTEGER PRIMARY KEY AUTOINCREMENT, " ++
    "gid TEXT NOT NULL, " ++
    "node_index INTEGER NOT NULL, " ++
    "path TEXT NOT NULL, " ++
    "title TEXT NOT NULL, " ++
    "excerpt TEXT NOT NULL, " ++
    "fingerprint TEXT NOT NULL, " ++
    "created_at INTEGER NOT NULL, " ++
    "UNIQUE (gid, node_index, fingerprint)" ++
    ");" ++
    "CREATE TABLE IF NOT EXISTS find_results (" ++
    "find_id INTEGER NOT NULL, " ++
    "place INTEGER NOT NULL, " ++
    "node_id INTEGER NOT NULL, " ++
    "project_name TEXT NOT NULL, " ++
    "final_score REAL NOT NULL, " ++
    "similarity REAL NOT NULL, " ++
    "rerank_score REAL NOT NULL, " ++
    "embedder_rank INTEGER NOT NULL, " ++
    "PRIMARY KEY (find_id, place)" ++
    ");" ++
    "CREATE TABLE IF NOT EXISTS find_corrections (" ++
    "find_id INTEGER NOT NULL, " ++
    "place INTEGER NOT NULL, " ++
    "node_id INTEGER NOT NULL, " ++
    "project_name TEXT NOT NULL, " ++
    "PRIMARY KEY (find_id, place)" ++
    ");" ++
    "CREATE TABLE IF NOT EXISTS find_learned (" ++
    "find_id INTEGER NOT NULL, " ++
    "model_id TEXT NOT NULL, " ++
    "weights_sha256 TEXT NOT NULL, " ++
    "learned_at INTEGER NOT NULL, " ++
    "query_vector BLOB NOT NULL, " ++
    "PRIMARY KEY (find_id, model_id, weights_sha256)" ++
    ");" ++
    "CREATE TABLE IF NOT EXISTS find_learned_topics (" ++
    "find_id INTEGER NOT NULL, " ++
    "model_id TEXT NOT NULL, " ++
    "weights_sha256 TEXT NOT NULL, " ++
    "place INTEGER NOT NULL, " ++
    "role TEXT NOT NULL, " ++
    "amount REAL NOT NULL, " ++
    "vector BLOB NOT NULL, " ++
    "PRIMARY KEY (find_id, model_id, weights_sha256, place)" ++
    ");";

/// Create the find log tables when they are missing. Idempotent.
pub fn ensureTables(db: *c.sqlite3) Error!void {
    try exec(db, TABLES_SQL);
}

/// How far a find got. The names are what the `status` column holds.
pub const Status = enum {
    embedding,
    searching,
    done,
    failed,
    stopped,

    pub fn isFinal(self: Status) bool {
        return switch (self) {
            .embedding, .searching => false,
            .done, .failed, .stopped => true,
        };
    }

    fn parse(text: []const u8) Status {
        inline for (@typeInfo(Status).@"enum".fields) |field| {
            if (std.mem.eql(u8, text, field.name)) return @enumFromInt(field.value);
        }
        // A status this version does not know cannot be waited on.
        return .failed;
    }
};

/// A node as it was at one moment.
pub const Node = struct {
    gid: []const u8,
    /// Its place among the entry's topics, counted from 0.
    node_index: u32,
    /// Its path in the entry ("cause:/|see|/cassette:").
    path: []const u8,
    /// The entry's title.
    title: []const u8,
    /// The lines leading to the node and the node's own lines, as gtext.
    excerpt: []const u8,
    /// SHA-256 of the text the models read for the node.
    fingerprint: [FINGERPRINT_LEN]u8,

    /// The same node of the same entry (its text may differ).
    pub fn sameNode(self: Node, other: Node) bool {
        return self.node_index == other.node_index and
            std.mem.eql(u8, self.gid, other.gid) and
            std.mem.eql(u8, self.path, other.path);
    }
};

pub const Result = struct {
    node: Node,
    project_name: []const u8,
    final_score: f32,
    similarity: f32,
    rerank_score: f32,
    embedder_rank: u32,
};

pub const Correction = struct {
    node: Node,
    project_name: []const u8,
};

/// Where a find stands, for whoever waits on it.
pub const State = struct {
    status: Status,
    /// Why it failed or stopped; null otherwise.
    error_text: ?[]const u8,
};

pub const Find = struct {
    id: i64,
    query: []const u8,
    status: Status,
    error_text: ?[]const u8,
    /// Its corrections were confirmed.
    corrected: bool,
    /// Best first.
    results: []Result,
    corrections: []Correction,
};

/// Write the row of a find that starts now in process `pid`; returns its id.
pub fn startFind(db: *c.sqlite3, pid: i64, query: []const u8, project_id: ?i64, status: Status, now_ms: i64) Error!i64 {
    const stmt = try prepare(db, "INSERT INTO finds (started_at, pid, query, project_id, status) VALUES (?, ?, ?, ?, ?);");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, now_ms);
    _ = c.sqlite3_bind_int64(stmt, 2, pid);
    bindText(stmt, 3, query);
    if (project_id) |id| _ = c.sqlite3_bind_int64(stmt, 4, id) else _ = c.sqlite3_bind_null(stmt, 4);
    bindText(stmt, 5, @tagName(status));
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    return c.sqlite3_last_insert_rowid(db);
}

pub fn setStatus(db: *c.sqlite3, find_id: i64, status: Status) Error!void {
    const stmt = try prepare(db, "UPDATE finds SET status = ? WHERE id = ?;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, @tagName(status));
    _ = c.sqlite3_bind_int64(stmt, 2, find_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
}

/// Save the results of a find, best first, with a copy of each node, and
/// mark it done. All or nothing.
pub fn finishFind(db: *c.sqlite3, find_id: i64, results: []const Result, now_ms: i64) Error!void {
    try exec(db, "BEGIN IMMEDIATE TRANSACTION;");
    errdefer rollback(db);
    for (results, 0..) |result, place| {
        const node_id = try storeNode(db, result.node, now_ms);
        const stmt = try prepare(db, "INSERT INTO find_results (find_id, place, node_id, project_name, " ++
            "final_score, similarity, rerank_score, embedder_rank) VALUES (?, ?, ?, ?, ?, ?, ?, ?);");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, find_id);
        _ = c.sqlite3_bind_int64(stmt, 2, @intCast(place));
        _ = c.sqlite3_bind_int64(stmt, 3, node_id);
        bindText(stmt, 4, result.project_name);
        _ = c.sqlite3_bind_double(stmt, 5, result.final_score);
        _ = c.sqlite3_bind_double(stmt, 6, result.similarity);
        _ = c.sqlite3_bind_double(stmt, 7, result.rerank_score);
        _ = c.sqlite3_bind_int64(stmt, 8, result.embedder_rank);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    try end(db, find_id, .done, null, now_ms);
    try exec(db, "COMMIT;");
}

/// Mark a find failed or stopped (`status`), with why.
pub fn failFind(db: *c.sqlite3, find_id: i64, status: Status, message: []const u8, now_ms: i64) Error!void {
    try end(db, find_id, status, message, now_ms);
}

fn end(db: *c.sqlite3, find_id: i64, status: Status, message: ?[]const u8, now_ms: i64) Error!void {
    const stmt = try prepare(db, "UPDATE finds SET status = ?, error = ?, ended_at = ? WHERE id = ?;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, @tagName(status));
    if (message) |text| bindText(stmt, 2, text) else _ = c.sqlite3_bind_null(stmt, 2);
    _ = c.sqlite3_bind_int64(stmt, 3, now_ms);
    _ = c.sqlite3_bind_int64(stmt, 4, find_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
}

/// The id of the find process `pid` started at or after `since_ms`, the
/// latest if several; null when it has written none (yet).
pub fn findOfProcess(db: *c.sqlite3, pid: i64, since_ms: i64) Error!?i64 {
    const stmt = try prepare(db, "SELECT id FROM finds WHERE pid = ? AND started_at >= ? ORDER BY id DESC LIMIT 1;");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, pid);
    _ = c.sqlite3_bind_int64(stmt, 2, since_ms);
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => c.sqlite3_column_int64(stmt, 0),
        c.SQLITE_DONE => null,
        else => error.SqliteStepFailed,
    };
}

/// Where find `find_id` stands; null when there is no such find. The error
/// text belongs to `allocator`.
pub fn state(allocator: std.mem.Allocator, db: *c.sqlite3, find_id: i64) Error!?State {
    const stmt = try prepare(db, "SELECT status, error FROM finds WHERE id = ?;");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, find_id);
    switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => {},
        c.SQLITE_DONE => return null,
        else => return error.SqliteStepFailed,
    }
    return .{
        .status = Status.parse(columnText(stmt, 0)),
        .error_text = try optionalText(allocator, stmt, 1),
    };
}

/// Find `find_id` with its results and corrections; null when there is no
/// such find. Everything returned belongs to `allocator` (use an arena).
pub fn loadFind(allocator: std.mem.Allocator, db: *c.sqlite3, find_id: i64) Error!?Find {
    var find: Find = undefined;
    {
        const stmt = try prepare(db, "SELECT query, status, error, corrected_at FROM finds WHERE id = ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, find_id);
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return null,
            else => return error.SqliteStepFailed,
        }
        find = .{
            .id = find_id,
            .query = try allocator.dupe(u8, columnText(stmt, 0)),
            .status = Status.parse(columnText(stmt, 1)),
            .error_text = try optionalText(allocator, stmt, 2),
            .corrected = c.sqlite3_column_type(stmt, 3) != c.SQLITE_NULL,
            .results = &.{},
            .corrections = &.{},
        };
    }

    var results = std.ArrayList(Result).init(allocator);
    {
        const stmt = try prepare(db, "SELECT " ++ NODE_COLUMNS ++ ", r.project_name, r.final_score, r.similarity, " ++
            "r.rerank_score, r.embedder_rank FROM find_results r JOIN find_nodes n ON n.id = r.node_id " ++
            "WHERE r.find_id = ? ORDER BY r.place;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, find_id);
        while (try nextRow(stmt)) {
            try results.append(.{
                .node = try readNode(allocator, stmt),
                .project_name = try allocator.dupe(u8, columnText(stmt, NODE_COLUMN_COUNT)),
                .final_score = @floatCast(c.sqlite3_column_double(stmt, NODE_COLUMN_COUNT + 1)),
                .similarity = @floatCast(c.sqlite3_column_double(stmt, NODE_COLUMN_COUNT + 2)),
                .rerank_score = @floatCast(c.sqlite3_column_double(stmt, NODE_COLUMN_COUNT + 3)),
                .embedder_rank = @intCast(c.sqlite3_column_int64(stmt, NODE_COLUMN_COUNT + 4)),
            });
        }
    }
    find.results = results.items;

    var corrections = std.ArrayList(Correction).init(allocator);
    {
        const stmt = try prepare(db, "SELECT " ++ NODE_COLUMNS ++ ", k.project_name " ++
            "FROM find_corrections k JOIN find_nodes n ON n.id = k.node_id WHERE k.find_id = ? ORDER BY k.place;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, find_id);
        while (try nextRow(stmt)) {
            try corrections.append(.{
                .node = try readNode(allocator, stmt),
                .project_name = try allocator.dupe(u8, columnText(stmt, NODE_COLUMN_COUNT)),
            });
        }
    }
    find.corrections = corrections.items;
    return find;
}

/// One find as `am log -y find` lists it.
pub const Recent = struct {
    id: i64,
    started_at: i64,
    /// Null while it runs (or when its process ended without saying).
    ended_at: ?i64,
    query: []const u8,
    /// The project's name (also when it was deleted since); null: every project.
    project: ?[]const u8,
    status: Status,
    error_text: ?[]const u8,
    /// Its corrections were confirmed.
    corrected: bool,
    /// How many results it saved.
    results: u64,
};

/// The columns of `Recent`, read by `readRecent`.
const RECENT_SELECT = "SELECT f.id, f.started_at, f.ended_at, f.query, p.name, f.status, f.error, " ++
    "f.corrected_at, (SELECT COUNT(*) FROM find_results r WHERE r.find_id = f.id) " ++
    "FROM finds f LEFT JOIN projects p ON p.id = f.project_id ";

fn readRecent(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt) Error!Recent {
    return .{
        .id = c.sqlite3_column_int64(stmt, 0),
        .started_at = c.sqlite3_column_int64(stmt, 1),
        .ended_at = if (c.sqlite3_column_type(stmt, 2) == c.SQLITE_NULL) null else c.sqlite3_column_int64(stmt, 2),
        .query = try allocator.dupe(u8, columnText(stmt, 3)),
        .project = try optionalText(allocator, stmt, 4),
        .status = Status.parse(columnText(stmt, 5)),
        .error_text = try optionalText(allocator, stmt, 6),
        .corrected = c.sqlite3_column_type(stmt, 7) != c.SQLITE_NULL,
        .results = @intCast(c.sqlite3_column_int64(stmt, 8)),
    };
}

/// The `limit` latest finds, newest first. Everything returned belongs to
/// `allocator` (use an arena).
pub fn recent(allocator: std.mem.Allocator, db: *c.sqlite3, limit: usize) Error![]Recent {
    const stmt = try prepare(db, RECENT_SELECT ++ "ORDER BY f.id DESC LIMIT ?;");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, @intCast(@min(limit, std.math.maxInt(i64))));
    var items = std.ArrayList(Recent).init(allocator);
    while (try nextRow(stmt)) try items.append(try readRecent(allocator, stmt));
    return items.items;
}

/// Find `find_id` as `recent` lists it; null when there is no such find.
/// Everything returned belongs to `allocator` (use an arena).
pub fn summary(allocator: std.mem.Allocator, db: *c.sqlite3, find_id: i64) Error!?Recent {
    const stmt = try prepare(db, RECENT_SELECT ++ "WHERE f.id = ?;");
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_int64(stmt, 1, find_id);
    if (!try nextRow(stmt)) return null;
    return try readRecent(allocator, stmt);
}

/// Save the confirmed corrections of find `find_id`, in order, with a copy
/// of each node. A find corrected before has its corrections replaced, and
/// what was learned from them (with every model) dropped, so the next
/// `am find` learns from the new ones. All or nothing.
pub fn saveCorrections(db: *c.sqlite3, find_id: i64, items: []const Correction, now_ms: i64) Error!void {
    try exec(db, "BEGIN IMMEDIATE TRANSACTION;");
    errdefer rollback(db);
    {
        const stmt = try prepare(db, "SELECT 1 FROM finds WHERE id = ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, find_id);
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return error.FindNotFound,
            else => return error.SqliteStepFailed,
        }
    }
    for ([_][*:0]const u8{
        "DELETE FROM find_corrections WHERE find_id = ?;",
        "DELETE FROM find_learned_topics WHERE find_id = ?;",
        "DELETE FROM find_learned WHERE find_id = ?;",
    }) |sql| {
        const stmt = try prepare(db, sql);
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, find_id);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    for (items, 0..) |item, place| {
        const node_id = try storeNode(db, item.node, now_ms);
        const stmt = try prepare(db, "INSERT INTO find_corrections (find_id, place, node_id, project_name) VALUES (?, ?, ?, ?);");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, find_id);
        _ = c.sqlite3_bind_int64(stmt, 2, @intCast(place));
        _ = c.sqlite3_bind_int64(stmt, 3, node_id);
        bindText(stmt, 4, item.project_name);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    {
        const stmt = try prepare(db, "UPDATE finds SET corrected_at = ? WHERE id = ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, now_ms);
        _ = c.sqlite3_bind_int64(stmt, 2, find_id);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    try exec(db, "COMMIT;");
}

/// The embedding model a correction was learned with.
pub const LearnedModel = struct {
    model_id: []const u8,
    weights_sha256: []const u8,
};

/// What a topic of a learned correction is. The names are what the `role`
/// column holds.
pub const LearnedRole = enum {
    correct,
    wrong,

    fn parse(text: []const u8) ?LearnedRole {
        inline for (@typeInfo(LearnedRole).@"enum".fields) |field| {
            if (std.mem.eql(u8, text, field.name)) return @enumFromInt(field.value);
        }
        return null;
    }
};

pub const LearnedTopic = struct {
    role: LearnedRole,
    /// How far the topic's score is moved: up when correct, down when wrong.
    amount: f32,
    vector: []const f32,
};

/// What `am find` learned from one find whose corrections were confirmed.
pub const Learned = struct {
    find_id: i64,
    /// The string of that find. Read from the find; not written by `saveLearned`.
    query: []const u8,
    /// Empty when what was learned changes nothing.
    query_vector: []const f32,
    topics: []const LearnedTopic,
};

/// The ids of the finds whose corrections were confirmed and that are not
/// learned yet with `model`, in the order they were confirmed. The result
/// belongs to `allocator`.
pub fn unlearned(allocator: std.mem.Allocator, db: *c.sqlite3, model: LearnedModel) Error![]i64 {
    const stmt = try prepare(db, "SELECT f.id FROM finds f WHERE f.corrected_at IS NOT NULL AND NOT EXISTS (" ++
        "SELECT 1 FROM find_learned l WHERE l.find_id = f.id AND l.model_id = ? AND l.weights_sha256 = ?) " ++
        "ORDER BY f.corrected_at, f.id;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, model.model_id);
    bindText(stmt, 2, model.weights_sha256);
    var ids = std.ArrayList(i64).init(allocator);
    errdefer ids.deinit();
    while (try nextRow(stmt)) try ids.append(c.sqlite3_column_int64(stmt, 0));
    return try ids.toOwnedSlice();
}

/// Keep what was learned from find `item.find_id` with `model`. Learned
/// once per find and model: when it is there already, nothing is written.
/// All or nothing.
pub fn saveLearned(db: *c.sqlite3, model: LearnedModel, item: Learned, now_ms: i64) Error!void {
    try exec(db, "BEGIN IMMEDIATE TRANSACTION;");
    errdefer rollback(db);
    {
        const stmt = try prepare(db, "INSERT OR IGNORE INTO find_learned " ++
            "(find_id, model_id, weights_sha256, learned_at, query_vector) VALUES (?, ?, ?, ?, ?);");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, item.find_id);
        bindText(stmt, 2, model.model_id);
        bindText(stmt, 3, model.weights_sha256);
        _ = c.sqlite3_bind_int64(stmt, 4, now_ms);
        bindVector(stmt, 5, item.query_vector);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    // Another process learned it first: its topics are there already.
    if (c.sqlite3_changes(db) > 0) {
        for (item.topics, 0..) |topic, place| {
            const stmt = try prepare(db, "INSERT INTO find_learned_topics " ++
                "(find_id, model_id, weights_sha256, place, role, amount, vector) VALUES (?, ?, ?, ?, ?, ?, ?);");
            defer _ = c.sqlite3_finalize(stmt);
            _ = c.sqlite3_bind_int64(stmt, 1, item.find_id);
            bindText(stmt, 2, model.model_id);
            bindText(stmt, 3, model.weights_sha256);
            _ = c.sqlite3_bind_int64(stmt, 4, @intCast(place));
            bindText(stmt, 5, @tagName(topic.role));
            _ = c.sqlite3_bind_double(stmt, 6, topic.amount);
            bindVector(stmt, 7, topic.vector);
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
        }
    }
    try exec(db, "COMMIT;");
}

/// Everything learned with `model`, in the order of the finds it was
/// learned from. Everything returned belongs to `allocator` (use an arena).
pub fn loadLearned(allocator: std.mem.Allocator, db: *c.sqlite3, model: LearnedModel) Error![]Learned {
    var items = std.ArrayList(Learned).init(allocator);
    {
        const stmt = try prepare(db, "SELECT l.find_id, f.query, l.query_vector FROM find_learned l " ++
            "JOIN finds f ON f.id = l.find_id WHERE l.model_id = ? AND l.weights_sha256 = ? ORDER BY l.find_id;");
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, model.model_id);
        bindText(stmt, 2, model.weights_sha256);
        while (try nextRow(stmt)) {
            try items.append(.{
                .find_id = c.sqlite3_column_int64(stmt, 0),
                .query = try allocator.dupe(u8, columnText(stmt, 1)),
                .query_vector = try columnVector(allocator, stmt, 2),
                .topics = &.{},
            });
        }
    }
    for (items.items) |*item| {
        const stmt = try prepare(db, "SELECT role, amount, vector FROM find_learned_topics " ++
            "WHERE find_id = ? AND model_id = ? AND weights_sha256 = ? ORDER BY place;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, item.find_id);
        bindText(stmt, 2, model.model_id);
        bindText(stmt, 3, model.weights_sha256);
        var topics = std.ArrayList(LearnedTopic).init(allocator);
        while (try nextRow(stmt)) {
            // A role this version does not know moves nothing.
            const role = LearnedRole.parse(columnText(stmt, 0)) orelse continue;
            try topics.append(.{
                .role = role,
                .amount = @floatCast(c.sqlite3_column_double(stmt, 1)),
                .vector = try columnVector(allocator, stmt, 2),
            });
        }
        item.topics = topics.items;
    }
    return items.items;
}

/// Bind a vector as its 32-bit floats. An empty one is an empty blob, not NULL.
fn bindVector(stmt: *c.sqlite3_stmt, index: c_int, vector: []const f32) void {
    const bytes = std.mem.sliceAsBytes(vector);
    if (bytes.len == 0) {
        _ = c.sqlite3_bind_zeroblob(stmt, index, 0);
    } else {
        _ = c.sqlite3_bind_blob(stmt, index, bytes.ptr, @intCast(bytes.len), null);
    }
}

/// The vector in a blob column, copied for `allocator`.
fn columnVector(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) Error![]f32 {
    const blob = c.sqlite3_column_blob(stmt, col);
    const blob_len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    const count = blob_len / @sizeOf(f32);
    const vector = try allocator.alloc(f32, count);
    if (count > 0 and blob != null) {
        const bytes: [*]const u8 = @ptrCast(blob.?);
        @memcpy(std.mem.sliceAsBytes(vector), bytes[0 .. count * @sizeOf(f32)]);
    }
    return vector;
}

/// The id of this version of `node`, stored now if it was not yet.
fn storeNode(db: *c.sqlite3, node: Node, now_ms: i64) Error!i64 {
    const hex = std.fmt.bytesToHex(node.fingerprint, .lower);
    {
        const stmt = try prepare(db, "INSERT OR IGNORE INTO find_nodes " ++
            "(gid, node_index, path, title, excerpt, fingerprint, created_at) VALUES (?, ?, ?, ?, ?, ?, ?);");
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, node.gid);
        _ = c.sqlite3_bind_int64(stmt, 2, node.node_index);
        bindText(stmt, 3, node.path);
        bindText(stmt, 4, node.title);
        bindText(stmt, 5, node.excerpt);
        bindText(stmt, 6, &hex);
        _ = c.sqlite3_bind_int64(stmt, 7, now_ms);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }
    const stmt = try prepare(db, "SELECT id FROM find_nodes WHERE gid = ? AND node_index = ? AND fingerprint = ?;");
    defer _ = c.sqlite3_finalize(stmt);
    bindText(stmt, 1, node.gid);
    _ = c.sqlite3_bind_int64(stmt, 2, node.node_index);
    bindText(stmt, 3, &hex);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.SqliteStepFailed;
    return c.sqlite3_column_int64(stmt, 0);
}

const NODE_COLUMNS = "n.gid, n.node_index, n.path, n.title, n.excerpt, n.fingerprint";
const NODE_COLUMN_COUNT = 6;

fn readNode(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt) Error!Node {
    var fingerprint = [_]u8{0} ** FINGERPRINT_LEN;
    _ = std.fmt.hexToBytes(&fingerprint, columnText(stmt, 5)) catch {};
    return .{
        .gid = try allocator.dupe(u8, columnText(stmt, 0)),
        .node_index = @intCast(c.sqlite3_column_int64(stmt, 1)),
        .path = try allocator.dupe(u8, columnText(stmt, 2)),
        .title = try allocator.dupe(u8, columnText(stmt, 3)),
        .excerpt = try allocator.dupe(u8, columnText(stmt, 4)),
        .fingerprint = fingerprint,
    };
}

fn optionalText(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) Error!?[]const u8 {
    if (c.sqlite3_column_type(stmt, col) == c.SQLITE_NULL) return null;
    return try allocator.dupe(u8, columnText(stmt, col));
}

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
    return db.?;
}

fn testNode(gid: []const u8, index: u32, path: []const u8, text: []const u8) Node {
    var fingerprint: [FINGERPRINT_LEN]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &fingerprint, .{});
    return .{ .gid = gid, .node_index = index, .path = path, .title = "bike", .excerpt = text, .fingerprint = fingerprint };
}

fn countRows(db: *c.sqlite3, sql: [*:0]const u8) !i64 {
    const stmt = try prepare(db, sql);
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.TestNoRow;
    return c.sqlite3_column_int64(stmt, 0);
}

test "a find is written when it starts and its results, with node copies, when it ends" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const id = try startFind(db, 4242, "worn teeth", 3, .embedding, 1000);
    try testing.expectEqual(@as(?i64, id), try findOfProcess(db, 4242, 1000));
    try testing.expectEqual(@as(?i64, null), try findOfProcess(db, 4242, 1001));
    try testing.expectEqual(@as(?i64, null), try findOfProcess(db, 7, 0));
    try testing.expectEqual(Status.embedding, (try state(a, db, id)).?.status);

    try setStatus(db, id, .searching);
    try testing.expectEqual(Status.searching, (try state(a, db, id)).?.status);

    const results = [_]Result{
        .{ .node = testNode("g1", 1, "cause:/|see|/cassette:", "teeth"), .project_name = "docs", .final_score = 20.5, .similarity = 0.6, .rerank_score = 2.5, .embedder_rank = 2 },
        .{ .node = testNode("g2", 0, "fix:", "replace"), .project_name = "docs", .final_score = 10, .similarity = 0.3, .rerank_score = 1, .embedder_rank = 1 },
    };
    try finishFind(db, id, &results, 2000);

    const find = (try loadFind(a, db, id)).?;
    try testing.expectEqual(Status.done, find.status);
    try testing.expect(find.error_text == null);
    try testing.expect(!find.corrected);
    try testing.expectEqualStrings("worn teeth", find.query);
    try testing.expectEqual(@as(usize, 2), find.results.len);
    try testing.expectEqualStrings("g1", find.results[0].node.gid);
    try testing.expectEqualStrings("cause:/|see|/cassette:", find.results[0].node.path);
    try testing.expectEqualStrings("teeth", find.results[0].node.excerpt);
    try testing.expectEqual(@as(u32, 1), find.results[0].node.node_index);
    try testing.expectEqual(results[0].node.fingerprint, find.results[0].node.fingerprint);
    try testing.expectApproxEqAbs(@as(f32, 20.5), find.results[0].final_score, 0.0001);
    try testing.expectEqual(@as(u32, 2), find.results[0].embedder_rank);
    try testing.expectEqualStrings("g2", find.results[1].node.gid);
}

test "recent finds: newest first, with project name, status, results and corrections" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    try exec(db, "CREATE TABLE projects (" ++ projects_schema.PROJECTS_TABLE_COLUMNS ++ ");" ++
        "INSERT INTO projects (id, name, created_at) VALUES (3, 'docs', 1);");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const first = try startFind(db, 1, "chain", 3, .searching, 10);
    try finishFind(db, first, &.{.{ .node = testNode("g1", 0, "fix:", "oil"), .project_name = "docs", .final_score = 1, .similarity = 0, .rerank_score = 1, .embedder_rank = 1 }}, 11);
    try saveCorrections(db, first, &.{.{ .node = testNode("g1", 0, "fix:", "oil"), .project_name = "docs" }}, 12);
    const second = try startFind(db, 1, "bread", null, .embedding, 20);
    try failFind(db, second, .failed, "no model", 21);

    const all = try recent(a, db, 10);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqual(second, all[0].id);
    try testing.expect(all[0].project == null);
    try testing.expectEqual(Status.failed, all[0].status);
    try testing.expectEqualStrings("no model", all[0].error_text.?);
    try testing.expectEqual(@as(u64, 0), all[0].results);
    try testing.expectEqualStrings("docs", all[1].project.?);
    try testing.expect(all[1].corrected);
    try testing.expectEqual(@as(u64, 1), all[1].results);
    try testing.expectEqual(@as(?i64, 11), all[1].ended_at);

    try testing.expectEqual(@as(usize, 1), (try recent(a, db, 1)).len);

    // One find by its id: the same as in the list.
    const one = (try summary(a, db, first)).?;
    try testing.expectEqual(first, one.id);
    try testing.expectEqualStrings("chain", one.query);
    try testing.expectEqualStrings("docs", one.project.?);
    try testing.expectEqual(@as(u64, 1), one.results);
    try testing.expect((try summary(a, db, 999)) == null);
}

test "the same version of a node is stored once, a changed one again" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);

    const node = testNode("g1", 0, "fix:", "replace both");
    const first = try startFind(db, 1, "a", null, .searching, 10);
    try finishFind(db, first, &.{.{ .node = node, .project_name = "docs", .final_score = 1, .similarity = 0, .rerank_score = 1, .embedder_rank = 1 }}, 11);
    const second = try startFind(db, 1, "b", null, .searching, 12);
    try finishFind(db, second, &.{.{ .node = node, .project_name = "docs", .final_score = 1, .similarity = 0, .rerank_score = 1, .embedder_rank = 1 }}, 13);
    try testing.expectEqual(@as(i64, 1), try countRows(db, "SELECT COUNT(*) FROM find_nodes;"));

    const changed = testNode("g1", 0, "fix:", "replace the chain");
    const third = try startFind(db, 1, "c", null, .searching, 14);
    try finishFind(db, third, &.{.{ .node = changed, .project_name = "docs", .final_score = 1, .similarity = 0, .rerank_score = 1, .embedder_rank = 1 }}, 15);
    try testing.expectEqual(@as(i64, 2), try countRows(db, "SELECT COUNT(*) FROM find_nodes;"));
}

test "a failed or stopped find keeps why" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const id = try startFind(db, 5, "x", null, .searching, 1);
    try failFind(db, id, .failed, "a model package is missing", 2);
    const got = (try state(arena.allocator(), db, id)).?;
    try testing.expectEqual(Status.failed, got.status);
    try testing.expectEqualStrings("a model package is missing", got.error_text.?);
    try testing.expect(got.status.isFinal());
    try testing.expect(!Status.searching.isFinal());

    const stopped = try startFind(db, 5, "y", null, .embedding, 3);
    try failFind(db, stopped, .stopped, "stopped", 4);
    try testing.expectEqual(Status.stopped, (try state(arena.allocator(), db, stopped)).?.status);
    try testing.expect((try state(arena.allocator(), db, 999)) == null);
}

test "corrections are saved in order, with node copies; saved again they replace the old" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const id = try startFind(db, 9, "chain", null, .searching, 1);
    try finishFind(db, id, &.{}, 2);
    const items = [_]Correction{
        .{ .node = testNode("g7", 2, "a:/|b|/c:", "c text"), .project_name = "notes" },
        .{ .node = testNode("g3", 0, "x:", "x text"), .project_name = "docs" },
    };
    try saveCorrections(db, id, &items, 3);

    const find = (try loadFind(arena.allocator(), db, id)).?;
    try testing.expect(find.corrected);
    try testing.expectEqual(@as(usize, 0), find.results.len);
    try testing.expectEqual(@as(usize, 2), find.corrections.len);
    try testing.expectEqualStrings("g7", find.corrections[0].node.gid);
    try testing.expectEqualStrings("notes", find.corrections[0].project_name);
    try testing.expectEqualStrings("g3", find.corrections[1].node.gid);

    try testing.expectError(error.FindNotFound, saveCorrections(db, 999, &items, 4));
    // Nothing of the refused save was kept.
    try testing.expectEqual(@as(i64, 2), try countRows(db, "SELECT COUNT(*) FROM find_corrections;"));

    // Learned, then corrected again: the new list replaces the old one and
    // what was learned is dropped, so the find waits to be learned again.
    try saveLearned(db, TEST_MODEL, .{ .find_id = id, .query = "", .query_vector = &.{ 0, 1 }, .topics = &.{.{ .role = .correct, .amount = 1, .vector = &.{ 0, 1 } }} }, 5);
    try testing.expectEqual(@as(usize, 0), (try unlearned(arena.allocator(), db, TEST_MODEL)).len);
    try saveCorrections(db, id, items[1..], 6);
    const again = (try loadFind(arena.allocator(), db, id)).?;
    try testing.expectEqual(@as(usize, 1), again.corrections.len);
    try testing.expectEqualStrings("g3", again.corrections[0].node.gid);
    try testing.expectEqual(@as(i64, 0), try countRows(db, "SELECT COUNT(*) FROM find_learned;"));
    try testing.expectEqual(@as(i64, 0), try countRows(db, "SELECT COUNT(*) FROM find_learned_topics;"));
    try testing.expectEqual(@as(usize, 1), (try unlearned(arena.allocator(), db, TEST_MODEL)).len);
}

const TEST_MODEL = LearnedModel{ .model_id = "embedder-a", .weights_sha256 = "aaaa" };
const OTHER_MODEL = LearnedModel{ .model_id = "embedder-b", .weights_sha256 = "bbbb" };

test "a confirmed find waits to be learned, once per model, and what is learned comes back" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A find that was not corrected is not waiting.
    const plain = try startFind(db, 1, "plain", null, .searching, 1);
    try finishFind(db, plain, &.{}, 2);
    const id = try startFind(db, 1, "oil chain", null, .searching, 3);
    try finishFind(db, id, &.{}, 4);
    try testing.expectEqual(@as(usize, 0), (try unlearned(a, db, TEST_MODEL)).len);

    try saveCorrections(db, id, &.{.{ .node = testNode("g1", 0, "a:", "a text"), .project_name = "docs" }}, 5);
    const waiting = try unlearned(a, db, TEST_MODEL);
    try testing.expectEqual(@as(usize, 1), waiting.len);
    try testing.expectEqual(id, waiting[0]);

    const topics = [_]LearnedTopic{
        .{ .role = .correct, .amount = 1.5, .vector = &.{ 0.6, 0.8 } },
        .{ .role = .wrong, .amount = 2.25, .vector = &.{ 1, 0 } },
    };
    try saveLearned(db, TEST_MODEL, .{ .find_id = id, .query = "", .query_vector = &.{ 0, 1 }, .topics = &topics }, 6);

    // Learned with this model; with another it still waits.
    try testing.expectEqual(@as(usize, 0), (try unlearned(a, db, TEST_MODEL)).len);
    try testing.expectEqual(@as(usize, 1), (try unlearned(a, db, OTHER_MODEL)).len);
    try testing.expectEqual(@as(usize, 0), (try loadLearned(a, db, OTHER_MODEL)).len);

    const learned = try loadLearned(a, db, TEST_MODEL);
    try testing.expectEqual(@as(usize, 1), learned.len);
    try testing.expectEqual(id, learned[0].find_id);
    try testing.expectEqualStrings("oil chain", learned[0].query);
    try testing.expectEqualSlices(f32, &.{ 0, 1 }, learned[0].query_vector);
    try testing.expectEqual(@as(usize, 2), learned[0].topics.len);
    try testing.expectEqual(LearnedRole.correct, learned[0].topics[0].role);
    try testing.expectEqual(@as(f32, 1.5), learned[0].topics[0].amount);
    try testing.expectEqualSlices(f32, &.{ 0.6, 0.8 }, learned[0].topics[0].vector);
    try testing.expectEqual(LearnedRole.wrong, learned[0].topics[1].role);
    try testing.expectEqual(@as(f32, 2.25), learned[0].topics[1].amount);

    // Saving it again changes nothing.
    try saveLearned(db, TEST_MODEL, .{ .find_id = id, .query = "", .query_vector = &.{ 1, 1 }, .topics = &topics }, 7);
    try testing.expectEqual(@as(i64, 1), try countRows(db, "SELECT COUNT(*) FROM find_learned;"));
    try testing.expectEqual(@as(i64, 2), try countRows(db, "SELECT COUNT(*) FROM find_learned_topics;"));
    try testing.expectEqualSlices(f32, &.{ 0, 1 }, (try loadLearned(a, db, TEST_MODEL))[0].query_vector);
}

test "what was learned can be nothing: no vector and no topics" {
    const db = try openLog();
    defer _ = c.sqlite3_close(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const id = try startFind(db, 1, "x", null, .searching, 1);
    try finishFind(db, id, &.{}, 2);
    try saveCorrections(db, id, &.{.{ .node = testNode("g1", 0, "a:", "a text"), .project_name = "docs" }}, 3);
    try saveLearned(db, TEST_MODEL, .{ .find_id = id, .query = "", .query_vector = &.{}, .topics = &.{} }, 4);

    try testing.expectEqual(@as(usize, 0), (try unlearned(a, db, TEST_MODEL)).len);
    const learned = try loadLearned(a, db, TEST_MODEL);
    try testing.expectEqual(@as(usize, 1), learned.len);
    try testing.expectEqual(@as(usize, 0), learned[0].query_vector.len);
    try testing.expectEqual(@as(usize, 0), learned[0].topics.len);
}

test "the same node is the same entry, place and path, whatever its text" {
    const a = testNode("g1", 1, "c:", "one");
    try testing.expect(a.sameNode(testNode("g1", 1, "c:", "two")));
    try testing.expect(!a.sameNode(testNode("g1", 2, "c:", "one")));
    try testing.expect(!a.sameNode(testNode("g2", 1, "c:", "one")));
    try testing.expect(!a.sameNode(testNode("g1", 1, "d:", "one")));
}
