//! `am log`: what happened, read from am.db.
//!
//!   am log [-lm <n>]                            the latest TUI sessions
//!   am log -y event|trace|snapshot [-s <id>]    one session's records (the
//!                                               latest closed session when
//!                                               -s is left out)
//!   am log -y find [-lm <n>]                    the latest finds (`am find`
//!                                               by meaning and the TUI's /find)
//!   am log -y embed [-lm <n>]                   the latest embed runs (`am
//!                                               embed`, find's embed, reset)
//!   am log [-y <type>] --id <id>                one of them, in full: a
//!                                               session, event, trace record
//!                                               (screen:<id> or key:<id>),
//!                                               snapshot, find or embed run
//!
//! Results go to stdout and messages to stderr, so the shell can send
//! either to a file or a pipe.

const std = @import("std");
const sqlite = @import("sqlite");
/// The one output format of every command (see `report`).
const say = @import("report").For("am");

/// Sessions, finds or embed runs listed when -lm/--limit is not given.
pub const DEFAULT_LIMIT: usize = 10;

const ExitCode = struct {
    const validation: u8 = 1;
    const not_found: u8 = 2;
    const data_error: u8 = 3;
};

pub const LogType = enum {
    event,
    trace,
    snapshot,
    find,
    embed,

    /// A type whose records belong to one TUI session (and take -s).
    fn ofSession(self: LogType) bool {
        return switch (self) {
            .event, .trace, .snapshot => true,
            .find, .embed => false,
        };
    }
};

const USAGE =
    "am: usage: am log [-lm <n>]\n" ++
    "           am log -y event|trace|snapshot [-s <id>]\n" ++
    "           am log -y find|embed [-lm <n>]\n" ++
    "           am log [-y <type>] --id <id>\n";

/// Trace records are kept in two tables, each with its own ids.
pub const TraceKind = enum { screen, key };

/// The id of one record: a number, and for a trace record which table.
pub const RecordId = struct {
    trace: ?TraceKind = null,
    n: i64,
};

/// What `am log` was asked for.
pub const LogArgs = struct {
    log_type: ?LogType = null,
    session: ?i64 = null,
    limit: ?usize = null,
    /// Show this one record (of `log_type`, a session without it) in full.
    id: ?RecordId = null,
};

/// Run `am log [args]`. Returns the exit code: 0 done, 1 bad arguments,
/// 2 no such session, 3 data error.
pub fn run(allocator: std.mem.Allocator, args: []const []const u8, stderr: anytype) u8 {
    return runInner(allocator, args, stderr) catch |err| {
        say.failed(stderr, "am log", err);
        return ExitCode.data_error;
    };
}

fn runInner(allocator: std.mem.Allocator, args: []const []const u8, stderr: anytype) !u8 {
    const parsed = (try parseArgs(args, stderr)) orelse return ExitCode.validation;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const limit = parsed.limit orelse DEFAULT_LIMIT;

    if (parsed.id) |id| return showOne(a, parsed.log_type, id, stderr);

    var info: ?sqlite.TraceSessionInfo = null;
    if (parsed.log_type) |t| {
        if (t.ofSession()) {
            const session_id = parsed.session orelse (try sqlite.latestClosedSessionId()) orelse {
                say.err(stderr, "no closed session yet", .{});
                return ExitCode.not_found;
            };
            info = (try sqlite.getTraceSessionInfo(session_id)) orelse {
                say.err(stderr, "session '{d}' not found", .{session_id});
                return ExitCode.not_found;
            };
        }
    }

    const out = std.io.getStdOut().writer();
    if (parsed.log_type) |t| switch (t) {
        .event => try listEvents(a, info.?, out),
        .trace => try listTrace(a, info.?, out),
        .snapshot => try listSnapshots(a, info.?, out),
        .find => try listFinds(a, limit, out),
        .embed => try listEmbeds(a, limit, out),
    } else try listSessions(a, limit, out);
    return 0;
}

