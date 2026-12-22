//! What `am embed` and `am find` do, written against the seams in
//! `retrieval_view.zig` so it runs the same with the native models and with
//! test fixtures. No output and no argument parsing here; see `retrieval_cmd.zig`.

const std = @import("std");
const gtext_parser = @import("gtext_parser");
const view = @import("retrieval_view.zig");
const correcting = @import("corrections.zig");

/// How many of the texts nearest the search string the embedder passes to
/// the reranker.
pub const SENT_TO_RERANKER: usize = 43;

/// How many results `find` returns: the best of those sent.
pub const RESULTS: usize = 7;

/// What the similarity counts for in a text's final score:
/// final score = reranker score + this * similarity + what the corrections add.
pub const SIMILARITY_WEIGHT: f32 = 30.0;

/// How many stored vectors are asked for around one topic of a correction.
/// Those the correction reaches are among them, unless more than this many
/// are that close to the topic.
const REACH_FETCH: usize = 64;

pub const Deps = struct {
    embedder: view.Embedder,
    reranker: view.Reranker,
    entries: view.EntrySource,
    store: view.VectorStore,
    /// Set from outside (a stop signal) to end an `embed` run between two
    /// entries. Everything embedded before that stays saved.
    stop: ?*const std.atomic.Value(bool) = null,
    /// Where `am find` records each find; records nothing unless wired.
    find_log: view.FindLog = .{},
    /// Where each embed run records the topics it embeds or removes and the
    /// projects it changes; records nothing unless wired. The run itself is
    /// started and ended by the command (see `retrieval_cmd.zig`).
    embed_log: view.EmbedLog = .{},
    /// Where the corrections `find` learns are kept; holds nothing unless wired.
    corrections: view.CorrectionStore = .{},
};

pub const Error = error{
    ProjectNotFound,
    EmptyQuery,
};

/// Longest gid kept for a failure message.
const GID_NOTE_MAX = 64;

/// One of the texts an entry is embedded and reranked as.
pub const NodeText = struct {
    /// What the models read.
    text: []const u8,
    /// The path of the topic the text is about, as `am entry` takes it after
    /// the gid ("cause:/|see|/cassette:").
    path: []const u8,
    /// The same lines as gtext, for showing the topic as it is written.
    excerpt: []const u8,
};

/// The texts of an entry: one per topic of its body, at any depth, in body
/// order. The models do not know gtext, so each text is a Markdown outline:
/// the title as "# title", the names of the topics and connections that lead
/// to the topic, then the topic with its own sentences and connections
/// (see `gtext_parser.outline`). For the entry
///
///   fix: bike chain skips under load
///     cause:
///       [The chain is stretched.]
///       |see|
///         cassette:
///           [worn teeth]
///
/// the texts are, for `cause:` and for `cause:/|see|/cassette:`,
///
///   # fix: bike chain skips under load      # fix: bike chain skips under load
///
///   ## cause                                ## cause
///   - The chain is stretched.               - see
///   - see                                     - cassette
///                                               - worn teeth
///
/// Only valid lines are read (the gtext rules; see `gtext_parser.outline`).
/// An entry with no topic, such as one with a title and no body, has no
/// texts: it is not embedded and cannot be found. Everything returned
/// belongs to `arena`.
pub fn nodeTexts(arena: std.mem.Allocator, title: []const u8, body: []const u8) ![]NodeText {
    const outlines = try gtext_parser.outline.nodeOutlines(arena, body);
    const texts = try arena.alloc(NodeText, outlines.len);
    for (outlines, texts) |outline, *text| {
        text.* = .{
            .text = try std.fmt.allocPrint(arena, "# {s}\n\n{s}", .{ title, outline.markdown }),
            .path = outline.path,
            .excerpt = outline.excerpt,
        };
    }
    return texts;
}

pub fn contentHash(text: []const u8) [view.CONTENT_HASH_LEN]u8 {
    var digest: [view.CONTENT_HASH_LEN]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    return digest;
}

/// Counts of an `embed` run. Each counts texts (see `nodeTexts`), of which
/// an entry has one per topic.
pub const EmbedSummary = struct {
    /// Texts embedded in this run (new, changed, or written by another model).
    embedded: u64 = 0,
    /// Texts whose stored vector was already current.
    unchanged: u64 = 0,
    /// Stored vectors dropped because their topic, entry or project is gone.
    removed: u64 = 0,
    /// Of the texts embedded in this run, those longer than the model reads.
    truncated: u64 = 0,
    /// The entry being worked on; still set after a failure, empty otherwise.
    current_buf: [GID_NOTE_MAX]u8 = undefined,
    current_len: usize = 0,

    /// The gid of the entry a failed run stopped at, or null.
    pub fn failedGid(self: *const EmbedSummary) ?[]const u8 {
        return if (self.current_len == 0) null else self.current_buf[0..self.current_len];
    }

    fn setCurrent(self: *EmbedSummary, gid: []const u8) void {
        self.current_len = @min(gid.len, GID_NOTE_MAX);
        @memcpy(self.current_buf[0..self.current_len], gid[0..self.current_len]);
    }

    fn clearCurrent(self: *EmbedSummary) void {
        self.current_len = 0;
    }
};

/// What an `embed` run changed in one project: `project` is its name, or
/// `DELETED_PROJECTS` for the vectors of projects that are gone. Only
/// projects with a change are listed.
pub const ProjectChange = struct {
    project: []const u8,
    embedded: u64 = 0,
    removed: u64 = 0,
    truncated: u64 = 0,
};

/// The `ProjectChange.project` of vectors dropped because their project was
/// deleted (it has no name any more).
pub const DELETED_PROJECTS = "(deleted projects)";

fn projectIdByName(projects: []const view.ProjectRef, name: []const u8) ?i64 {
    for (projects) |p| {
        if (std.mem.eql(u8, p.name, name)) return p.id;
    }
    return null;
}

fn isActiveProject(projects: []const view.ProjectRef, id: i64) bool {
    for (projects) |p| {
        if (p.id == id) return true;
    }
    return false;
}

/// Bring the stored vectors up to date with the texts of the active
/// g-entries of one project, or of every project when `project` is null.
/// Each vector is saved as it is made, so an interrupted run loses nothing
/// already done.
pub fn embedAll(allocator: std.mem.Allocator, deps: Deps, project: ?[]const u8) !EmbedSummary {
    var summary: EmbedSummary = .{};
    try embedInto(allocator, deps, project, &summary, null);
    return summary;
}

/// `embedAll` that counts into `summary` as it goes, so a caller can still
/// report what was done, and which entry it stopped at, when the run fails.
/// With `changes`, each project the run changed is added to it once that
/// project is done, its name owned by the list's allocator (the caller
/// frees the names).
pub fn embedInto(
    allocator: std.mem.Allocator,
    deps: Deps,
    project: ?[]const u8,
    summary: *EmbedSummary,
    changes: ?*std.ArrayList(ProjectChange),
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const model = try deps.embedder.identity();
    const projects = try deps.entries.listProjects(arena);

    if (project) |name| {
        const id = projectIdByName(projects, name) orelse return Error.ProjectNotFound;
        return embedProjectNoting(allocator, deps, model, .{ .id = id, .name = name }, summary, changes);
    }
    for (projects) |p| try embedProjectNoting(allocator, deps, model, p, summary, changes);
    // A run over every project also drops vectors left behind by deleted projects.
    const gone = try removeDeletedProjects(arena, deps, projects);
    summary.removed += gone;
    if (gone > 0) try noteChange(deps, changes, DELETED_PROJECTS, .{ .project = "", .removed = gone });
}

