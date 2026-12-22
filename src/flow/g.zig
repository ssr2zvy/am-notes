//! `am embed` / `am find`: embed g-entries and find them by meaning.
//!
//! The process wires this once at start (`setPolicy`, `useNativeModels`).
//! For one command the CLI installs the entry source, the vector store, the
//! find log, the embed log and the correction store (`useEntryData`,
//! `useFindLog`, `useEmbedLog`, `useCorrections`, then `clearEntryData`) and
//! calls `run`.
//!
//! Until something is installed, the models and the data refuse every call;
//! nothing here invents a vector, a score or an empty result.

const std = @import("std");

pub const outcome = @import("outcome.zig");
pub const policy = @import("policy.zig");
pub const retrieval_view = @import("retrieval_view.zig");
pub const retrieval = @import("retrieval.zig");
pub const retrieval_cmd = @import("retrieval_cmd.zig");
pub const corrections = @import("corrections.zig");
pub const native_models = @import("native_models.zig");

pub const RunOutcome = outcome.RunOutcome;
pub const ExitCode = outcome.ExitCode;
pub const Policy = policy.Policy;

var global_policy: Policy = .{};
/// Raised by a stop signal; ends `embed` between entries and reranking between texts.
var global_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var global_models: ?native_models.Models = null;
var global_refusing_models: retrieval_view.RefusingModels = .{};
var global_missing_data: retrieval_view.MissingData = .{};
var global_entries: ?retrieval_view.EntrySource = null;
var global_vector_store: ?retrieval_view.VectorStore = null;
var global_find_log: retrieval_view.FindLog = .{};
var global_embed_log: retrieval_view.EmbedLog = .{};
var global_corrections: retrieval_view.CorrectionStore = .{};

pub fn setPolicy(new_policy: Policy) void {
    global_policy = new_policy;
}

pub const ModelOptions = struct {
    /// Package folders. Borrowed until `releaseModels`.
    embedder_dir: []const u8,
    reranker_dir: []const u8,
    embed_threads: u32,
    find_threads: u32,
};

/// Name the model packages to use. Nothing is loaded until a command needs it.
pub fn useNativeModels(options: ModelOptions) void {
    releaseModels();
    global_models = native_models.Models.init(.{
        .embedder_dir = options.embedder_dir,
        .reranker_dir = options.reranker_dir,
        .embed_threads = options.embed_threads,
        .find_threads = options.find_threads,
        .stop = &global_stop,
    });
}

/// Unload any loaded package. Safe to call when none is.
pub fn releaseModels() void {
    if (global_models) |*models| models.deinit();
    global_models = null;
}

/// Install the g-entry source and the vector store for one command. The
/// caller keeps both open and calls `clearEntryData` before closing them.
pub fn useEntryData(entries: retrieval_view.EntrySource, store: retrieval_view.VectorStore) void {
    global_entries = entries;
    global_vector_store = store;
}

/// Install where `find` records each find, for one command; cleared with
/// the entry data.
pub fn useFindLog(log: retrieval_view.FindLog) void {
    global_find_log = log;
}

/// Install where every embed run is recorded, for one command; cleared with
/// the entry data.
pub fn useEmbedLog(log: retrieval_view.EmbedLog) void {
    global_embed_log = log;
}

/// Install where `find` keeps the corrections it learns, for one command;
/// cleared with the entry data.
pub fn useCorrections(store: retrieval_view.CorrectionStore) void {
    global_corrections = store;
}

pub fn clearEntryData() void {
    global_entries = null;
    global_vector_store = null;
    global_find_log = .{};
    global_embed_log = .{};
    global_corrections = .{};
}

/// Ask a running command to stop at the next safe point. Only stores a flag,
/// so it may be called from a signal handler.
pub fn requestShutdown() void {
    global_stop.store(true, .seq_cst);
}

/// True when `argv` (`embed ...` or `find ...`) will read g-entries and stored
/// embeddings, so the caller must open them first. Help, malformed commands
/// and commands that policy refuses do not.
pub fn needsEntryData(argv: []const []const u8) bool {
    if (!global_policy.flow_enabled or !global_policy.model_enabled) return false;
    return retrieval_cmd.needsEntryData(argv);
}

fn currentDeps() retrieval.Deps {
    global_refusing_models.reason = if (global_policy.model_enabled) .unconfigured else .disabled;
    var embedder = global_refusing_models.embedder();
    var reranker = global_refusing_models.reranker();
    if (global_policy.model_enabled) {
        if (global_models) |*models| {
            embedder = models.embedder();
            reranker = models.reranker();
        }
    }
    return .{
        .embedder = embedder,
        .reranker = reranker,
        .entries = global_entries orelse global_missing_data.entries(),
        .store = global_vector_store orelse global_missing_data.store(),
        .stop = &global_stop,
        .find_log = global_find_log,
        .embed_log = global_embed_log,
        .corrections = global_corrections,
    };
}