/// Read the words after `am log`. Each option at most once: `-y <type>`
/// (`--type <type>`, `--type=<type>`), `-s <id>` (`--session <id>`,
/// `--session=<id>`), `-lm <n>` (`--limit <n>`, `--limit=<n>`), `--id <id>`
/// (`--id=<id>`; long form only). Returns null after printing what is wrong.
pub fn parseArgs(words: []const []const u8, stderr: anytype) !?LogArgs {
    var parsed = LogArgs{};
    var id_text: ?[]const u8 = null;
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const word = words[i];
        const found = optionValue(words, &i, "-y") orelse optionValue(words, &i, "--type") orelse
            optionValue(words, &i, "-s") orelse optionValue(words, &i, "--session") orelse
            optionValue(words, &i, "-lm") orelse optionValue(words, &i, "--limit") orelse
            optionValue(words, &i, "--id");
        const option = found orelse {
            if (std.mem.startsWith(u8, word, "-")) {
                say.unknownOption(stderr, word, "am log");
            } else {
                say.unexpectedArgument(stderr, word, "an id is given as --id <id>", "am log");
            }
            return null;
        };
        const value = option.value orelse "";
        if (value.len == 0) {
            say.err(stderr, "{s} needs {s}", .{ bothNames(option.name), valueNeeded(option.name) });
            return null;
        }
        if (std.mem.eql(u8, option.name, "--id")) {
            if (id_text != null) {
                say.err(stderr, "--id given more than once", .{});
                return null;
            }
            id_text = value;
        } else if (std.mem.eql(u8, option.name, "-y") or std.mem.eql(u8, option.name, "--type")) {
            if (parsed.log_type != null) {
                say.err(stderr, "-y/--type given more than once", .{});
                return null;
            }
            parsed.log_type = std.meta.stringToEnum(LogType, value) orelse {
                say.err(stderr, "-y/--type needs event, trace, snapshot, find or embed, not '{s}'", .{value});
                return null;
            };
        } else if (std.mem.eql(u8, option.name, "-s") or std.mem.eql(u8, option.name, "--session")) {
            if (parsed.session != null) {
                say.err(stderr, "-s/--session given more than once", .{});
                return null;
            }
            parsed.session = std.fmt.parseInt(i64, value, 10) catch {
                say.err(stderr, "-s/--session needs a session id (a number), not '{s}'", .{value});
                return null;
            };
        } else {
            if (parsed.limit != null) {
                say.err(stderr, "-lm/--limit given more than once", .{});
                return null;
            }
            const n = std.fmt.parseInt(usize, value, 10) catch 0;
            if (n == 0) {
                say.err(stderr, "-lm/--limit needs a number of 1 or more, not '{s}'", .{value});
                return null;
            }
            parsed.limit = n;
        }
    }

    if (id_text) |text| {
        if (parsed.session != null or parsed.limit != null) {
            const option: []const u8 = if (parsed.session != null) "-s/--session" else "-lm/--limit";
            say.notTaken(stderr, option, "am log --id", "the lists");
            try stderr.writeAll(USAGE);
            return null;
        }
        parsed.id = parseRecordId(parsed.log_type, text) orelse {
            if (parsed.log_type != null and parsed.log_type.? == .trace) {
                say.err(stderr, "--id of a trace record is screen:<id> or key:<id>, not '{s}'", .{text});
            } else {
                say.err(stderr, "--id needs an id (a number), not '{s}'", .{text});
            }
            return null;
        };
        return parsed;
    }

    // Which options go together.
    const session_kind = if (parsed.log_type) |t| t.ofSession() else false;
    var cmd_buf: [32]u8 = undefined;
    const command = if (parsed.log_type) |t|
        std.fmt.bufPrint(&cmd_buf, "am log -y {s}", .{@tagName(t)}) catch "am log"
    else
        "am log";
    if (parsed.session != null and !session_kind) {
        say.notTaken(stderr, "-s/--session", command, "am log -y event, trace and snapshot");
        try stderr.writeAll(USAGE);
        return null;
    }
    if (parsed.limit != null and session_kind) {
        say.notTaken(stderr, "-lm/--limit", command, "am log (the session list), -y find and -y embed");
        try stderr.writeAll(USAGE);
        return null;
    }
    return parsed;
}

/// `name` (one way an option of `am log` is written) as `-x/--long`.
fn bothNames(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "-y") or std.mem.eql(u8, name, "--type")) return "-y/--type";
    if (std.mem.eql(u8, name, "-s") or std.mem.eql(u8, name, "--session")) return "-s/--session";
    if (std.mem.eql(u8, name, "-lm") or std.mem.eql(u8, name, "--limit")) return "-lm/--limit";
    return name;
}

