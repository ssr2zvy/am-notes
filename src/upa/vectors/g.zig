//! Stored embeddings of g-entries, kept in their own SQLite file
//! (`vin/am.index.db` by default) and never in am.db.
//!
//! Everything here is derived from the entries and can be rebuilt with
//! `am embed`, so the file may be deleted at any time. A g-entry is
//! embedded as several texts (the caller decides which; `am embed` makes one
//! per topic), numbered from 0 in the order they stand in the entry. One row
//! per text, keyed by gid and that number (`node`): which model wrote it, a
//! hash of the text that was embedded, and the vector packed as one signed
//! byte per number plus one scale factor.
//!
//! Vectors are normalised to unit length before packing, so the dot product
//! of a unit query with an unpacked row is their cosine similarity.
//!
//! This module knows nothing about flow or the entry database; the caller
//! passes the path. It is its own test root (in-memory databases).

const std = @import("std");

pub const c = @cImport({
    @cInclude("sqlite3.h");
});

/// Stored in `PRAGMA user_version`. A file written by a newer layout is
/// refused; one written by an older layout is emptied and rebuilt (version 1
/// had one row per entry, which cannot be read as one row per text).
pub const SCHEMA_VERSION: i32 = 2;
/// Longest gid a row may carry.
pub const GID_MAX: usize = 32;
pub const CONTENT_HASH_LEN: usize = 32;

pub const Error = error{
    OpenFailed,
    SchemaUnsupported,
    PrepareFailed,
    StepFailed,
    InvalidVector,
    InvalidRow,
    OutOfMemory,
};

/// The exact model build that wrote a row. Rows from another build are never
/// compared with a query from this one.
pub const Model = struct {
    model_id: []const u8,
    weights_sha256: []const u8,
};

pub const Meta = struct {
    /// SHA-256 of the text that was embedded.
    content_sha256: [CONTENT_HASH_LEN]u8,
    /// True when the row was written by the model asked about.
    same_model: bool,
    /// The project the row is stored under.
    project_id: i64,
};

pub const PutRow = struct {
    gid: []const u8,
    /// Which of the entry's texts this is, counted from 0.
    node: u32,
    project_id: i64,
    model: Model,
    content_sha256: [CONTENT_HASH_LEN]u8,
    token_count: u32,
    truncated: bool,
    vector: []const f32,
};

pub const Neighbor = struct {
    gid_buf: [GID_MAX]u8 = undefined,
    gid_len: u8 = 0,
    /// Which of the entry's texts the vector belongs to, counted from 0.
    node: u32 = 0,
    /// Cosine similarity to the query.
    similarity: f32 = 0,
    truncated: bool = false,

    pub fn gid(self: *const Neighbor) []const u8 {
        return self.gid_buf[0..self.gid_len];
    }
};

const SCHEMA_SQL =
    "CREATE TABLE IF NOT EXISTS entry_vectors (" ++
    "gid TEXT NOT NULL, " ++
    "node INTEGER NOT NULL, " ++
    "project_id INTEGER NOT NULL, " ++
    "model_id TEXT NOT NULL, " ++
    "weights_sha256 TEXT NOT NULL, " ++
    "content_sha256 BLOB NOT NULL, " ++
    "token_count INTEGER NOT NULL, " ++
    "truncated INTEGER NOT NULL, " ++
    "scale REAL NOT NULL, " ++
    "vector BLOB NOT NULL, " ++
    "embedded_at INTEGER NOT NULL, " ++
    "PRIMARY KEY (gid, node)" ++
    ");" ++
    "CREATE INDEX IF NOT EXISTS idx_entry_vectors_project ON entry_vectors(project_id);" ++
    // When the last completed `am embed` of a project began, per model.
    "CREATE TABLE IF NOT EXISTS embed_runs (" ++
    "project_id INTEGER NOT NULL, " ++
    "model_id TEXT NOT NULL, " ++
    "weights_sha256 TEXT NOT NULL, " ++
    "started_at INTEGER NOT NULL, " ++
    "PRIMARY KEY (project_id, model_id, weights_sha256)" ++
    ");";

/// Replaces whatever layout the file has with the current one, empty. Run in
/// one transaction, so a failure leaves the file as it was.
const REBUILD_SQL = "BEGIN IMMEDIATE;" ++
    "DROP TABLE IF EXISTS entry_vectors;" ++
    "DROP TABLE IF EXISTS embed_runs;" ++
    SCHEMA_SQL ++
    std.fmt.comptimePrint("PRAGMA user_version = {d};", .{SCHEMA_VERSION}) ++
    "COMMIT;";

fn prepare(db: *c.sqlite3, sql: [*c]const u8) Error!*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
        if (stmt) |s| _ = c.sqlite3_finalize(s);
        return error.PrepareFailed;
    }
    return stmt.?;
}

fn bindText(stmt: *c.sqlite3_stmt, index: c_int, text: []const u8) void {
    _ = c.sqlite3_bind_text(stmt, index, text.ptr, @intCast(text.len), null);
}

fn bindBlob(stmt: *c.sqlite3_stmt, index: c_int, bytes: []const u8) void {
    _ = c.sqlite3_bind_blob(stmt, index, bytes.ptr, @intCast(bytes.len), null);
}