/// `embedProject`, adding to `changes` and the embed log what it changed in
/// the project.
fn embedProjectNoting(
    allocator: std.mem.Allocator,
    deps: Deps,
    model: view.ModelIdentity,
    project: view.ProjectRef,
    summary: *EmbedSummary,
    changes: ?*std.ArrayList(ProjectChange),
) !void {
    const before = summary.*;
    try embedProject(allocator, deps, model, project, summary);
    const change = ProjectChange{
        .project = "",
        .embedded = summary.embedded - before.embedded,
        .removed = summary.removed - before.removed,
        .truncated = summary.truncated - before.truncated,
    };
    if (change.embedded + change.removed > 0) try noteChange(deps, changes, project.name, change);
}

fn noteChange(deps: Deps, changes: ?*std.ArrayList(ProjectChange), name: []const u8, change: ProjectChange) !void {
    try deps.embed_log.project(.{
        .project = name,
        .embedded = change.embedded,
        .removed = change.removed,
        .truncated = change.truncated,
    });
    const list = changes orelse return;
    var named = change;
    named.project = try list.allocator.dupe(u8, name);
    errdefer list.allocator.free(named.project);
    try list.append(named);
}

/// Tell the embed log about each stored text of `gid` numbered `first_node`
/// and up, about to be dropped. Nothing is read when no log is wired.
fn logRemoved(arena: std.mem.Allocator, deps: Deps, project_name: []const u8, gid: []const u8, first_node: u32) !void {
    if (!deps.embed_log.enabled()) return;
    for (try deps.store.listNodes(arena, gid)) |node| {
        if (node < first_node) continue;
        try deps.embed_log.topic(.{ .action = .removed, .project = project_name, .gid = gid, .node = node, .path = null });
    }
}

/// Drop the vectors of projects that are no longer active; returns how many.
fn removeDeletedProjects(
    arena: std.mem.Allocator,
    deps: Deps,
    projects: []const view.ProjectRef,
) !u64 {
    var removed: u64 = 0;
    for (try deps.store.listProjectIds(arena)) |stored_id| {
        if (isActiveProject(projects, stored_id)) continue;
        if (deps.embed_log.enabled()) {
            for (try deps.store.listGids(arena, stored_id)) |gid| try logRemoved(arena, deps, DELETED_PROJECTS, gid, 0);
        }
        removed += try deps.store.removeProject(stored_id);
    }
    return removed;
}

fn embedProject(
    allocator: std.mem.Allocator,
    deps: Deps,
    model: view.ModelIdentity,
    project: view.ProjectRef,
    summary: *EmbedSummary,
) !void {
    const project_id = project.id;
    // Taken before the entries are listed: anything written after this
    // moment counts as not yet embedded on the next `find`.
    const started_ms = std.time.milliTimestamp();

    var list_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer list_arena_state.deinit();
    const list_arena = list_arena_state.allocator();

    const gids = try deps.entries.listEntryIds(list_arena, project_id);

    var active = std.StringHashMap(void).init(allocator);
    defer active.deinit();

    var item_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer item_arena_state.deinit();

    for (gids) |gid| {
        _ = item_arena_state.reset(.retain_capacity);
        summary.setCurrent(gid);
        const exists = try embedEntry(item_arena_state.allocator(), deps, model, project, gid, summary);
        if (exists) try active.put(gid, {});
        summary.clearCurrent();
    }

    summary.removed += try removeStaleVectors(list_arena, deps, project, &active);
    try deps.store.setRunMark(project_id, model, started_ms);
}

/// Bring the stored vectors of one entry up to date: embed and store each of
/// its texts whose stored vector is not current, and drop the vectors of
/// texts it no longer has. Counts into `summary`. False when the entry was
/// deleted between the listing and now. A stop request ends the run before
/// the next text is looked at.
fn embedEntry(
    arena: std.mem.Allocator,
    deps: Deps,
    model: view.ModelIdentity,
    project: view.ProjectRef,
    gid: []const u8,
    summary: *EmbedSummary,
) !bool {
    const project_id = project.id;
    const detail = (try deps.entries.loadEntry(arena, gid)) orelse return false;

    const texts = try nodeTexts(arena, detail.title, detail.body);
    for (texts, 0..) |node_text, index| {
        if (deps.stop) |stop| {
            if (stop.load(.seq_cst)) return view.Error.Interrupted;
        }
        const node: u32 = @intCast(index);
        const hash = contentHash(node_text.text);
        if (try deps.store.getMeta(gid, node, model)) |meta| {
            if (meta.same_model and std.mem.eql(u8, &meta.content_sha256, &hash)) {
                // The entry moved to another project since: its vectors
                // still hold, and follow it there.
                if (meta.project_id != project_id) _ = try deps.store.setProject(gid, project_id);
                summary.unchanged += 1;
                continue;
            }
        }

        const embedding = try deps.embedder.embed(arena, node_text.text, .entry);
        try deps.store.put(.{
            .gid = gid,
            .node = node,
            .project_id = project_id,
            .model = model,
            .content_sha256 = hash,
            .token_count = embedding.token_count,
            .truncated = embedding.truncated,
            .vector = embedding.values,
        });
        summary.embedded += 1;
        if (embedding.truncated) summary.truncated += 1;
        try deps.embed_log.topic(.{
            .action = .embedded,
            .project = project.name,
            .gid = gid,
            .node = node,
            .path = node_text.path,
            .truncated = embedding.truncated,
        });
    }

    // Topics were removed since the entry was last embedded.
    try logRemoved(arena, deps, project.name, gid, @intCast(texts.len));
    summary.removed += try deps.store.removeNodesFrom(gid, @intCast(texts.len));
    return true;
}

/// Drop the project's stored vectors whose entry is not in `active`;
/// returns how many.
fn removeStaleVectors(
    arena: std.mem.Allocator,
    deps: Deps,
    project: view.ProjectRef,
    active: *const std.StringHashMap(void),
) !u64 {
    var removed: u64 = 0;
    for (try deps.store.listGids(arena, project.id)) |gid| {
        if (active.contains(gid)) continue;
        try logRemoved(arena, deps, project.name, gid, 0);
        removed += try deps.store.remove(gid);
    }
    return removed;
}

/// Embeddings stored now, for any model, in every project.
pub fn storedCount(deps: Deps) !u64 {
    return deps.store.countAll();
}

/// Drop every stored embedding and every run mark, of every project and
/// model; returns how many embeddings were dropped. Entries are not touched:
/// the next `embedAll` embeds them all again.
pub fn resetAll(deps: Deps) !u64 {
    return deps.store.removeAll();
}

/// One text of an entry that matched a search (see `nodeTexts`). An entry
/// with several topics can be several hits.
pub const Hit = struct {
    project: []const u8,
    gid: []const u8,
    title: []const u8,
    /// Which of the entry's texts this is, counted from 0.
    node: u32,
    /// The path of the topic the text is about. `gid/path` names it for
    /// `am entry`.
    path: []const u8,
    /// The text the models read (its sha256 is the topic's fingerprint).
    text: []const u8,
    /// The topic's lines as gtext (see `NodeText.excerpt`).
    excerpt: []const u8,
    /// Cosine similarity between the search string and the stored vector.
    similarity: f32,
    /// Place of this text among those the embedder passed to the reranker,
    /// nearest first, counted from 1. What the order would be without reranking.
    embedder_rank: usize,
    /// Raw reranker score; higher is better, and it is not a probability.
    rerank_score: f32,
    /// What sets the order: the reranker score plus `SIMILARITY_WEIGHT`
    /// times the similarity plus `adjustment`.
    final_score: f32,
    /// The stored vector covers only the start of this text.
    truncated: bool,
    /// What the corrections this search used add to the score (see
    /// `corrections.zig`); 0 when none reached this text.
    adjustment: f32 = 0,
    /// One for each correction that moved this text.
    contributions: []const Contribution = &.{},
    /// Not among the nearest: sent to the reranker because it is close to a
    /// correct topic of a correction this search used.
    extra: bool = false,
};

