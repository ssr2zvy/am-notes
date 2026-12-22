//! Injectable boundaries for `am embed` and `am find`.
//!
//! Six seams: the embedding model, the reranking model, the g-entry source,
//! the vector store, the find log and the correction store. Production wires
//! the native models and the SQLite adapters; tests wire
//! `retrieval_fixture.zig`. Nothing behind these seams may invent a vector or
//! a score: a missing model or store is an error. A find log that is not
//! wired records nothing; a correction store that is not wired holds nothing.

const std = @import("std");

/// What a text is being embedded as. Models that treat the search string
/// differently from stored text use this to pick the right form.
pub const Role = enum { query, entry };

/// One embedded text. `values` belongs to the allocator passed to `embed`.
pub const Embedding = struct {
    values: []f32 = &.{},
    /// Tokens the model read.
    token_count: u32 = 0,
    /// True when the text was longer than the model reads, so only its start
    /// was embedded.
    truncated: bool = false,

    pub fn deinit(self: *Embedding, allocator: std.mem.Allocator) void {
        if (self.values.len != 0) allocator.free(self.values);
        self.* = .{};
    }
};

/// Names the exact model build behind a seam. Stored with every vector so
/// vectors from another model are never compared with the current one.
/// Borrowed from the backend; valid until the backend is reset.
pub const ModelIdentity = struct {
    model_id: []const u8,
    weights_sha256: []const u8,
};

pub const Error = error{
    /// Policy switches the model off.
    ModelDisabled,
    /// No model is wired into this process.
    BackendUnavailable,
    /// A model package folder or one of its files does not exist.
    PackageMissing,
    /// A model package is damaged, inconsistent, or of a kind this engine cannot run.
    PackageInvalid,
    StoreUnavailable,
    InvalidRequest,
    InputTooLarge,
    InferenceFailed,
    /// A stop signal arrived between two texts.
    Interrupted,
    OutOfMemory,
};

pub const Embedder = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        identity: *const fn (ptr: *anyopaque) anyerror!ModelIdentity,
        embed: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            text: []const u8,
            role: Role,
        ) anyerror!Embedding,
    };

    pub fn identity(self: Embedder) anyerror!ModelIdentity {
        return self.vtable.identity(self.ptr);
    }

    pub fn embed(
        self: Embedder,
        allocator: std.mem.Allocator,
        text: []const u8,
        role: Role,
    ) anyerror!Embedding {
        return self.vtable.embed(self.ptr, allocator, text, role);
    }
};

pub const Reranker = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The model build that scores. Nothing is stored under it;
        /// `find --diagnostics` writes it down.
        identity: *const fn (ptr: *anyopaque) anyerror!ModelIdentity,
        /// One raw relevance score per text, in the order given; higher is
        /// more relevant. The scores are not probabilities. Caller frees.
        score: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
            query: []const u8,
            texts: []const []const u8,
        ) anyerror![]f32,
    };

    pub fn identity(self: Reranker) anyerror!ModelIdentity {
        return self.vtable.identity(self.ptr);
    }

    pub fn score(
        self: Reranker,
        allocator: std.mem.Allocator,
        query: []const u8,
        texts: []const []const u8,
    ) anyerror![]f32 {
        return self.vtable.score(self.ptr, allocator, query, texts);
    }
};

pub const ProjectRef = struct {
    id: i64,
    name: []const u8,
};

pub const EntryDetail = struct {
    gid: []const u8,
    project_id: i64,
    title: []const u8,
    /// Empty when the entry has no body.
    body: []const u8,
};