fn bindModel(stmt: *c.sqlite3_stmt, first_index: c_int, model: Model) void {
    bindText(stmt, first_index, model.model_id);
    bindText(stmt, first_index + 1, model.weights_sha256);
}

/// Text of a column; valid until the statement is stepped or finalized.
fn columnText(stmt: *c.sqlite3_stmt, col: c_int) []const u8 {
    const ptr: [*c]const u8 = c.sqlite3_column_text(stmt, col);
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, col));
    if (ptr == null or len == 0) return "";
    return ptr[0..len];
}

const Quantized = struct {
    /// One signed byte per number, stored as raw bytes.
    bytes: []u8,
    /// Multiply an unpacked byte by this to get the unit-length number back.
    scale: f64,
};

/// Length of `vector`. An empty, non-finite or all-zero vector is refused.
fn vectorNorm(vector: []const f32) Error!f64 {
    if (vector.len == 0) return error.InvalidVector;
    var sum_squares: f64 = 0;
    for (vector) |x| {
        if (!std.math.isFinite(x)) return error.InvalidVector;
        sum_squares += @as(f64, x) * @as(f64, x);
    }
    const norm = @sqrt(sum_squares);
    if (!(norm > 0)) return error.InvalidVector;
    return norm;
}

/// Unit-length copy of `vector`; the caller frees it.
fn unitCopy(allocator: std.mem.Allocator, vector: []const f32) Error![]f32 {
    const norm = try vectorNorm(vector);
    const unit = allocator.alloc(f32, vector.len) catch return error.OutOfMemory;
    for (vector, 0..) |x, i| unit[i] = @floatCast(@as(f64, x) / norm);
    return unit;
}

/// Score the row under `stmt` (columns gid, node, scale, truncated, vector)
/// against a unit-length query. Null when the row cannot be compared with it.
fn scoreRow(stmt: *c.sqlite3_stmt, unit: []const f32) ?Neighbor {
    const row_gid = columnText(stmt, 0);
    if (row_gid.len == 0 or row_gid.len > GID_MAX) return null;
    var item = Neighbor{};
    @memcpy(item.gid_buf[0..row_gid.len], row_gid);
    item.gid_len = @intCast(row_gid.len);
    item.node = std.math.cast(u32, c.sqlite3_column_int64(stmt, 1)) orelse return null;

    const scale: f32 = @floatCast(c.sqlite3_column_double(stmt, 2));
    item.truncated = c.sqlite3_column_int(stmt, 3) != 0;

    const blob = c.sqlite3_column_blob(stmt, 4);
    const blob_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
    // A row of another width cannot be compared with this query.
    if (blob == null or blob_len != unit.len) return null;
    const bytes: [*]const u8 = @ptrCast(blob.?);

    var dot: f32 = 0;
    for (unit, 0..) |u, i| {
        const level: i8 = @bitCast(bytes[i]);
        dot += u * @as(f32, @floatFromInt(level));
    }
    item.similarity = dot * scale;
    if (!std.math.isFinite(item.similarity)) return null;
    return item;
}

/// Normalise `vector` to unit length and pack it one byte per number.
fn quantize(allocator: std.mem.Allocator, vector: []const f32) Error!Quantized {
    const norm = try vectorNorm(vector);

    var largest: f64 = 0;
    for (vector) |x| largest = @max(largest, @abs(@as(f64, x)) / norm);
    const scale = largest / 127.0;

    const bytes = allocator.alloc(u8, vector.len) catch return error.OutOfMemory;
    for (vector, 0..) |x, i| {
        const unit = @as(f64, x) / norm;
        const level: i8 = @intFromFloat(std.math.clamp(@round(unit / scale), -127.0, 127.0));
        bytes[i] = @bitCast(level);
    }
    return .{ .bytes = bytes, .scale = scale };
}

/// True when `a` goes before `b`: the more similar first; equal similarities
/// by gid, then node, so the order does not depend on how rows are stored.
fn nearer(a: *const Neighbor, b: *const Neighbor) bool {
    if (a.similarity != b.similarity) return a.similarity > b.similarity;
    return switch (std.mem.order(u8, a.gid(), b.gid())) {
        .lt => true,
        .gt => false,
        .eq => a.node < b.node,
    };
}

/// Keep `top` sorted best first and no longer than `k`.
fn insertTop(top: *std.ArrayList(Neighbor), k: usize, item: Neighbor) Error!void {
    if (top.items.len == k and !nearer(&item, &top.items[k - 1])) return;
    var pos: usize = top.items.len;
    while (pos > 0 and nearer(&item, &top.items[pos - 1])) : (pos -= 1) {}
    if (top.items.len == k) _ = top.pop();
    top.insert(pos, item) catch return error.OutOfMemory;
}

