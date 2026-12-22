//! Test-only stand-ins for the six retrieval seams. Never wire these into
//! the shipped program: the "models" here are word-counting toys that exist
//! so the embed and find logic can be tested without weights or a database.

const std = @import("std");
const view = @import("retrieval_view.zig");
const retrieval = @import("retrieval.zig");

const DIMS = 32;
const MODEL_ID = "fixture-embedder";
const RERANKER_ID = "fixture-reranker";
const WEIGHTS_SHA256 = "fixture";
/// What separates words for the toy models: white space, punctuation, and
/// the marks of the Markdown outline entries are read as ('#' and '-').
const WORD_SEPARATORS = " \t\r\n.,:;!?()[]|#-";

const Project = struct {
    id: i64,
    name: []const u8,
    deleted: bool = false,
};

const Entry = struct {
    gid: []const u8,
    project_id: i64,
    title: []const u8,
    body: []const u8,
    updated_ms: i64,
    deleted: bool = false,
};

const Row = struct {
    gid: []const u8,
    node: u32,
    project_id: i64,
    model_id: []const u8,
    weights_sha256: []const u8,
    content_sha256: [view.CONTENT_HASH_LEN]u8,
    truncated: bool,
    vector: []f32,
};

const RunMark = struct {
    project_id: i64,
    started_ms: i64,
};

/// What the find log was told about the last find.
pub const LoggedFind = struct {
    query: []const u8,
    project: ?[]const u8,
    /// Each stage in the order it was recorded, the first one included.
    stages: std.ArrayListUnmanaged(view.FindStage) = .{},
    /// Set when it finished: how many results, and the first one.
    result_count: ?usize = null,
    first: ?view.FoundTopic = null,
    /// Set when it ended without results.
    end: ?view.FindEnd = null,
    message: []const u8 = "",
};

/// What the embed log was told about the last embed run.
pub const LoggedEmbed = struct {
    kind: view.EmbedKind,
    project: ?[]const u8,
    find_id: ?i64,
    model_id: ?[]const u8,
    topics: std.ArrayListUnmanaged(view.EmbedTopic) = .{},
    projects: std.ArrayListUnmanaged(view.EmbedProjectChange) = .{},
    /// Set when it ended.
    end: ?view.EmbedEnd = null,
    totals: view.EmbedTotals = .{},
    message: ?[]const u8 = null,
};