/// What the value of option `name` is, for "<option> needs ...".
fn valueNeeded(name: []const u8) []const u8 {
    const both = bothNames(name);
    if (std.mem.eql(u8, both, "-y/--type")) return "a type (event, trace, snapshot, find or embed)";
    if (std.mem.eql(u8, both, "-s/--session")) return "a session id";
    if (std.mem.eql(u8, both, "-lm/--limit")) return "a number of 1 or more";
    return "an id";
}

/// `text` as the id of a record of `log_type`: a number; for a trace record
/// `screen:<n>` or `key:<n>`. Null when it is neither.
fn parseRecordId(log_type: ?LogType, text: []const u8) ?RecordId {
    if (log_type != null and log_type.? == .trace) {
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
        const kind = std.meta.stringToEnum(TraceKind, text[0..colon]) orelse return null;
        const n = std.fmt.parseInt(i64, text[colon + 1 ..], 10) catch return null;
        return .{ .trace = kind, .n = n };
    }
    const n = std.fmt.parseInt(i64, text, 10) catch return null;
    return .{ .n = n };
}

const OptionValue = struct {
    name: []const u8,
    /// Null when the option is the last word and has no `=`.
    value: ?[]const u8,
};

/// `words[i.*]` as `<name>=<value>` or `<name> <value>` (moving `i` past
/// the value); null when it is not option `name`.
fn optionValue(words: []const []const u8, i: *usize, name: []const u8) ?OptionValue {
    const word = words[i.*];
    if (!std.mem.startsWith(u8, word, name)) return null;
    const rest = word[name.len..];
    if (rest.len > 0) {
        if (rest[0] != '=') return null;
        return .{ .name = name, .value = rest[1..] };
    }
    if (i.* + 1 >= words.len) return .{ .name = name, .value = null };
    i.* += 1;
    return .{ .name = name, .value = words[i.*] };
}

// ---------------------------------------------------------------------------
// Sessions
// ---------------------------------------------------------------------------

/// `am log`: the latest sessions, newest first, with what each holds.
fn listSessions(a: std.mem.Allocator, limit: usize, out: anytype) !void {
    const sessions = try sqlite.listRecentSessions(a, limit);
    if (sessions.len == 0) try out.writeAll("(no sessions)\n");
    for (sessions) |s| try writeSession(out, s);
}

/// The header line of one session's records.
fn writeSessionHeader(out: anytype, info: sqlite.TraceSessionInfo) !void {
    try out.print("session {d}  start={d}", .{ info.session_id, info.start_time });
    if (info.end_time) |et| try out.print("  end={d}", .{et}) else try out.writeAll("  end=(none)");
    if (info.initial_rows) |r| if (info.initial_cols) |cols| try out.print("  {d}x{d}", .{ r, cols });
    try out.writeByte('\n');
}

/// `am log -y event`: the semantic events of one session (logged while
/// `log_event` is on).
fn listEvents(a: std.mem.Allocator, info: sqlite.TraceSessionInfo, out: anytype) !void {
    const events = try sqlite.listEventsBySession(a, info.session_id);
    try writeSessionHeader(out, info);
    try out.print("{d} events\n---\n", .{events.len});
    for (events) |r| try out.print("{d}  {d}  {s}  {s}\n", .{ r.id, r.timestamp, r.stage, r.event });
}

/// `am log -y trace`: the screen output and key input records of one session
/// (logged while `log_trace` is on), in time order. The bytes themselves are
/// replayed by the viewer's Trace mode.
fn listTrace(a: std.mem.Allocator, info: sqlite.TraceSessionInfo, out: anytype) !void {
    const traces = try sqlite.listTraceBySession(a, info.session_id);
    var screen_count: usize = 0;
    var key_count: usize = 0;
    for (traces) |r| {
        switch (r.trace_type) {
            .screen => screen_count += 1,
            .key => key_count += 1,
        }
    }
    try writeSessionHeader(out, info);
    try out.print("screen={d}  key={d}\n---\n", .{ screen_count, key_count });
    for (traces) |r| {
        // Written as `am log -y trace --id <id>` takes it.
        try out.print("{s}:{d}  {d}  {d}b", .{ @tagName(r.trace_type), r.id, r.timestamp, r.bytes_len });
        if (r.rows) |rows| if (r.cols) |cols| try out.print("  {d}x{d}", .{ rows, cols });
        if (r.decoded_key) |dk| try out.print("  key={s}", .{dk});
        if (r.key_code) |kc| try out.print("  code=0x{x:0>2}", .{@as(u32, @intCast(kc))});
        try out.writeByte('\n');
    }
}