/// The process's stdin, read so that a stop signal ends the wait: the plain
/// reader starts the read again after a signal, which would leave
/// `embed reset` waiting for an answer after Ctrl+C.
const StoppableStdin = struct {
    const ReadError = error{ Interrupted, InputOutput };
    const Reader = std.io.GenericReader(void, ReadError, read);

    fn read(_: void, buffer: []u8) ReadError!usize {
        while (true) {
            const rc = std.posix.system.read(std.posix.STDIN_FILENO, buffer.ptr, buffer.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => if (global_stop.load(.seq_cst)) return ReadError.Interrupted,
                else => return ReadError.InputOutput,
            }
        }
    }

    fn reader() Reader {
        return .{ .context = {} };
    }
};

/// Run `am <argv>` (`embed ...` or `find ...`): results to stdout, messages to `stderr`, the answer
/// `embed reset` asks for from stdin.
pub fn run(allocator: std.mem.Allocator, argv: []const []const u8, stderr: anytype) !RunOutcome {
    return runTo(allocator, argv, StoppableStdin.reader(), std.io.getStdOut().writer(), stderr);
}

/// `run` with the input and result streams given, so tests need not touch
/// the process's own.
pub fn runTo(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    stdin: anytype,
    stdout: anytype,
    stderr: anytype,
) !RunOutcome {
    return retrieval_cmd.run(allocator, argv, currentDeps(), global_policy, stdin, stdout, stderr);
}

test {
    _ = outcome;
    _ = policy;
    _ = retrieval_view;
    _ = retrieval;
    _ = retrieval_cmd;
    _ = corrections;
    _ = native_models;
    _ = @import("retrieval_fixture.zig");
}

const testing = std.testing;

fn resetGlobals() void {
    releaseModels();
    clearEntryData();
    setPolicy(.{});
    global_stop.store(false, .seq_cst);
}

/// Nothing typed: what a test's command reads when it asks a question.
fn noInput() std.io.FixedBufferStream([]const u8) {
    return std.io.fixedBufferStream(@as([]const u8, ""));
}

test "with nothing wired a command fails honestly and help still works" {
    defer resetGlobals();
    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    var err = std.ArrayList(u8).init(testing.allocator);
    defer err.deinit();

    var input = noInput();

    const embed = try runTo(testing.allocator, &.{"embed"}, input.reader(), out.writer(), err.writer());
    try testing.expectEqual(ExitCode.model_disabled, embed.error_exit);
    try testing.expectEqualStrings("", out.items);
    try testing.expect(std.mem.indexOf(u8, err.items, "not part of this build") != null);

    const help = try runTo(testing.allocator, &.{"--help"}, input.reader(), out.writer(), err.writer());
    try testing.expect(help == .handled);
    try testing.expect(std.mem.indexOf(u8, out.items, "am embed") != null);
}

test "missing packages are exit 4 and name where to look" {
    defer resetGlobals();
    useNativeModels(.{
        .embedder_dir = "/nonexistent-am-models/embedder",
        .reranker_dir = "/nonexistent-am-models/reranker",
        .embed_threads = 1,
        .find_threads = 2,
    });
    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    var err = std.ArrayList(u8).init(testing.allocator);
    defer err.deinit();

    var input = noInput();

    const find = try runTo(testing.allocator, &.{ "find", "bread" }, input.reader(), out.writer(), err.writer());
    try testing.expectEqual(ExitCode.model_disabled, find.error_exit);
    try testing.expectEqualStrings("", out.items);
    try testing.expect(std.mem.indexOf(u8, err.items, "a model package is missing") != null);
    try testing.expect(std.mem.indexOf(u8, err.items, "am upaupa") != null);
}

test "policy decides whether entry data is opened" {
    defer resetGlobals();
    try testing.expect(needsEntryData(&.{"embed"}));
    try testing.expect(!needsEntryData(&.{"--help"}));

    setPolicy(.{ .model_enabled = false });
    try testing.expect(!needsEntryData(&.{"embed"}));
    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    var err = std.ArrayList(u8).init(testing.allocator);
    defer err.deinit();
    var input = noInput();
    const refused = try runTo(testing.allocator, &.{"embed"}, input.reader(), out.writer(), err.writer());
    try testing.expectEqual(ExitCode.model_disabled, refused.error_exit);

    setPolicy(.{ .flow_enabled = false });
    try testing.expect(!needsEntryData(&.{ "find", "x" }));
    try testing.expect(!needsEntryData(&.{ "embed", "reset" }));
    const denied = try runTo(testing.allocator, &.{ "find", "x" }, input.reader(), out.writer(), err.writer());
    try testing.expectEqual(ExitCode.policy_denied, denied.error_exit);

    // Reset is a flow command too: with flow off it deletes nothing.
    const reset_argv = [_][]const u8{ "embed", "reset" };
    const reset_denied = try runTo(testing.allocator, &reset_argv, input.reader(), out.writer(), err.writer());
    try testing.expectEqual(ExitCode.policy_denied, reset_denied.error_exit);
}

test "a stop request reaches a running command" {
    defer resetGlobals();
    requestShutdown();
    try testing.expect(currentDeps().stop.?.load(.seq_cst));
}
