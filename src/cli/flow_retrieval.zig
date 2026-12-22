//! Connects `am embed` / `am find` to real data: g-entries, the
//! find log and the learned corrections from the entry database (the
//! `sqlite` module) and stored embeddings from the vector file (the
//! `vectors` module). Flow itself only sees the seams in `flow.retrieval_view`.

const std = @import("std");
const sqlite = @import("sqlite");
const vectors = @import("vectors");
const app_config = @import("config");
const flow = @import("flow");

const view = flow.retrieval_view;

/// One command's worth of open data. Must stay at a fixed address while its
/// seams are installed in flow.
pub const Session = struct {
    allocator: std.mem.Allocator,
    store: vectors.Store,
    /// The find log row of this command's find, once it has started.
    find_id: ?i64 = null,
    /// The embed log row of this command's embed run, once it has started.
    embed_id: ?i64 = null,

    /// Opens the vector file named by the configuration. The entry database
    /// must already be open.
    pub fn open(allocator: std.mem.Allocator) !Session {
        const cfg = app_config.tryGet() orelse return error.ConfigNotInitialized;
        const path = try allocator.dupeZ(u8, cfg.resolved.index_file);
        defer allocator.free(path);
        const opened = try vectors.Store.open(path, cfg.database.busy_timeout_ms);
        return .{ .allocator = allocator, .store = opened };
    }

    pub fn close(self: *Session) void {
        self.store.close();
    }

    pub fn entries(self: *Session) view.EntrySource {
        return .{ .ptr = self, .vtable = &entries_vtable };
    }

    pub fn vectorStore(self: *Session) view.VectorStore {
        return .{ .ptr = self, .vtable = &store_vtable };
    }

    pub fn findLog(self: *Session) view.FindLog {
        return .{ .ptr = self, .vtable = &find_log_vtable };
    }

    pub fn embedLog(self: *Session) view.EmbedLog {
        return .{ .ptr = self, .vtable = &embed_log_vtable };
    }

    pub fn corrections(self: *Session) view.CorrectionStore {
        return .{ .ptr = self, .vtable = &corrections_vtable };
    }

    fn fromPtr(ptr: *anyopaque) *Session {
        return @ptrCast(@alignCast(ptr));
    }

    // ---- g-entries (entry database) ---------------------------------------

    fn listProjects(ptr: *anyopaque, arena: std.mem.Allocator) anyerror![]view.ProjectRef {
        _ = ptr;
        const projects = try sqlite.listProjects(arena, false);
        const out = try arena.alloc(view.ProjectRef, projects.len);
        for (projects, 0..) |project, i| out[i] = .{ .id = project.id, .name = project.name };
        return out;
    }

    fn listEntryIds(ptr: *anyopaque, arena: std.mem.Allocator, project_id: i64) anyerror![]const []const u8 {
        _ = ptr;
        const rows = try sqlite.listGentriesByProject(arena, project_id);
        const out = try arena.alloc([]const u8, rows.len);
        for (rows, 0..) |row, i| out[i] = row.id;
        return out;
    }

    fn loadEntry(ptr: *anyopaque, arena: std.mem.Allocator, gid: []const u8) anyerror!?view.EntryDetail {
        _ = ptr;
        const entry = (try sqlite.getGentryWithBody(arena, gid)) orelse return null;
        // Entries from before projects existed have no project; they are not searchable.
        const owner = entry.project_id orelse return null;
        return view.EntryDetail{
            .gid = entry.id,
            .project_id = owner,
            .title = entry.text,
            .body = entry.content orelse "",
        };
    }

    fn countChangedSince(ptr: *anyopaque, project_id: i64, since_ms: i64) anyerror!u64 {
        _ = ptr;
        const changed = try sqlite.countGentriesChangedSince(project_id, since_ms);
        return @intCast(changed);
    }

    // ---- stored embeddings (vector file) ----------------------------------

    fn toModel(model: view.ModelIdentity) vectors.Model {
        return .{ .model_id = model.model_id, .weights_sha256 = model.weights_sha256 };
    }

    fn getMeta(ptr: *anyopaque, gid: []const u8, node: u32, model: view.ModelIdentity) anyerror!?view.StoredMeta {
        const self = fromPtr(ptr);
        const meta = (try self.store.getMeta(gid, node, toModel(model))) orelse return null;
        return view.StoredMeta{
            .content_sha256 = meta.content_sha256,
            .same_model = meta.same_model,
            .project_id = meta.project_id,
        };
    }

    fn setProject(ptr: *anyopaque, gid: []const u8, project_id: i64) anyerror!u64 {
        const self = fromPtr(ptr);
        return try self.store.setProject(gid, project_id);
    }

    fn put(ptr: *anyopaque, row: view.PutRow) anyerror!void {
        const self = fromPtr(ptr);
        try self.store.put(self.allocator, .{
            .gid = row.gid,
            .node = row.node,
            .project_id = row.project_id,
            .model = toModel(row.model),
            .content_sha256 = row.content_sha256,
            .token_count = row.token_count,
            .truncated = row.truncated,
            .vector = row.vector,
        });
    }

    fn remove(ptr: *anyopaque, gid: []const u8) anyerror!u64 {
        const self = fromPtr(ptr);
        return try self.store.remove(gid);
    }

    fn removeNodesFrom(ptr: *anyopaque, gid: []const u8, first_node: u32) anyerror!u64 {
        const self = fromPtr(ptr);
        return try self.store.removeNodesFrom(gid, first_node);
    }

    fn listGids(ptr: *anyopaque, arena: std.mem.Allocator, project_id: i64) anyerror![]const []const u8 {
        const self = fromPtr(ptr);
        return try self.store.listGids(arena, project_id);
    }

    fn listNodes(ptr: *anyopaque, arena: std.mem.Allocator, gid: []const u8) anyerror![]u32 {
        const self = fromPtr(ptr);
        return try self.store.listNodes(arena, gid);
    }

    fn listProjectIds(ptr: *anyopaque, arena: std.mem.Allocator) anyerror![]i64 {
        const self = fromPtr(ptr);
        return try self.store.listProjectIds(arena);
    }

    fn removeProject(ptr: *anyopaque, project_id: i64) anyerror!u64 {
        const self = fromPtr(ptr);
        return try self.store.removeProject(project_id);
    }

    fn count(ptr: *anyopaque, project_id: ?i64, model: view.ModelIdentity) anyerror!u64 {
        const self = fromPtr(ptr);
        return try self.store.count(project_id, toModel(model));
    }

    fn countAll(ptr: *anyopaque) anyerror!u64 {
        const self = fromPtr(ptr);
        return try self.store.countAll();
    }

    fn removeAll(ptr: *anyopaque) anyerror!u64 {
        const self = fromPtr(ptr);
        return try self.store.removeAll();
    }

    fn nearest(
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        query: []const f32,
        project_id: ?i64,
        model: view.ModelIdentity,
        k: usize,
    ) anyerror![]view.Neighbor {
        const self = fromPtr(ptr);
        const found = try self.store.nearest(arena, query, project_id, toModel(model), k);
        const out = try arena.alloc(view.Neighbor, found.len);
        for (found, 0..) |*item, i| {
            out[i] = .{
                .gid = try arena.dupe(u8, item.gid()),
                .node = item.node,
                .similarity = item.similarity,
                .truncated = item.truncated,
            };
        }
        return out;
    }

    fn similarityTo(
        ptr: *anyopaque,
        query: []const f32,
        gid: []const u8,
        node: u32,
        model: view.ModelIdentity,
    ) anyerror!?view.StoredSimilarity {
        const self = fromPtr(ptr);
        const found = (try self.store.similarityTo(self.allocator, query, gid, node, toModel(model))) orelse return null;
        return view.StoredSimilarity{ .similarity = found.similarity, .truncated = found.truncated };
    }

    fn getRunMark(ptr: *anyopaque, project_id: i64, model: view.ModelIdentity) anyerror!?i64 {
        const self = fromPtr(ptr);
        return try self.store.getRunMark(project_id, toModel(model));
    }

    fn setRunMark(ptr: *anyopaque, project_id: i64, model: view.ModelIdentity, started_ms: i64) anyerror!void {
        const self = fromPtr(ptr);
        try self.store.setRunMark(project_id, toModel(model), started_ms);
    }

    // ---- find log (entry database) ----------------------------------------

    fn findStatus(stage: view.FindStage) sqlite.FindStatus {
        return switch (stage) {
            .embedding => .embedding,
            .searching => .searching,
        };
    }

    /// The row is written under this process's id, so whoever started the
    /// process (the TUI) can find it.
    fn logStart(ptr: *anyopaque, query: []const u8, project: ?[]const u8, stage: view.FindStage) anyerror!i64 {
        const self = fromPtr(ptr);
        // An unknown project is recorded as none; the find then fails, and
        // its row says the project was not found.
        const project_id: ?i64 = if (project) |name| try sqlite.getProjectByName(name) else null;
        const pid: i64 = std.os.linux.getpid();
        const id = try sqlite.startFind(pid, query, project_id, findStatus(stage));
        self.find_id = id;
        return id;
    }

    fn logStage(ptr: *anyopaque, stage: view.FindStage) anyerror!void {
        const self = fromPtr(ptr);
        try sqlite.setFindStatus(self.find_id orelse return error.FindNotStarted, findStatus(stage));
    }

    fn logFinish(ptr: *anyopaque, topics: []const view.FoundTopic) anyerror!void {
        const self = fromPtr(ptr);
        const results = try self.allocator.alloc(sqlite.FindResult, topics.len);
        defer self.allocator.free(results);
        for (topics, results) |topic, *result| {
            result.* = .{
                .node = .{
                    .gid = topic.gid,
                    .node_index = topic.node,
                    .path = topic.path,
                    .title = topic.title,
                    .excerpt = topic.excerpt,
                    .fingerprint = topic.fingerprint,
                },
                .project_name = topic.project,
                .final_score = topic.final_score,
                .similarity = topic.similarity,
                .rerank_score = topic.rerank_score,
                .embedder_rank = @intCast(topic.embedder_rank),
            };
        }
        try sqlite.finishFind(self.find_id orelse return error.FindNotStarted, results);
    }

    fn logFail(ptr: *anyopaque, end: view.FindEnd, message: []const u8) anyerror!void {
        const self = fromPtr(ptr);
        const status: sqlite.FindStatus = switch (end) {
            .failed => .failed,
            .stopped => .stopped,
        };
        try sqlite.failFind(self.find_id orelse return error.FindNotStarted, status, message);
    }

    const find_log_vtable = view.FindLog.VTable{
        .start = logStart,
        .stage = logStage,
        .finish = logFinish,
        .fail = logFail,
    };

    // ---- embed log (entry database) ---------------------------------------

    /// The row is written under this process's id, like a find's.
    fn embedStart(
        ptr: *anyopaque,
        kind: view.EmbedKind,
        project: ?[]const u8,
        find_id: ?i64,
        model_id: ?[]const u8,
    ) anyerror!i64 {
        const self = fromPtr(ptr);
        // An unknown project is recorded as none; the run then fails, and
        // its row says the project was not found.
        const project_id: ?i64 = if (project) |name| try sqlite.getProjectByName(name) else null;
        const stored_kind: sqlite.EmbedKind = switch (kind) {
            .embed => .embed,
            .find => .find,
            .reset => .reset,
        };
        const id = try sqlite.startEmbed(std.os.linux.getpid(), stored_kind, find_id, project_id, model_id);
        self.embed_id = id;
        return id;
    }

    /// Topics and project changes outside a run (none was started) are not kept.
    fn embedTopic(ptr: *anyopaque, topic: view.EmbedTopic) anyerror!void {
        const self = fromPtr(ptr);
        const id = self.embed_id orelse return;
        try sqlite.addEmbedTopic(id, .{
            .action = switch (topic.action) {
                .embedded => .embedded,
                .removed => .removed,
            },
            .project_name = topic.project,
            .gid = topic.gid,
            .node_index = topic.node,
            .path = topic.path,
            .truncated = topic.truncated,
        });
    }

    fn embedProject(ptr: *anyopaque, change: view.EmbedProjectChange) anyerror!void {
        const self = fromPtr(ptr);
        const id = self.embed_id orelse return;
        try sqlite.addEmbedProject(id, .{
            .project_name = change.project,
            .embedded = change.embedded,
            .removed = change.removed,
            .truncated = change.truncated,
        });
    }

    fn embedFinish(ptr: *anyopaque, end: view.EmbedEnd, totals: view.EmbedTotals, message: ?[]const u8) anyerror!void {
        const self = fromPtr(ptr);
        const id = self.embed_id orelse return error.EmbedNotStarted;
        const status: sqlite.EmbedStatus = switch (end) {
            .done => .done,
            .stopped => .stopped,
            .failed => .failed,
        };
        try sqlite.finishEmbed(id, status, .{
            .embedded = totals.embedded,
            .unchanged = totals.unchanged,
            .removed = totals.removed,
            .truncated = totals.truncated,
        }, message);
        self.embed_id = null;
    }

    const embed_log_vtable = view.EmbedLog.VTable{
        .start = embedStart,
        .topic = embedTopic,
        .project = embedProject,
        .finish = embedFinish,
    };

    // ---- learned corrections (entry database) -----------------------------

    fn toLearnedModel(model: view.ModelIdentity) sqlite.FindLearnedModel {
        return .{ .model_id = model.model_id, .weights_sha256 = model.weights_sha256 };
    }

    fn topicCopy(node: sqlite.FindNode) view.TopicCopy {
        return .{
            .gid = node.gid,
            .node = node.node_index,
            .path = node.path,
            .title = node.title,
            .excerpt = node.excerpt,
        };
    }

    /// The finds whose corrections were confirmed in the TUI and that are
    /// not learned yet with `model`, each with what it showed and what was
    /// confirmed as correct.
    fn pendingCorrections(
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        model: view.ModelIdentity,
    ) anyerror![]const view.ConfirmedFind {
        _ = ptr;
        const ids = try sqlite.unlearnedFinds(arena, toLearnedModel(model));
        var waiting = std.ArrayList(view.ConfirmedFind).init(arena);
        for (ids) |id| {
            const logged = (try sqlite.loadFind(arena, id)) orelse continue;
            const shown = try arena.alloc(view.TopicCopy, logged.results.len);
            for (logged.results, shown) |result, *copy| copy.* = topicCopy(result.node);
            const correct = try arena.alloc(view.TopicCopy, logged.corrections.len);
            for (logged.corrections, correct) |item, *copy| copy.* = topicCopy(item.node);
            try waiting.append(.{ .find_id = id, .query = logged.query, .shown = shown, .correct = correct });
        }
        return waiting.items;
    }

    fn saveCorrection(ptr: *anyopaque, model: view.ModelIdentity, correction: view.LearnedCorrection) anyerror!void {
        const self = fromPtr(ptr);
        const topics = try self.allocator.alloc(sqlite.FindLearnedTopic, correction.topics.len);
        defer self.allocator.free(topics);
        for (correction.topics, topics) |topic, *row| {
            const role: sqlite.FindLearnedRole = switch (topic.role) {
                .correct => .correct,
                .wrong => .wrong,
            };
            row.* = .{ .role = role, .amount = topic.amount, .vector = topic.vector };
        }
        try sqlite.saveLearnedFind(toLearnedModel(model), .{
            .find_id = correction.find_id,
            .query = correction.query,
            .query_vector = correction.query_vector,
            .topics = topics,
        });
    }

    fn learnedCorrections(
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        model: view.ModelIdentity,
    ) anyerror![]const view.LearnedCorrection {
        _ = ptr;
        const rows = try sqlite.loadLearnedFinds(arena, toLearnedModel(model));
        const learned = try arena.alloc(view.LearnedCorrection, rows.len);
        for (rows, learned) |row, *correction| {
            const topics = try arena.alloc(view.LearnedTopic, row.topics.len);
            for (row.topics, topics) |stored, *topic| {
                const role: view.TopicRole = switch (stored.role) {
                    .correct => .correct,
                    .wrong => .wrong,
                };
                topic.* = .{ .role = role, .amount = stored.amount, .vector = stored.vector };
            }
            correction.* = .{
                .find_id = row.find_id,
                .query = row.query,
                .query_vector = row.query_vector,
                .topics = topics,
            };
        }
        return learned;
    }

    const corrections_vtable = view.CorrectionStore.VTable{
        .pending = pendingCorrections,
        .save = saveCorrection,
        .learned = learnedCorrections,
    };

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