/// Read-only view of active g-entries. Every returned slice is allocated
/// from the allocator passed in; callers use an arena.
pub const EntrySource = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Active projects.
        listProjects: *const fn (ptr: *anyopaque, arena: std.mem.Allocator) anyerror![]ProjectRef,
        /// Gids of the active entries in one project.
        listEntryIds: *const fn (
            ptr: *anyopaque,
            arena: std.mem.Allocator,
            project_id: i64,
        ) anyerror![]const []const u8,
        /// Null when the entry does not exist or is deleted.
        loadEntry: *const fn (
            ptr: *anyopaque,
            arena: std.mem.Allocator,
            gid: []const u8,
        ) anyerror!?EntryDetail,
        /// Active entries in the project created or edited at or after `since_ms`.
        countChangedSince: *const fn (ptr: *anyopaque, project_id: i64, since_ms: i64) anyerror!u64,
    };

    pub fn listProjects(self: EntrySource, arena: std.mem.Allocator) anyerror![]ProjectRef {
        return self.vtable.listProjects(self.ptr, arena);
    }

    pub fn listEntryIds(
        self: EntrySource,
        arena: std.mem.Allocator,
        project_id: i64,
    ) anyerror![]const []const u8 {
        return self.vtable.listEntryIds(self.ptr, arena, project_id);
    }

    pub fn loadEntry(self: EntrySource, arena: std.mem.Allocator, gid: []const u8) anyerror!?EntryDetail {
        return self.vtable.loadEntry(self.ptr, arena, gid);
    }

    pub fn countChangedSince(self: EntrySource, project_id: i64, since_ms: i64) anyerror!u64 {
        return self.vtable.countChangedSince(self.ptr, project_id, since_ms);
    }
};

pub const CONTENT_HASH_LEN = 32;

pub const StoredMeta = struct {
    /// SHA-256 of the text that was embedded.
    content_sha256: [CONTENT_HASH_LEN]u8,
    /// True when the row was written by the model identity asked about.
    same_model: bool,
    /// The project the row is stored under.
    project_id: i64,
};

pub const PutRow = struct {
    gid: []const u8,
    /// Which of the entry's texts this is, counted from 0.
    node: u32,
    project_id: i64,
    model: ModelIdentity,
    content_sha256: [CONTENT_HASH_LEN]u8,
    token_count: u32,
    truncated: bool,
    vector: []const f32,
};

pub const Neighbor = struct {
    gid: []const u8,
    /// Which of the entry's texts the vector belongs to, counted from 0.
    node: u32,
    /// Cosine similarity to the query vector.
    similarity: f32,
    /// The stored vector covers only the start of that text.
    truncated: bool,
};

/// How similar one stored vector is to a vector asked about.
pub const StoredSimilarity = struct {
    /// Cosine similarity.
    similarity: f32,
    /// The stored vector covers only the start of its text.
    truncated: bool,
};