/// `am log -y snapshot`: the stored screen copies of one session (logged
/// only while `log_snapshot` is on, off by default).
fn listSnapshots(a: std.mem.Allocator, info: sqlite.TraceSessionInfo, out: anytype) !void {
    const snaps = try sqlite.listSnapshotsBySession(a, info.session_id);
    try writeSessionHeader(out, info);
    try out.print("{d} snapshots\n---\n", .{snaps.len});
    for (snaps) |s| try out.print("{d}  {d}  {d}x{d}  {d}b\n", .{ s.id, s.timestamp, s.rows, s.cols, s.data_len });
}

// ---------------------------------------------------------------------------
// Finds
// ---------------------------------------------------------------------------

/// `am log -y find`: the latest finds, newest first.
fn listFinds(a: std.mem.Allocator, limit: usize, out: anytype) !void {
    const items = try sqlite.recentFinds(a, limit);
    if (items.len == 0) try out.writeAll("(no finds)\n");
    for (items) |f| {
        try out.print("{d}  {d}  {s}  {s}  results={d}", .{
            f.id, f.started_at, f.project orelse "(every project)", @tagName(f.status), f.results,
        });
        if (f.corrected) try out.writeAll("  corrected");
        try out.writeAll("  ");
        try std.json.encodeJsonString(f.query, .{}, out);
        if (f.error_text) |e| try out.print("  error: {s}", .{e});
        try out.writeByte('\n');
    }
}

// ---------------------------------------------------------------------------
// Embed runs
// ---------------------------------------------------------------------------

/// What started an embed run, as the lists show it: `find <id>` for the
/// embed a find did first.
fn writeEmbedKind(out: anytype, e: sqlite.RecentEmbed) !void {
    try out.writeAll(@tagName(e.kind));
    if (e.find_id) |id| try out.print(" {d}", .{id});
}

fn writeEmbedTotals(out: anytype, t: sqlite.EmbedTotals) !void {
    try out.print("embedded={d}  unchanged={d}  removed={d}  truncated={d}", .{
        t.embedded, t.unchanged, t.removed, t.truncated,
    });
}

/// `am log -y embed`: the latest embed runs, newest first.
fn listEmbeds(a: std.mem.Allocator, limit: usize, out: anytype) !void {
    const items = try sqlite.recentEmbeds(a, limit);
    if (items.len == 0) try out.writeAll("(no embed runs)\n");
    for (items) |e| {
        try out.print("{d}  {d}  ", .{ e.id, e.started_at });
        try writeEmbedKind(out, e);
        try out.print("  {s}  {s}  ", .{ e.project orelse "(every project)", @tagName(e.status) });
        try writeEmbedTotals(out, e.totals);
        if (e.error_text) |text| try out.print("  error: {s}", .{text});
        try out.writeByte('\n');
    }
}

/// One embed run: what `am log -y embed` lists of it, each project it
/// changed, then every topic it embedded or removed.
fn writeEmbed(out: anytype, d: sqlite.EmbedDetail) !void {
    const e = d.summary;
    try out.print("embed {d}\nkind: ", .{e.id});
    try writeEmbedKind(out, e);
    try out.print("\nproject: {s}\nmodel: {s}\nstatus: {s}\nstarted: {d}\n", .{
        e.project orelse "(every project)", e.model_id orelse "(none)", @tagName(e.status), e.started_at,
    });
    if (e.ended_at) |end| try out.print("ended: {d}\n", .{end}) else try out.writeAll("ended: (not yet)\n");
    if (e.error_text) |text| try out.print("error: {s}\n", .{text});
    try out.writeAll("totals: ");
    try writeEmbedTotals(out, e.totals);
    try out.print("\nprojects: {d}\n", .{d.projects.len});
    for (d.projects) |p| {
        try out.print("  {s}  embedded={d}  removed={d}  truncated={d}\n", .{ p.project_name, p.embedded, p.removed, p.truncated });
    }
    try out.print("topics: {d}\n", .{d.topics.len});
    for (d.topics) |t| {
        switch (t.action) {
            .embedded => {
                try out.print("  embedded  {s}  {s}/{s}", .{ t.project_name, t.gid, t.path orelse "" });
                if (t.truncated) try out.writeAll("  [truncated]");
            },
            .removed => try out.print("  removed  {s}  {s}  node {d}", .{ t.project_name, t.gid, t.node_index }),
        }
        try out.writeByte('\n');
    }
}