pub const World = struct {
    /// Everything the world owns lives here and is freed together.
    arena_state: std.heap.ArenaAllocator,
    projects: std.ArrayListUnmanaged(Project) = .{},
    entries: std.ArrayListUnmanaged(Entry) = .{},
    rows: std.ArrayListUnmanaged(Row) = .{},
    marks: std.ArrayListUnmanaged(RunMark) = .{},
    next_project_id: i64 = 1,
    /// Calls made to the embedder for entries, so tests can see what was skipped.
    entry_embeds: u64 = 0,
    /// When set, raised after each entry is embedded: a stop signal arriving mid-run.
    raise_after_entry_embed: ?*std.atomic.Value(bool) = null,
    /// The last find the find log was told about; finds so far.
    logged: ?LoggedFind = null,
    finds_logged: u64 = 0,
    /// The last embed run the embed log was told about; runs so far.
    logged_embed: ?LoggedEmbed = null,
    embeds_logged: u64 = 0,
    /// Finds whose corrections were confirmed (see `confirm`), and what
    /// `find` learned from them.
    confirmed: std.ArrayListUnmanaged(view.ConfirmedFind) = .{},
    learned_corrections: std.ArrayListUnmanaged(view.LearnedCorrection) = .{},

    pub fn init(allocator: std.mem.Allocator) World {
        return .{ .arena_state = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *World) void {
        self.arena_state.deinit();
    }

    fn arena(self: *World) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn deps(self: *World) retrieval.Deps {
        return .{
            .embedder = .{ .ptr = self, .vtable = &embedder_vtable },
            .reranker = .{ .ptr = self, .vtable = &reranker_vtable },
            .entries = .{ .ptr = self, .vtable = &entries_vtable },
            .store = .{ .ptr = self, .vtable = &store_vtable },
            .find_log = .{ .ptr = self, .vtable = &find_log_vtable },
            .embed_log = .{ .ptr = self, .vtable = &embed_log_vtable },
            .corrections = .{ .ptr = self, .vtable = &corrections_vtable },
        };
    }

    /// Like `/confirm` in the TUI: the find's corrections wait to be
    /// learned. Everything `confirmed_find` points at must outlive the world's use.
    pub fn confirm(self: *World, confirmed_find: view.ConfirmedFind) !void {
        try self.confirmed.append(self.arena(), confirmed_find);
    }

    pub fn addProject(self: *World, name: []const u8) !i64 {
        const id = self.next_project_id;
        self.next_project_id += 1;
        try self.projects.append(self.arena(), .{ .id = id, .name = try self.arena().dupe(u8, name) });
        return id;
    }

    /// Adds an entry last edited a minute ago, so an `embed` run started now
    /// is unambiguously later than the edit.
    pub fn addEntry(self: *World, project_id: i64, gid: []const u8, title: []const u8, body: []const u8) !void {
        try self.addEntryAt(project_id, gid, title, body, std.time.milliTimestamp() - 60_000);
    }

    pub fn addEntryAt(
        self: *World,
        project_id: i64,
        gid: []const u8,
        title: []const u8,
        body: []const u8,
        updated_ms: i64,
    ) !void {
        try self.entries.append(self.arena(), .{
            .gid = try self.arena().dupe(u8, gid),
            .project_id = project_id,
            .title = try self.arena().dupe(u8, title),
            .body = try self.arena().dupe(u8, body),
            .updated_ms = updated_ms,
        });
    }

    pub fn setBody(self: *World, gid: []const u8, body: []const u8) !void {
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.gid, gid)) continue;
            entry.body = try self.arena().dupe(u8, body);
            entry.updated_ms = std.time.milliTimestamp();
            return;
        }
        return error.EntryNotFound;
    }

    /// Like the TUI's `/move`: the entry goes to another project and counts
    /// as edited now.
    pub fn moveEntry(self: *World, gid: []const u8, project_id: i64) !void {
        for (self.entries.items) |*entry| {
            if (!std.mem.eql(u8, entry.gid, gid)) continue;
            entry.project_id = project_id;
            entry.updated_ms = std.time.milliTimestamp();
            return;
        }
        return error.EntryNotFound;
    }

    pub fn deleteEntry(self: *World, gid: []const u8) void {
        for (self.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.gid, gid)) entry.deleted = true;
        }
    }

    /// Like `am project delete`: the project and its entries become inactive.
    pub fn deleteProject(self: *World, project_id: i64) void {
        for (self.projects.items) |*project| {
            if (project.id == project_id) project.deleted = true;
        }
        for (self.entries.items) |*entry| {
            if (entry.project_id == project_id) entry.deleted = true;
        }
    }

    fn fromPtr(ptr: *anyopaque) *World {
        return @ptrCast(@alignCast(ptr));
    }

    // ---- toy models -------------------------------------------------------

    fn identity(ptr: *anyopaque) anyerror!view.ModelIdentity {
        _ = ptr;
        return .{ .model_id = MODEL_ID, .weights_sha256 = WEIGHTS_SHA256 };
    }

    /// Counts words into `DIMS` buckets. Texts that share words get similar vectors.
    fn embed(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        text: []const u8,
        role: view.Role,
    ) anyerror!view.Embedding {
        const self = fromPtr(ptr);
        if (role == .entry) self.entry_embeds += 1;
        const values = try allocator.alloc(f32, DIMS);
        @memset(values, 0);
        var words: u32 = 0;
        var it = std.mem.tokenizeAny(u8, text, WORD_SEPARATORS);
        while (it.next()) |word| {
            values[bucket(word)] += 1;
            words += 1;
        }
        if (words == 0) {
            allocator.free(values);
            return view.Error.InvalidRequest;
        }
        if (role == .entry) {
            if (self.raise_after_entry_embed) |flag| flag.store(true, .seq_cst);
        }
        return .{ .values = values, .token_count = words, .truncated = false };
    }

    fn bucket(word: []const u8) usize {
        var hash: u32 = 2166136261;
        for (word) |ch| {
            hash ^= std.ascii.toLower(ch);
            hash *%= 16777619;
        }
        return hash % DIMS;
    }

    fn rerankerIdentity(ptr: *anyopaque) anyerror!view.ModelIdentity {
        _ = ptr;
        return .{ .model_id = RERANKER_ID, .weights_sha256 = WEIGHTS_SHA256 };
    }

    /// Scores a text by how many of the query's words it contains.
    fn score(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        query: []const u8,
        texts: []const []const u8,
    ) anyerror![]f32 {
        _ = ptr;
        const scores = try allocator.alloc(f32, texts.len);
        for (texts, 0..) |text, i| {
            var shared: f32 = 0;
            var query_words = std.mem.tokenizeAny(u8, query, WORD_SEPARATORS);
            while (query_words.next()) |wanted| {
                var text_words = std.mem.tokenizeAny(u8, text, WORD_SEPARATORS);
                while (text_words.next()) |word| {
                    if (std.ascii.eqlIgnoreCase(wanted, word)) {
                        shared += 1;
                        break;
                    }
                }
            }
            scores[i] = shared;
        }
        return scores;
    }

    // ---- entries ----------------------------------------------------------

    fn listProjects(ptr: *anyopaque, out: std.mem.Allocator) anyerror![]view.ProjectRef {
        const self = fromPtr(ptr);
        var list = std.ArrayList(view.ProjectRef).init(out);
        for (self.projects.items) |project| {
            if (project.deleted) continue;
            try list.append(.{ .id = project.id, .name = try out.dupe(u8, project.name) });
        }
        return list.toOwnedSlice();
    }

    fn listEntryIds(ptr: *anyopaque, out: std.mem.Allocator, project_id: i64) anyerror![]const []const u8 {
        const self = fromPtr(ptr);
        var list = std.ArrayList([]const u8).init(out);
        for (self.entries.items) |entry| {
            if (entry.deleted or entry.project_id != project_id) continue;
            try list.append(try out.dupe(u8, entry.gid));
        }
        return list.toOwnedSlice();
    }

    fn loadEntry(ptr: *anyopaque, out: std.mem.Allocator, gid: []const u8) anyerror!?view.EntryDetail {
        const self = fromPtr(ptr);
        for (self.entries.items) |entry| {
            if (entry.deleted or !std.mem.eql(u8, entry.gid, gid)) continue;
            return view.EntryDetail{
                .gid = try out.dupe(u8, entry.gid),
                .project_id = entry.project_id,
                .title = try out.dupe(u8, entry.title),
                .body = try out.dupe(u8, entry.body),
            };
        }
        return null;
    }

    fn countChangedSince(ptr: *anyopaque, project_id: i64, since_ms: i64) anyerror!u64 {
        const self = fromPtr(ptr);
        var changed: u64 = 0;
        for (self.entries.items) |entry| {
            if (entry.deleted or entry.project_id != project_id) continue;
            if (entry.updated_ms >= since_ms) changed += 1;
        }
        return changed;
    }

    // ---- vector store -----------------------------------------------------

    fn sameModel(row: Row, model: view.ModelIdentity) bool {
        return std.mem.eql(u8, row.model_id, model.model_id) and
            std.mem.eql(u8, row.weights_sha256, model.weights_sha256);
    }

    fn getMeta(ptr: *anyopaque, gid: []const u8, node: u32, model: view.ModelIdentity) anyerror!?view.StoredMeta {
        const self = fromPtr(ptr);
        for (self.rows.items) |row| {
            if (row.node != node or !std.mem.eql(u8, row.gid, gid)) continue;
            return view.StoredMeta{
                .content_sha256 = row.content_sha256,
                .same_model = sameModel(row, model),
                .project_id = row.project_id,
            };
        }
        return null;
    }

    fn setProject(ptr: *anyopaque, gid: []const u8, project_id: i64) anyerror!u64 {
        const self = fromPtr(ptr);
        var changed: u64 = 0;
        for (self.rows.items) |*row| {
            if (row.project_id == project_id or !std.mem.eql(u8, row.gid, gid)) continue;
            row.project_id = project_id;
            changed += 1;
        }
        return changed;
    }

    fn put(ptr: *anyopaque, new: view.PutRow) anyerror!void {
        const self = fromPtr(ptr);
        const row = Row{
            .gid = try self.arena().dupe(u8, new.gid),
            .node = new.node,
            .project_id = new.project_id,
            .model_id = try self.arena().dupe(u8, new.model.model_id),
            .weights_sha256 = try self.arena().dupe(u8, new.model.weights_sha256),
            .content_sha256 = new.content_sha256,
            .truncated = new.truncated,
            .vector = try self.arena().dupe(f32, new.vector),
        };
        for (self.rows.items) |*existing| {
            if (existing.node == new.node and std.mem.eql(u8, existing.gid, new.gid)) {
                existing.* = row;
                return;
            }
        }
        try self.rows.append(self.arena(), row);
    }

    fn remove(ptr: *anyopaque, gid: []const u8) anyerror!u64 {
        return removeNodesFrom(ptr, gid, 0);
    }

    fn removeNodesFrom(ptr: *anyopaque, gid: []const u8, first_node: u32) anyerror!u64 {
        const self = fromPtr(ptr);
        var removed: u64 = 0;
        var i: usize = 0;
        while (i < self.rows.items.len) {
            const row = self.rows.items[i];
            if (row.node >= first_node and std.mem.eql(u8, row.gid, gid)) {
                _ = self.rows.orderedRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Each gid once, however many of its texts are stored.
    fn listGids(ptr: *anyopaque, out: std.mem.Allocator, project_id: i64) anyerror![]const []const u8 {
        const self = fromPtr(ptr);
        var list = std.ArrayList([]const u8).init(out);
        rows: for (self.rows.items) |row| {
            if (row.project_id != project_id) continue;
            for (list.items) |listed| {
                if (std.mem.eql(u8, listed, row.gid)) continue :rows;
            }
            try list.append(try out.dupe(u8, row.gid));
        }
        return list.toOwnedSlice();
    }

    fn listNodes(ptr: *anyopaque, out: std.mem.Allocator, gid: []const u8) anyerror![]u32 {
        const self = fromPtr(ptr);
        var list = std.ArrayList(u32).init(out);
        for (self.rows.items) |row| {
            if (std.mem.eql(u8, row.gid, gid)) try list.append(row.node);
        }
        std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
        return list.toOwnedSlice();
    }

    fn listProjectIds(ptr: *anyopaque, out: std.mem.Allocator) anyerror![]i64 {
        const self = fromPtr(ptr);
        var list = std.ArrayList(i64).init(out);
        for (self.rows.items) |row| {
            var seen = false;
            for (list.items) |id| {
                if (id == row.project_id) seen = true;
            }
            if (!seen) try list.append(row.project_id);
        }
        return list.toOwnedSlice();
    }

    fn removeProject(ptr: *anyopaque, project_id: i64) anyerror!u64 {
        const self = fromPtr(ptr);
        var removed: u64 = 0;
        var i: usize = 0;
        while (i < self.rows.items.len) {
            if (self.rows.items[i].project_id == project_id) {
                _ = self.rows.orderedRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    fn count(ptr: *anyopaque, project_id: ?i64, model: view.ModelIdentity) anyerror!u64 {
        const self = fromPtr(ptr);
        var total: u64 = 0;
        for (self.rows.items) |row| {
            if (!sameModel(row, model)) continue;
            if (project_id) |only| {
                if (row.project_id != only) continue;
            }
            total += 1;
        }
        return total;
    }

    fn countAll(ptr: *anyopaque) anyerror!u64 {
        return fromPtr(ptr).rows.items.len;
    }

    fn removeAll(ptr: *anyopaque) anyerror!u64 {
        const self = fromPtr(ptr);
        const removed: u64 = self.rows.items.len;
        self.rows.clearRetainingCapacity();
        self.marks.clearRetainingCapacity();
        return removed;
    }

    fn cosine(a: []const f32, b: []const f32) f32 {
        var dot: f32 = 0;
        var aa: f32 = 0;
        var bb: f32 = 0;
        for (a, b) |x, y| {
            dot += x * y;
            aa += x * x;
            bb += y * y;
        }
        if (aa == 0 or bb == 0) return 0;
        return dot / (@sqrt(aa) * @sqrt(bb));
    }

    fn nearer(_: void, a: view.Neighbor, b: view.Neighbor) bool {
        if (a.similarity != b.similarity) return a.similarity > b.similarity;
        return switch (std.mem.order(u8, a.gid, b.gid)) {
            .lt => true,
            .gt => false,
            .eq => a.node < b.node,
        };
    }

    fn nearest(
        ptr: *anyopaque,
        out: std.mem.Allocator,
        query: []const f32,
        project_id: ?i64,
        model: view.ModelIdentity,
        k: usize,
    ) anyerror![]view.Neighbor {
        const self = fromPtr(ptr);
        var list = std.ArrayList(view.Neighbor).init(out);
        for (self.rows.items) |row| {
            if (!sameModel(row, model) or row.vector.len != query.len) continue;
            if (project_id) |only| {
                if (row.project_id != only) continue;
            }
            try list.append(.{
                .gid = try out.dupe(u8, row.gid),
                .node = row.node,
                .similarity = cosine(query, row.vector),
                .truncated = row.truncated,
            });
        }
        const all = try list.toOwnedSlice();
        std.mem.sort(view.Neighbor, all, {}, nearer);
        return all[0..@min(k, all.len)];
    }

    fn similarityTo(
        ptr: *anyopaque,
        query: []const f32,
        gid: []const u8,
        node: u32,
        model: view.ModelIdentity,
    ) anyerror!?view.StoredSimilarity {
        const self = fromPtr(ptr);
        for (self.rows.items) |row| {
            if (row.node != node or !std.mem.eql(u8, row.gid, gid)) continue;
            if (!sameModel(row, model) or row.vector.len != query.len) return null;
            return view.StoredSimilarity{ .similarity = cosine(query, row.vector), .truncated = row.truncated };
        }
        return null;
    }

    fn getRunMark(ptr: *anyopaque, project_id: i64, model: view.ModelIdentity) anyerror!?i64 {
        _ = model;
        const self = fromPtr(ptr);
        for (self.marks.items) |mark| {
            if (mark.project_id == project_id) return mark.started_ms;
        }
        return null;
    }

    fn setRunMark(ptr: *anyopaque, project_id: i64, model: view.ModelIdentity, started_ms: i64) anyerror!void {
        _ = model;
        const self = fromPtr(ptr);
        for (self.marks.items) |*mark| {
            if (mark.project_id == project_id) {
                mark.started_ms = started_ms;
                return;
            }
        }
        try self.marks.append(self.arena(), .{ .project_id = project_id, .started_ms = started_ms });
    }

    // ---- find log ---------------------------------------------------------

    /// The finds of a world are numbered 1, 2, ... in the order they start.
    fn logStart(ptr: *anyopaque, query: []const u8, project: ?[]const u8, stage: view.FindStage) anyerror!i64 {
        const self = fromPtr(ptr);
        self.finds_logged += 1;
        self.logged = .{
            .query = try self.arena().dupe(u8, query),
            .project = if (project) |name| try self.arena().dupe(u8, name) else null,
        };
        try self.logged.?.stages.append(self.arena(), stage);
        return @intCast(self.finds_logged);
    }

    fn logStage(ptr: *anyopaque, stage: view.FindStage) anyerror!void {
        const self = fromPtr(ptr);
        try self.logged.?.stages.append(self.arena(), stage);
    }

    fn logFinish(ptr: *anyopaque, topics: []const view.FoundTopic) anyerror!void {
        const self = fromPtr(ptr);
        const logged = &self.logged.?;
        logged.result_count = topics.len;
        if (topics.len > 0) {
            var first = topics[0];
            first.project = try self.arena().dupe(u8, first.project);
            first.gid = try self.arena().dupe(u8, first.gid);
            first.path = try self.arena().dupe(u8, first.path);
            first.title = try self.arena().dupe(u8, first.title);
            first.excerpt = try self.arena().dupe(u8, first.excerpt);
            logged.first = first;
        }
    }

    fn logFail(ptr: *anyopaque, end: view.FindEnd, message: []const u8) anyerror!void {
        const self = fromPtr(ptr);
        const logged = &self.logged.?;
        logged.end = end;
        logged.message = try self.arena().dupe(u8, message);
    }

    const find_log_vtable = view.FindLog.VTable{
        .start = logStart,
        .stage = logStage,
        .finish = logFinish,
        .fail = logFail,
    };

    // ---- embed log --------------------------------------------------------

    /// The runs of a world are numbered 1, 2, ... in the order they start.
    /// Topics and project changes told before a run started are dropped,
    /// as the real log does (`embedAll` in a test has no run).
    fn embedStart(ptr: *anyopaque, kind: view.EmbedKind, project: ?[]const u8, find_id: ?i64, model_id: ?[]const u8) anyerror!i64 {
        const self = fromPtr(ptr);
        self.embeds_logged += 1;
        self.logged_embed = .{
            .kind = kind,
            .project = if (project) |name| try self.arena().dupe(u8, name) else null,
            .find_id = find_id,
            .model_id = if (model_id) |id| try self.arena().dupe(u8, id) else null,
        };
        return @intCast(self.embeds_logged);
    }

    fn embedTopic(ptr: *anyopaque, topic: view.EmbedTopic) anyerror!void {
        const self = fromPtr(ptr);
        const logged = if (self.logged_embed) |*run| run else return;
        if (logged.end != null) return;
        var copy = topic;
        copy.project = try self.arena().dupe(u8, topic.project);
        copy.gid = try self.arena().dupe(u8, topic.gid);
        copy.path = if (topic.path) |path| try self.arena().dupe(u8, path) else null;
        try logged.topics.append(self.arena(), copy);
    }

    fn embedProject(ptr: *anyopaque, change: view.EmbedProjectChange) anyerror!void {
        const self = fromPtr(ptr);
        const logged = if (self.logged_embed) |*run| run else return;
        if (logged.end != null) return;
        var copy = change;
        copy.project = try self.arena().dupe(u8, change.project);
        try logged.projects.append(self.arena(), copy);
    }

    fn embedFinish(ptr: *anyopaque, end: view.EmbedEnd, totals: view.EmbedTotals, message: ?[]const u8) anyerror!void {
        const self = fromPtr(ptr);
        const logged = &self.logged_embed.?;
        logged.end = end;
        logged.totals = totals;
        logged.message = if (message) |text| try self.arena().dupe(u8, text) else null;
    }

    const embed_log_vtable = view.EmbedLog.VTable{
        .start = embedStart,
        .topic = embedTopic,
        .project = embedProject,
        .finish = embedFinish,
    };

    // ---- corrections ------------------------------------------------------

    fn isLearned(self: *const World, find_id: i64) bool {
        for (self.learned_corrections.items) |correction| {
            if (correction.find_id == find_id) return true;
        }
        return false;
    }

    fn pendingCorrections(
        ptr: *anyopaque,
        out: std.mem.Allocator,
        model: view.ModelIdentity,
    ) anyerror![]const view.ConfirmedFind {
        _ = model;
        const self = fromPtr(ptr);
        var list = std.ArrayList(view.ConfirmedFind).init(out);
        for (self.confirmed.items) |confirmed_find| {
            if (!self.isLearned(confirmed_find.find_id)) try list.append(confirmed_find);
        }
        return try list.toOwnedSlice();
    }

    fn saveCorrection(ptr: *anyopaque, model: view.ModelIdentity, correction: view.LearnedCorrection) anyerror!void {
        _ = model;
        const self = fromPtr(ptr);
        if (self.isLearned(correction.find_id)) return;
        const topics = try self.arena().alloc(view.LearnedTopic, correction.topics.len);
        for (correction.topics, topics) |topic, *copy| {
            copy.* = .{
                .role = topic.role,
                .amount = topic.amount,
                .vector = try self.arena().dupe(f32, topic.vector),
            };
        }
        try self.learned_corrections.append(self.arena(), .{
            .find_id = correction.find_id,
            .query = try self.arena().dupe(u8, correction.query),
            .query_vector = try self.arena().dupe(f32, correction.query_vector),
            .topics = topics,
        });
    }

    fn learnedCorrections(
        ptr: *anyopaque,
        out: std.mem.Allocator,
        model: view.ModelIdentity,
    ) anyerror![]const view.LearnedCorrection {
        _ = model;
        const self = fromPtr(ptr);
        return try out.dupe(view.LearnedCorrection, self.learned_corrections.items);
    }

    const corrections_vtable = view.CorrectionStore.VTable{
        .pending = pendingCorrections,
        .save = saveCorrection,
        .learned = learnedCorrections,
    };

    const embedder_vtable = view.Embedder.VTable{ .identity = identity, .embed = embed };
    const reranker_vtable = view.Reranker.VTable{ .identity = rerankerIdentity, .score = score };

    const entries_vtable = view.EntrySource.VTable{
        .listProjects = listProjects,
        .listEntryIds = listEntryIds,
        .loadEntry = loadEntry,
        .countChangedSince = countChangedSince,
    };

    const store_vtable = view.VectorStore.VTable{
        .getMeta = getMeta,
        .put = put,
        .setProject = setProject,
        .remove = remove,
        .removeNodesFrom = removeNodesFrom,
        .listGids = listGids,
        .listNodes = listNodes,
        .listProjectIds = listProjectIds,
        .removeProject = removeProject,
        .count = count,
        .countAll = countAll,
        .removeAll = removeAll,
        .nearest = nearest,
        .similarity = similarityTo,
        .getRunMark = getRunMark,
        .setRunMark = setRunMark,
    };
};

test "fixture embedder gives texts that share words a higher similarity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const d = world.deps();
    const a = std.testing.allocator;

    var bread = try d.embedder.embed(a, "how to bake bread", .entry);
    defer bread.deinit(a);
    var also_bread = try d.embedder.embed(a, "bake bread at home", .query);
    defer also_bread.deinit(a);
    var chain = try d.embedder.embed(a, "bicycle chain oil", .entry);
    defer chain.deinit(a);

    try std.testing.expect(World.cosine(bread.values, also_bread.values) >
        World.cosine(bread.values, chain.values));
    try std.testing.expectEqual(@as(u64, 2), world.entry_embeds);
}