/// Stored vectors. A g-entry is embedded as several texts, numbered from 0
/// in the order they stand in it; there is one vector per text, named by the
/// entry's gid and that number. How the numbers are packed is the store's
/// business; the seam speaks f32.
pub const VectorStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        getMeta: *const fn (ptr: *anyopaque, gid: []const u8, node: u32, model: ModelIdentity) anyerror!?StoredMeta,
        put: *const fn (ptr: *anyopaque, row: PutRow) anyerror!void,
        /// File every vector of an entry under `project_id` (the entry
        /// moved); returns how many changed.
        setProject: *const fn (ptr: *anyopaque, gid: []const u8, project_id: i64) anyerror!u64,
        /// Drop every vector of an entry; returns how many were dropped.
        remove: *const fn (ptr: *anyopaque, gid: []const u8) anyerror!u64,
        /// Drop the vectors of an entry's texts numbered `first_node` and
        /// up; returns how many were dropped.
        removeNodesFrom: *const fn (ptr: *anyopaque, gid: []const u8, first_node: u32) anyerror!u64,
        /// Gids stored for one project, whatever model wrote them.
        listGids: *const fn (
            ptr: *anyopaque,
            arena: std.mem.Allocator,
            project_id: i64,
        ) anyerror![]const []const u8,
        /// The numbers of the texts stored for one entry, lowest first,
        /// whatever model wrote them.
        listNodes: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, gid: []const u8) anyerror![]u32,
        /// Every project id that has at least one stored vector.
        listProjectIds: *const fn (ptr: *anyopaque, arena: std.mem.Allocator) anyerror![]i64,
        /// Drop every vector of a project; returns how many were dropped.
        removeProject: *const fn (ptr: *anyopaque, project_id: i64) anyerror!u64,
        /// Vectors written by `model`, in one project or (null) in all.
        count: *const fn (ptr: *anyopaque, project_id: ?i64, model: ModelIdentity) anyerror!u64,
        /// Every stored vector, whatever model wrote it.
        countAll: *const fn (ptr: *anyopaque) anyerror!u64,
        /// Drop every vector and every run mark, of every project and model;
        /// returns how many vectors were dropped.
        removeAll: *const fn (ptr: *anyopaque) anyerror!u64,
        /// The `k` vectors written by `model` that are nearest to `query`,
        /// nearest first. Fewer than `k` only when no more exist.
        nearest: *const fn (
            ptr: *anyopaque,
            arena: std.mem.Allocator,
            query: []const f32,
            project_id: ?i64,
            model: ModelIdentity,
            k: usize,
        ) anyerror![]Neighbor,
        /// How similar the vector `model` stored for one text of an entry is
        /// to `query`; null when it stored none for that text.
        similarity: *const fn (
            ptr: *anyopaque,
            query: []const f32,
            gid: []const u8,
            node: u32,
            model: ModelIdentity,
        ) anyerror!?StoredSimilarity,
        /// When the last completed `embed` run of this project began, for `model`.
        getRunMark: *const fn (ptr: *anyopaque, project_id: i64, model: ModelIdentity) anyerror!?i64,
        setRunMark: *const fn (
            ptr: *anyopaque,
            project_id: i64,
            model: ModelIdentity,
            started_ms: i64,
        ) anyerror!void,
    };

    pub fn getMeta(self: VectorStore, gid: []const u8, node: u32, model: ModelIdentity) anyerror!?StoredMeta {
        return self.vtable.getMeta(self.ptr, gid, node, model);
    }

    pub fn put(self: VectorStore, row: PutRow) anyerror!void {
        return self.vtable.put(self.ptr, row);
    }

    pub fn setProject(self: VectorStore, gid: []const u8, project_id: i64) anyerror!u64 {
        return self.vtable.setProject(self.ptr, gid, project_id);
    }

    pub fn remove(self: VectorStore, gid: []const u8) anyerror!u64 {
        return self.vtable.remove(self.ptr, gid);
    }

    pub fn removeNodesFrom(self: VectorStore, gid: []const u8, first_node: u32) anyerror!u64 {
        return self.vtable.removeNodesFrom(self.ptr, gid, first_node);
    }

    pub fn listGids(
        self: VectorStore,
        arena: std.mem.Allocator,
        project_id: i64,
    ) anyerror![]const []const u8 {
        return self.vtable.listGids(self.ptr, arena, project_id);
    }

    pub fn listNodes(self: VectorStore, arena: std.mem.Allocator, gid: []const u8) anyerror![]u32 {
        return self.vtable.listNodes(self.ptr, arena, gid);
    }

    pub fn listProjectIds(self: VectorStore, arena: std.mem.Allocator) anyerror![]i64 {
        return self.vtable.listProjectIds(self.ptr, arena);
    }

    pub fn removeProject(self: VectorStore, project_id: i64) anyerror!u64 {
        return self.vtable.removeProject(self.ptr, project_id);
    }

    pub fn count(self: VectorStore, project_id: ?i64, model: ModelIdentity) anyerror!u64 {
        return self.vtable.count(self.ptr, project_id, model);
    }

    pub fn countAll(self: VectorStore) anyerror!u64 {
        return self.vtable.countAll(self.ptr);
    }

    pub fn removeAll(self: VectorStore) anyerror!u64 {
        return self.vtable.removeAll(self.ptr);
    }

    pub fn nearest(
        self: VectorStore,
        arena: std.mem.Allocator,
        query: []const f32,
        project_id: ?i64,
        model: ModelIdentity,
        k: usize,
    ) anyerror![]Neighbor {
        return self.vtable.nearest(self.ptr, arena, query, project_id, model, k);
    }

    pub fn similarity(
        self: VectorStore,
        query: []const f32,
        gid: []const u8,
        node: u32,
        model: ModelIdentity,
    ) anyerror!?StoredSimilarity {
        return self.vtable.similarity(self.ptr, query, gid, node, model);
    }

    pub fn getRunMark(self: VectorStore, project_id: i64, model: ModelIdentity) anyerror!?i64 {
        return self.vtable.getRunMark(self.ptr, project_id, model);
    }

    pub fn setRunMark(
        self: VectorStore,
        project_id: i64,
        model: ModelIdentity,
        started_ms: i64,
    ) anyerror!void {
        return self.vtable.setRunMark(self.ptr, project_id, model, started_ms);
    }
};

/// What a find is doing, as its log records it.
pub const FindStage = enum { embedding, searching };

/// How a find that returned nothing ended.
pub const FindEnd = enum { failed, stopped };