pub const Store = struct {
    db: *c.sqlite3,

    /// Open (creating if needed) the vector file at `path`. `":memory:"` gives
    /// a private in-memory store.
    pub fn open(path: [:0]const u8, busy_timeout_ms: u32) Error!Store {
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open(path.ptr, &db) != c.SQLITE_OK or db == null) {
            if (db) |d| _ = c.sqlite3_close(d);
            return error.OpenFailed;
        }
        var store = Store{ .db = db.? };
        errdefer store.close();

        _ = c.sqlite3_exec(store.db, "PRAGMA journal_mode=WAL;", null, null, null);
        _ = c.sqlite3_exec(store.db, "PRAGMA synchronous=NORMAL;", null, null, null);
        const timeout: c_int = @intCast(@min(busy_timeout_ms, 60_000));
        _ = c.sqlite3_busy_timeout(store.db, timeout);

        try store.ensureSchema();
        return store;
    }

    pub fn close(self: *Store) void {
        _ = c.sqlite3_exec(self.db, "PRAGMA wal_checkpoint(TRUNCATE);", null, null, null);
        _ = c.sqlite3_close(self.db);
    }

    fn ensureSchema(self: *Store) Error!void {
        const version = try self.userVersion();
        if (version > SCHEMA_VERSION) return error.SchemaUnsupported;
        if (version == SCHEMA_VERSION) {
            if (c.sqlite3_exec(self.db, SCHEMA_SQL, null, null, null) != c.SQLITE_OK) return error.StepFailed;
            return;
        }
        // A new file, or one of an older layout. Its rows are derived from
        // the entries, so they are dropped and `am embed` makes them again.
        if (c.sqlite3_exec(self.db, REBUILD_SQL, null, null, null) != c.SQLITE_OK) {
            _ = c.sqlite3_exec(self.db, "ROLLBACK;", null, null, null);
            return error.StepFailed;
        }
    }

    fn userVersion(self: *Store) Error!i32 {
        const stmt = try prepare(self.db, "PRAGMA user_version;");
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
        return @intCast(c.sqlite3_column_int(stmt, 0));
    }

    /// Null when that text of the entry has no stored vector (or its row is
    /// unreadable, which is treated the same so the text is embedded again).
    pub fn getMeta(self: *Store, gid: []const u8, node: u32, model: Model) Error!?Meta {
        const stmt = try prepare(
            self.db,
            "SELECT content_sha256, model_id, weights_sha256, project_id FROM entry_vectors WHERE gid = ? AND node = ?;",
        );
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, gid);
        _ = c.sqlite3_bind_int64(stmt, 2, node);
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => {},
            c.SQLITE_DONE => return null,
            else => return error.StepFailed,
        }

        const hash_ptr = c.sqlite3_column_blob(stmt, 0);
        const hash_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        if (hash_ptr == null or hash_len != CONTENT_HASH_LEN) return null;
        const hash_bytes: [*]const u8 = @ptrCast(hash_ptr.?);

        var meta = Meta{
            .content_sha256 = undefined,
            .same_model = false,
            .project_id = c.sqlite3_column_int64(stmt, 3),
        };
        @memcpy(&meta.content_sha256, hash_bytes[0..CONTENT_HASH_LEN]);
        meta.same_model = std.mem.eql(u8, columnText(stmt, 1), model.model_id) and
            std.mem.eql(u8, columnText(stmt, 2), model.weights_sha256);
        return meta;
    }

    /// Store (or replace) the vector of one text of an entry. `allocator` is
    /// used only for a temporary packed copy.
    pub fn put(self: *Store, allocator: std.mem.Allocator, row: PutRow) Error!void {
        if (row.gid.len == 0 or row.gid.len > GID_MAX) return error.InvalidRow;
        const quantized = try quantize(allocator, row.vector);
        defer allocator.free(quantized.bytes);

        const stmt = try prepare(
            self.db,
            "INSERT OR REPLACE INTO entry_vectors " ++
                "(gid, node, project_id, model_id, weights_sha256, content_sha256, token_count, truncated, scale, vector, embedded_at) " ++
                "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        );
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, row.gid);
        _ = c.sqlite3_bind_int64(stmt, 2, row.node);
        _ = c.sqlite3_bind_int64(stmt, 3, row.project_id);
        bindModel(stmt, 4, row.model);
        bindBlob(stmt, 6, &row.content_sha256);
        _ = c.sqlite3_bind_int64(stmt, 7, row.token_count);
        _ = c.sqlite3_bind_int(stmt, 8, @intFromBool(row.truncated));
        _ = c.sqlite3_bind_double(stmt, 9, quantized.scale);
        bindBlob(stmt, 10, quantized.bytes);
        _ = c.sqlite3_bind_int64(stmt, 11, std.time.milliTimestamp());
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    }

    /// File every vector of an entry under `project_id` (the entry moved);
    /// returns how many rows changed.
    pub fn setProject(self: *Store, gid: []const u8, project_id: i64) Error!u64 {
        const stmt = try prepare(self.db, "UPDATE entry_vectors SET project_id = ? WHERE gid = ? AND project_id != ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, project_id);
        bindText(stmt, 2, gid);
        _ = c.sqlite3_bind_int64(stmt, 3, project_id);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
        return @intCast(c.sqlite3_changes(self.db));
    }

    /// Drop every vector of an entry; returns how many were dropped.
    pub fn remove(self: *Store, gid: []const u8) Error!u64 {
        return self.removeNodesFrom(gid, 0);
    }

    /// Drop the vectors of an entry's texts numbered `first_node` and up
    /// (those left over when the entry now has fewer texts); returns how
    /// many were dropped.
    pub fn removeNodesFrom(self: *Store, gid: []const u8, first_node: u32) Error!u64 {
        const stmt = try prepare(self.db, "DELETE FROM entry_vectors WHERE gid = ? AND node >= ?;");
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, gid);
        _ = c.sqlite3_bind_int64(stmt, 2, first_node);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
        return @intCast(c.sqlite3_changes(self.db));
    }

    /// Drop every vector of a project and its run marks; returns how many
    /// vectors were dropped.
    pub fn removeProject(self: *Store, project_id: i64) Error!u64 {
        var removed: u64 = 0;
        {
            const stmt = try prepare(self.db, "DELETE FROM entry_vectors WHERE project_id = ?;");
            defer _ = c.sqlite3_finalize(stmt);
            _ = c.sqlite3_bind_int64(stmt, 1, project_id);
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
            removed = @intCast(c.sqlite3_changes(self.db));
        }
        {
            const stmt = try prepare(self.db, "DELETE FROM embed_runs WHERE project_id = ?;");
            defer _ = c.sqlite3_finalize(stmt);
            _ = c.sqlite3_bind_int64(stmt, 1, project_id);
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
        }
        return removed;
    }

    /// Every stored vector, whatever model wrote it.
    pub fn countAll(self: *Store) Error!u64 {
        const stmt = try prepare(self.db, "SELECT COUNT(*) FROM entry_vectors;");
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
        return @intCast(c.sqlite3_column_int64(stmt, 0));
    }

    /// Drop every vector and every run mark, of every project and model, in
    /// one transaction; returns how many vectors were dropped.
    pub fn removeAll(self: *Store) Error!u64 {
        if (c.sqlite3_exec(self.db, "BEGIN IMMEDIATE;", null, null, null) != c.SQLITE_OK) return error.StepFailed;
        errdefer _ = c.sqlite3_exec(self.db, "ROLLBACK;", null, null, null);

        if (c.sqlite3_exec(self.db, "DELETE FROM entry_vectors;", null, null, null) != c.SQLITE_OK) return error.StepFailed;
        const removed: u64 = @intCast(c.sqlite3_changes(self.db));
        if (c.sqlite3_exec(self.db, "DELETE FROM embed_runs;", null, null, null) != c.SQLITE_OK) return error.StepFailed;

        if (c.sqlite3_exec(self.db, "COMMIT;", null, null, null) != c.SQLITE_OK) return error.StepFailed;
        return removed;
    }

    /// Gids stored for one project, whatever model wrote them. Every string
    /// and the slice itself belong to `allocator`.
    pub fn listGids(self: *Store, allocator: std.mem.Allocator, project_id: i64) Error![]const []const u8 {
        const stmt = try prepare(self.db, "SELECT DISTINCT gid FROM entry_vectors WHERE project_id = ?;");
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, project_id);

        var list = std.ArrayList([]const u8).init(allocator);
        errdefer {
            for (list.items) |item| allocator.free(item);
            list.deinit();
        }
        while (true) {
            switch (c.sqlite3_step(stmt)) {
                c.SQLITE_ROW => {},
                c.SQLITE_DONE => break,
                else => return error.StepFailed,
            }
            const copy = allocator.dupe(u8, columnText(stmt, 0)) catch return error.OutOfMemory;
            list.append(copy) catch {
                allocator.free(copy);
                return error.OutOfMemory;
            };
        }
        return list.toOwnedSlice() catch return error.OutOfMemory;
    }

    /// The numbers of the texts stored for one entry, lowest first, whatever
    /// model wrote them. The slice belongs to `allocator`.
    pub fn listNodes(self: *Store, allocator: std.mem.Allocator, gid: []const u8) Error![]u32 {
        const stmt = try prepare(self.db, "SELECT node FROM entry_vectors WHERE gid = ? ORDER BY node;");
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, gid);

        var list = std.ArrayList(u32).init(allocator);
        errdefer list.deinit();
        while (true) {
            switch (c.sqlite3_step(stmt)) {
                c.SQLITE_ROW => {},
                c.SQLITE_DONE => break,
                else => return error.StepFailed,
            }
            list.append(@intCast(c.sqlite3_column_int64(stmt, 0))) catch return error.OutOfMemory;
        }
        return list.toOwnedSlice() catch return error.OutOfMemory;
    }

    /// Every project id that has at least one stored vector.
    pub fn listProjectIds(self: *Store, allocator: std.mem.Allocator) Error![]i64 {
        const stmt = try prepare(self.db, "SELECT DISTINCT project_id FROM entry_vectors;");
        defer _ = c.sqlite3_finalize(stmt);

        var list = std.ArrayList(i64).init(allocator);
        errdefer list.deinit();
        while (true) {
            switch (c.sqlite3_step(stmt)) {
                c.SQLITE_ROW => {},
                c.SQLITE_DONE => break,
                else => return error.StepFailed,
            }
            list.append(c.sqlite3_column_int64(stmt, 0)) catch return error.OutOfMemory;
        }
        return list.toOwnedSlice() catch return error.OutOfMemory;
    }

    /// Vectors written by `model`, in one project or (null) in all.
    pub fn count(self: *Store, project_id: ?i64, model: Model) Error!u64 {
        const sql = if (project_id != null)
            "SELECT COUNT(*) FROM entry_vectors WHERE model_id = ? AND weights_sha256 = ? AND project_id = ?;"
        else
            "SELECT COUNT(*) FROM entry_vectors WHERE model_id = ? AND weights_sha256 = ?;";
        const stmt = try prepare(self.db, sql);
        defer _ = c.sqlite3_finalize(stmt);
        bindModel(stmt, 1, model);
        if (project_id) |only| _ = c.sqlite3_bind_int64(stmt, 3, only);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
        return @intCast(c.sqlite3_column_int64(stmt, 0));
    }

    /// The `k` vectors written by `model` nearest to `query`, nearest first.
    /// Reads every candidate row (a plain scan). The result belongs to `allocator`.
    pub fn nearest(
        self: *Store,
        allocator: std.mem.Allocator,
        query: []const f32,
        project_id: ?i64,
        model: Model,
        k: usize,
    ) Error![]Neighbor {
        var top = std.ArrayList(Neighbor).init(allocator);
        errdefer top.deinit();
        if (k == 0) return top.toOwnedSlice() catch return error.OutOfMemory;

        // Unit-length query, so its dot product with a row is the cosine.
        const unit = try unitCopy(allocator, query);
        defer allocator.free(unit);

        const sql = if (project_id != null)
            "SELECT gid, node, scale, truncated, vector FROM entry_vectors " ++
                "WHERE model_id = ? AND weights_sha256 = ? AND project_id = ?;"
        else
            "SELECT gid, node, scale, truncated, vector FROM entry_vectors " ++
                "WHERE model_id = ? AND weights_sha256 = ?;";
        const stmt = try prepare(self.db, sql);
        defer _ = c.sqlite3_finalize(stmt);
        bindModel(stmt, 1, model);
        if (project_id) |only| _ = c.sqlite3_bind_int64(stmt, 3, only);

        while (true) {
            switch (c.sqlite3_step(stmt)) {
                c.SQLITE_ROW => {},
                c.SQLITE_DONE => break,
                else => return error.StepFailed,
            }
            if (scoreRow(stmt, unit)) |item| try insertTop(&top, k, item);
        }
        return top.toOwnedSlice() catch return error.OutOfMemory;
    }

    /// How similar the vector `model` wrote for one text of an entry is to
    /// `query`. Null when it wrote none for that text, or one that cannot be
    /// compared with `query`. `allocator` is used only for a temporary copy.
    pub fn similarityTo(
        self: *Store,
        allocator: std.mem.Allocator,
        query: []const f32,
        gid: []const u8,
        node: u32,
        model: Model,
    ) Error!?Neighbor {
        const unit = try unitCopy(allocator, query);
        defer allocator.free(unit);

        const stmt = try prepare(
            self.db,
            "SELECT gid, node, scale, truncated, vector FROM entry_vectors " ++
                "WHERE gid = ? AND node = ? AND model_id = ? AND weights_sha256 = ?;",
        );
        defer _ = c.sqlite3_finalize(stmt);
        bindText(stmt, 1, gid);
        _ = c.sqlite3_bind_int64(stmt, 2, node);
        bindModel(stmt, 3, model);
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => scoreRow(stmt, unit),
            c.SQLITE_DONE => null,
            else => error.StepFailed,
        };
    }

    /// When the last completed `embed` run of this project began, for `model`.
    pub fn getRunMark(self: *Store, project_id: i64, model: Model) Error!?i64 {
        const stmt = try prepare(
            self.db,
            "SELECT started_at FROM embed_runs WHERE project_id = ? AND model_id = ? AND weights_sha256 = ?;",
        );
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, project_id);
        bindModel(stmt, 2, model);
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => c.sqlite3_column_int64(stmt, 0),
            c.SQLITE_DONE => null,
            else => error.StepFailed,
        };
    }

    pub fn setRunMark(self: *Store, project_id: i64, model: Model, started_ms: i64) Error!void {
        const stmt = try prepare(
            self.db,
            "INSERT OR REPLACE INTO embed_runs (project_id, model_id, weights_sha256, started_at) VALUES (?, ?, ?, ?);",
        );
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, project_id);
        bindModel(stmt, 2, model);
        _ = c.sqlite3_bind_int64(stmt, 4, started_ms);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    }
};