/// What one correction did to one text.
pub const Contribution = struct {
    /// The corrected find the correction was learned from.
    find_id: i64,
    /// How much of the correction this search used.
    weight: f32,
    boost: f32,
    penalty: f32,
    /// weight x (boost - penalty): what it added to the final score.
    added: f32,
};

/// A correction a search used.
pub const FiredCorrection = struct {
    /// The corrected find it was learned from.
    find_id: i64,
    /// The string that find was asked.
    query: []const u8,
    /// Similarity of this search's string to that string.
    similarity: f32,
    /// How much of the correction this search used, from that similarity.
    weight: f32,
    /// Topics the correction holds.
    topics: usize,
};

/// What a search did with corrections.
pub const CorrectionsUsed = struct {
    /// Corrections learned so far with this embedder.
    stored: usize = 0,
    /// Of those, learned at the start of this search: finds whose
    /// corrections were confirmed since the search before.
    learned_now: usize = 0,
    /// The corrections this search used, oldest first.
    used: []const FiredCorrection = &.{},
    /// Texts sent to the reranker beyond the nearest (see `Hit.extra`).
    extra: usize = 0,
};

/// What the embedder read of the search string.
pub const QueryReading = struct {
    /// Tokens read.
    token_count: u32,
    /// The string is longer than the model reads; only its start was read.
    truncated: bool,
};

/// How a search got to its hits: what it ran with, every text it sent to the
/// reranker, and the time each step took. `am find --diagnostics`
/// writes it down. Recording it costs no extra work from the models.
pub const Diagnostics = struct {
    embedder: view.ModelIdentity,
    /// Null when no text was scored.
    reranker: ?view.ModelIdentity = null,
    /// Null when the string was not embedded, nothing being embedded to
    /// compare it with.
    query: ?QueryReading = null,
    /// Every text sent to the reranker, in final order; the hits are the
    /// start of them.
    sent: []Hit = &.{},
    corrections: CorrectionsUsed = .{},
    /// Milliseconds each step took.
    embed_query_ms: u64 = 0,
    /// Learning newly confirmed corrections and looking up those to use.
    corrections_ms: u64 = 0,
    /// Includes reading the entries the nearest vectors belong to.
    nearest_ms: u64 = 0,
    rerank_ms: u64 = 0,
};

pub const FindResult = struct {
    /// Owns every slice in `hits` and in `diagnostics`.
    arena: std.heap.ArenaAllocator,
    /// Most relevant first.
    hits: []Hit = &.{},
    /// How many texts the embedder passed to the reranker; `hits` is the
    /// best of these.
    reranked: usize = 0,
    /// Vectors available to this search.
    embedded: u64 = 0,
    /// Entries in scope created or edited since the last completed `embed`.
    pending: u64 = 0,
    diagnostics: Diagnostics,

    pub fn deinit(self: *FindResult) void {
        self.arena.deinit();
    }
};

/// Find the stored texts that best match `query`: embed the string, take the
/// `SENT_TO_RERANKER` nearest vectors, score the texts they belong to with
/// the reranker, order them by final score and return the best `RESULTS`.
/// An empty store gives no hits, which is not an error.
///
/// Corrections confirmed in the TUI change the scores (see
/// `corrections.zig`): the search first learns from the confirmed finds it
/// has not learned yet, then uses every learned correction whose string is
/// similar enough to `query`. Texts close to a correct topic of such a
/// correction are sent to the reranker too, up to
/// `corrections.EXTRA_TOPICS`, when they are not among the nearest.
pub fn find(
    allocator: std.mem.Allocator,
    deps: Deps,
    query: []const u8,
    project: ?[]const u8,
) !FindResult {
    if (std.mem.trim(u8, query, " \t\r\n").len == 0) return Error.EmptyQuery;

    const model = try deps.embedder.identity();
    var out = FindResult{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .diagnostics = .{ .embedder = model },
    };
    errdefer out.arena.deinit();
    const arena = out.arena.allocator();
    out.diagnostics.embedder = try ownedIdentity(arena, model);

    const projects = try deps.entries.listProjects(arena);

    var scope: ?i64 = null;
    if (project) |name| {
        scope = projectIdByName(projects, name) orelse return Error.ProjectNotFound;
    }

    out.pending = try countPending(deps, model, projects, scope);
    out.embedded = try deps.store.count(scope, model);
    if (out.embedded == 0) return out;

    var clock = Clock.start();
    const query_embedding = try deps.embedder.embed(arena, query, .query);
    out.diagnostics.query = .{
        .token_count = query_embedding.token_count,
        .truncated = query_embedding.truncated,
    };
    out.diagnostics.embed_query_ms = clock.lap();

    out.diagnostics.corrections.learned_now = try learnConfirmed(arena, deps, model);
    const used = try usedCorrections(arena, deps, model, query_embedding.values, scope, &out.diagnostics.corrections);
    out.diagnostics.corrections_ms = clock.lap();

    var loaded = LoadedEntries.init(arena);
    const nearest_live = try liveCandidates(arena, deps, model, &loaded, query_embedding.values, scope, SENT_TO_RERANKER);
    const candidates = try withExtraTopics(arena, deps, model, &loaded, query_embedding.values, nearest_live, used);
    out.diagnostics.corrections.extra = candidates.len - nearest_live.len;
    out.diagnostics.nearest_ms = clock.lap();
    if (candidates.len == 0) return out;

    const hits = try rerankCandidates(arena, deps.reranker, query, candidates, projects, used);
    out.diagnostics.rerank_ms = clock.lap();
    out.diagnostics.reranker = try ownedIdentity(arena, try deps.reranker.identity());
    out.diagnostics.sent = hits;
    out.reranked = hits.len;
    out.hits = hits[0..@min(RESULTS, hits.len)];
    return out;
}

/// A copy that lives as long as `arena`; what a model hands out is only
/// borrowed from it.
fn ownedIdentity(arena: std.mem.Allocator, identity: view.ModelIdentity) !view.ModelIdentity {
    return .{
        .model_id = try arena.dupe(u8, identity.model_id),
        .weights_sha256 = try arena.dupe(u8, identity.weights_sha256),
    };
}

/// Times the steps of a search.
const Clock = struct {
    last_ms: i64,

    fn start() Clock {
        return .{ .last_ms = std.time.milliTimestamp() };
    }

    /// Milliseconds since `start` or the previous `lap`; 0 when the system
    /// clock was set back in between.
    fn lap(self: *Clock) u64 {
        const now = std.time.milliTimestamp();
        defer self.last_ms = now;
        return @intCast(@max(0, now - self.last_ms));
    }
};

/// Entries of one project, or of every project when `project` is null,
/// created or edited since the last completed `embed`: what `find` would
/// miss. `error.ProjectNotFound` for an unknown project.
pub fn pendingIn(allocator: std.mem.Allocator, deps: Deps, project: ?[]const u8) !u64 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const model = try deps.embedder.identity();
    const projects = try deps.entries.listProjects(arena_state.allocator());
    var scope: ?i64 = null;
    if (project) |name| {
        scope = projectIdByName(projects, name) orelse return Error.ProjectNotFound;
    }
    return countPending(deps, model, projects, scope);
}