/// A topic a find returned, as the find log keeps it.
pub const FoundTopic = struct {
    project: []const u8,
    gid: []const u8,
    /// Which of the entry's texts it is, counted from 0.
    node: u32,
    path: []const u8,
    title: []const u8,
    /// The topic's lines as gtext.
    excerpt: []const u8,
    /// SHA-256 of the text the models read.
    fingerprint: [CONTENT_HASH_LEN]u8,
    final_score: f32,
    similarity: f32,
    rerank_score: f32,
    embedder_rank: usize,
};

/// Where every `find` is recorded: once when it starts, when it moves on
/// from embedding to searching, and when it ends, with its results or why it
/// returned none. One find per log. The default (nothing wired) records
/// nothing.
pub const FindLog = struct {
    ptr: ?*anyopaque = null,
    vtable: ?*const VTable = null,

    pub const VTable = struct {
        /// Returns the id the find is recorded under.
        start: *const fn (ptr: *anyopaque, query: []const u8, project: ?[]const u8, stage: FindStage) anyerror!i64,
        stage: *const fn (ptr: *anyopaque, stage: FindStage) anyerror!void,
        /// The results, best first.
        finish: *const fn (ptr: *anyopaque, topics: []const FoundTopic) anyerror!void,
        fail: *const fn (ptr: *anyopaque, end: FindEnd, message: []const u8) anyerror!void,
    };

    /// The id the find is recorded under; null when nothing is wired.
    pub fn start(self: FindLog, query: []const u8, project: ?[]const u8, first: FindStage) anyerror!?i64 {
        const vtable = self.vtable orelse return null;
        return try vtable.start(self.ptr.?, query, project, first);
    }

    pub fn stage(self: FindLog, now: FindStage) anyerror!void {
        const vtable = self.vtable orelse return;
        return vtable.stage(self.ptr.?, now);
    }

    pub fn finish(self: FindLog, topics: []const FoundTopic) anyerror!void {
        const vtable = self.vtable orelse return;
        return vtable.finish(self.ptr.?, topics);
    }

    pub fn fail(self: FindLog, end: FindEnd, message: []const u8) anyerror!void {
        const vtable = self.vtable orelse return;
        return vtable.fail(self.ptr.?, end, message);
    }
};

/// What started an embed run.
pub const EmbedKind = enum { embed, find, reset };

/// What an embed run did to a topic.
pub const EmbedAction = enum { embedded, removed };

/// How an embed run ended.
pub const EmbedEnd = enum { done, stopped, failed };

/// A topic an embed run embedded or removed, as the embed log keeps it.
pub const EmbedTopic = struct {
    action: EmbedAction,
    project: []const u8,
    gid: []const u8,
    /// Which of the entry's texts it is, counted from 0.
    node: u32,
    /// Its path in the entry; null for a removed topic (it is gone).
    path: ?[]const u8,
    /// Only its start was embedded.
    truncated: bool = false,
};

/// What an embed run changed in one project.
pub const EmbedProjectChange = struct {
    project: []const u8,
    embedded: u64 = 0,
    removed: u64 = 0,
    truncated: u64 = 0,
};

pub const EmbedTotals = struct {
    embedded: u64 = 0,
    unchanged: u64 = 0,
    removed: u64 = 0,
    truncated: u64 = 0,
};

/// Where every embed run is recorded: once when it starts, each topic it
/// embeds or removes and each project it changes as it goes, and its totals
/// when it ends. One run per log. The default (nothing wired) records
/// nothing.
pub const EmbedLog = struct {
    ptr: ?*anyopaque = null,
    vtable: ?*const VTable = null,

    pub const VTable = struct {
        /// Returns the id the run is recorded under.
        start: *const fn (
            ptr: *anyopaque,
            kind: EmbedKind,
            project: ?[]const u8,
            find_id: ?i64,
            model_id: ?[]const u8,
        ) anyerror!i64,
        topic: *const fn (ptr: *anyopaque, topic: EmbedTopic) anyerror!void,
        project: *const fn (ptr: *anyopaque, change: EmbedProjectChange) anyerror!void,
        finish: *const fn (ptr: *anyopaque, end: EmbedEnd, totals: EmbedTotals, message: ?[]const u8) anyerror!void,
    };

    /// True when runs are recorded somewhere.
    pub fn enabled(self: EmbedLog) bool {
        return self.vtable != null;
    }

    /// The id the run is recorded under; null when nothing is wired.
    /// `scope` is the project it embeds; null for every project.
    pub fn start(self: EmbedLog, kind: EmbedKind, scope: ?[]const u8, find_id: ?i64, model_id: ?[]const u8) anyerror!?i64 {
        const vtable = self.vtable orelse return null;
        return try vtable.start(self.ptr.?, kind, scope, find_id, model_id);
    }

    pub fn topic(self: EmbedLog, item: EmbedTopic) anyerror!void {
        const vtable = self.vtable orelse return;
        return vtable.topic(self.ptr.?, item);
    }

    pub fn project(self: EmbedLog, change: EmbedProjectChange) anyerror!void {
        const vtable = self.vtable orelse return;
        return vtable.project(self.ptr.?, change);
    }

    pub fn finish(self: EmbedLog, end: EmbedEnd, totals: EmbedTotals, message: ?[]const u8) anyerror!void {
        const vtable = self.vtable orelse return;
        return vtable.finish(self.ptr.?, end, totals, message);
    }
};