// ============================================================================
// Tests (in-memory databases; no am.db, config or filesystem involved)
// ============================================================================

const testing = std.testing;

const MODEL_A = Model{ .model_id = "embedder-a", .weights_sha256 = "aaaa" };
const MODEL_B = Model{ .model_id = "embedder-b", .weights_sha256 = "bbbb" };

fn hashOf(byte: u8) [CONTENT_HASH_LEN]u8 {
    return [_]u8{byte} ** CONTENT_HASH_LEN;
}

/// Stores `vector` as the entry's first text (node 0).
fn putVector(store: *Store, gid: []const u8, project_id: i64, model: Model, vector: []const f32) !void {
    try putNode(store, gid, 0, project_id, model, vector);
}

fn putNode(store: *Store, gid: []const u8, node: u32, project_id: i64, model: Model, vector: []const f32) !void {
    try store.put(testing.allocator, .{
        .gid = gid,
        .node = node,
        .project_id = project_id,
        .model = model,
        .content_sha256 = hashOf(1),
        .token_count = 3,
        .truncated = false,
        .vector = vector,
    });
}

test "put then getMeta returns the hash and whether the model matches" {
    var store = try Store.open(":memory:", 0);
    defer store.close();

    try testing.expect((try store.getMeta("g00000001", 0, MODEL_A)) == null);
    try store.put(testing.allocator, .{
        .gid = "g00000001",
        .node = 0,
        .project_id = 7,
        .model = MODEL_A,
        .content_sha256 = hashOf(9),
        .token_count = 12,
        .truncated = true,
        .vector = &.{ 1, 2, 3 },
    });

    const same = (try store.getMeta("g00000001", 0, MODEL_A)).?;
    try testing.expect(same.same_model);
    try testing.expectEqualSlices(u8, &hashOf(9), &same.content_sha256);
    try testing.expectEqual(@as(i64, 7), same.project_id);

    const other = (try store.getMeta("g00000001", 0, MODEL_B)).?;
    try testing.expect(!other.same_model);

    // Another text of the same entry has its own row.
    try testing.expect((try store.getMeta("g00000001", 1, MODEL_A)) == null);
}

