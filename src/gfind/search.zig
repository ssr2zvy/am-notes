//! The search behind `find|`: the TUI starts its own executable as the
//! command line would (`am [--config=…] find [--project=<name>] -- <string>`)
//! and leaves it to run. That process embeds what is new or changed,
//! searches, and records the find in the find log under its process id, as
//! every `am find` (by meaning) does; the TUI reads that row for how far it
//! got and for the results.
//!
//! One search runs at a time, for the whole TUI: leaving `find|` does not
//! stop it, and it is recorded whether or not anyone waits for it. The
//! process is in its own process group, so it is not stopped with the
//! terminal; its output goes nowhere (the find log has what matters).
//!
//! A process that ends without writing its row (it could not open the
//! database, say) gets a failed row written for it here; one that ends with
//! its row unfinished gets that row marked failed.

const std = @import("std");
const sqlite = @import("sqlite");
const config = @import("config");
const labels = @import("labels.zig");

/// What is searched: one project, or every project (null).
pub const Scope = struct {
    project: ?[]const u8 = null,
};

pub const Progress = union(enum) {
    /// No search is running.
    idle,
    /// Still running: what it is doing.
    embedding,
    searching,
    /// Done: the find's id in the find log.
    done: i64,
    /// Failed or stopped: why (valid until the next `start` or `poll`).
    failed: []const u8,
};

const Running = struct {
    pid: std.posix.pid_t,
    /// Taken before the process started: its row starts at or after this.
    since_ms: i64,
    /// For a row written on its behalf.
    query: []const u8,
    project: ?[]const u8,
};

var running: ?Running = null;
/// Owns what `running` points to.
var running_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
/// Why the last search failed, for `Progress.failed`.
var message_buf: [512]u8 = undefined;

/// True while a search is running. A search that has ended is settled
/// (and recorded) on the way.
pub fn busy(allocator: std.mem.Allocator) bool {
    const progress = poll(allocator) catch return running != null;
    return switch (progress) {
        .embedding, .searching => true,
        .idle, .done, .failed => false,
    };
}

/// Start searching for `query` in `scope`. `error.Busy` while a search runs.
pub fn start(allocator: std.mem.Allocator, query: []const u8, scope: Scope) !void {
    if (busy(allocator)) return error.Busy;
    _ = running_arena.reset(.retain_capacity);
    const arena = running_arena.allocator();

    var argv = std.ArrayList([]const u8).init(arena);
    try argv.append(try std.fs.selfExePathAlloc(arena));
    if (config.explicitPath()) |path| try argv.append(try std.fmt.allocPrint(arena, "--config={s}", .{path}));
    try argv.append("find");
    if (scope.project) |name| try argv.append(try std.fmt.allocPrint(arena, "--project={s}", .{name}));
    // After `--`, a string that starts with '-' is still the string.
    try argv.append("--");
    try argv.append(try arena.dupe(u8, query));

    var child = std.process.Child.init(argv.items, arena);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    // Its own process group: the terminal's signals do not reach it.
    child.pgid = 0;
    const since_ms = std.time.milliTimestamp();
    try child.spawn();
    running = .{
        .pid = child.id,
        .since_ms = since_ms,
        .query = try arena.dupe(u8, query),
        .project = if (scope.project) |name| try arena.dupe(u8, name) else null,
    };
}

/// Where the running search stands. A search that has ended is settled:
/// it is no longer running, and its outcome is returned this once.
pub fn poll(allocator: std.mem.Allocator) !Progress {
    const run = running orelse return .idle;
    const ended = std.posix.waitpid(run.pid, std.posix.W.NOHANG).pid != 0;
    const find_id = try sqlite.findOfProcess(run.pid, run.since_ms);

    if (!ended) {
        const id = find_id orelse return .searching;
        const state = (try sqlite.findState(allocator, id)) orelse return .searching;
        defer if (state.error_text) |text| allocator.free(text);
        switch (state.status) {
            .embedding => return .embedding,
            .searching => return .searching,
            // Recorded: the process is about to end; wait for it.
            .done, .failed, .stopped => _ = std.posix.waitpid(run.pid, 0),
        }
    }
    running = null;
    return settle(allocator, run, find_id);
}

/// The outcome of a search whose process has ended, with its row made final.
fn settle(allocator: std.mem.Allocator, run: Running, find_id: ?i64) !Progress {
    const id = find_id orelse {
        // It wrote no row: record the search for it.
        const project_id: ?i64 = if (run.project) |name| sqlite.getProjectByName(name) catch null else null;
        const written = try sqlite.startFind(run.pid, run.query, project_id, .searching);
        try sqlite.failFind(written, .failed, labels.SEARCH_FAILED);
        return .{ .failed = labels.SEARCH_FAILED };
    };
    const state = (try sqlite.findState(allocator, id)) orelse return .{ .failed = labels.SEARCH_FAILED };
    defer if (state.error_text) |text| allocator.free(text);
    switch (state.status) {
        .done => return .{ .done = id },
        .failed, .stopped => return .{ .failed = keep(state.error_text orelse labels.SEARCH_FAILED) },
        .embedding, .searching => {
            try sqlite.failFind(id, .failed, labels.SEARCH_FAILED);
            return .{ .failed = labels.SEARCH_FAILED };
        },
    }
}

/// `text` copied where it outlives this call (cut to fit).
fn keep(text: []const u8) []const u8 {
    const len = @min(text.len, message_buf.len);
    @memcpy(message_buf[0..len], text[0..len]);
    return message_buf[0..len];
}