// ---------------------------------------------------------------------------
// One record by id
// ---------------------------------------------------------------------------

/// `am log [-y <type>] --id <id>`: one session, event, trace record,
/// snapshot, find or embed run, in full. Exit 2 when there is none with
/// that id.
fn showOne(a: std.mem.Allocator, log_type: ?LogType, id: RecordId, stderr: anytype) !u8 {
    const Found = union(enum) {
        session: sqlite.SessionSummary,
        record: struct { kind: sqlite.LogRecordKind, row: sqlite.LogRecord },
        find: struct { summary: sqlite.RecentFind, detail: sqlite.Find },
        embed: sqlite.EmbedDetail,
    };
    const found: ?Found = blk: {
        const t = log_type orelse {
            const s = (try sqlite.getSessionSummary(id.n)) orelse break :blk null;
            break :blk .{ .session = s };
        };
        if (t == .find) {
            const summary = (try sqlite.findSummary(a, id.n)) orelse break :blk null;
            const detail = (try sqlite.loadFind(a, id.n)) orelse break :blk null;
            break :blk .{ .find = .{ .summary = summary, .detail = detail } };
        }
        if (t == .embed) {
            const detail = (try sqlite.loadEmbed(a, id.n)) orelse break :blk null;
            break :blk .{ .embed = detail };
        }
        const kind: sqlite.LogRecordKind = switch (t) {
            .event => .event,
            .snapshot => .snapshot,
            .trace => if (id.trace.? == .screen) .screen else .key,
            .find, .embed => unreachable,
        };
        const row = (try sqlite.getLogRecord(a, kind, id.n)) orelse break :blk null;
        break :blk .{ .record = .{ .kind = kind, .row = row } };
    };
    const item = found orelse {
        const what: []const u8 = if (log_type) |t| @tagName(t) else "session";
        if (id.trace) |kind| {
            say.err(stderr, "trace record '{s}:{d}' not found", .{ @tagName(kind), id.n });
        } else {
            say.err(stderr, "{s} '{d}' not found", .{ what, id.n });
        }
        return ExitCode.not_found;
    };

    const out = std.io.getStdOut().writer();
    switch (item) {
        .session => |s| try writeSession(out, s),
        .record => |r| try writeRecord(a, out, r.kind, r.row),
        .find => |f| try writeFind(out, f.summary, f.detail),
        .embed => |d| try writeEmbed(out, d),
    }
    return 0;
}

/// One session: the line the session list prints.
fn writeSession(out: anytype, s: sqlite.SessionSummary) !void {
    try out.print("{d}  start={d}  ", .{ s.session_id, s.start_time });
    if (s.end_time) |end| {
        try out.print("end={d}", .{end});
    } else if (s.open) {
        try out.writeAll("end=(open)");
    } else {
        try out.writeAll("end=(none: did not close)");
    }
    if (s.initial_rows) |r| if (s.initial_cols) |cols| try out.print("  {d}x{d}", .{ r, cols });
    try out.print("  events={d}  trace={d}  snapshots={d}\n", .{
        s.events, s.screen_traces + s.key_traces, s.snapshots,
    });
}