/// Entries in scope created or edited since the last completed `embed`.
fn countPending(
    deps: Deps,
    model: view.ModelIdentity,
    projects: []const view.ProjectRef,
    scope: ?i64,
) !u64 {
    var pending: u64 = 0;
    for (projects) |p| {
        if (scope) |only| {
            if (p.id != only) continue;
        }
        const mark = (try deps.store.getRunMark(p.id, model)) orelse 0;
        pending += try deps.entries.countChangedSince(p.id, mark);
    }
    return pending;
}

/// An entry as it is now, with the texts it is made of.
const LoadedEntry = struct {
    detail: view.EntryDetail,
    texts: []const NodeText,
};

/// Entries loaded during one search, by gid; null for one that is gone. An
/// entry with several topics is near the search string several times, and is
/// read and split into texts once.
const LoadedEntries = std.StringHashMap(?*const LoadedEntry);

fn loadOnce(
    arena: std.mem.Allocator,
    entries: view.EntrySource,
    loaded: *LoadedEntries,
    gid: []const u8,
) !?*const LoadedEntry {
    if (loaded.get(gid)) |known| return known;
    var found: ?*const LoadedEntry = null;
    if (try entries.loadEntry(arena, gid)) |detail| {
        const entry = try arena.create(LoadedEntry);
        entry.* = .{ .detail = detail, .texts = try nodeTexts(arena, detail.title, detail.body) };
        found = entry;
    }
    try loaded.put(gid, found);
    return found;
}

/// Learn from every confirmed find not learned yet with this embedder,
/// oldest first, and keep what was learned; returns how many. Each is sized
/// on scores that include the corrections learned before it.
fn learnConfirmed(arena: std.mem.Allocator, deps: Deps, model: view.ModelIdentity) !usize {
    const pending = try deps.corrections.pending(arena, model);
    if (pending.len == 0) return 0;

    var known = std.ArrayList(view.LearnedCorrection).init(arena);
    try known.appendSlice(try deps.corrections.learned(arena, model));
    const models = correcting.Models{ .embedder = deps.embedder, .reranker = deps.reranker, .stop = deps.stop };
    for (pending) |confirmed| {
        if (deps.stop) |stop| {
            if (stop.load(.seq_cst)) return view.Error.Interrupted;
        }
        const learned = try correcting.learn(arena, models, confirmed, known.items);
        try deps.corrections.save(model, learned);
        try known.append(learned);
    }
    return pending.len;
}

/// A learned correction this search uses.
const UsedCorrection = struct {
    correction: view.LearnedCorrection,
    /// How much of it is used, from how similar the two strings are.
    weight: f32,
    /// For each topic of the correction, the stored vectors it reaches,
    /// nearest first.
    reached: []const []const view.Neighbor,

    /// How close the stored vector of one text is to each topic of the
    /// correction; 0 for a topic that does not reach it.
    fn closeTo(self: UsedCorrection, arena: std.mem.Allocator, gid: []const u8, node: u32) ![]f32 {
        const close = try arena.alloc(f32, self.reached.len);
        for (self.reached, close) |neighbors, *near| {
            near.* = 0;
            for (neighbors) |neighbor| {
                if (neighbor.node == node and std.mem.eql(u8, neighbor.gid, gid)) {
                    near.* = correcting.closeness(neighbor.similarity);
                    break;
                }
            }
        }
        return close;
    }
};

/// The learned corrections whose string is similar enough to this search's
/// string, oldest first, each with the stored vectors (in scope) its topics
/// reach. Notes in `info` how many are stored and which are used.
fn usedCorrections(
    arena: std.mem.Allocator,
    deps: Deps,
    model: view.ModelIdentity,
    query_vector: []const f32,
    scope: ?i64,
    info: *CorrectionsUsed,
) ![]const UsedCorrection {
    const learned = try deps.corrections.learned(arena, model);
    info.stored = learned.len;

    var used = std.ArrayList(UsedCorrection).init(arena);
    var fired = std.ArrayList(FiredCorrection).init(arena);
    for (learned) |correction| {
        // One that changes nothing.
        if (correction.topics.len == 0) continue;
        const similarity = correcting.cosine(query_vector, correction.query_vector);
        const weight = correcting.queryWeight(similarity);
        if (weight == 0) continue;

        const reached = try arena.alloc([]const view.Neighbor, correction.topics.len);
        for (correction.topics, reached) |topic, *neighbors| {
            const near = try deps.store.nearest(arena, topic.vector, scope, model, REACH_FETCH);
            var within: usize = 0;
            while (within < near.len and near[within].similarity > correcting.TOPIC_GATE_FROM) within += 1;
            neighbors.* = near[0..within];
        }
        try used.append(.{ .correction = correction, .weight = weight, .reached = reached });
        try fired.append(.{
            .find_id = correction.find_id,
            .query = correction.query,
            .similarity = similarity,
            .weight = weight,
            .topics = correction.topics.len,
        });
    }
    info.used = fired.items;
    return used.items;
}

/// A text that is not among the nearest and is close to a correct topic of
/// a correction in use.
const ExtraTopic = struct {
    gid: []const u8,
    node: u32,
    /// The correction's weight times the text's closeness to the topic; the
    /// largest when several corrections reach it.
    pull: f32,
};

/// The stronger pull first; equal pulls by gid, then node, so the order is
/// the same on every run.
fn strongerPull(_: void, a: ExtraTopic, b: ExtraTopic) bool {
    if (a.pull != b.pull) return a.pull > b.pull;
    return switch (std.mem.order(u8, a.gid, b.gid)) {
        .lt => true,
        .gt => false,
        .eq => a.node < b.node,
    };
}

fn isCandidate(candidates: []const Candidate, gid: []const u8, node: u32) bool {
    for (candidates) |candidate| {
        if (candidate.neighbor.node == node and std.mem.eql(u8, candidate.neighbor.gid, gid)) return true;
    }
    return false;
}

/// `nearest_live`, then up to `corrections.EXTRA_TOPICS` texts that are not
/// among them and are close to a correct topic of a correction in use, the
/// strongest pull first. Without them a topic a correction was made for
/// could not be returned when it is not among the nearest.
fn withExtraTopics(
    arena: std.mem.Allocator,
    deps: Deps,
    model: view.ModelIdentity,
    loaded: *LoadedEntries,
    query_vector: []const f32,
    nearest_live: []Candidate,
    used: []const UsedCorrection,
) ![]Candidate {
    var wanted = std.ArrayList(ExtraTopic).init(arena);
    for (used) |applied| {
        for (applied.correction.topics, applied.reached) |topic, neighbors| {
            if (topic.role != .correct) continue;
            for (neighbors) |neighbor| {
                if (isCandidate(nearest_live, neighbor.gid, neighbor.node)) continue;
                const pull = applied.weight * correcting.closeness(neighbor.similarity);
                if (!(pull > 0)) continue;
                var known = false;
                for (wanted.items) |*extra| {
                    if (extra.node == neighbor.node and std.mem.eql(u8, extra.gid, neighbor.gid)) {
                        extra.pull = @max(extra.pull, pull);
                        known = true;
                    }
                }
                if (!known) try wanted.append(.{ .gid = neighbor.gid, .node = neighbor.node, .pull = pull });
            }
        }
    }
    if (wanted.items.len == 0) return nearest_live;
    std.mem.sort(ExtraTopic, wanted.items, {}, strongerPull);

    var all = std.ArrayList(Candidate).init(arena);
    try all.appendSlice(nearest_live);
    var added: usize = 0;
    for (wanted.items) |extra| {
        if (added == correcting.EXTRA_TOPICS) break;
        const entry = (try loadOnce(arena, deps.entries, loaded, extra.gid)) orelse continue;
        // The entry has fewer texts now than when it was embedded.
        if (extra.node >= entry.texts.len) continue;
        const stored = (try deps.store.similarity(query_vector, extra.gid, extra.node, model)) orelse continue;
        try all.append(.{
            .neighbor = .{
                .gid = extra.gid,
                .node = extra.node,
                .similarity = stored.similarity,
                .truncated = stored.truncated,
            },
            .entry = entry,
            .extra = true,
        });
        added += 1;
    }
    return all.items;
}