test "put replaces the row of the same gid and node, and keeps other nodes" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 1, 0, 0 });
    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 0, 1, 0 });
    try testing.expectEqual(@as(u64, 1), try store.count(null, MODEL_A));

    try putNode(&store, "g00000001", 1, 1, MODEL_A, &.{ 0, 0, 1 });
    try putNode(&store, "g00000001", 2, 1, MODEL_A, &.{ 1, 1, 0 });
    try testing.expectEqual(@as(u64, 3), try store.count(null, MODEL_A));
}

test "nearest returns each text of an entry with its node number" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putNode(&store, "g00000001", 0, 1, MODEL_A, &.{ 1, 0, 0 });
    try putNode(&store, "g00000001", 1, 1, MODEL_A, &.{ 0, 1, 0 });
    try putNode(&store, "g00000002", 0, 1, MODEL_A, &.{ 0, 0, 1 });

    const near = try store.nearest(testing.allocator, &.{ 1, 5, 0 }, null, MODEL_A, 3);
    defer testing.allocator.free(near);
    try testing.expectEqual(@as(usize, 3), near.len);
    try testing.expectEqualStrings("g00000001", near[0].gid());
    try testing.expectEqual(@as(u32, 1), near[0].node);
    try testing.expectEqualStrings("g00000001", near[1].gid());
    try testing.expectEqual(@as(u32, 0), near[1].node);
    try testing.expectEqualStrings("g00000002", near[2].gid());
}