/// A topic as the find log copied it, when a find returned it or when it was
/// taken as correct.
pub const TopicCopy = struct {
    gid: []const u8,
    /// Which of the entry's texts it was, counted from 0.
    node: u32,
    path: []const u8,
    title: []const u8,
    /// The topic's lines as gtext.
    excerpt: []const u8,
};

/// A find whose corrections were confirmed: what it was asked, what it
/// showed and what it should have returned.
pub const ConfirmedFind = struct {
    find_id: i64,
    query: []const u8,
    /// The results it showed, best first.
    shown: []const TopicCopy,
    /// The topics confirmed as the ones it should have returned.
    correct: []const TopicCopy,
};

/// What a topic of a learned correction is: one the find should have
/// returned, or a result that was passed over.
pub const TopicRole = enum { correct, wrong };

pub const LearnedTopic = struct {
    role: TopicRole,
    /// How far the correction moves the topic's final score: up for a
    /// correct topic, down for a wrong one. Never negative.
    amount: f32,
    /// The topic's vector when the correction was learned, unit length.
    vector: []const f32,
};

/// What `find` keeps of a confirmed find, to change the scores of later
/// finds (see `corrections.zig`).
pub const LearnedCorrection = struct {
    find_id: i64,
    /// The string the corrected find was asked.
    query: []const u8,
    /// Its vector, unit length. Empty when the correction changes nothing.
    query_vector: []const f32,
    /// Empty when the correction changes nothing.
    topics: []const LearnedTopic,
};

/// Where the corrections `find` has learned are kept, one per confirmed find
/// and embedder. The default (nothing wired) holds nothing: no find is
/// waiting to be learned, nothing is learned, saving does nothing.
pub const CorrectionStore = struct {
    ptr: ?*anyopaque = null,
    vtable: ?*const VTable = null,

    pub const VTable = struct {
        /// The confirmed finds not yet learned for `model`, oldest first.
        pending: *const fn (
            ptr: *anyopaque,
            arena: std.mem.Allocator,
            model: ModelIdentity,
        ) anyerror![]const ConfirmedFind,
        /// Keep what was learned from one confirmed find, for `model`.
        save: *const fn (ptr: *anyopaque, model: ModelIdentity, correction: LearnedCorrection) anyerror!void,
        /// Every correction learned for `model`, oldest first.
        learned: *const fn (
            ptr: *anyopaque,
            arena: std.mem.Allocator,
            model: ModelIdentity,
        ) anyerror![]const LearnedCorrection,
    };

    pub fn pending(self: CorrectionStore, arena: std.mem.Allocator, model: ModelIdentity) anyerror![]const ConfirmedFind {
        const vtable = self.vtable orelse return &.{};
        return vtable.pending(self.ptr.?, arena, model);
    }

    pub fn save(self: CorrectionStore, model: ModelIdentity, correction: LearnedCorrection) anyerror!void {
        const vtable = self.vtable orelse return;
        return vtable.save(self.ptr.?, model, correction);
    }

    pub fn learned(self: CorrectionStore, arena: std.mem.Allocator, model: ModelIdentity) anyerror![]const LearnedCorrection {
        const vtable = self.vtable orelse return &.{};
        return vtable.learned(self.ptr.?, arena, model);
    }
};

