//! The real embedding and reranking models behind the seams in
//! `retrieval_view.zig`, run by the native engine (the `encoder` module).
//!
//! A package is loaded the first time it is needed and kept until `deinit`,
//! so help, a refused command or a search of an empty store load nothing.
//! A missing or damaged package is an error; nothing stands in for a result.

const std = @import("std");
const encoder = @import("encoder");
const view = @import("retrieval_view.zig");

pub const Options = struct {
    /// Package folders. Borrowed; they must outlive the `Models`.
    embedder_dir: []const u8,
    reranker_dir: []const u8,
    /// Threads used to embed entries (`am embed`).
    embed_threads: u32 = 1,
    /// Threads used to embed the search string and to rerank (`am find`).
    find_threads: u32 = 2,
    /// When set and raised, reranking stops between two texts.
    stop: ?*const std.atomic.Value(bool) = null,
};

fn translate(err: encoder.Error) view.Error {
    return switch (err) {
        error.Missing => view.Error.PackageMissing,
        error.Unsupported, error.InvalidPackage, error.Io => view.Error.PackageInvalid,
        // The engine refuses only text that is not valid UTF-8.
        error.TokenizeFailed => view.Error.InvalidRequest,
        error.OutOfMemory => view.Error.OutOfMemory,
        error.ShapeMismatch, error.InferenceFailed, error.Arg => view.Error.InferenceFailed,
    };
}

/// One package: loaded on first use, with one running context.
const Slot = struct {
    kind: encoder.Kind,
    model: ?encoder.Model = null,
    context: ?encoder.Context = null,
    context_threads: u32 = 0,

    fn loaded(self: *Slot, dir: []const u8) view.Error!*encoder.Model {
        if (self.model == null) {
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            // A path too long to exist names no package.
            const path = std.fmt.bufPrintZ(&path_buf, "{s}", .{dir}) catch return view.Error.PackageMissing;
            self.model = encoder.Model.load(path, self.kind) catch |err| return translate(err);
        }
        return &self.model.?;
    }

    fn contextFor(self: *Slot, dir: []const u8, threads: u32) view.Error!*encoder.Context {
        const model = try self.loaded(dir);
        if (self.context_threads != threads) self.dropContext();
        if (self.context == null) {
            self.context = encoder.Context.init(model, threads) catch |err| return translate(err);
            self.context_threads = threads;
        }
        return &self.context.?;
    }

    fn dropContext(self: *Slot) void {
        if (self.context) |*ctx| ctx.deinit();
        self.context = null;
        self.context_threads = 0;
    }

    fn release(self: *Slot) void {
        self.dropContext();
        if (self.model) |*model| model.unload();
        self.model = null;
    }
};

/// Must stay at a fixed address while its seams are in use.
pub const Models = struct {
    options: Options,
    embedder_slot: Slot = .{ .kind = .embedder },
    reranker_slot: Slot = .{ .kind = .reranker },

    pub fn init(options: Options) Models {
        return .{ .options = options };
    }

    pub fn deinit(self: *Models) void {
        self.embedder_slot.release();
        self.reranker_slot.release();
    }

    pub fn embedder(self: *Models) view.Embedder {
        return .{ .ptr = self, .vtable = &embedder_vtable };
    }

    pub fn reranker(self: *Models) view.Reranker {
        return .{ .ptr = self, .vtable = &reranker_vtable };
    }

    fn fromPtr(ptr: *anyopaque) *Models {
        return @ptrCast(@alignCast(ptr));
    }

    fn stopRequested(self: *const Models) bool {
        const stop = self.options.stop orelse return false;
        return stop.load(.seq_cst);
    }

    fn identity(ptr: *anyopaque) anyerror!view.ModelIdentity {
        const self = fromPtr(ptr);
        const model = try self.embedder_slot.loaded(self.options.embedder_dir);
        return .{ .model_id = model.modelId(), .weights_sha256 = model.weightsSha256() };
    }

    fn embed(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        text: []const u8,
        role: view.Role,
    ) anyerror!view.Embedding {
        const self = fromPtr(ptr);
        const threads = switch (role) {
            .entry => self.options.embed_threads,
            .query => self.options.find_threads,
        };
        const context = try self.embedder_slot.contextFor(self.options.embedder_dir, threads);
        const model = try self.embedder_slot.loaded(self.options.embedder_dir);

        const values = try allocator.alloc(f32, model.vectorLen());
        errdefer allocator.free(values);
        const usage = context.embed(text, values) catch |err| return translate(err);
        return .{ .values = values, .token_count = usage.token_count, .truncated = usage.truncated };
    }

    fn rerankerIdentity(ptr: *anyopaque) anyerror!view.ModelIdentity {
        const self = fromPtr(ptr);
        const model = try self.reranker_slot.loaded(self.options.reranker_dir);
        return .{ .model_id = model.modelId(), .weights_sha256 = model.weightsSha256() };
    }

    fn score(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
        query: []const u8,
        texts: []const []const u8,
    ) anyerror![]f32 {
        const self = fromPtr(ptr);
        const context = try self.reranker_slot.contextFor(self.options.reranker_dir, self.options.find_threads);

        const scores = try allocator.alloc(f32, texts.len);
        errdefer allocator.free(scores);
        for (texts, 0..) |text, i| {
            if (self.stopRequested()) return view.Error.Interrupted;
            const scored = context.score(query, text) catch |err| return translate(err);
            scores[i] = scored.score;
        }
        return scores;
    }

    const embedder_vtable = view.Embedder.VTable{ .identity = identity, .embed = embed };
    const reranker_vtable = view.Reranker.VTable{ .identity = rerankerIdentity, .score = score };
};

// ============================================================================
// Tests (no model weights; the real packages are run by test-encoder-models)
// ============================================================================

const testing = std.testing;

test "engine errors become the errors flow reports" {
    try testing.expectEqual(view.Error.PackageMissing, translate(error.Missing));
    try testing.expectEqual(view.Error.PackageInvalid, translate(error.Unsupported));
    try testing.expectEqual(view.Error.PackageInvalid, translate(error.InvalidPackage));
    try testing.expectEqual(view.Error.PackageInvalid, translate(error.Io));
    try testing.expectEqual(view.Error.InvalidRequest, translate(error.TokenizeFailed));
    try testing.expectEqual(view.Error.OutOfMemory, translate(error.OutOfMemory));
    try testing.expectEqual(view.Error.InferenceFailed, translate(error.ShapeMismatch));
    try testing.expectEqual(view.Error.InferenceFailed, translate(error.InferenceFailed));
    try testing.expectEqual(view.Error.InferenceFailed, translate(error.Arg));
}

test "a missing package is reported, never replaced by a result" {
    var models = Models.init(.{
        .embedder_dir = "/nonexistent-am-models/embedder",
        .reranker_dir = "/nonexistent-am-models/reranker",
    });
    defer models.deinit();

    try testing.expectError(view.Error.PackageMissing, models.embedder().identity());
    try testing.expectError(view.Error.PackageMissing, models.reranker().identity());
    try testing.expectError(
        view.Error.PackageMissing,
        models.embedder().embed(testing.allocator, "text", .entry),
    );
    try testing.expectError(
        view.Error.PackageMissing,
        models.reranker().score(testing.allocator, "query", &.{"text"}),
    );
}

test "a package path too long to exist is reported as missing" {
    const long_dir = "/" ++ "d" ** (std.fs.max_path_bytes + 8);
    var models = Models.init(.{ .embedder_dir = long_dir, .reranker_dir = long_dir });
    defer models.deinit();
    try testing.expectError(view.Error.PackageMissing, models.embedder().identity());
}