test "nearest orders equal similarities by gid, then node" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    // Stored in the opposite order to the one expected back.
    try putNode(&store, "g00000002", 0, 1, MODEL_A, &.{ 1, 0 });
    try putNode(&store, "g00000001", 1, 1, MODEL_A, &.{ 1, 0 });
    try putNode(&store, "g00000001", 0, 1, MODEL_A, &.{ 1, 0 });

    const near = try store.nearest(testing.allocator, &.{ 1, 0 }, null, MODEL_A, 2);
    defer testing.allocator.free(near);
    try testing.expectEqual(@as(usize, 2), near.len);
    try testing.expectEqualStrings("g00000001", near[0].gid());
    try testing.expectEqual(@as(u32, 0), near[0].node);
    try testing.expectEqualStrings("g00000001", near[1].gid());
    try testing.expectEqual(@as(u32, 1), near[1].node);
}

test "removeNodesFrom drops an entry's texts from a number up; remove drops them all" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putNode(&store, "g00000001", 0, 1, MODEL_A, &.{ 1, 0 });
    try putNode(&store, "g00000001", 1, 1, MODEL_A, &.{ 0, 1 });
    try putNode(&store, "g00000001", 2, 1, MODEL_A, &.{ 1, 1 });
    try putNode(&store, "g00000002", 0, 1, MODEL_A, &.{ 1, 1 });

    try testing.expectEqual(@as(u64, 0), try store.removeNodesFrom("g00000001", 3));
    try testing.expectEqual(@as(u64, 2), try store.removeNodesFrom("g00000001", 1));
    try testing.expect((try store.getMeta("g00000001", 0, MODEL_A)) != null);
    try testing.expect((try store.getMeta("g00000001", 1, MODEL_A)) == null);
    try testing.expectEqual(@as(u64, 2), try store.countAll());

    try testing.expectEqual(@as(u64, 1), try store.remove("g00000001"));
    try testing.expectEqual(@as(u64, 0), try store.remove("g00000001"));
    try testing.expectEqual(@as(u64, 1), try store.countAll());
}

test "nearest orders by cosine similarity and ignores length" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 1, 0, 0 });
    try putVector(&store, "g00000002", 1, MODEL_A, &.{ 5, 5, 0 });
    try putVector(&store, "g00000003", 1, MODEL_A, &.{ 0, 0, 9 });

    const near = try store.nearest(testing.allocator, &.{ 10, 1, 0 }, null, MODEL_A, 2);
    defer testing.allocator.free(near);
    try testing.expectEqual(@as(usize, 2), near.len);
    try testing.expectEqualStrings("g00000001", near[0].gid());
    try testing.expectEqualStrings("g00000002", near[1].gid());
    try testing.expect(near[0].similarity > near[1].similarity);
    // Packing to one byte per number costs very little accuracy.
    try testing.expectApproxEqAbs(@as(f32, 0.995), near[0].similarity, 0.01);
}