/// Models that refuse every call. Used when the process has not wired the
/// native models (`unconfigured`) and when policy turns the model off
/// (`disabled`). An honest failure: it never returns a vector or a score.
pub const RefusingModels = struct {
    reason: Reason = .unconfigured,

    pub const Reason = enum { unconfigured, disabled };

    pub fn embedder(self: *RefusingModels) Embedder {
        return .{ .ptr = self, .vtable = &embedder_vtable };
    }

    pub fn reranker(self: *RefusingModels) Reranker {
        return .{ .ptr = self, .vtable = &reranker_vtable };
    }

    fn refusal(ptr: *anyopaque) anyerror {
        const self: *RefusingModels = @ptrCast(@alignCast(ptr));
        return switch (self.reason) {
            .unconfigured => Error.BackendUnavailable,
            .disabled => Error.ModelDisabled,
        };
    }

    fn identity(ptr: *anyopaque) anyerror!ModelIdentity {
        return refusal(ptr);
    }

    fn embed(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        text: []const u8,
        role: Role,
    ) anyerror!Embedding {
        _ = allocator;
        _ = text;
        _ = role;
        return refusal(ptr);
    }

    fn score(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        query: []const u8,
        texts: []const []const u8,
    ) anyerror![]f32 {
        _ = allocator;
        _ = query;
        _ = texts;
        return refusal(ptr);
    }

    const embedder_vtable = Embedder.VTable{ .identity = identity, .embed = embed };
    const reranker_vtable = Reranker.VTable{ .identity = identity, .score = score };
};