/// A stored vector near the search string, with the entry it belongs to.
const Candidate = struct {
    neighbor: view.Neighbor,
    entry: *const LoadedEntry,
    /// Not among the nearest (see `withExtraTopics`).
    extra: bool = false,

    /// The text the vector was made from, as the entry has it now.
    fn nodeText(self: Candidate) NodeText {
        return self.entry.texts[self.neighbor.node];
    }
};

/// Up to `wanted` of the nearest stored vectors whose text still exists,
/// nearest first. A stored vector can outlive its entry, or the topic it was
/// made from, until the next `embed`: those are skipped, and the store is
/// asked for more until enough live texts are found or it has no more to give.
fn liveCandidates(
    arena: std.mem.Allocator,
    deps: Deps,
    model: view.ModelIdentity,
    loaded: *LoadedEntries,
    query_vector: []const f32,
    scope: ?i64,
    wanted: usize,
) ![]Candidate {
    var candidates = std.ArrayList(Candidate).init(arena);
    var fetch = wanted;
    while (true) {
        candidates.clearRetainingCapacity();
        const near = try deps.store.nearest(arena, query_vector, scope, model, fetch);
        for (near) |neighbor| {
            if (candidates.items.len == wanted) break;
            const entry = (try loadOnce(arena, deps.entries, loaded, neighbor.gid)) orelse continue;
            // The entry has fewer texts now than when it was embedded.
            if (neighbor.node >= entry.texts.len) continue;
            try candidates.append(.{ .neighbor = neighbor, .entry = entry });
        }
        if (candidates.items.len == wanted or near.len < fetch) break;
        fetch *= 2;
    }
    return candidates.items;
}

/// Score every candidate against the search string with the reranker, give
/// each its final score (what the corrections in `used` add included), and
/// order them by it, best first. `candidates` arrive nearest first, then
/// the extra ones, which is each one's embedder rank.
fn rerankCandidates(
    arena: std.mem.Allocator,
    reranker: view.Reranker,
    query: []const u8,
    candidates: []const Candidate,
    projects: []const view.ProjectRef,
    used: []const UsedCorrection,
) ![]Hit {
    const texts = try arena.alloc([]const u8, candidates.len);
    for (candidates, texts) |candidate, *text| text.* = candidate.nodeText().text;
    const scores = try reranker.score(arena, query, texts);
    if (scores.len != texts.len) return view.Error.InferenceFailed;
    for (scores) |score| {
        if (!std.math.isFinite(score)) return view.Error.InferenceFailed;
    }

    const hits = try arena.alloc(Hit, candidates.len);
    for (candidates, 0..) |candidate, i| {
        const detail = candidate.entry.detail;

        var adjustment: f32 = 0;
        var contributions = std.ArrayList(Contribution).init(arena);
        for (used) |applied| {
            const close = try applied.closeTo(arena, candidate.neighbor.gid, candidate.neighbor.node);
            const moved = correcting.parts(applied.correction.topics, close);
            if (moved.boost == 0 and moved.penalty == 0) continue;
            const added = applied.weight * moved.net();
            adjustment += added;
            try contributions.append(.{
                .find_id = applied.correction.find_id,
                .weight = applied.weight,
                .boost = moved.boost,
                .penalty = moved.penalty,
                .added = added,
            });
        }

        hits[i] = .{
            .project = projectName(projects, detail.project_id),
            .gid = detail.gid,
            .title = detail.title,
            .node = candidate.neighbor.node,
            .path = candidate.nodeText().path,
            .text = candidate.nodeText().text,
            .excerpt = candidate.nodeText().excerpt,
            .similarity = candidate.neighbor.similarity,
            .embedder_rank = i + 1,
            .rerank_score = scores[i],
            .final_score = scores[i] + SIMILARITY_WEIGHT * candidate.neighbor.similarity + adjustment,
            .truncated = candidate.neighbor.truncated,
            .adjustment = adjustment,
            .contributions = contributions.items,
            .extra = candidate.extra,
        };
    }
    std.mem.sort(Hit, hits, {}, moreRelevant);
    return hits;
}

fn projectName(projects: []const view.ProjectRef, id: i64) []const u8 {
    for (projects) |p| {
        if (p.id == id) return p.name;
    }
    return "?";
}

/// The final score decides. The embedder rank, which no two hits share,
/// breaks a tie, so the order is the same on every run.
fn moreRelevant(_: void, a: Hit, b: Hit) bool {
    if (a.final_score != b.final_score) return a.final_score > b.final_score;
    return a.embedder_rank < b.embedder_rank;
}

// ============================================================================
// Tests (fixtures only; no model weights, no database)
// ============================================================================

const fixture = @import("retrieval_fixture.zig");
const testing = std.testing;

test "find sends the 43 nearest to the reranker and returns the best 7" {
    try testing.expectEqual(@as(usize, 43), SENT_TO_RERANKER);
    try testing.expectEqual(@as(usize, 7), RESULTS);

    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    var gid_buf: [16]u8 = undefined;
    var n: usize = 1;
    while (n <= 50) : (n += 1) {
        const gid = try std.fmt.bufPrint(&gid_buf, "g{d:0>8}", .{n});
        try world.addEntry(docs, gid, "how to bake bread", "note:\n\t[flour water yeast salt]");
    }
    _ = try embedAll(testing.allocator, world.deps(), null);

    var result = try find(testing.allocator, world.deps(), "bread flour", null);
    defer result.deinit();
    try testing.expectEqual(@as(u64, 50), result.embedded);
    try testing.expectEqual(@as(usize, 43), result.reranked);
    try testing.expectEqual(@as(usize, 7), result.hits.len);
    // Every text is the same, so every final score is: the embedder rank decides.
    for (result.hits, 1..) |hit, place| try testing.expectEqual(place, hit.embedder_rank);
}

test "the final score is the reranker score plus 30 times the similarity, and it sets the order" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    // Both words of the search string among many others: the toy reranker
    // scores it 2, the toy embedder finds it far from the string.
    try world.addEntry(docs, "g00000001", "bike", "parts:\n\t[oil chain grease rag brush stand pump lever tube patch]");
    // One of the words and nothing else: reranker 1, embedder near.
    try world.addEntry(docs, "g00000002", "oil", "oil:\n\t[oil]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    var result = try find(testing.allocator, world.deps(), "oil chain", null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 2), result.hits.len);
    for (result.hits) |hit| {
        try testing.expectApproxEqAbs(hit.rerank_score + 30.0 * hit.similarity, hit.final_score, 0.0001);
    }
    // The reranker alone would put g00000001 first; the similarity outweighs it.
    try testing.expectEqualStrings("g00000002", result.hits[0].gid);
    try testing.expect(result.hits[0].rerank_score < result.hits[1].rerank_score);
    try testing.expect(result.hits[0].final_score > result.hits[1].final_score);
}

/// A hit as the find log would copy it.
fn copyOfHit(hit: Hit) view.TopicCopy {
    return .{ .gid = hit.gid, .node = hit.node, .path = hit.path, .title = hit.title, .excerpt = hit.excerpt };
}