test "similarityTo is the similarity of one stored text, for the model that wrote it" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putNode(&store, "g00000001", 0, 1, MODEL_A, &.{ 1, 0, 0 });
    try putNode(&store, "g00000001", 1, 1, MODEL_A, &.{ 0, 1, 0 });

    const same = (try store.similarityTo(testing.allocator, &.{ 2, 0, 0 }, "g00000001", 0, MODEL_A)).?;
    try testing.expectApproxEqAbs(@as(f32, 1), same.similarity, 0.01);
    try testing.expectEqual(@as(u32, 0), same.node);
    const other = (try store.similarityTo(testing.allocator, &.{ 2, 0, 0 }, "g00000001", 1, MODEL_A)).?;
    try testing.expectApproxEqAbs(@as(f32, 0), other.similarity, 0.01);

    // No such text, another model, or a query of another width: nothing.
    try testing.expect((try store.similarityTo(testing.allocator, &.{ 2, 0, 0 }, "g00000001", 2, MODEL_A)) == null);
    try testing.expect((try store.similarityTo(testing.allocator, &.{ 2, 0, 0 }, "g00000001", 0, MODEL_B)) == null);
    try testing.expect((try store.similarityTo(testing.allocator, &.{ 2, 0 }, "g00000001", 0, MODEL_A)) == null);
}

test "nearest stays inside the project and the model asked for" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 1, 0 });
    try putVector(&store, "g00000002", 2, MODEL_A, &.{ 1, 0 });
    try putVector(&store, "g00000003", 1, MODEL_B, &.{ 1, 0 });

    const in_project = try store.nearest(testing.allocator, &.{ 1, 0 }, 2, MODEL_A, 10);
    defer testing.allocator.free(in_project);
    try testing.expectEqual(@as(usize, 1), in_project.len);
    try testing.expectEqualStrings("g00000002", in_project[0].gid());

    const all_a = try store.nearest(testing.allocator, &.{ 1, 0 }, null, MODEL_A, 10);
    defer testing.allocator.free(all_a);
    try testing.expectEqual(@as(usize, 2), all_a.len);

    try testing.expectEqual(@as(u64, 2), try store.count(null, MODEL_A));
    try testing.expectEqual(@as(u64, 1), try store.count(1, MODEL_A));
    try testing.expectEqual(@as(u64, 1), try store.count(null, MODEL_B));
}

test "nearest skips rows of another width" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 1, 0, 0 });
    try putVector(&store, "g00000002", 1, MODEL_A, &.{ 1, 0 });

    const near = try store.nearest(testing.allocator, &.{ 1, 0 }, null, MODEL_A, 10);
    defer testing.allocator.free(near);
    try testing.expectEqual(@as(usize, 1), near.len);
    try testing.expectEqualStrings("g00000002", near[0].gid());
}

test "setProject files all of an entry's texts under its new project" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putNode(&store, "g00000001", 0, 1, MODEL_A, &.{ 1, 0 });
    try putNode(&store, "g00000001", 1, 1, MODEL_A, &.{ 0, 1 });
    try putVector(&store, "g00000002", 1, MODEL_A, &.{ 1, 1 });

    try testing.expectEqual(@as(u64, 2), try store.setProject("g00000001", 2));
    try testing.expectEqual(@as(u64, 0), try store.setProject("g00000001", 2));
    try testing.expectEqual(@as(u64, 1), try store.count(1, MODEL_A));
    try testing.expectEqual(@as(u64, 2), try store.count(2, MODEL_A));
    try testing.expectEqual(@as(i64, 2), (try store.getMeta("g00000001", 1, MODEL_A)).?.project_id);
}

test "remove, removeProject and the listings" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 1, 0 });
    try putNode(&store, "g00000001", 1, 1, MODEL_A, &.{ 1, 1 });
    try putVector(&store, "g00000002", 1, MODEL_A, &.{ 0, 1 });
    try putVector(&store, "g00000003", 2, MODEL_A, &.{ 1, 1 });

    // An entry with several texts is listed once.
    const gids = try store.listGids(testing.allocator, 1);
    defer {
        for (gids) |item| testing.allocator.free(item);
        testing.allocator.free(gids);
    }
    try testing.expectEqual(@as(usize, 2), gids.len);

    const projects = try store.listProjectIds(testing.allocator);
    defer testing.allocator.free(projects);
    try testing.expectEqual(@as(usize, 2), projects.len);

    try testing.expectEqual(@as(u64, 2), try store.remove("g00000001"));
    try testing.expectEqual(@as(u64, 1), try store.count(1, MODEL_A));

    try testing.expectEqual(@as(u64, 1), try store.removeProject(2));
    try testing.expectEqual(@as(u64, 1), try store.count(null, MODEL_A));
}