/// Entry source and vector store that refuse every call. Used when the
/// process has not opened the entry database and the vector file.
pub const MissingData = struct {
    pub fn entries(self: *MissingData) EntrySource {
        return .{ .ptr = self, .vtable = &entries_vtable };
    }

    pub fn store(self: *MissingData) VectorStore {
        return .{ .ptr = self, .vtable = &store_vtable };
    }

    fn listProjects(ptr: *anyopaque, arena: std.mem.Allocator) anyerror![]ProjectRef {
        _ = ptr;
        _ = arena;
        return Error.StoreUnavailable;
    }

    fn listEntryIds(ptr: *anyopaque, arena: std.mem.Allocator, project_id: i64) anyerror![]const []const u8 {
        _ = ptr;
        _ = arena;
        _ = project_id;
        return Error.StoreUnavailable;
    }

    fn loadEntry(ptr: *anyopaque, arena: std.mem.Allocator, gid: []const u8) anyerror!?EntryDetail {
        _ = ptr;
        _ = arena;
        _ = gid;
        return Error.StoreUnavailable;
    }

    fn countChangedSince(ptr: *anyopaque, project_id: i64, since_ms: i64) anyerror!u64 {
        _ = ptr;
        _ = project_id;
        _ = since_ms;
        return Error.StoreUnavailable;
    }

    fn getMeta(ptr: *anyopaque, gid: []const u8, node: u32, model: ModelIdentity) anyerror!?StoredMeta {
        _ = ptr;
        _ = gid;
        _ = node;
        _ = model;
        return Error.StoreUnavailable;
    }

    fn put(ptr: *anyopaque, row: PutRow) anyerror!void {
        _ = ptr;
        _ = row;
        return Error.StoreUnavailable;
    }

    fn setProject(ptr: *anyopaque, gid: []const u8, project_id: i64) anyerror!u64 {
        _ = ptr;
        _ = gid;
        _ = project_id;
        return Error.StoreUnavailable;
    }

    fn remove(ptr: *anyopaque, gid: []const u8) anyerror!u64 {
        _ = ptr;
        _ = gid;
        return Error.StoreUnavailable;
    }

    fn removeNodesFrom(ptr: *anyopaque, gid: []const u8, first_node: u32) anyerror!u64 {
        _ = ptr;
        _ = gid;
        _ = first_node;
        return Error.StoreUnavailable;
    }

    fn listGids(ptr: *anyopaque, arena: std.mem.Allocator, project_id: i64) anyerror![]const []const u8 {
        _ = ptr;
        _ = arena;
        _ = project_id;
        return Error.StoreUnavailable;
    }

    fn listNodes(ptr: *anyopaque, arena: std.mem.Allocator, gid: []const u8) anyerror![]u32 {
        _ = ptr;
        _ = arena;
        _ = gid;
        return Error.StoreUnavailable;
    }

    fn listProjectIds(ptr: *anyopaque, arena: std.mem.Allocator) anyerror![]i64 {
        _ = ptr;
        _ = arena;
        return Error.StoreUnavailable;
    }

    fn removeProject(ptr: *anyopaque, project_id: i64) anyerror!u64 {
        _ = ptr;
        _ = project_id;
        return Error.StoreUnavailable;
    }

    fn count(ptr: *anyopaque, project_id: ?i64, model: ModelIdentity) anyerror!u64 {
        _ = ptr;
        _ = project_id;
        _ = model;
        return Error.StoreUnavailable;
    }

    fn countAll(ptr: *anyopaque) anyerror!u64 {
        _ = ptr;
        return Error.StoreUnavailable;
    }

    fn removeAll(ptr: *anyopaque) anyerror!u64 {
        _ = ptr;
        return Error.StoreUnavailable;
    }

    fn nearest(
        ptr: *anyopaque,
        arena: std.mem.Allocator,
        query: []const f32,
        project_id: ?i64,
        model: ModelIdentity,
        k: usize,
    ) anyerror![]Neighbor {
        _ = ptr;
        _ = arena;
        _ = query;
        _ = project_id;
        _ = model;
        _ = k;
        return Error.StoreUnavailable;
    }

    fn similarityTo(
        ptr: *anyopaque,
        query: []const f32,
        gid: []const u8,
        node: u32,
        model: ModelIdentity,
    ) anyerror!?StoredSimilarity {
        _ = ptr;
        _ = query;
        _ = gid;
        _ = node;
        _ = model;
        return Error.StoreUnavailable;
    }

    fn getRunMark(ptr: *anyopaque, project_id: i64, model: ModelIdentity) anyerror!?i64 {
        _ = ptr;
        _ = project_id;
        _ = model;
        return Error.StoreUnavailable;
    }

    fn setRunMark(ptr: *anyopaque, project_id: i64, model: ModelIdentity, started_ms: i64) anyerror!void {
        _ = ptr;
        _ = project_id;
        _ = model;
        _ = started_ms;
        return Error.StoreUnavailable;
    }

    const entries_vtable = EntrySource.VTable{
        .listProjects = listProjects,
        .listEntryIds = listEntryIds,
        .loadEntry = loadEntry,
        .countChangedSince = countChangedSince,
    };

    const store_vtable = VectorStore.VTable{
        .getMeta = getMeta,
        .put = put,
        .setProject = setProject,
        .remove = remove,
        .removeNodesFrom = removeNodesFrom,
        .listNodes = listNodes,
        .listGids = listGids,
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

test "refusing models never return a vector or a score" {
    var unconfigured = RefusingModels{};
    try std.testing.expectError(Error.BackendUnavailable, unconfigured.embedder().identity());
    try std.testing.expectError(
        Error.BackendUnavailable,
        unconfigured.embedder().embed(std.testing.allocator, "text", .entry),
    );
    try std.testing.expectError(
        Error.BackendUnavailable,
        unconfigured.reranker().score(std.testing.allocator, "q", &.{"a"}),
    );
    try std.testing.expectError(Error.BackendUnavailable, unconfigured.reranker().identity());

    var disabled = RefusingModels{ .reason = .disabled };
    try std.testing.expectError(Error.ModelDisabled, disabled.embedder().identity());
}

test "a find log that is not wired records nothing and does not fail" {
    const none = FindLog{};
    try std.testing.expect((try none.start("q", null, .searching)) == null);
    try none.stage(.searching);
    try none.finish(&.{});
    try none.fail(.failed, "why");
}

test "a correction store that is not wired holds nothing and does not fail" {
    const none = CorrectionStore{};
    const model = ModelIdentity{ .model_id = "m", .weights_sha256 = "h" };
    try std.testing.expectEqual(@as(usize, 0), (try none.pending(std.testing.allocator, model)).len);
    try std.testing.expectEqual(@as(usize, 0), (try none.learned(std.testing.allocator, model)).len);
    try none.save(model, .{ .find_id = 1, .query = "q", .query_vector = &.{}, .topics = &.{} });
}

test "missing data refuses instead of reporting an empty store" {
    var missing = MissingData{};
    const model = ModelIdentity{ .model_id = "m", .weights_sha256 = "h" };
    try std.testing.expectError(Error.StoreUnavailable, missing.store().count(null, model));
    try std.testing.expectError(Error.StoreUnavailable, missing.store().countAll());
    try std.testing.expectError(Error.StoreUnavailable, missing.store().removeAll());
    try std.testing.expectError(
        Error.StoreUnavailable,
        missing.entries().listProjects(std.testing.allocator),
    );
}