test "a confirmed correction is learned by the next find and puts the correct topic first" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "bike", "parts:\n\t[oil chain grease rag brush stand pump lever tube patch]");
    try world.addEntry(docs, "g00000002", "oil", "oil:\n\t[oil]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    // As it stands the similarity puts g00000002 first.
    var before = try find(testing.allocator, world.deps(), "oil chain", null);
    defer before.deinit();
    try testing.expectEqualStrings("g00000002", before.hits[0].gid);
    try testing.expectEqualStrings("g00000001", before.hits[1].gid);
    try testing.expectEqual(@as(usize, 0), before.diagnostics.corrections.stored);
    try testing.expectEqual(@as(f32, 0), before.hits[0].adjustment);

    // The second result is taken as correct and the list is confirmed: the
    // first result was passed over above it.
    const shown = [_]view.TopicCopy{ copyOfHit(before.hits[0]), copyOfHit(before.hits[1]) };
    const correct = [_]view.TopicCopy{copyOfHit(before.hits[1])};
    try world.confirm(.{ .find_id = 1, .query = "oil chain", .shown = &shown, .correct = &correct });

    // The next find learns from it and uses it.
    var after = try find(testing.allocator, world.deps(), "oil chain", null);
    defer after.deinit();
    try testing.expectEqual(@as(usize, 1), after.diagnostics.corrections.learned_now);
    try testing.expectEqual(@as(usize, 1), after.diagnostics.corrections.stored);
    try testing.expectEqual(@as(usize, 1), after.diagnostics.corrections.used.len);
    try testing.expectEqual(@as(i64, 1), after.diagnostics.corrections.used[0].find_id);
    try testing.expectEqualStrings("g00000001", after.hits[0].gid);
    try testing.expectEqualStrings("g00000002", after.hits[1].gid);
    // The correct topic was raised and the wrong one lowered, and the final
    // score says so.
    try testing.expect(after.hits[0].adjustment > 0);
    try testing.expect(after.hits[1].adjustment < 0);
    for (after.hits) |hit| {
        try testing.expectApproxEqAbs(hit.rerank_score + 30.0 * hit.similarity + hit.adjustment, hit.final_score, 0.0001);
        try testing.expectEqual(@as(usize, 1), hit.contributions.len);
    }

    // It is learned once: a later find only uses it.
    var later = try find(testing.allocator, world.deps(), "oil chain", null);
    defer later.deinit();
    try testing.expectEqual(@as(usize, 0), later.diagnostics.corrections.learned_now);
    try testing.expectEqual(@as(usize, 1), later.diagnostics.corrections.used.len);
    try testing.expectEqualStrings("g00000001", later.hits[0].gid);
}

test "find records the models, what it read of the string and every text it sent" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    // More words beside those of the search string put a text further from it.
    const fillers = [_][]const u8{ "", " salt", " salt yeast", " salt yeast oven", " salt yeast oven tin" };
    var gid_buf: [16]u8 = undefined;
    var body_buf: [64]u8 = undefined;
    var n: usize = 1;
    while (n <= 50) : (n += 1) {
        const gid = try std.fmt.bufPrint(&gid_buf, "g{d:0>8}", .{n});
        const body = try std.fmt.bufPrint(&body_buf, "note:\n\t[bread flour{s}]", .{fillers[n % fillers.len]});
        try world.addEntry(docs, gid, "bake", body);
    }
    _ = try embedAll(testing.allocator, world.deps(), null);

    var result = try find(testing.allocator, world.deps(), "bread flour", null);
    defer result.deinit();
    const diagnostics = result.diagnostics;
    try testing.expectEqualStrings("fixture-embedder", diagnostics.embedder.model_id);
    try testing.expectEqualStrings("fixture-reranker", diagnostics.reranker.?.model_id);
    try testing.expectEqual(@as(u32, 2), diagnostics.query.?.token_count);
    try testing.expect(!diagnostics.query.?.truncated);

    // The 43 sent and no other, in final order; the hits are the start of them.
    try testing.expectEqual(@as(usize, 43), diagnostics.sent.len);
    try testing.expectEqual(result.reranked, diagnostics.sent.len);
    for (result.hits, diagnostics.sent[0..result.hits.len]) |hit, sent| {
        try testing.expectEqualStrings(hit.gid, sent.gid);
    }
    for (diagnostics.sent, 0..) |sent, i| {
        try testing.expect(sent.embedder_rank <= 43);
        try testing.expectApproxEqAbs(sent.rerank_score + 30.0 * sent.similarity, sent.final_score, 0.0001);
        if (i > 0) try testing.expect(diagnostics.sent[i - 1].final_score >= sent.final_score);
    }
}

test "find with nothing embedded records the embedder and no score" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");

    var result = try find(testing.allocator, world.deps(), "bread", null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), result.hits.len);
    try testing.expectEqualStrings("fixture-embedder", result.diagnostics.embedder.model_id);
    try testing.expect(result.diagnostics.reranker == null);
    try testing.expect(result.diagnostics.query == null);
    try testing.expectEqual(@as(usize, 0), result.diagnostics.sent.len);
}

/// Three topics: `cause:`, `cause:/|see|/cassette:` and `fix:`.
const NESTED_BODY = "cause:\n\t[The chain is stretched.]\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]\nfix:\n\t[Replace both.]";

test "nodeTexts is one text per topic: the title, the lines leading to the topic, its own lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const texts = try nodeTexts(arena_state.allocator(), "fix: bike chain skips under load", NESTED_BODY);
    try testing.expectEqual(@as(usize, 3), texts.len);

    try testing.expectEqualStrings("cause:", texts[0].path);
    try testing.expectEqualStrings(
        "# fix: bike chain skips under load\n" ++
            "\n" ++
            "## cause\n" ++
            "- The chain is stretched.\n" ++
            "- see",
        texts[0].text,
    );

    try testing.expectEqualStrings("cause:/|see|/cassette:", texts[1].path);
    try testing.expectEqualStrings(
        "# fix: bike chain skips under load\n" ++
            "\n" ++
            "## cause\n" ++
            "- see\n" ++
            "  - cassette\n" ++
            "    - worn teeth",
        texts[1].text,
    );

    try testing.expectEqualStrings("fix:", texts[2].path);
    try testing.expectEqualStrings(
        "# fix: bike chain skips under load\n" ++
            "\n" ++
            "## fix\n" ++
            "- Replace both.",
        texts[2].text,
    );
}

test "nodeTexts of an entry without a valid topic is nothing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // No body, blank lines only, and lines that are not valid gtext.
    for ([_][]const u8{ "", " \n\t\n", "flour water", "[a sentence with no topic]" }) |body| {
        const texts = try nodeTexts(arena, "title", body);
        try testing.expectEqual(@as(usize, 0), texts.len);
    }

    // An invalid line inside a topic is left out of the topic's text.
    const texts = try nodeTexts(arena, "title", "note:\n\t[kept]\n\tnot valid here");
    try testing.expectEqual(@as(usize, 1), texts.len);
    try testing.expectEqualStrings("# title\n\n## note\n- kept", texts[0].text);
}

test "an entry without a topic is not embedded, and its old vectors are dropped" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "title only", "");
    try world.addEntry(docs, "g00000002", "bike chain", NESTED_BODY);

    const first = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 3), first.embedded);

    var result = try find(testing.allocator, world.deps(), "title only", null);
    defer result.deinit();
    for (result.hits) |hit| try testing.expectEqualStrings("g00000002", hit.gid);

    // The body is emptied: the entry's three vectors go.
    try world.setBody("g00000002", "");
    const second = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 0), second.embedded);
    try testing.expectEqual(@as(u64, 3), second.removed);
    try testing.expectEqual(@as(u64, 0), try storedCount(world.deps()));
}