/// One event, trace record or snapshot, in full. Trace bytes are written
/// escaped (`\x1b`, `\n`, ...), so they never act on the terminal.
fn writeRecord(a: std.mem.Allocator, out: anytype, kind: sqlite.LogRecordKind, r: sqlite.LogRecord) !void {
    const name: []const u8 = switch (kind) {
        .event => "event",
        .screen => "screen",
        .key => "key",
        .snapshot => "snapshot",
    };
    const escaped: []const u8 = switch (kind) {
        .screen, .key => try std.fmt.allocPrint(a, "{}", .{std.zig.fmtEscapes(r.data)}),
        .event, .snapshot => "",
    };
    switch (kind) {
        .event, .snapshot => try out.print("{s} {d}\n", .{ name, r.id }),
        .screen, .key => try out.print("{s}:{d}\n", .{ name, r.id }),
    }
    if (r.session_id) |sid| try out.print("session: {d}\n", .{sid}) else try out.writeAll("session: (none)\n");
    try out.print("time: {d}\n", .{r.timestamp});
    switch (kind) {
        .event => try out.print("stage: {s}\nevent: {s}\n", .{ r.stage, r.data }),
        .screen, .key, .snapshot => {
            if (r.rows) |rows| if (r.cols) |cols| try out.print("size: {d}x{d}\n", .{ rows, cols });
            if (r.decoded_key) |key| try out.print("key: {s}\n", .{key});
            if (r.key_code) |code| try out.print("code: 0x{x:0>2}\n", .{@as(u32, @intCast(code))});
            try out.print("bytes: {d}\n", .{r.bytes});
            if (kind != .snapshot) try out.print("data: \"{s}\"\n", .{escaped});
        },
    }
}

/// One find: what `am log -y find` lists of it, then each result with its
/// scores and each confirmed correction.
fn writeFind(out: anytype, s: sqlite.RecentFind, f: sqlite.Find) !void {
    try out.print("find {d}\nstring: ", .{s.id});
    try std.json.encodeJsonString(s.query, .{}, out);
    try out.print("\nproject: {s}\nstatus: {s}\nstarted: {d}\n", .{
        s.project orelse "(every project)", @tagName(s.status), s.started_at,
    });
    if (s.ended_at) |end| try out.print("ended: {d}\n", .{end}) else try out.writeAll("ended: (not yet)\n");
    if (s.error_text) |e| try out.print("error: {s}\n", .{e});
    try out.print("results: {d}\n", .{f.results.len});
    for (f.results, 0..) |r, n| {
        try out.print("  {d}  {s}  {s}/{s}  {s}  final={d:.4}  similarity={d:.4}  reranker={d:.4}  rank={d}\n", .{
            n + 1, r.project_name, r.node.gid, r.node.path, r.node.title,
            r.final_score, r.similarity, r.rerank_score, r.embedder_rank,
        });
    }
    if (!s.corrected) {
        try out.writeAll("corrections: (none confirmed)\n");
        return;
    }
    try out.print("corrections: {d}\n", .{f.corrections.len});
    for (f.corrections) |k| {
        try out.print("  {s}  {s}/{s}  {s}\n", .{ k.project_name, k.node.gid, k.node.path, k.node.title });
    }
}

// ============================================================================
// Tests
// ============================================================================