test "run marks are kept per project and per model" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try testing.expect((try store.getRunMark(1, MODEL_A)) == null);

    try store.setRunMark(1, MODEL_A, 1000);
    try store.setRunMark(1, MODEL_A, 2000);
    try store.setRunMark(2, MODEL_A, 3000);
    try testing.expectEqual(@as(i64, 2000), (try store.getRunMark(1, MODEL_A)).?);
    try testing.expectEqual(@as(i64, 3000), (try store.getRunMark(2, MODEL_A)).?);
    try testing.expect((try store.getRunMark(1, MODEL_B)) == null);

    _ = try store.removeProject(2);
    try testing.expect((try store.getRunMark(2, MODEL_A)) == null);
}

test "removeAll drops every vector and run mark, of every project and model" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try testing.expectEqual(@as(u64, 0), try store.countAll());
    try testing.expectEqual(@as(u64, 0), try store.removeAll());

    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 1, 0 });
    try putVector(&store, "g00000002", 2, MODEL_A, &.{ 0, 1 });
    try putVector(&store, "g00000003", 2, MODEL_B, &.{ 1, 1 });
    try store.setRunMark(1, MODEL_A, 1000);
    try store.setRunMark(2, MODEL_B, 2000);
    try testing.expectEqual(@as(u64, 3), try store.countAll());

    try testing.expectEqual(@as(u64, 3), try store.removeAll());
    try testing.expectEqual(@as(u64, 0), try store.countAll());
    try testing.expectEqual(@as(u64, 0), try store.count(null, MODEL_A));
    try testing.expect((try store.getRunMark(1, MODEL_A)) == null);
    try testing.expect((try store.getRunMark(2, MODEL_B)) == null);

    // The store is still usable afterwards.
    try putVector(&store, "g00000001", 1, MODEL_A, &.{ 1, 0 });
    try testing.expectEqual(@as(u64, 1), try store.countAll());
}

test "a vector that cannot be normalised is rejected, not stored" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    try testing.expectError(error.InvalidVector, putVector(&store, "g00000001", 1, MODEL_A, &.{ 0, 0, 0 }));
    try testing.expectError(error.InvalidVector, putVector(&store, "g00000001", 1, MODEL_A, &.{}));
    try testing.expectEqual(@as(u64, 0), try store.count(null, MODEL_A));
}

test "a gid longer than the row allows is rejected" {
    var store = try Store.open(":memory:", 0);
    defer store.close();
    const long_gid = "g" ++ "0" ** GID_MAX;
    try testing.expectError(error.InvalidRow, putVector(&store, long_gid, 1, MODEL_A, &.{ 1, 0 }));
}

test "a file of the older one-row-per-entry layout is emptied and rebuilt" {
    var db: ?*c.sqlite3 = null;
    try testing.expect(c.sqlite3_open(":memory:", &db) == c.SQLITE_OK);
    var old = Store{ .db = db.? };
    defer old.close();
    // Version 1: gid alone was the key and there was no node column.
    const version_1 =
        "CREATE TABLE entry_vectors (gid TEXT PRIMARY KEY, project_id INTEGER NOT NULL, " ++
        "model_id TEXT NOT NULL, weights_sha256 TEXT NOT NULL, content_sha256 BLOB NOT NULL, " ++
        "token_count INTEGER NOT NULL, truncated INTEGER NOT NULL, scale REAL NOT NULL, " ++
        "vector BLOB NOT NULL, embedded_at INTEGER NOT NULL);" ++
        "CREATE TABLE embed_runs (project_id INTEGER NOT NULL, model_id TEXT NOT NULL, " ++
        "weights_sha256 TEXT NOT NULL, started_at INTEGER NOT NULL, " ++
        "PRIMARY KEY (project_id, model_id, weights_sha256));" ++
        "INSERT INTO entry_vectors VALUES ('g00000001', 1, 'embedder-a', 'aaaa', x'00', 3, 0, 1.0, x'7f00', 0);" ++
        "INSERT INTO embed_runs VALUES (1, 'embedder-a', 'aaaa', 1000);" ++
        "PRAGMA user_version = 1;";
    try testing.expect(c.sqlite3_exec(old.db, version_1, null, null, null) == c.SQLITE_OK);

    try old.ensureSchema();
    try testing.expectEqual(SCHEMA_VERSION, try old.userVersion());
    // The old row and run mark are gone, so every entry is embedded again.
    try testing.expectEqual(@as(u64, 0), try old.countAll());
    try testing.expect((try old.getRunMark(1, MODEL_A)) == null);
    // The new layout is in place.
    try putNode(&old, "g00000001", 1, 1, MODEL_A, &.{ 1, 0 });
    try testing.expect((try old.getMeta("g00000001", 1, MODEL_A)) != null);

    // Opening it again changes nothing.
    try old.ensureSchema();
    try testing.expectEqual(@as(u64, 1), try old.countAll());
}

test "a file from a newer layout is refused" {
    var db: ?*c.sqlite3 = null;
    try testing.expect(c.sqlite3_open(":memory:", &db) == c.SQLITE_OK);
    var future = Store{ .db = db.? };
    defer future.close();
    try testing.expect(c.sqlite3_exec(future.db, "PRAGMA user_version = 99;", null, null, null) == c.SQLITE_OK);
    try testing.expectError(error.SchemaUnsupported, future.ensureSchema());
}