test "embedAll embeds every topic of an entry, then only the topics that changed" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "bike chain", NESTED_BODY);

    const first = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 3), first.embedded);
    try testing.expectEqual(@as(u64, 3), try storedCount(world.deps()));

    const second = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 0), second.embedded);
    try testing.expectEqual(@as(u64, 3), second.unchanged);

    // One sentence of the nested topic changes: only that topic's text does.
    try world.setBody(
        "g00000001",
        "cause:\n\t[The chain is stretched.]\n\t|see|\n\t\tcassette:\n\t\t\t[hooked teeth]\nfix:\n\t[Replace both.]",
    );
    const third = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 1), third.embedded);
    try testing.expectEqual(@as(u64, 2), third.unchanged);
    try testing.expectEqual(@as(u64, 0), third.removed);
}

test "a moved entry's vectors follow it to its new project without being embedded again" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    try world.addEntry(docs, "g00000001", "bike chain", NESTED_BODY);
    _ = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 3), world.entry_embeds);

    try world.moveEntry("g00000001", notes);
    const moved = try embedAll(testing.allocator, world.deps(), "notes");
    try testing.expectEqual(@as(u64, 0), moved.embedded);
    try testing.expectEqual(@as(u64, 3), moved.unchanged);
    try testing.expectEqual(@as(u64, 3), world.entry_embeds);

    var in_notes = try find(testing.allocator, world.deps(), "worn teeth cassette", "notes");
    defer in_notes.deinit();
    try testing.expectEqual(@as(usize, 3), in_notes.hits.len);
    try testing.expectEqualStrings("notes", in_notes.hits[0].project);

    var in_docs = try find(testing.allocator, world.deps(), "worn teeth cassette", "docs");
    defer in_docs.deinit();
    try testing.expectEqual(@as(usize, 0), in_docs.hits.len);

    // A run over every project keeps them: the old project no longer lists them.
    const all = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 0), all.removed);
    try testing.expectEqual(@as(u64, 3), try storedCount(world.deps()));
}

test "embedAll drops the vectors of topics an entry no longer has" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "bike chain", NESTED_BODY);
    _ = try embedAll(testing.allocator, world.deps(), null);

    // Only `fix:` is left, now the entry's first text.
    try world.setBody("g00000001", "fix:\n\t[Replace both.]");
    const summary = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 1), summary.embedded);
    try testing.expectEqual(@as(u64, 0), summary.unchanged);
    try testing.expectEqual(@as(u64, 2), summary.removed);
    try testing.expectEqual(@as(u64, 1), try storedCount(world.deps()));
}

test "find returns the topic that matches, with its path" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "bike chain", NESTED_BODY);
    try world.addEntry(docs, "g00000002", "how to bake bread", "dough:\n\t[flour water yeast]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    var result = try find(testing.allocator, world.deps(), "worn teeth cassette", null);
    defer result.deinit();
    try testing.expectEqual(@as(u64, 4), result.embedded);
    try testing.expectEqual(@as(usize, 4), result.reranked);
    try testing.expectEqual(@as(usize, 4), result.hits.len);
    try testing.expectEqualStrings("g00000001", result.hits[0].gid);
    try testing.expectEqual(@as(u32, 1), result.hits[0].node);
    try testing.expectEqualStrings("cause:/|see|/cassette:", result.hits[0].path);
    try testing.expectEqualStrings("bike chain", result.hits[0].title);
    // The text the models read and the topic's lines as written.
    try testing.expectEqualStrings("# bike chain\n\n## cause\n- see\n  - cassette\n    - worn teeth", result.hits[0].text);
    try testing.expectEqualStrings("cause:\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]", result.hits[0].excerpt);

    // A top-level topic of the same entry is a hit of its own.
    var fix = try find(testing.allocator, world.deps(), "replace both", null);
    defer fix.deinit();
    try testing.expectEqualStrings("g00000001", fix.hits[0].gid);
    try testing.expectEqualStrings("fix:", fix.hits[0].path);
}

test "find skips a vector whose topic the entry no longer has" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "bike chain", NESTED_BODY);
    _ = try embedAll(testing.allocator, world.deps(), null);

    // Edited after embedding: one topic left, three vectors still stored.
    try world.setBody("g00000001", "fix:\n\t[Replace both.]");
    var result = try find(testing.allocator, world.deps(), "replace both", null);
    defer result.deinit();
    try testing.expectEqual(@as(u64, 3), result.embedded);
    try testing.expectEqual(@as(usize, 1), result.hits.len);
    try testing.expectEqual(@as(u32, 0), result.hits[0].node);
    try testing.expectEqualStrings("fix:", result.hits[0].path);
    try testing.expectEqual(@as(u64, 1), result.pending);
}

test "embed stops between the texts of an entry and a later run finishes it" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "bike chain", NESTED_BODY);

    // The stop arrives while the first text is being embedded.
    var stop = std.atomic.Value(bool).init(false);
    world.raise_after_entry_embed = &stop;
    var deps = world.deps();
    deps.stop = &stop;
    var summary: EmbedSummary = .{};
    try testing.expectError(view.Error.Interrupted, embedInto(testing.allocator, deps, null, &summary, null));
    try testing.expectEqual(@as(u64, 1), summary.embedded);
    try testing.expectEqual(@as(u64, 1), world.entry_embeds);

    world.raise_after_entry_embed = null;
    stop.store(false, .seq_cst);
    const done = try embedAll(testing.allocator, deps, null);
    try testing.expectEqual(@as(u64, 2), done.embedded);
    try testing.expectEqual(@as(u64, 1), done.unchanged);
}

test "embedAll embeds new entries once and skips them on the next run" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain and check the links]");

    const first = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 2), first.embedded);
    try testing.expectEqual(@as(u64, 0), first.unchanged);

    const second = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 0), second.embedded);
    try testing.expectEqual(@as(u64, 2), second.unchanged);
}

test "embedAll re-embeds a changed body and drops a deleted entry" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    try world.setBody("g00000001", "note:\n\t[flour water yeast salt and time]");
    world.deleteEntry("g00000002");

    const summary = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 1), summary.embedded);
    try testing.expectEqual(@as(u64, 0), summary.unchanged);
    try testing.expectEqual(@as(u64, 1), summary.removed);
}

test "embedAll with a project name leaves other projects alone" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");
    try world.addEntry(notes, "g00000002", "fix: bicycle chain", "note:\n\t[oil]");

    const summary = try embedAll(testing.allocator, world.deps(), "docs");
    try testing.expectEqual(@as(u64, 1), summary.embedded);
    try testing.expectError(Error.ProjectNotFound, embedAll(testing.allocator, world.deps(), "nope"));
}

test "embedAll over all projects drops vectors of a deleted project" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");
    try world.addEntry(notes, "g00000002", "fix: bicycle chain", "note:\n\t[oil]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    world.deleteProject(notes);
    const summary = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 1), summary.removed);
    try testing.expectEqual(@as(u64, 1), summary.unchanged);
}

test "resetAll drops every embedding, so every entry is pending and embedded again" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");
    try world.addEntry(notes, "g00000002", "fix: bicycle chain", "note:\n\t[oil]");
    _ = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 2), try storedCount(world.deps()));

    try testing.expectEqual(@as(u64, 2), try resetAll(world.deps()));
    try testing.expectEqual(@as(u64, 0), try storedCount(world.deps()));
    try testing.expectEqual(@as(u64, 0), try resetAll(world.deps()));

    var result = try find(testing.allocator, world.deps(), "bread", null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), result.hits.len);
    try testing.expectEqual(@as(u64, 0), result.embedded);
    try testing.expectEqual(@as(u64, 2), result.pending);

    const again = try embedAll(testing.allocator, world.deps(), null);
    try testing.expectEqual(@as(u64, 2), again.embedded);
    try testing.expectEqual(@as(u64, 0), again.unchanged);
}