test "log options: forms, defaults, and what goes together" {
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();

    const bare = (try parseArgs(&.{}, w)).?;
    try std.testing.expect(bare.log_type == null and bare.session == null and bare.limit == null);

    const event = (try parseArgs(&.{ "-y", "event", "--session=42" }, w)).?;
    try std.testing.expectEqual(LogType.event, event.log_type.?);
    try std.testing.expectEqual(@as(i64, 42), event.session.?);

    const find = (try parseArgs(&.{ "--type=find", "--limit", "3" }, w)).?;
    try std.testing.expectEqual(LogType.find, find.log_type.?);
    try std.testing.expectEqual(@as(usize, 3), find.limit.?);

    try std.testing.expectEqual(@as(usize, 25), (try parseArgs(&.{"--limit=25"}, w)).?.limit.?);
    try std.testing.expectEqual(LogType.trace, (try parseArgs(&.{ "--type", "trace" }, w)).?.log_type.?);
    const short = (try parseArgs(&.{ "-y", "snapshot", "-s", "7" }, w)).?;
    try std.testing.expectEqual(@as(i64, 7), short.session.?);
    try std.testing.expectEqual(@as(usize, 4), (try parseArgs(&.{ "-y", "find", "-lm", "4" }, w)).?.limit.?);
    try std.testing.expect((try parseArgs(&.{ "-lm", "2", "--limit=3" }, w)) == null);

    try std.testing.expect((try parseArgs(&.{ "-y", "logs" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{"-y"}, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "-y", "event", "-y", "trace" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{"--session=5"}, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "-y", "find", "--session=5" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "-y", "event", "--limit=5" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "-y", "event", "--session=x" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{"--limit=0"}, w)) == null);
    try std.testing.expect((try parseArgs(&.{"--limit=-1"}, w)) == null);
    // One record by --id: a session without -y, a record of the -y type.
    try std.testing.expectEqual(@as(i64, 42), (try parseArgs(&.{ "--id", "42" }, w)).?.id.?.n);
    const one_find = (try parseArgs(&.{ "-y", "find", "--id=7" }, w)).?;
    try std.testing.expectEqual(LogType.find, one_find.log_type.?);
    try std.testing.expectEqual(@as(i64, 7), one_find.id.?.n);
    const screen = (try parseArgs(&.{ "--type=trace", "--id", "screen:12" }, w)).?;
    try std.testing.expectEqual(TraceKind.screen, screen.id.?.trace.?);
    try std.testing.expectEqual(@as(i64, 12), screen.id.?.n);
    try std.testing.expectEqual(TraceKind.key, (try parseArgs(&.{ "-y", "trace", "--id", "key:3" }, w)).?.id.?.trace.?);
    // A trace id names its table; other ids are numbers; --id once; no bare id.
    try std.testing.expect((try parseArgs(&.{ "-y", "trace", "--id", "12" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "-y", "trace", "--id", "mouse:1" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "-y", "event", "--id", "screen:1" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "--id", "abc" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "--id", "1", "--id", "2" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{"--id"}, w)) == null);
    try std.testing.expect((try parseArgs(&.{"42"}, w)) == null);
    // --id shows one record: no -s, no -lm.
    try std.testing.expect((try parseArgs(&.{ "-y", "event", "--id", "5", "-s", "1" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{ "-y", "find", "--id", "5", "-lm", "2" }, w)) == null);
    try std.testing.expect((try parseArgs(&.{"--sessions=1"}, w)) == null);

    // Embed runs: a list with -lm like finds, one run by --id, no -s.
    const embeds = (try parseArgs(&.{ "-y", "embed", "-lm", "5" }, w)).?;
    try std.testing.expectEqual(LogType.embed, embeds.log_type.?);
    try std.testing.expectEqual(@as(usize, 5), embeds.limit.?);
    try std.testing.expectEqual(@as(i64, 3), (try parseArgs(&.{ "-y", "embed", "--id", "3" }, w)).?.id.?.n);
    try std.testing.expect((try parseArgs(&.{ "-y", "embed", "-s", "1" }, w)) == null);
}

test "an embed run in full: header, projects, then every topic" {
    var buf: [2048]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var projects = [_]sqlite.EmbedProjectChange{.{ .project_name = "docs", .embedded = 1, .removed = 1 }};
    var topics = [_]sqlite.EmbedTopic{
        .{ .action = .embedded, .project_name = "docs", .gid = "g00000001", .node_index = 0, .path = "fix:", .truncated = true },
        .{ .action = .removed, .project_name = "docs", .gid = "g00000002", .node_index = 2, .path = null },
    };
    try writeEmbed(fbs.writer(), .{
        .summary = .{
            .id = 7,
            .started_at = 10,
            .ended_at = 11,
            .kind = .find,
            .find_id = 17,
            .project = null,
            .model_id = "embedder-a",
            .status = .done,
            .error_text = null,
            .totals = .{ .embedded = 1, .unchanged = 3, .removed = 1 },
        },
        .projects = &projects,
        .topics = &topics,
    });
    try std.testing.expectEqualStrings(
        "embed 7\nkind: find 17\nproject: (every project)\nmodel: embedder-a\nstatus: done\nstarted: 10\nended: 11\n" ++
            "totals: embedded=1  unchanged=3  removed=1  truncated=0\n" ++
            "projects: 1\n  docs  embedded=1  removed=1  truncated=0\n" ++
            "topics: 2\n  embedded  docs  g00000001/fix:  [truncated]\n  removed  docs  g00000002  node 2\n",
        fbs.getWritten(),
    );
}