test "find returns nothing, without error, when nothing is embedded" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");

    var result = try find(testing.allocator, world.deps(), "bread", null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 0), result.hits.len);
    try testing.expectEqual(@as(u64, 0), result.embedded);
    try testing.expectEqual(@as(u64, 1), result.pending);
}

test "find puts the best match first" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt oven]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain and check the links]");
    try world.addEntry(docs, "g00000003", "what is sourdough", "note:\n\t[bread made with a starter of flour and water]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    var result = try find(testing.allocator, world.deps(), "bicycle chain oil", null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 3), result.hits.len);
    try testing.expectEqualStrings("g00000002", result.hits[0].gid);
    try testing.expectEqualStrings("docs", result.hits[0].project);
    try testing.expectEqualStrings("fix: bicycle chain", result.hits[0].title);
    try testing.expectEqual(@as(u64, 3), result.embedded);
    try testing.expectEqual(@as(u64, 0), result.pending);
    try testing.expect(result.hits[0].final_score >= result.hits[1].final_score);
    try testing.expect(result.hits[1].final_score >= result.hits[2].final_score);
}

test "find records each hit's embedder rank, whatever the final order" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt oven]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain and check the links]");
    try world.addEntry(docs, "g00000003", "what is sourdough", "note:\n\t[bread made with a starter of flour and water]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    var result = try find(testing.allocator, world.deps(), "bread flour water", null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 3), result.hits.len);
    try testing.expectEqual(@as(usize, 3), result.reranked);

    // The ranks are 1..3, each once, and follow the similarity: a nearer
    // entry never has a later embedder rank.
    var seen = [_]bool{false} ** 3;
    for (result.hits) |hit| {
        try testing.expect(hit.embedder_rank >= 1 and hit.embedder_rank <= 3);
        try testing.expect(!seen[hit.embedder_rank - 1]);
        seen[hit.embedder_rank - 1] = true;
    }
    for (result.hits) |a| {
        for (result.hits) |b| {
            if (a.similarity > b.similarity) try testing.expect(a.embedder_rank < b.embedder_rank);
        }
    }
}

test "find limited to a project ignores the others" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    try world.addEntry(docs, "g00000001", "fix: bicycle chain", "note:\n\t[oil the chain]");
    try world.addEntry(notes, "g00000002", "how to bake bread", "note:\n\t[flour water]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    var result = try find(testing.allocator, world.deps(), "bicycle chain", "notes");
    defer result.deinit();
    try testing.expectEqual(@as(usize, 1), result.hits.len);
    try testing.expectEqualStrings("g00000002", result.hits[0].gid);

    try testing.expectError(
        Error.ProjectNotFound,
        find(testing.allocator, world.deps(), "bicycle", "nope"),
    );
}

test "find skips a vector whose entry was deleted after embedding" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "fix: bicycle chain", "note:\n\t[oil the chain]");
    try world.addEntry(docs, "g00000002", "how to bake bread", "note:\n\t[flour water]");
    _ = try embedAll(testing.allocator, world.deps(), null);
    world.deleteEntry("g00000001");

    var result = try find(testing.allocator, world.deps(), "bicycle chain", null);
    defer result.deinit();
    try testing.expectEqual(@as(usize, 1), result.hits.len);
    try testing.expectEqualStrings("g00000002", result.hits[0].gid);
}

test "find counts entries written after the last embed as pending" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "fix: bicycle chain", "note:\n\t[oil the chain]");
    _ = try embedAll(testing.allocator, world.deps(), null);
    try world.addEntryAt(docs, "g00000002", "how to bake bread", "note:\n\t[flour water]", std.time.milliTimestamp() + 60_000);

    var result = try find(testing.allocator, world.deps(), "bread", null);
    defer result.deinit();
    try testing.expectEqual(@as(u64, 1), result.pending);
    try testing.expectEqual(@as(usize, 1), result.hits.len);
    try testing.expectEqualStrings("g00000001", result.hits[0].gid);
}

test "pendingIn counts what find would miss, in one project or in all" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");
    try world.addEntry(notes, "g00000002", "fix: bicycle chain", "note:\n\t[oil]");
    try testing.expectEqual(@as(u64, 2), try pendingIn(testing.allocator, world.deps(), null));
    try testing.expectEqual(@as(u64, 1), try pendingIn(testing.allocator, world.deps(), "docs"));

    _ = try embedAll(testing.allocator, world.deps(), "docs");
    try testing.expectEqual(@as(u64, 0), try pendingIn(testing.allocator, world.deps(), "docs"));
    try testing.expectEqual(@as(u64, 1), try pendingIn(testing.allocator, world.deps(), null));
    try testing.expectError(Error.ProjectNotFound, pendingIn(testing.allocator, world.deps(), "nope"));
}

test "find rejects an empty string" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try testing.expectError(Error.EmptyQuery, find(testing.allocator, world.deps(), "  ", null));
    try testing.expectError(Error.EmptyQuery, find(testing.allocator, world.deps(), "", null));
}

test "find fails honestly when the models are not available" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    var refusing = view.RefusingModels{};
    var deps = world.deps();
    deps.embedder = refusing.embedder();
    deps.reranker = refusing.reranker();
    try testing.expectError(view.Error.BackendUnavailable, find(testing.allocator, deps, "x", null));
    try testing.expectError(view.Error.BackendUnavailable, embedAll(testing.allocator, deps, null));
}

test "embed stops between entries when asked and a later run finishes the work" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain]");

    var stop = std.atomic.Value(bool).init(true);
    var deps = world.deps();
    deps.stop = &stop;
    try testing.expectError(view.Error.Interrupted, embedAll(testing.allocator, deps, null));
    try testing.expectEqual(@as(u64, 0), world.entry_embeds);

    stop.store(false, .seq_cst);
    const done = try embedAll(testing.allocator, deps, null);
    try testing.expectEqual(@as(u64, 2), done.embedded);
}

test "a failed embed run reports the entry it stopped at and what it had done" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water]");
    // The toy embedder rejects a text with no words in it.
    try world.addEntry(docs, "g00000002", "...", "...:\n\t[...]");

    var summary: EmbedSummary = .{};
    try testing.expectError(
        view.Error.InvalidRequest,
        embedInto(testing.allocator, world.deps(), null, &summary, null),
    );
    try testing.expectEqual(@as(u64, 1), summary.embedded);
    try testing.expectEqualStrings("g00000002", summary.failedGid().?);
}

test "embedInto lists the projects it changed, and the vectors of deleted projects" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    const old = try world.addProject("old");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");
    try world.addEntry(notes, "g00000002", "fix: bicycle chain", "note:\n\t[oil]");
    try world.addEntry(old, "g00000003", "fix: kettle", "note:\n\t[descale]");
    _ = try embedAll(testing.allocator, world.deps(), null);

    // notes changes, docs does not, old is deleted.
    try world.setBody("g00000002", "note:\n\t[oil and clean]");
    world.deleteProject(old);

    var changes = std.ArrayList(ProjectChange).init(testing.allocator);
    defer {
        for (changes.items) |c| testing.allocator.free(c.project);
        changes.deinit();
    }
    var summary: EmbedSummary = .{};
    try embedInto(testing.allocator, world.deps(), null, &summary, &changes);
    try testing.expectEqual(@as(usize, 2), changes.items.len);
    try testing.expectEqualStrings("notes", changes.items[0].project);
    try testing.expectEqual(@as(u64, 1), changes.items[0].embedded);
    try testing.expectEqualStrings(DELETED_PROJECTS, changes.items[1].project);
    try testing.expectEqual(@as(u64, 1), changes.items[1].removed);
}
