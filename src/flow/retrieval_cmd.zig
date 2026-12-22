//! `am embed` and `am find`: arguments, output and exit codes.
//! The work itself is in `retrieval.zig`.

const std = @import("std");
const outcome = @import("outcome.zig");
const Policy = @import("policy.zig").Policy;
const view = @import("retrieval_view.zig");
const retrieval = @import("retrieval.zig");
const corrections = @import("corrections.zig");
const prompt = @import("prompt");
/// The one output format of every command (see the `report` module).
const say = @import("report").For("am");
const Stage = @import("report").Stage;

const ExitCode = outcome.ExitCode;
const RunOutcome = outcome.RunOutcome;

pub const HELP_TEXT =
    \\am embed / am find — embed g-entries and find them by meaning (or by
    \\exact text, with -e)
    \\
    \\  -p <name> is --project <name> (or --project=<name>).
    \\
    \\  am embed [-p <name>] [-n]
    \\      Update the stored embeddings. Every topic of a g-entry, at any
    \\      depth, is embedded on its own. Embeds each topic that is new or
    \\      changed since it was last embedded and drops the embeddings of
    \\      deleted topics and entries. Without -p, every project.
    \\      Prints `embed: <id>`, the id the run is recorded under in the
    \\      embed log (`am log -y embed --id <id>` shows it in full: each
    \\      project it changed and every topic it embedded or removed), then
    \\      how many embeddings were made, unchanged, removed and
    \\      truncated, then one line for each project it changed (made or
    \\      removed embeddings in): project, embedded, removed, truncated;
    \\      `(deleted projects)` for the embeddings of projects deleted
    \\      since. Each is saved as it is made, so a stopped run
    \\      continues where it left off. -n (--dry-run) prints how many
    \\      entries are new or changed since the last embed and embeds
    \\      nothing.
    \\
    \\  am embed reset [-n]
    \\      Delete every stored embedding, of every project. Entries are not
    \\      changed; the next `am embed` embeds them all again. Always asks
    \\      first (g/n) and goes on only when the answer is `g`. Prints
    \\      `embed: <id>` (the run in the embed log, with how many it removed)
    \\      and how many embeddings were removed. -n (--dry-run) prints how
    \\      many would be, without asking. Takes no -p.
    \\
    \\  am find "<string>" [-p <name>] [-dg <file>] [-n]
    \\      Print `find: <id>`, the id the find is recorded under
    \\      (`am log -y find --id <id>` shows it in full), then the 7 topics
    \\      that best match the string, best first, one per line:
    \\      project, entry path, title of the entry. The entry
    \\      path is the gid, then the path of the topic inside the entry
    \\      (g00000012/cause:/|see|/cassette:); `am entry <entry path>` shows
    \\      that topic. An entry can appear several times, once per
    \\      matching topic. Without -p, every project. The number of
    \\      results is fixed.
    \\      How the 7 are chosen: the embedder takes the 43 topics nearest
    \\      the string; the reranker scores each of those; a topic's final
    \\      score is its reranker score plus 30 times its similarity plus
    \\      what corrections add (see Corrections below); the 7 with the
    \\      highest final score are printed.
    \\      -dg <file> (--diagnostics <file>) also writes to <file> every
    \\      score and how the search got to its results, for experiments.
    \\      The search itself is the same: the same lines are printed and it
    \\      takes the same time. The file has five parts:
    \\        === results      the printed lines, each with its scores:
    \\                         [embedder: rank 2 of 43, similarity 0.6120;
    \\                         reranker: score 3.2150; corrections: 0.0000;
    \\                         final: 21.5750]. The rank is the topic's place
    \\                         among those sent to the reranker ("of 43",
    \\                         fewer when fewer are embedded, more when
    \\                         corrections added topics), 1 being nearest. The
    \\                         similarity runs from -1 to 1. The reranker's
    \\                         score has no fixed range; higher is better.
    \\                         `corrections` is what corrections add; it can
    \\                         be negative.
    \\        === run          the string, the models, the counts, the weight,
    \\                         what was done with corrections and their
    \\                         settings, and the milliseconds each step took,
    \\                         one `name: value` per line
    \\        === topics       a tab-separated table with a header line, then
    \\                         one line per topic sent to the reranker, in
    \\                         final order: final place, returned, embedder
    \\                         rank, similarity, weight x similarity, reranker
    \\                         score, corrections, final score, truncated,
    \\                         extra, project, entry path, title. The final
    \\                         score is the sum of the three columns before
    \\                         it. `extra` is yes for a topic sent only
    \\                         because a correction reaches it.
    \\        === corrections  a table of the corrections this search used:
    \\                         find (the id of the corrected find in the find
    \\                         log), string similarity, weight, topics, the
    \\                         corrected string
    \\        === adjustments  a table with one line for each topic a
    \\                         correction moved: final place, find, weight,
    \\                         boost, penalty, added (weight x (boost -
    \\                         penalty)). A topic's `corrections` column is
    \\                         the sum of its `added` lines.
    \\      Topics that were not sent to the reranker are not in the file.
    \\      <file> is replaced if it exists. When it cannot be written,
    \\      nothing is searched (exit 3).
    \\      When entries in scope are new or changed since the last embed,
    \\      find embeds them first (as `am embed` would, for the same
    \\      scope; recorded in the embed log as a run of this find) and says
    \\      so on stderr, then searches.
    \\      Every find is recorded in the entry database (am.db): the string,
    \\      the project, the results with their scores and a copy of each
    \\      result's topic as it was, or why it found nothing. A find that
    \\      fails or is stopped is recorded too, and prints its id.
    \\      -n (--dry-run) says how many entries would be embedded first;
    \\      nothing is embedded, searched, learned, recorded or written.
    \\      A string that starts with '-', or the word `correct`, goes after
    \\      `--`: am find -- "-x", am find -- correct.
    \\
    \\  am find correct --id <find id> -cn <entry path> [-cn <entry path> ...] [-n]
    \\      Save the nodes find <find id> should have returned, as the TUI's
    \\      `/correction` and `/confirm` do (see Corrections below). --id is
    \\      the id find printed first (`am log -y find` lists them). Each
    \\      -cn (--correct-nodes) is one entry path, <gid>/<path>, written as
    \\      `am entry` takes it; its node is the topic the line belongs to
    \\      (a sentence or connection belongs to its topic). A node the find
    \\      returned is saved as it was found, even when its entry changed or
    \\      was deleted since; any other node as it is now, the same as the
    \\      TUI's /correct and ::correct. ::np in the editor adds node paths
    \\      to the nodepad file (`am upaupa nodepad <file>`).
    \\      The find must have finished. A node is listed once. A find
    \\      corrected before gets these nodes instead of its earlier ones,
    \\      and the next find learns them again. Prints the nodes saved.
    \\      -n (--dry-run) checks everything and saves nothing.
    \\
    \\  am find "<text>" -e [-p <name>] [-b] [-cs]
    \\      -e (--exact): print the active entries whose title contains the
    \\      text, newest first, one per line: project, gid, title. The text
    \\      is matched as written (`%`, `_` and `\` are ordinary characters).
    \\      -b (--body) looks in the body too. Case-insensitive (ASCII
    \\      letters) unless -cs (--case-sensitive). Without -p, every
    \\      project. No model is used: nothing is embedded or recorded, and
    \\      the policy switches below do not apply. -dg and -n belong to the
    \\      search by meaning; -b and -cs to this one.
    \\
    \\Corrections: a find corrected and confirmed in the TUI (`/find`, then
    \\`/correction` and `/confirm`) or with `am find correct` changes later
    \\finds: the first `am find` after a confirmation learns from it
    \\(it says so on stderr), and every find uses what was learned.
    \\  What is learned: the topics of the confirmed list are correct; the
    \\  results that were shown, not taken, and stood above a correct topic
    \\  are wrong (a correct topic that was not among the results counts as
    \\  below all of them; a result that is nearly a copy of a correct topic,
    \\  similarity 0.985 or more, is not wrong). Each topic gets an amount:
    \\  correct topics are raised and wrong ones lowered, by equal steps,
    \\  until for that string every correct topic scores at least 1 above
    \\  each wrong topic that stood above it.
    \\  How it is used: a correction counts for a later string by how similar
    \\  the two strings are (not at all up to 0.80, in full from 0.90). It
    \\  reaches a topic by how similar that topic is to one of its topics
    \\  (not at all up to 0.90, in full at 1), so it also reaches an edited
    \\  or moved topic and near copies. What it adds to a topic's score:
    \\  weight x (boost - penalty); a topic at a wrong topic gets no boost
    \\  and a topic at a correct one no penalty. What several corrections
    \\  add is summed. Up to 7 topics that a correction's correct topics
    \\  reach are sent to the reranker beyond the 43 nearest.
    \\  Corrections apply to every find, whatever the project. They are kept
    \\  in the entry database with the embedder they were learned with; with
    \\  another embedder they are learned again.
    \\
    \\What the models read for a topic: the entry's title, the names of the
    \\topics and connections that lead to it, then the topic with its own
    \\sentences and connections (topics nested under it are read on their own).
    \\Only valid lines are read. An entry with no topic (a title with no body)
    \\is not embedded and cannot be found.
    \\
    \\A topic can be found only once it is embedded; `am find` embeds what
    \\is new or changed before it searches. A topic longer than the embedding
    \\model reads is embedded from its start and marked [truncated] in results.
    \\
    \\Settings (`am upaupa` shows them): the two model packages are the folders
    \\model.embedder_id and model.reranker_id under paths.models_dir; the
    \\embeddings are kept in paths.index_file; model.embed_threads and
    \\model.find_threads set how many threads each command uses.
    \\policy.flow_enabled and policy.model_enabled can switch both commands off.
    \\
    \\Output: results on stdout; on stderr `am: == start: <command>` before
    \\embed, embed reset and find (by meaning) run and `am: == done: ...`
    \\(`failed`, `stopped`) after, with progress (`am: ...`), warnings
    \\(`am: warning: ...`) and errors (`am: error: ...`) between. Dry-run
    \\lines read `dry run: would ...`; `am embed reset` prints
    \\`embeddings removed: <n>`.
    \\
    \\Exit codes: 0 done, 1 bad arguments or a reset that was not confirmed,
    \\2 unknown project, 3 data error, 4 model switched off or its package
    \\unusable, 5 flow switched off, 130 stopped by a signal.
    \\
;

pub const Command = union(enum) {
    help,
    embed: EmbedArgs,
    embed_reset: ResetArgs,
    find: FindArgs,
};

pub const EmbedArgs = struct {
    project: ?[]const u8 = null,
    /// Say how many entries would be embedded; embed nothing.
    dry_run: bool = false,
};

pub const ResetArgs = struct {
    /// Say how many embeddings would be deleted; delete nothing.
    dry_run: bool = false,
};

pub const FindArgs = struct {
    query: []const u8,
    project: ?[]const u8 = null,
    /// File to write every score and how the search got to its results to (see
    /// `writeDiagnostics`).
    diagnostics: ?[]const u8 = null,
    /// Say what the find would do; search and record nothing.
    dry_run: bool = false,
};

pub const ParseError = error{
    MissingCommand,
    UnknownCommand,
    UnknownOption,
    /// An option that takes a value was given none, or an empty one.
    MissingValue,
    /// An option was given twice.
    RepeatedOption,
    MissingQuery,
    TooManyArguments,
    /// `embed reset` clears every project, so it takes no `--project`.
    ResetTakesNoProject,
};

/// What a parse error is about, for its message: the option (written
/// `-x/--long`) or the word that was refused.
pub const ParseDetail = struct {
    option: []const u8 = "",
    word: []const u8 = "",
};

/// The options of `am embed` and `am find`: how each is written, and for
/// one that takes a value, what the value is (for "needs ...").
const Opt = struct { short: []const u8, long: []const u8, both: []const u8, value: []const u8 = "" };
const OPT_PROJECT = Opt{ .short = "-p", .long = "--project", .both = "-p/--project", .value = "a project name" };
const OPT_DIAGNOSTICS = Opt{ .short = "-dg", .long = "--diagnostics", .both = "-dg/--diagnostics", .value = "a file name" };
const OPT_DRY_RUN = Opt{ .short = "-n", .long = "--dry-run", .both = "-n/--dry-run" };

fn isHelp(arg: []const u8) bool {
    return isFlag(arg, "-h", "--help");
}

fn isFlag(arg: []const u8, short: []const u8, long: []const u8) bool {
    return std.mem.eql(u8, arg, short) or std.mem.eql(u8, arg, long);
}

/// True when the command will read g-entries and stored embeddings, so the
/// caller has to open them first. Help and malformed commands do not.
pub fn needsEntryData(argv: []const []const u8) bool {
    const command = parse(argv) catch return false;
    return switch (command) {
        .help => false,
        .embed, .embed_reset, .find => true,
    };
}

/// `argv` is the command line from the command word on: `embed ...` or
/// `find ...` (`am find -e` never reaches here). After `--` the search
/// string may start with '-'. Each option at most once.
pub fn parse(argv: []const []const u8) ParseError!Command {
    var detail: ParseDetail = .{};
    return parseDetailed(argv, &detail);
}

/// `parse`, also saying in `detail` which option or word an error is about.
pub fn parseDetailed(argv: []const []const u8, detail: *ParseDetail) ParseError!Command {
    if (argv.len == 0) return ParseError.MissingCommand;
    if (isHelp(argv[0]) or std.mem.eql(u8, argv[0], "help")) return .help;
    const is_find = std.mem.eql(u8, argv[0], "find");
    if (!is_find and !std.mem.eql(u8, argv[0], "embed")) {
        detail.word = argv[0];
        return ParseError.UnknownCommand;
    }

    var project: ?[]const u8 = null;
    var diagnostics: ?[]const u8 = null;
    var query: ?[]const u8 = null;
    var reset = false;
    var dry_run = false;
    var after_dashes = false;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (!after_dashes) {
            if (isHelp(arg)) return .help;
            if (std.mem.eql(u8, arg, "--")) {
                after_dashes = true;
                continue;
            }
            if (try takeValue(argv, &i, OPT_PROJECT, detail)) |value| {
                try setOnce(&project, value, OPT_PROJECT, detail);
                continue;
            }
            if (isFlag(arg, OPT_DRY_RUN.short, OPT_DRY_RUN.long)) {
                try flagOnce(&dry_run, OPT_DRY_RUN, detail);
                continue;
            }
            if (is_find) {
                if (try takeValue(argv, &i, OPT_DIAGNOSTICS, detail)) |value| {
                    try setOnce(&diagnostics, value, OPT_DIAGNOSTICS, detail);
                    continue;
                }
            } else {
                if (!reset and std.mem.eql(u8, arg, "reset")) {
                    reset = true;
                    continue;
                }
            }
            if (arg.len > 1 and arg[0] == '-') {
                detail.word = arg;
                return ParseError.UnknownOption;
            }
        }

        // Anything else is the search string; `embed` takes none.
        if (!is_find or query != null) {
            detail.word = arg;
            return ParseError.TooManyArguments;
        }
        query = arg;
    }

    if (!is_find) {
        if (!reset) return .{ .embed = .{ .project = project, .dry_run = dry_run } };
        if (project != null) return ParseError.ResetTakesNoProject;
        return .{ .embed_reset = .{ .dry_run = dry_run } };
    }
    const text = query orelse return ParseError.MissingQuery;
    return .{ .find = .{
        .query = text,
        .project = project,
        .diagnostics = diagnostics,
        .dry_run = dry_run,
    } };
}

/// The value of option `opt` at `argv[i]`, written `<short|long> <value>`
/// or `<short|long>=<value>`; null when `argv[i]` is not that option. A
/// missing or empty value is an error.
fn takeValue(argv: []const []const u8, i: *usize, opt: Opt, detail: *ParseDetail) ParseError!?[]const u8 {
    const arg = argv[i.*];
    for ([_][]const u8{ opt.short, opt.long }) |name| {
        var value: ?[]const u8 = null;
        if (std.mem.eql(u8, arg, name)) {
            if (i.* + 1 < argv.len) {
                i.* += 1;
                value = argv[i.*];
            } else {
                value = "";
            }
        } else if (std.mem.startsWith(u8, arg, name) and arg.len > name.len and arg[name.len] == '=') {
            value = arg[name.len + 1 ..];
        }
        if (value) |v| {
            if (v.len == 0) {
                detail.option = opt.both;
                return ParseError.MissingValue;
            }
            return v;
        }
    }
    return null;
}

fn setOnce(slot: *?[]const u8, value: []const u8, opt: Opt, detail: *ParseDetail) ParseError!void {
    if (slot.* != null) {
        detail.option = opt.both;
        return ParseError.RepeatedOption;
    }
    slot.* = value;
}

fn flagOnce(slot: *bool, opt: Opt, detail: *ParseDetail) ParseError!void {
    if (slot.*) {
        detail.option = opt.both;
        return ParseError.RepeatedOption;
    }
    slot.* = true;
}

/// What `opt` (written `-x/--long`) needs, for "<option> needs ...".
fn valueOf(both: []const u8) []const u8 {
    for ([_]Opt{ OPT_PROJECT, OPT_DIAGNOSTICS }) |opt| {
        if (std.mem.eql(u8, opt.both, both)) return opt.value;
    }
    return "a value";
}

/// The message of a parse error of `am <command>` (`embed` or `find`).
fn writeParseError(stderr: anytype, err: ParseError, detail: ParseDetail, command: []const u8) !void {
    var buf: [16]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "am {s}", .{command}) catch "am";
    switch (err) {
        ParseError.MissingCommand => say.err(stderr, "a command (embed or find) is required", .{}),
        ParseError.UnknownCommand => say.unknownCommand(stderr, detail.word, "am"),
        ParseError.UnknownOption => say.unknownOption(stderr, detail.word, full),
        ParseError.MissingValue => say.needsValue(stderr, detail.option, valueOf(detail.option)),
        ParseError.RepeatedOption => say.givenTwice(stderr, detail.option),
        ParseError.MissingQuery => {
            say.err(stderr, "a search string is required for am find", .{});
            say.usage(stderr, "am find \"<string>\" [-p <project>] [-dg <file>] [-n]", .{});
        },
        ParseError.TooManyArguments => say.unexpectedArgument(
            stderr,
            detail.word,
            if (std.mem.eql(u8, command, "find")) "find takes one string; quote it" else "embed takes only `reset`",
            full,
        ),
        ParseError.ResetTakesNoProject => say.notTaken(stderr, "-p/--project", "am embed reset", "am embed and am find"),
    }
}

/// The command as the stage lines name it: `am <word>[ -p <project>]`.
fn stageCommand(buf: []u8, word: []const u8, project: ?[]const u8) []const u8 {
    if (project) |p| return std.fmt.bufPrint(buf, "am {s} -p {s}", .{ word, p }) catch word;
    return std.fmt.bufPrint(buf, "am {s}", .{word}) catch word;
}

/// The stage line that ends a run with `outcome`: done, stopped (by a
/// signal) or failed.
fn endStage(stderr: anytype, command: []const u8, dry_run: bool, ran: RunOutcome) void {
    const which: Stage = switch (ran) {
        .handled => .done,
        .error_exit => |code| if (code == ExitCode.interrupted) .stopped else .failed,
    };
    say.stage(stderr, which, command, dry_run);
}

/// Run one command. `stdout` receives results; `stderr` receives messages;
/// `stdin` is read only for the answer `embed reset` asks for.
pub fn run(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    deps: retrieval.Deps,
    policy: Policy,
    stdin: anytype,
    stdout: anytype,
    stderr: anytype,
) !RunOutcome {
    var detail: ParseDetail = .{};
    const command = parseDetailed(argv, &detail) catch |err| {
        const word: []const u8 = if (argv.len > 0 and std.mem.eql(u8, argv[0], "embed")) "embed" else "find";
        writeParseError(stderr, err, detail, word) catch {};
        return .{ .error_exit = ExitCode.validation };
    };

    // Help always works, including when policy switches flow or the model off.
    if (command == .help) {
        try stdout.writeAll(HELP_TEXT);
        return .handled;
    }

    if (!policy.flow_enabled) {
        say.err(stderr, "flow is switched off (policy.flow_enabled)", .{});
        return .{ .error_exit = ExitCode.policy_denied };
    }
    if (!policy.model_enabled) {
        say.err(stderr, "the model is switched off (policy.model_enabled)", .{});
        return .{ .error_exit = ExitCode.model_disabled };
    }

    // Each of these runs in steps: its start and end are marked on stderr.
    var buf: [96]u8 = undefined;
    const stage_command, const dry_run = switch (command) {
        .help => unreachable,
        .embed => |args| .{ stageCommand(&buf, "embed", args.project), args.dry_run },
        .embed_reset => |args| .{ stageCommand(&buf, "embed reset", null), args.dry_run },
        .find => |args| .{ stageCommand(&buf, "find", args.project), args.dry_run },
    };
    say.stage(stderr, .start, stage_command, dry_run);
    const ran = switch (command) {
        .help => unreachable,
        .embed => |args| runEmbed(allocator, deps, args, stdout, stderr),
        .embed_reset => |args| runReset(deps, args, stdin, stdout, stderr),
        .find => |args| runFind(allocator, deps, args, stdout, stderr),
    } catch |err| {
        say.stage(stderr, .failed, stage_command, dry_run);
        return err;
    };
    endStage(stderr, stage_command, dry_run, ran);
    return ran;
}

/// Delete every stored embedding, always after asking.
fn runReset(
    deps: retrieval.Deps,
    args: ResetArgs,
    stdin: anytype,
    stdout: anytype,
    stderr: anytype,
) !RunOutcome {
    const stored = retrieval.storedCount(deps) catch |err| return reportFailure(stderr, err, null);
    if (args.dry_run) {
        try say.dryRun(stdout, "remove embeddings: {d}", .{stored});
        return .handled;
    }
    say.progress(stderr, "embed reset deletes every stored embedding, of every project (stored now: {d})", .{stored});
    say.progress(stderr, "entries are not changed; `am embed` makes the embeddings again", .{});
    switch (prompt.ask(stdin, stderr, "am: delete them?", deps.stop)) {
        .go => {},
        .no => {
            say.err(stderr, "not confirmed; nothing was deleted", .{});
            return .{ .error_exit = ExitCode.validation };
        },
        .stopped => {
            // The question's line is still open.
            stderr.writeAll("\n") catch {};
            say.err(stderr, "stopped; nothing was deleted", .{});
            return .{ .error_exit = ExitCode.interrupted };
        },
    }

    // Recorded once it was confirmed: a declined reset did nothing.
    const log = deps.embed_log;
    const embed_id = log.start(.reset, null, null, null) catch |err| return embedLogFailure(stderr, err);
    if (embed_id) |id| try stdout.print("embed: {d}\n", .{id});
    const removed = retrieval.resetAll(deps) catch |err| {
        endEmbedRun(log, stderr, err, .{}, null);
        return reportFailure(stderr, err, null);
    };
    log.finish(.done, .{ .removed = removed }, null) catch |err| return embedLogFailure(stderr, err);
    try say.result(stdout, "embeddings removed: {d}", .{removed});
    return .handled;
}

fn embedLogFailure(stderr: anytype, err: anyerror) RunOutcome {
    say.err(stderr, "cannot write the embed log: {s}", .{@errorName(err)});
    return .{ .error_exit = ExitCode.data_error };
}

fn totalsOf(summary: *const retrieval.EmbedSummary) view.EmbedTotals {
    return .{
        .embedded = summary.embedded,
        .unchanged = summary.unchanged,
        .removed = summary.removed,
        .truncated = summary.truncated,
    };
}

/// Record that an embed run ended with `err` (stopped by a signal, failed
/// otherwise), with what it had done and why. A log that cannot be written
/// is said on stderr; the run's own failure decides the exit code.
fn endEmbedRun(log: view.EmbedLog, stderr: anytype, err: anyerror, totals: view.EmbedTotals, project: ?[]const u8) void {
    var buf: [FAILURE_TEXT_MAX]u8 = undefined;
    const failure = failureOf(err, project, &buf);
    const end: view.EmbedEnd = if (err == view.Error.Interrupted) .stopped else .failed;
    log.finish(end, totals, failure.text) catch |log_err| {
        say.err(stderr, "cannot write the embed log: {s}", .{@errorName(log_err)});
    };
}

/// The embedding model's id for the embed log; null when it cannot be had
/// (the run then fails, and its row says why).
fn modelIdOf(deps: retrieval.Deps) ?[]const u8 {
    const model = deps.embedder.identity() catch return null;
    return model.model_id;
}

fn printSummary(writer: anytype, summary: *const retrieval.EmbedSummary) !void {
    try writer.print("embedded: {d}  unchanged: {d}  removed: {d}  truncated: {d}\n", .{
        summary.embedded, summary.unchanged, summary.removed, summary.truncated,
    });
}

/// One line per project the run changed, under the summary line.
fn printChanges(writer: anytype, changes: []const retrieval.ProjectChange) !void {
    for (changes) |c| {
        try writer.print("  {s}  embedded: {d}  removed: {d}  truncated: {d}\n", .{
            c.project, c.embedded, c.removed, c.truncated,
        });
    }
}

fn runEmbed(
    allocator: std.mem.Allocator,
    deps: retrieval.Deps,
    args: EmbedArgs,
    stdout: anytype,
    stderr: anytype,
) !RunOutcome {
    if (args.dry_run) {
        const pending = retrieval.pendingIn(allocator, deps, args.project) catch |err| {
            return reportFailure(stderr, err, args.project);
        };
        try say.dryRun(stdout, "embed entries: {d} (new or changed since the last embed)", .{pending});
        return .handled;
    }
    // Every run is recorded from here on, whatever happens to it.
    const log = deps.embed_log;
    const embed_id = log.start(.embed, args.project, null, modelIdOf(deps)) catch |err| return embedLogFailure(stderr, err);
    // The first line: what `am log -y embed --id <id>` shows this run by.
    if (embed_id) |id| try stdout.print("embed: {d}\n", .{id});

    var summary: retrieval.EmbedSummary = .{};
    var changes = std.ArrayList(retrieval.ProjectChange).init(allocator);
    defer {
        for (changes.items) |c| allocator.free(c.project);
        changes.deinit();
    }
    retrieval.embedInto(allocator, deps, args.project, &summary, &changes) catch |err| {
        endEmbedRun(log, stderr, err, totalsOf(&summary), args.project);
        const result = reportFailure(stderr, err, args.project);
        // What was embedded before the stop is saved; say so, and name the
        // entry a failure happened at.
        if (err != view.Error.Interrupted) {
            if (summary.failedGid()) |gid| say.progress(stderr, "stopped at entry {s}", .{gid});
        }
        if (summary.embedded + summary.unchanged + summary.removed > 0) {
            say.progress(stderr, "before stopping: embedded: {d}  unchanged: {d}  removed: {d}  truncated: {d}", .{
                summary.embedded, summary.unchanged, summary.removed, summary.truncated,
            });
            for (changes.items) |c| {
                say.progress(stderr, "  {s}  embedded: {d}  removed: {d}  truncated: {d}", .{
                    c.project, c.embedded, c.removed, c.truncated,
                });
            }
        }
        return result;
    };
    log.finish(.done, totalsOf(&summary), null) catch |err| return embedLogFailure(stderr, err);
    try printSummary(stdout, &summary);
    try printChanges(stdout, changes.items);
    return .handled;
}

fn runFind(
    allocator: std.mem.Allocator,
    deps: retrieval.Deps,
    args: FindArgs,
    stdout: anytype,
    stderr: anytype,
) !RunOutcome {
    if (args.dry_run) return dryRunFind(allocator, deps, args, stdout, stderr);

    // Opened before the search: a file that cannot be written costs no search.
    // Nothing is left behind unless the diagnostics are written in full.
    var report: ?std.fs.AtomicFile = null;
    defer if (report) |*file| file.deinit();
    if (args.diagnostics) |path| {
        report = std.fs.cwd().atomicFile(path, .{}) catch |err| return diagnosticsFailure(stderr, path, err);
    }

    // Every find is recorded from here on, whatever happens to it.
    const log = deps.find_log;
    const pending = retrieval.pendingIn(allocator, deps, args.project);
    const first: view.FindStage = if (pending) |count| (if (count > 0) .embedding else .searching) else |_| .searching;
    const find_id = log.start(args.query, args.project, first) catch |err| return findLogFailure(stderr, err);
    // The first line: what `am log -y find --id <id>` shows this find by.
    if (find_id) |id| try stdout.print("find: {d}\n", .{id});

    if (std.mem.trim(u8, args.query, " \t\r\n").len == 0) {
        return failFind(log, stderr, retrieval.Error.EmptyQuery, args.project);
    }
    const behind = pending catch |err| return failFind(log, stderr, err, args.project);

    // What changed since the last embed is embedded first, so it can be found.
    if (behind > 0) {
        if (behind == 1) {
            say.progress(stderr, "embedding 1 new or changed entry first", .{});
        } else {
            say.progress(stderr, "embedding {d} new or changed entries first", .{behind});
        }
        // The embed is a run of its own in the embed log, linked to this find.
        const embed_log = deps.embed_log;
        _ = embed_log.start(.find, args.project, find_id, modelIdOf(deps)) catch |err| return embedLogFailure(stderr, err);
        var summary: retrieval.EmbedSummary = .{};
        retrieval.embedInto(allocator, deps, args.project, &summary, null) catch |err| {
            endEmbedRun(embed_log, stderr, err, totalsOf(&summary), args.project);
            return failFind(log, stderr, err, args.project);
        };
        embed_log.finish(.done, totalsOf(&summary), null) catch |err| return embedLogFailure(stderr, err);
        log.stage(.searching) catch |err| return findLogFailure(stderr, err);
    }

    var result = retrieval.find(allocator, deps, args.query, args.project) catch |err| {
        return failFind(log, stderr, err, args.project);
    };
    defer result.deinit();

    const learned_now = result.diagnostics.corrections.learned_now;
    if (learned_now == 1) {
        say.progress(stderr, "learned from 1 confirmed correction first", .{});
    } else if (learned_now > 1) {
        say.progress(stderr, "learned from {d} confirmed corrections first", .{learned_now});
    }

    // Recorded before anything is printed: what is printed is what is kept.
    const topics = try foundTopics(result.arena.allocator(), result.hits);
    log.finish(topics) catch |err| return findLogFailure(stderr, err);

    try printHits(stdout, &result, false);
    if (report) |*file| {
        saveDiagnostics(file, args, &result) catch |err| {
            return diagnosticsFailure(stderr, args.diagnostics orelse "", err);
        };
    }

    if (result.embedded == 0) {
        say.warn(stderr, "nothing is embedded: no entry in scope has a topic", .{});
    }
    return .handled;
}

/// `am find -n`: the checks a find makes before it searches, then what it
/// would do. Nothing is embedded, searched, learned or recorded, and no
/// diagnostics file is written.
fn dryRunFind(
    allocator: std.mem.Allocator,
    deps: retrieval.Deps,
    args: FindArgs,
    stdout: anytype,
    stderr: anytype,
) !RunOutcome {
    if (std.mem.trim(u8, args.query, " \t\r\n").len == 0) {
        return reportFailure(stderr, retrieval.Error.EmptyQuery, args.project);
    }
    const pending = retrieval.pendingIn(allocator, deps, args.project) catch |err| {
        return reportFailure(stderr, err, args.project);
    };
    if (pending > 0) {
        try say.dryRun(stdout, "embed entries: {d} (new or changed since the last embed, before searching)", .{pending});
    }
    try say.dryRun(stdout, "search and record find: '{s}'", .{args.query});
    return .handled;
}

/// The hits as the find log keeps them, each with its fingerprint.
fn foundTopics(arena: std.mem.Allocator, hits: []const retrieval.Hit) ![]view.FoundTopic {
    const topics = try arena.alloc(view.FoundTopic, hits.len);
    for (hits, topics) |hit, *topic| {
        topic.* = .{
            .project = hit.project,
            .gid = hit.gid,
            .node = hit.node,
            .path = hit.path,
            .title = hit.title,
            .excerpt = hit.excerpt,
            .fingerprint = retrieval.contentHash(hit.text),
            .final_score = hit.final_score,
            .similarity = hit.similarity,
            .rerank_score = hit.rerank_score,
            .embedder_rank = hit.embedder_rank,
        };
    }
    return topics;
}

/// Report why a find failed, record it in the find log (stopped when a stop
/// signal ended it), and pick the exit code.
fn failFind(log: view.FindLog, stderr: anytype, err: anyerror, project: ?[]const u8) RunOutcome {
    var buf: [FAILURE_TEXT_MAX]u8 = undefined;
    const failure = failureOf(err, project, &buf);
    say.err(stderr, "{s}", .{failure.text});
    const end: view.FindEnd = if (err == view.Error.Interrupted) .stopped else .failed;
    log.fail(end, failure.text) catch |log_err| return findLogFailure(stderr, log_err);
    return .{ .error_exit = failure.exit };
}

fn findLogFailure(stderr: anytype, err: anyerror) RunOutcome {
    say.err(stderr, "cannot write the find log: {s}", .{@errorName(err)});
    return .{ .error_exit = ExitCode.data_error };
}

/// One line per hit, best first: project, the topic's entry path (gid/path),
/// the entry's title; with `scores`, what each model made of it and its
/// final score. A line saying so when there is no hit.
fn printHits(writer: anytype, result: *const retrieval.FindResult, scores: bool) !void {
    if (result.hits.len == 0) return writer.writeAll("(no matches)\n");
    for (result.hits) |hit| {
        try writer.print("{s}  {s}/{s}  {s}", .{ hit.project, hit.gid, hit.path, hit.title });
        if (hit.truncated) try writer.writeAll("  [truncated]");
        if (scores) {
            try writer.print("  [embedder: rank {d} of {d}, similarity {d:.4}; reranker: score {d:.4}; corrections: {d:.4}; final: {d:.4}]", .{
                hit.embedder_rank, result.reranked, hit.similarity, hit.rerank_score, hit.adjustment, hit.final_score,
            });
        }
        try writer.writeAll("\n");
    }
}

/// The header line of the topics table in the diagnostics; one column per
/// name. `weight x similarity`, `reranker score` and `corrections` are the
/// three terms of the final score, which is the column after them.
const TOPICS_HEADER = "final place\treturned\tembedder rank\tsimilarity\tweight x similarity\t" ++
    "reranker score\tcorrections\tfinal score\ttruncated\textra\tproject\tentry path\ttitle\n";

/// The header line of the table of the corrections a search used.
const CORRECTIONS_HEADER = "find\tstring similarity\tweight\ttopics\tstring\n";

/// The header line of the table of what each correction did to each topic.
/// `added` is weight x (boost - penalty).
const ADJUSTMENTS_HEADER = "final place\tfind\tweight\tboost\tpenalty\tadded\n";

/// How a search got to its results, as text in five parts, each under a
/// line that starts with "===":
///   === results      the lines `find` prints, with their scores
///   === run          what was searched for and with what, the counts, what
///                    was done with corrections and the milliseconds each
///                    step took, one `name: value` per line
///   === topics       a tab-separated table under `TOPICS_HEADER`, one line
///                    per topic sent to the reranker, in final order
///   === corrections  a table under `CORRECTIONS_HEADER`, one line per
///                    correction the search used
///   === adjustments  a table under `ADJUSTMENTS_HEADER`, one line for each
///                    topic a correction moved
/// Topics that were not sent to the reranker are not written.
fn writeDiagnostics(writer: anytype, args: FindArgs, result: *const retrieval.FindResult) !void {
    const diagnostics = result.diagnostics;

    try writer.writeAll("=== results\n");
    try printHits(writer, result, true);

    // The string is written as a JSON string, so it stays on one line.
    try writer.writeAll("=== run\nstring: ");
    try std.json.encodeJsonString(args.query, .{}, writer);
    try writer.print("\nproject: {s}\n", .{args.project orelse "(every project)"});
    try writer.print("embedder model: {s}\nembedder weights sha256: {s}\n", .{
        diagnostics.embedder.model_id, diagnostics.embedder.weights_sha256,
    });
    if (diagnostics.reranker) |reranker| {
        try writer.print("reranker model: {s}\nreranker weights sha256: {s}\n", .{
            reranker.model_id, reranker.weights_sha256,
        });
    } else {
        try writer.writeAll("reranker model: (not used: nothing was scored)\n");
    }
    if (diagnostics.query) |query| {
        try writer.print("string tokens: {d}\nstring truncated: {s}\n", .{ query.token_count, yesNo(query.truncated) });
    } else {
        try writer.writeAll("string tokens: (not read: nothing is embedded)\n");
    }
    try writer.print(
        "embeddings in scope: {d}\n" ++
            "entries new or changed since the last embed: {d}\n" ++
            "sent to the reranker: {d}\n" ++
            "sent limit: {d}\n" ++
            "returned: {d}\n" ++
            "returned limit: {d}\n" ++
            "similarity weight: {d}\n" ++
            "final score: reranker score + similarity weight x similarity + corrections\n" ++
            "ms embedding the string: {d}\n" ++
            "ms finding the nearest: {d}\n" ++
            "ms reranking those sent: {d}\n",
        .{
            result.embedded,
            result.pending,
            diagnostics.sent.len,
            retrieval.SENT_TO_RERANKER,
            result.hits.len,
            retrieval.RESULTS,
            retrieval.SIMILARITY_WEIGHT,
            diagnostics.embed_query_ms,
            diagnostics.nearest_ms,
            diagnostics.rerank_ms,
        },
    );
    // What was done with corrections, then the settings they work by.
    try writer.print(
        "ms learning and looking up corrections: {d}\n" ++
            "corrections learned so far: {d}\n" ++
            "corrections learned in this find: {d}\n" ++
            "corrections used: {d}\n" ++
            "extra topics sent: {d}\n" ++
            "extra topics limit: {d}\n" ++
            "correction used from string similarity: {d}\n" ++
            "correction used in full from string similarity: {d}\n" ++
            "correction reaches topics from similarity: {d}\n" ++
            "near copy from similarity: {d}\n" ++
            "correction margin: {d}\n",
        .{
            diagnostics.corrections_ms,
            diagnostics.corrections.stored,
            diagnostics.corrections.learned_now,
            diagnostics.corrections.used.len,
            diagnostics.corrections.extra,
            corrections.EXTRA_TOPICS,
            corrections.QUERY_GATE_FROM,
            corrections.QUERY_GATE_FULL,
            corrections.TOPIC_GATE_FROM,
            corrections.NEAR_COPY,
            corrections.MARGIN,
        },
    );

    try writer.writeAll("=== topics\n" ++ TOPICS_HEADER);
    for (diagnostics.sent, 1..) |topic, place| {
        try writer.print("{d}\t{s}\t{d}\t{d:.6}\t{d:.6}\t{d:.6}\t{d:.6}\t{d:.6}\t{s}\t{s}\t", .{
            place,
            yesNo(place <= result.hits.len),
            topic.embedder_rank,
            topic.similarity,
            retrieval.SIMILARITY_WEIGHT * topic.similarity,
            topic.rerank_score,
            topic.adjustment,
            topic.final_score,
            yesNo(topic.truncated),
            yesNo(topic.extra),
        });
        try writeField(writer, topic.project);
        try writer.writeByte('\t');
        try writeField(writer, topic.gid);
        try writer.writeByte('/');
        try writeField(writer, topic.path);
        try writer.writeByte('\t');
        try writeField(writer, topic.title);
        try writer.writeByte('\n');
    }

    try writer.writeAll("=== corrections\n" ++ CORRECTIONS_HEADER);
    for (diagnostics.corrections.used) |used| {
        try writer.print("{d}\t{d:.6}\t{d:.6}\t{d}\t", .{ used.find_id, used.similarity, used.weight, used.topics });
        // Written as a JSON string, so it stays one field of one line.
        try std.json.encodeJsonString(used.query, .{}, writer);
        try writer.writeByte('\n');
    }

    try writer.writeAll("=== adjustments\n" ++ ADJUSTMENTS_HEADER);
    for (diagnostics.sent, 1..) |topic, place| {
        for (topic.contributions) |part| {
            try writer.print("{d}\t{d}\t{d:.6}\t{d:.6}\t{d:.6}\t{d:.6}\n", .{
                place, part.find_id, part.weight, part.boost, part.penalty, part.added,
            });
        }
    }
}

fn yesNo(value: bool) []const u8 {
    return if (value) "yes" else "no";
}

/// `text` with every tab and line break written as a space, so that it stays
/// one field of one line of the table.
fn writeField(writer: anytype, text: []const u8) !void {
    for (text) |byte| {
        try writer.writeByte(switch (byte) {
            '\t', '\n', '\r' => ' ',
            else => byte,
        });
    }
}

/// Write the diagnostics into `file` and put it in place of what was there.
fn saveDiagnostics(file: *std.fs.AtomicFile, args: FindArgs, result: *const retrieval.FindResult) !void {
    var buffered = std.io.bufferedWriter(file.file.writer());
    try writeDiagnostics(buffered.writer(), args, result);
    try buffered.flush();
    try file.finish();
}

fn diagnosticsFailure(stderr: anytype, path: []const u8, err: anyerror) RunOutcome {
    say.err(stderr, "cannot write the diagnostics to '{s}': {s}", .{ path, @errorName(err) });
    return .{ .error_exit = ExitCode.data_error };
}

/// Print why a command failed and pick its exit code. Never reports success.
fn reportFailure(stderr: anytype, err: anyerror, project: ?[]const u8) RunOutcome {
    var buf: [FAILURE_TEXT_MAX]u8 = undefined;
    const failure = failureOf(err, project, &buf);
    say.err(stderr, "{s}", .{failure.text});
    return .{ .error_exit = failure.exit };
}

/// Room for a failure text that names a project.
const FAILURE_TEXT_MAX = 256;

const Failure = struct {
    /// Why, without the "am: " in front; may point into the buffer.
    text: []const u8,
    exit: u8,
};

/// Why a command failed, in words, and its exit code: what stderr says and
/// what the find log keeps.
fn failureOf(err: anyerror, project: ?[]const u8, buf: []u8) Failure {
    return switch (err) {
        retrieval.Error.ProjectNotFound => .{
            .text = std.fmt.bufPrint(buf, "project '{s}' not found", .{project orelse ""}) catch "project not found",
            .exit = ExitCode.not_found,
        },
        retrieval.Error.EmptyQuery => .{ .text = "the search string is empty", .exit = ExitCode.validation },
        view.Error.InvalidRequest => .{ .text = "the model cannot read the text (it is not valid UTF-8)", .exit = ExitCode.validation },
        view.Error.InputTooLarge => .{ .text = "the text is longer than the model reads", .exit = ExitCode.validation },
        view.Error.ModelDisabled => .{ .text = "the model is switched off (policy.model_enabled)", .exit = ExitCode.model_disabled },
        view.Error.BackendUnavailable => .{
            .text = "the embedding and reranking models are not part of this build",
            .exit = ExitCode.model_disabled,
        },
        view.Error.PackageMissing => .{
            .text = "a model package is missing; `am upaupa` shows where the embedder and reranker folders are expected",
            .exit = ExitCode.model_disabled,
        },
        view.Error.PackageInvalid => .{
            .text = "a model package is damaged or not of the kind expected; `am upaupa` shows the embedder and reranker folders",
            .exit = ExitCode.model_disabled,
        },
        view.Error.StoreUnavailable => .{
            .text = "the entry database or the embedding store is not open",
            .exit = ExitCode.data_error,
        },
        view.Error.Interrupted => .{ .text = "stopped", .exit = ExitCode.interrupted },
        else => .{
            .text = std.fmt.bufPrint(buf, "failed ({s})", .{@errorName(err)}) catch "failed",
            .exit = ExitCode.data_error,
        },
    };
}

// ============================================================================
// Tests (fixtures only)
// ============================================================================

const fixture = @import("retrieval_fixture.zig");
const testing = std.testing;

fn expectParseError(expected: ParseError, argv: []const []const u8) !void {
    try testing.expectError(expected, parse(argv));
}

test "parse embed with and without a project" {
    const bare = try parse(&.{"embed"});
    try testing.expect(bare.embed.project == null);

    const eq = try parse(&.{ "embed", "--project=docs" });
    try testing.expectEqualStrings("docs", eq.embed.project.?);

    const spaced = try parse(&.{ "embed", "--project", "docs" });
    try testing.expectEqualStrings("docs", spaced.embed.project.?);

    const short = try parse(&.{ "embed", "-p", "docs" });
    try testing.expectEqualStrings("docs", short.embed.project.?);
    const find_short = try parse(&.{ "find", "x", "-p", "docs" });
    try testing.expectEqualStrings("docs", find_short.find.project.?);
    try expectParseError(ParseError.MissingValue, &.{ "find", "x", "-p" });
}

test "parse embed reset, with and without -n; it has no -f" {
    const asking = try parse(&.{ "embed", "reset" });
    try testing.expect(!asking.embed_reset.dry_run);

    try testing.expect((try parse(&.{ "embed", "reset", "-n" })).embed_reset.dry_run);
    try testing.expect((try parse(&.{ "embed", "--dry-run" })).embed.dry_run);
    try testing.expect(!(try parse(&.{"embed"})).embed.dry_run);

    // Reset always asks: there is no option to skip the question.
    try expectParseError(ParseError.UnknownOption, &.{ "embed", "reset", "-f" });
    try expectParseError(ParseError.UnknownOption, &.{ "embed", "reset", "--force" });
    try expectParseError(ParseError.UnknownOption, &.{ "embed", "-f" });
    try expectParseError(ParseError.ResetTakesNoProject, &.{ "embed", "reset", "--project=docs" });
    try expectParseError(ParseError.TooManyArguments, &.{ "embed", "reset", "reset" });
    // `reset` belongs to embed only; find takes -n too.
    try expectParseError(ParseError.UnknownOption, &.{ "find", "x", "-f" });
    try testing.expect((try parse(&.{ "find", "x", "-n" })).find.dry_run);
    try testing.expect(!(try parse(&.{ "find", "x" })).find.dry_run);
    const query = try parse(&.{ "find", "reset" });
    try testing.expectEqualStrings("reset", query.find.query);
    try testing.expect((try parse(&.{ "embed", "reset", "--help" })) == .help);
}

test "parse find needs only the string" {
    const cmd = try parse(&.{ "find", "bake bread" });
    try testing.expectEqualStrings("bake bread", cmd.find.query);
    try testing.expect(cmd.find.project == null);
    try testing.expect(cmd.find.diagnostics == null);
}

test "parse find --diagnostics takes a file name" {
    const eq = try parse(&.{ "find", "x", "--diagnostics=out.txt" });
    try testing.expectEqualStrings("out.txt", eq.find.diagnostics.?);

    const spaced = try parse(&.{ "find", "--diagnostics", "dir/out.txt", "x" });
    try testing.expectEqualStrings("dir/out.txt", spaced.find.diagnostics.?);
    try testing.expectEqualStrings("x", spaced.find.query);

    try expectParseError(ParseError.MissingValue, &.{ "find", "x", "--diagnostics=" });
    try expectParseError(ParseError.MissingValue, &.{ "find", "x", "--diagnostics" });
    try testing.expectEqualStrings("d.txt", (try parse(&.{ "find", "x", "-dg", "d.txt" })).find.diagnostics.?);
    try expectParseError(ParseError.MissingValue, &.{ "find", "x", "-dg" });
    // It belongs to find only.
    try expectParseError(ParseError.UnknownOption, &.{ "embed", "--diagnostics=out.txt" });
}

test "parse find with every option, in any order" {
    const cmd = try parse(&.{ "find", "-dg", "d.txt", "bake bread", "--project", "docs", "-n" });
    try testing.expectEqualStrings("bake bread", cmd.find.query);
    try testing.expectEqualStrings("docs", cmd.find.project.?);
    try testing.expectEqualStrings("d.txt", cmd.find.diagnostics.?);
    try testing.expect(cmd.find.dry_run);

    const eq = try parse(&.{ "find", "bake bread", "--project=docs" });
    try testing.expectEqualStrings("docs", eq.find.project.?);

    // -ps is gone: -dg writes every score.
    try expectParseError(ParseError.UnknownOption, &.{ "find", "-ps", "x" });
    try expectParseError(ParseError.UnknownOption, &.{ "find", "x", "--print-scores" });
}

test "parse find: after -- the string may start with '-'" {
    const cmd = try parse(&.{ "find", "-p", "docs", "--", "-dg" });
    try testing.expectEqualStrings("-dg", cmd.find.query);
    try testing.expect(cmd.find.diagnostics == null);
    try testing.expectEqualStrings("docs", cmd.find.project.?);
    try expectParseError(ParseError.UnknownOption, &.{ "find", "-x" });
    try expectParseError(ParseError.TooManyArguments, &.{ "embed", "--", "reset" });
}

test "find has no option for the number of results" {
    try expectParseError(ParseError.UnknownOption, &.{ "find", "x", "--results=3" });
    try expectParseError(ParseError.UnknownOption, &.{ "find", "x", "--results", "3" });
    try expectParseError(ParseError.UnknownOption, &.{ "find", "--results=3", "x" });
}

test "parse accepts nothing beyond the agreed arguments" {
    try expectParseError(ParseError.UnknownOption, &.{ "embed", "--watch" });
    try expectParseError(ParseError.UnknownOption, &.{ "embed", "--results=3" });
    try expectParseError(ParseError.UnknownOption, &.{ "embed", "-dg", "x" });
    try expectParseError(ParseError.UnknownOption, &.{ "find", "x", "--dry-run=yes" });
    try expectParseError(ParseError.TooManyArguments, &.{ "embed", "stray" });
    try expectParseError(ParseError.UnknownOption, &.{ "find", "x", "--rerank=9" });
    try expectParseError(ParseError.UnknownOption, &.{ "find", "x", "--format=json" });
    try expectParseError(ParseError.TooManyArguments, &.{ "find", "one", "two" });
    try expectParseError(ParseError.MissingQuery, &.{"find"});
    try expectParseError(ParseError.MissingValue, &.{ "find", "x", "--project" });
    try expectParseError(ParseError.MissingValue, &.{ "find", "x", "--project=" });
}

test "parse refuses an option given twice, and names it" {
    try expectParseError(ParseError.RepeatedOption, &.{ "find", "x", "-p", "a", "--project=b" });
    try expectParseError(ParseError.RepeatedOption, &.{ "find", "x", "-n", "--dry-run" });
    try expectParseError(ParseError.RepeatedOption, &.{ "find", "x", "-dg", "a", "-dg", "b" });
    try expectParseError(ParseError.RepeatedOption, &.{ "embed", "reset", "-n", "-n" });
    try expectParseError(ParseError.RepeatedOption, &.{ "embed", "-p", "a", "-p", "a" });

    var detail: ParseDetail = .{};
    try testing.expectError(ParseError.RepeatedOption, parseDetailed(&.{ "find", "x", "-p", "a", "-p", "b" }, &detail));
    try testing.expectEqualStrings("-p/--project", detail.option);
    detail = .{};
    try testing.expectError(ParseError.MissingValue, parseDetailed(&.{ "find", "x", "-dg" }, &detail));
    try testing.expectEqualStrings("-dg/--diagnostics", detail.option);
    detail = .{};
    try testing.expectError(ParseError.UnknownOption, parseDetailed(&.{ "find", "x", "-zz" }, &detail));
    try testing.expectEqualStrings("-zz", detail.word);

    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try writeParseError(fbs.writer(), ParseError.MissingValue, .{ .option = "-p/--project" }, "find");
    try testing.expectEqualStrings("am: error: -p/--project needs a project name\n", fbs.getWritten());
}

test "parse knows only embed, find and help" {
    try expectParseError(ParseError.MissingCommand, &.{});
    try expectParseError(ParseError.UnknownCommand, &.{"search"});
    try expectParseError(ParseError.UnknownCommand, &.{"--limit=3"});
    try testing.expect((try parse(&.{"--help"})) == .help);
    try testing.expect((try parse(&.{"-h"})) == .help);
    try testing.expect((try parse(&.{"help"})) == .help);
    try testing.expect((try parse(&.{ "embed", "--help" })) == .help);
}

test "help needs no entry data; real commands do" {
    try testing.expect(!needsEntryData(&.{"--help"}));
    try testing.expect(!needsEntryData(&.{ "find", "--help" }));
    try testing.expect(!needsEntryData(&.{"find"}));
    try testing.expect(!needsEntryData(&.{}));
    try testing.expect(needsEntryData(&.{"embed"}));
    try testing.expect(needsEntryData(&.{ "embed", "reset" }));
    try testing.expect(needsEntryData(&.{ "find", "x" }));
}

const Capture = struct {
    out: std.ArrayList(u8),
    err: std.ArrayList(u8),

    fn init() Capture {
        return .{
            .out = std.ArrayList(u8).init(testing.allocator),
            .err = std.ArrayList(u8).init(testing.allocator),
        };
    }

    fn deinit(self: *Capture) void {
        self.out.deinit();
        self.err.deinit();
    }
};

fn runCaptured(
    capture: *Capture,
    argv: []const []const u8,
    deps: retrieval.Deps,
    policy: Policy,
) !RunOutcome {
    return runAnswering(capture, argv, deps, policy, "");
}

/// `runCaptured` with `typed` as what is waiting on stdin.
fn runAnswering(
    capture: *Capture,
    argv: []const []const u8,
    deps: retrieval.Deps,
    policy: Policy,
    typed: []const u8,
) !RunOutcome {
    var input = std.io.fixedBufferStream(typed);
    return run(testing.allocator, argv, deps, policy, input.reader(), capture.out.writer(), capture.err.writer());
}

const allowed = Policy{};

test "embed prints a summary line, then one line per project it changed" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    const notes = try world.addProject("notes");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");
    try world.addEntry(notes, "g00000002", "fix: bicycle chain", "note:\n\t[oil]");

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{"embed"}, world.deps(), allowed);
    try testing.expect(result == .handled);
    try testing.expectEqualStrings(
        "embed: 1\n" ++
            "embedded: 2  unchanged: 0  removed: 0  truncated: 0\n" ++
            "  docs  embedded: 1  removed: 0  truncated: 0\n" ++
            "  notes  embedded: 1  removed: 0  truncated: 0\n",
        capture.out.items,
    );
    try testing.expectEqualStrings("am: == start: am embed\nam: == done: am embed\n", capture.err.items);

    // Only notes changes: only notes is listed.
    try world.setBody("g00000002", "note:\n\t[oil and clean]");
    var again = Capture.init();
    defer again.deinit();
    _ = try runCaptured(&again, &.{"embed"}, world.deps(), allowed);
    try testing.expectEqualStrings(
        "embed: 2\n" ++
            "embedded: 1  unchanged: 1  removed: 0  truncated: 0\n" ++
            "  notes  embedded: 1  removed: 0  truncated: 0\n",
        again.out.items,
    );
}

/// A world with two embedded entries, for the reset tests.
fn embeddedWorld(world: *fixture.World) !void {
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain and check the links]");
    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);
}

test "embed reset asks g/n first and deletes only on g" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runAnswering(&capture, &.{ "embed", "reset" }, world.deps(), allowed, "g\n");
    try testing.expect(result == .handled);
    try testing.expectEqualStrings("embed: 1\nembeddings removed: 2\n", capture.out.items);
    try testing.expect(std.mem.startsWith(u8, capture.err.items, "am: == start: am embed reset\n"));
    try testing.expect(std.mem.endsWith(u8, capture.err.items, "am: == done: am embed reset\n"));
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "(stored now: 2)") != null);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: delete them? g/n: ") != null);
    try testing.expectEqual(@as(u64, 0), try retrieval.storedCount(world.deps()));
}

test "embed reset deletes nothing when the answer is not g" {
    // Anything but g declines, including no answer at all.
    const answers = [_][]const u8{ "", "\n", "n\n", "yes\n", "go\n", "g please\n", "x" ** 200 ++ "\n" };
    for (answers) |typed| {
        var world = fixture.World.init(testing.allocator);
        defer world.deinit();
        try embeddedWorld(&world);

        var capture = Capture.init();
        defer capture.deinit();
        const result = try runAnswering(&capture, &.{ "embed", "reset" }, world.deps(), allowed, typed);
        try testing.expectEqual(ExitCode.validation, result.error_exit);
        try testing.expectEqualStrings("", capture.out.items);
        try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: error: not confirmed; nothing was deleted\n") != null);
        try testing.expect(std.mem.endsWith(u8, capture.err.items, "am: == failed: am embed reset\n"));
        try testing.expectEqual(@as(u64, 2), try retrieval.storedCount(world.deps()));
    }
}

test "embed reset accepts g with surrounding spaces and a CR" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runAnswering(&capture, &.{ "embed", "reset" }, world.deps(), allowed, "  g \r\n");
    try testing.expect(result == .handled);
    try testing.expectEqualStrings("embed: 1\nembeddings removed: 2\n", capture.out.items);
}

test "embed reset has no -f, and asks even when nothing is stored" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var capture = Capture.init();
    defer capture.deinit();
    const forced = try runAnswering(&capture, &.{ "embed", "reset", "-f" }, world.deps(), allowed, "g\n");
    try testing.expectEqual(ExitCode.validation, forced.error_exit);
    try testing.expectEqualStrings("", capture.out.items);
    try testing.expectEqual(@as(u64, 2), try retrieval.storedCount(world.deps()));

    _ = try retrieval.resetAll(world.deps());
    var again = Capture.init();
    defer again.deinit();
    const empty = try runAnswering(&again, &.{ "embed", "reset" }, world.deps(), allowed, "g\n");
    try testing.expect(empty == .handled);
    try testing.expect(std.mem.indexOf(u8, again.err.items, "(stored now: 0)") != null);
    try testing.expectEqualStrings("embed: 1\nembeddings removed: 0\n", again.out.items);
}

test "embed reset -n says how many would go and deletes nothing, without asking" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var capture = Capture.init();
    defer capture.deinit();
    const argv = [_][]const u8{ "embed", "reset", "--dry-run" };
    const result = try runAnswering(&capture, &argv, world.deps(), allowed, "g\n");
    try testing.expect(result == .handled);
    try testing.expectEqualStrings("dry run: would remove embeddings: 2\n", capture.out.items);
    try testing.expectEqualStrings(
        "am: == start: am embed reset (dry run)\nam: == done: am embed reset (dry run)\n",
        capture.err.items,
    );
    try testing.expectEqual(@as(u64, 2), try retrieval.storedCount(world.deps()));
}

test "embed -n counts what would be embedded and embeds nothing" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "embed", "-n" }, world.deps(), allowed);
    try testing.expect(result == .handled);
    try testing.expectEqualStrings("dry run: would embed entries: 1 (new or changed since the last embed)\n", capture.out.items);
    try testing.expectEqualStrings("am: == start: am embed (dry run)\nam: == done: am embed (dry run)\n", capture.err.items);
    try testing.expectEqual(@as(u64, 0), try retrieval.storedCount(world.deps()));
}

test "a stop signal while embed reset waits for the answer deletes nothing, exit 130" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var stop = std.atomic.Value(bool).init(true);
    var deps = world.deps();
    deps.stop = &stop;

    var capture = Capture.init();
    defer capture.deinit();
    // Even with g typed: the stop wins.
    const result = try runAnswering(&capture, &.{ "embed", "reset" }, deps, allowed, "g\n");
    try testing.expectEqual(ExitCode.interrupted, result.error_exit);
    try testing.expectEqualStrings("", capture.out.items);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: error: stopped; nothing was deleted\n") != null);
    try testing.expect(std.mem.endsWith(u8, capture.err.items, "am: == stopped: am embed reset\n"));
    try testing.expectEqual(@as(u64, 2), try retrieval.storedCount(world.deps()));
}

test "find prints project, entry path and title, best match first" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water yeast salt]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain and check the links]");
    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bicycle chain" }, world.deps(), allowed);
    try testing.expect(result == .handled);
    // The find's id first; then both embedded topics (fewer than 7 exist),
    // the match first.
    try testing.expectEqualStrings(
        "find: 1\n" ++
            "docs  g00000002/note:  fix: bicycle chain\n" ++
            "docs  g00000001/note:  how to bake bread\n",
        capture.out.items,
    );
    try testing.expectEqualStrings("am: == start: am find\nam: == done: am find\n", capture.err.items);
}

test "find prints 7 lines when more topics are embedded" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    var gid_buf: [16]u8 = undefined;
    var n: usize = 1;
    while (n <= 12) : (n += 1) {
        const gid = try std.fmt.bufPrint(&gid_buf, "g{d:0>8}", .{n});
        try world.addEntry(docs, gid, "how to bake bread", "note:\n\t[flour water yeast salt]");
    }
    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread flour" }, world.deps(), allowed);
    try testing.expect(result == .handled);
    // The id line and 7 results.
    try testing.expectEqual(@as(usize, 8), std.mem.count(u8, capture.out.items, "\n"));
}

test "find prints the entry path of the topic that matched" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(
        docs,
        "g00000001",
        "bike chain",
        "cause:\n\t[The chain is stretched.]\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]\nfix:\n\t[Replace both.]",
    );
    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "worn teeth cassette" }, world.deps(), allowed);
    try testing.expect(result == .handled);
    // The entry's three topics are three lines after the id; the one that
    // matched is first.
    try testing.expect(std.mem.startsWith(u8, capture.out.items, "find: 1\ndocs  g00000001/cause:/|see|/cassette:  bike chain\n"));
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, capture.out.items, "\n"));

    // The summary of embed counts topics, not entries.
    var embed = Capture.init();
    defer embed.deinit();
    _ = try runCaptured(&embed, &.{"embed"}, world.deps(), allowed);
    try testing.expectEqualStrings("embed: 1\nembedded: 0  unchanged: 3  removed: 0  truncated: 0\n", embed.out.items);
}

test "the diagnostics results carry both models' scores and the final score" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "fix: bicycle chain", "note:\n\t[oil the chain and check the links]");
    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);

    var result = try retrieval.find(testing.allocator, world.deps(), "bicycle chain", null);
    defer result.deinit();
    var text = std.ArrayList(u8).init(testing.allocator);
    defer text.deinit();
    try writeDiagnostics(text.writer(), .{ .query = "bicycle chain" }, &result);
    const results = partOf(text.items, "=== results\n");
    // One entry: it is rank 1 of the 1 sent. The toy reranker scores it 2
    // (both words of the string are in it).
    try testing.expect(std.mem.startsWith(u8, results, "docs  g00000001/note:  fix: bicycle chain  [embedder: rank 1 of 1, similarity "));
    // No correction is in use; the final score is 2 plus 30 times the
    // similarity, so it is above 2.
    try testing.expect(std.mem.indexOf(u8, results, "; reranker: score 2.0000; corrections: 0.0000; final: ") != null);
    try testing.expect(std.mem.indexOf(u8, results, "; final: 2.0000]") == null);
}

/// What follows the line `heading` in `text`, up to the next "===" line or
/// the end.
fn partOf(text: []const u8, heading: []const u8) []const u8 {
    const start = (std.mem.indexOf(u8, text, heading) orelse return "") + heading.len;
    const len = std.mem.indexOf(u8, text[start..], "\n===") orelse return text[start..];
    return text[start .. start + len + 1];
}

test "the diagnostics are the results, the run and a table of the topics sent" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var result = try retrieval.find(testing.allocator, world.deps(), "bicycle chain", "docs");
    defer result.deinit();
    var text = std.ArrayList(u8).init(testing.allocator);
    defer text.deinit();
    try writeDiagnostics(text.writer(), .{ .query = "bicycle chain", .project = "docs" }, &result);

    // The lines find prints, with their scores.
    try testing.expect(std.mem.startsWith(u8, text.items, "=== results\n"));
    var printed = std.ArrayList(u8).init(testing.allocator);
    defer printed.deinit();
    try printHits(printed.writer(), &result, true);
    try testing.expectEqualStrings(printed.items, partOf(text.items, "=== results\n"));
    try testing.expect(std.mem.startsWith(u8, printed.items, "docs  g00000002/note:  fix: bicycle chain  [embedder: rank 1 of 2, "));

    // Everything of the run but the times, which differ from run to run.
    const run_part = partOf(text.items, "=== run\n");
    try testing.expect(std.mem.startsWith(
        u8,
        run_part,
        "string: \"bicycle chain\"\n" ++
            "project: docs\n" ++
            "embedder model: fixture-embedder\n" ++
            "embedder weights sha256: fixture\n" ++
            "reranker model: fixture-reranker\n" ++
            "reranker weights sha256: fixture\n" ++
            "string tokens: 2\n" ++
            "string truncated: no\n" ++
            "embeddings in scope: 2\n" ++
            "entries new or changed since the last embed: 0\n" ++
            "sent to the reranker: 2\n" ++
            "sent limit: 43\n" ++
            "returned: 2\n" ++
            "returned limit: 7\n" ++
            "similarity weight: 30\n" ++
            "final score: reranker score + similarity weight x similarity + corrections\n" ++
            "ms embedding the string: ",
    ));
    try testing.expect(std.mem.indexOf(u8, run_part, "\nms finding the nearest: ") != null);
    try testing.expect(std.mem.indexOf(u8, run_part, "\nms reranking those sent: ") != null);
    // Nothing was corrected: no correction is learned, used or adds a topic.
    try testing.expect(std.mem.indexOf(u8, run_part, "\nms learning and looking up corrections: ") != null);
    try testing.expect(std.mem.endsWith(
        u8,
        run_part,
        "\ncorrections learned so far: 0\n" ++
            "corrections learned in this find: 0\n" ++
            "corrections used: 0\n" ++
            "extra topics sent: 0\n" ++
            "extra topics limit: 7\n" ++
            "correction used from string similarity: 0.8\n" ++
            "correction used in full from string similarity: 0.9\n" ++
            "correction reaches topics from similarity: 0.9\n" ++
            "near copy from similarity: 0.985\n" ++
            "correction margin: 1\n",
    ));
    try testing.expectEqualStrings(CORRECTIONS_HEADER, partOf(text.items, "=== corrections\n"));
    try testing.expectEqualStrings(ADJUSTMENTS_HEADER, partOf(text.items, "=== adjustments\n"));

    // The header, then one line per topic sent, the best first.
    var rows = std.mem.splitScalar(u8, std.mem.trimRight(u8, partOf(text.items, "=== topics\n"), "\n"), '\n');
    try testing.expectEqualStrings(std.mem.trimRight(u8, TOPICS_HEADER, "\n"), rows.next().?);
    const first = rows.next().?;
    try testing.expect(std.mem.startsWith(u8, first, "1\tyes\t1\t"));
    try testing.expect(std.mem.endsWith(u8, first, "\tno\tdocs\tg00000002/note:\tfix: bicycle chain"));
    // The steps of the equation are columns: 30 times the similarity, the
    // reranker score (2: both words of the string are in the text), what
    // corrections add (nothing here), their sum.
    var fields = std.mem.splitScalar(u8, first, '\t');
    _ = fields.next(); // final place
    _ = fields.next(); // returned
    _ = fields.next(); // embedder rank
    const similarity = try std.fmt.parseFloat(f32, fields.next().?);
    const weighted = try std.fmt.parseFloat(f32, fields.next().?);
    const reranker_score = try std.fmt.parseFloat(f32, fields.next().?);
    const added = try std.fmt.parseFloat(f32, fields.next().?);
    const final_score = try std.fmt.parseFloat(f32, fields.next().?);
    try testing.expectApproxEqAbs(30.0 * similarity, weighted, 0.0001);
    try testing.expectEqual(@as(f32, 2), reranker_score);
    try testing.expectEqual(@as(f32, 0), added);
    try testing.expectApproxEqAbs(weighted + reranker_score + added, final_score, 0.0001);

    const second = rows.next().?;
    try testing.expect(std.mem.startsWith(u8, second, "2\tyes\t2\t"));
    try testing.expect(std.mem.endsWith(u8, second, "\tno\tdocs\tg00000001/note:\thow to bake bread"));
    try testing.expect(rows.next() == null);
}

test "the diagnostics table has the topics sent and no other, and marks those returned" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    // 45 topics with the same text: every score is the same, so both the
    // embedder rank and the final place follow the gid.
    var gid_buf: [16]u8 = undefined;
    var n: usize = 1;
    while (n <= 45) : (n += 1) {
        const gid = try std.fmt.bufPrint(&gid_buf, "g{d:0>8}", .{n});
        try world.addEntry(docs, gid, "how to bake bread", "note:\n\t[flour water yeast salt]");
    }
    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);

    var result = try retrieval.find(testing.allocator, world.deps(), "bread flour", null);
    defer result.deinit();
    var text = std.ArrayList(u8).init(testing.allocator);
    defer text.deinit();
    try writeDiagnostics(text.writer(), .{ .query = "bread flour" }, &result);

    const run_part = partOf(text.items, "=== run\n");
    try testing.expect(std.mem.indexOf(u8, run_part, "\nproject: (every project)\n") != null);
    try testing.expect(std.mem.indexOf(u8, run_part, "\nembeddings in scope: 45\n") != null);
    try testing.expect(std.mem.indexOf(u8, run_part, "\nsent to the reranker: 43\n") != null);
    try testing.expect(std.mem.indexOf(u8, run_part, "\nreturned: 7\n") != null);

    var rows = std.mem.splitScalar(u8, std.mem.trimRight(u8, partOf(text.items, "=== topics\n"), "\n"), '\n');
    _ = rows.next(); // the header
    var place: usize = 1;
    while (rows.next()) |row| : (place += 1) {
        var expected_buf: [64]u8 = undefined;
        const returned = if (place <= 7) "yes" else "no";
        const expected = try std.fmt.bufPrint(&expected_buf, "{d}\t{s}\t{d}\t", .{ place, returned, place });
        try testing.expect(std.mem.startsWith(u8, row, expected));
    }
    // 43 lines: the two topics that were not sent are not written.
    try testing.expectEqual(@as(usize, 44), place);
}

test "the diagnostics of a search with nothing embedded say what was not done" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");

    var result = try retrieval.find(testing.allocator, world.deps(), "line one\nline two", null);
    defer result.deinit();
    var text = std.ArrayList(u8).init(testing.allocator);
    defer text.deinit();
    try writeDiagnostics(text.writer(), .{ .query = "line one\nline two" }, &result);

    try testing.expectEqualStrings("(no matches)\n", partOf(text.items, "=== results\n"));
    const run_part = partOf(text.items, "=== run\n");
    // A line break in the string does not break the line it is written on.
    try testing.expect(std.mem.startsWith(u8, run_part, "string: \"line one\\nline two\"\nproject: "));
    try testing.expect(std.mem.indexOf(u8, run_part, "\nreranker model: (not used: nothing was scored)\n") != null);
    try testing.expect(std.mem.indexOf(u8, run_part, "\nstring tokens: (not read: nothing is embedded)\n") != null);
    try testing.expect(std.mem.indexOf(u8, run_part, "\nembeddings in scope: 0\n") != null);
    try testing.expect(std.mem.indexOf(u8, run_part, "\nentries new or changed since the last embed: 1\n") != null);
    try testing.expectEqualStrings(TOPICS_HEADER, partOf(text.items, "=== topics\n"));
}

test "a tab or line break inside a field of the diagnostics table is written as a space" {
    var text = std.ArrayList(u8).init(testing.allocator);
    defer text.deinit();
    try writeField(text.writer(), "a\tb\nc\rd e");
    try testing.expectEqualStrings("a b c d e", text.items);
}

/// `--diagnostics=<dir>/<name>`, for a file in a test's own directory. The
/// caller frees it.
fn diagnosticsOption(dir: std.fs.Dir, name: []const u8) ![]u8 {
    const dir_path = try dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(dir_path);
    return std.fmt.allocPrint(testing.allocator, "--diagnostics={s}/{s}", .{ dir_path, name });
}

test "find --diagnostics prints what find prints and writes the file" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const option = try diagnosticsOption(tmp.dir, "diagnostics.txt");
    defer testing.allocator.free(option);

    var plain = Capture.init();
    defer plain.deinit();
    _ = try runCaptured(&plain, &.{ "find", "bicycle chain" }, world.deps(), allowed);

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bicycle chain", option }, world.deps(), allowed);
    try testing.expect(result == .handled);
    // The same lines; only the id differs (finds 1 and 2).
    try testing.expect(std.mem.startsWith(u8, plain.out.items, "find: 1\n"));
    try testing.expect(std.mem.startsWith(u8, capture.out.items, "find: 2\n"));
    try testing.expectEqualStrings(plain.out.items["find: 1\n".len..], capture.out.items["find: 2\n".len..]);
    try testing.expectEqualStrings("am: == start: am find\nam: == done: am find\n", capture.err.items);

    const written = try tmp.dir.readFileAlloc(testing.allocator, "diagnostics.txt", 1 << 20);
    defer testing.allocator.free(written);
    try testing.expect(std.mem.startsWith(u8, written, "=== results\ndocs  g00000002/note:  fix: bicycle chain  [embedder: rank 1 of 2, "));
    try testing.expect(std.mem.indexOf(u8, written, "\n=== run\nstring: \"bicycle chain\"\nproject: (every project)\n") != null);
    try testing.expect(std.mem.indexOf(u8, written, "\n=== topics\n" ++ TOPICS_HEADER ++ "1\tyes\t1\t") != null);

    // A second search replaces the file; it does not add to it.
    var again = Capture.init();
    defer again.deinit();
    _ = try runCaptured(&again, &.{ "find", "bake bread", option }, world.deps(), allowed);
    const replaced = try tmp.dir.readFileAlloc(testing.allocator, "diagnostics.txt", 1 << 20);
    defer testing.allocator.free(replaced);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, replaced, "=== results\n"));
    try testing.expect(std.mem.indexOf(u8, replaced, "\nstring: \"bake bread\"\n") != null);
}

test "find --diagnostics to a file that cannot be written searches nothing, exit 3" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var capture = Capture.init();
    defer capture.deinit();
    const argv = [_][]const u8{ "find", "bicycle chain", "--diagnostics=/nonexistent-am-dir/diagnostics.txt" };
    const result = try runCaptured(&capture, &argv, world.deps(), allowed);
    try testing.expectEqual(ExitCode.data_error, result.error_exit);
    try testing.expectEqualStrings("", capture.out.items);
    try testing.expect(std.mem.indexOf(
        u8,
        capture.err.items,
        "am: error: cannot write the diagnostics to '/nonexistent-am-dir/diagnostics.txt'",
    ) != null);
    try testing.expect(std.mem.endsWith(u8, capture.err.items, "am: == failed: am find\n"));
}

test "a find that fails leaves no diagnostics file" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    try embeddedWorld(&world);

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const option = try diagnosticsOption(tmp.dir, "diagnostics.txt");
    defer testing.allocator.free(option);

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread", "--project=nope", option }, world.deps(), allowed);
    try testing.expectEqual(ExitCode.not_found, result.error_exit);
    // Neither the file nor the temporary one it is written through.
    var left = tmp.dir.iterate();
    try testing.expect((try left.next()) == null);
}

test "find embeds what is new or changed first, says so, then finds it" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread" }, world.deps(), allowed);
    try testing.expect(result == .handled);
    try testing.expectEqualStrings("find: 1\ndocs  g00000001/note:  how to bake bread\n", capture.out.items);
    try testing.expectEqualStrings(
        "am: == start: am find\nam: embedding 1 new or changed entry first\nam: == done: am find\n",
        capture.err.items,
    );
    try testing.expectEqual(@as(u64, 1), world.entry_embeds);
    // The log saw it embed, then search.
    const logged = world.logged.?;
    try testing.expectEqualSlices(view.FindStage, &.{ .embedding, .searching }, logged.stages.items);

    // Nothing changed since: the next find only searches.
    var again = Capture.init();
    defer again.deinit();
    _ = try runCaptured(&again, &.{ "find", "bread" }, world.deps(), allowed);
    try testing.expectEqualStrings("am: == start: am find\nam: == done: am find\n", again.err.items);
    try testing.expectEqual(@as(u64, 1), world.entry_embeds);
    try testing.expectEqualSlices(view.FindStage, &.{.searching}, world.logged.?.stages.items);

    // Two changed entries are counted as such.
    try world.setBody("g00000001", "note:\n\t[flour water]");
    try world.addEntryAt(docs, "g00000002", "fix: chain", "note:\n\t[oil]", std.time.milliTimestamp());
    var two = Capture.init();
    defer two.deinit();
    _ = try runCaptured(&two, &.{ "find", "bread" }, world.deps(), allowed);
    try testing.expectEqualStrings(
        "am: == start: am find\nam: embedding 2 new or changed entries first\nam: == done: am find\n",
        two.err.items,
    );
}

test "find with no topic to search prints no matches and says why, exit 0" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "");

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread" }, world.deps(), allowed);
    try testing.expect(result == .handled);
    try testing.expectEqualStrings("find: 1\n(no matches)\n", capture.out.items);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: warning: nothing is embedded: no entry in scope has a topic\n") != null);
    try testing.expectEqual(@as(?usize, 0), world.logged.?.result_count);
}

test "every find is logged: the string, the project, the results with their topic copies" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(
        docs,
        "g00000001",
        "bike chain",
        "cause:\n\t[The chain is stretched.]\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]",
    );
    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);

    var capture = Capture.init();
    defer capture.deinit();
    _ = try runCaptured(&capture, &.{ "find", "worn teeth cassette", "--project=docs" }, world.deps(), allowed);
    const logged = world.logged.?;
    try testing.expectEqual(@as(u64, 1), world.finds_logged);
    try testing.expectEqualStrings("worn teeth cassette", logged.query);
    try testing.expectEqualStrings("docs", logged.project.?);
    try testing.expectEqual(@as(?usize, 2), logged.result_count);
    try testing.expect(logged.end == null);
    const first = logged.first.?;
    try testing.expectEqualStrings("g00000001", first.gid);
    try testing.expectEqualStrings("cause:/|see|/cassette:", first.path);
    try testing.expectEqualStrings("cause:\n\t|see|\n\t\tcassette:\n\t\t\t[worn teeth]", first.excerpt);
    try testing.expectEqualStrings("docs", first.project);
    try testing.expectEqual(@as(u32, 1), first.node);
    // The fingerprint is the hash the vectors store for that text.
    try testing.expectEqual(
        retrieval.contentHash("# bike chain\n\n## cause\n- see\n  - cassette\n    - worn teeth"),
        first.fingerprint,
    );
}

test "a find that fails is logged with why it failed" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();

    var capture = Capture.init();
    defer capture.deinit();
    _ = try runCaptured(&capture, &.{ "find", "bread", "--project=nope" }, world.deps(), allowed);
    var logged = world.logged.?;
    try testing.expectEqual(view.FindEnd.failed, logged.end.?);
    try testing.expectEqualStrings("project 'nope' not found", logged.message);
    try testing.expect(logged.result_count == null);

    var empty = Capture.init();
    defer empty.deinit();
    const result = try runCaptured(&empty, &.{ "find", "   " }, world.deps(), allowed);
    try testing.expectEqual(ExitCode.validation, result.error_exit);
    logged = world.logged.?;
    try testing.expectEqualStrings("the search string is empty", logged.message);
    try testing.expectEqual(@as(u64, 2), world.finds_logged);
}

test "a find stopped while it embeds is logged as stopped, exit 130" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain]");

    var stop = std.atomic.Value(bool).init(false);
    world.raise_after_entry_embed = &stop;
    var deps = world.deps();
    deps.stop = &stop;

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread" }, deps, allowed);
    try testing.expectEqual(ExitCode.interrupted, result.error_exit);
    // It was recorded, so its id is printed; no result is.
    try testing.expectEqualStrings("find: 1\n", capture.out.items);
    try testing.expectEqual(view.FindEnd.stopped, world.logged.?.end.?);
    try testing.expectEqualStrings("stopped", world.logged.?.message);
}

test "an unknown project is exit 2" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread", "--project=nope" }, world.deps(), allowed);
    try testing.expect(result == .error_exit);
    try testing.expectEqual(ExitCode.not_found, result.error_exit);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: error: project 'nope' not found\n") != null);
    try testing.expect(std.mem.endsWith(u8, capture.err.items, "am: == failed: am find -p nope\n"));
}

test "bad arguments are exit 1 and nothing is printed to stdout" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "embed", "--watch" }, world.deps(), allowed);
    try testing.expectEqual(ExitCode.validation, result.error_exit);
    try testing.expectEqualStrings("", capture.out.items);
    // Refused before it starts: no stage line.
    try testing.expectEqualStrings("am: error: unknown option '--watch'. See `am embed --help`.\n", capture.err.items);

    var bare = Capture.init();
    defer bare.deinit();
    const no_command = try runCaptured(&bare, &.{}, world.deps(), allowed);
    try testing.expectEqual(ExitCode.validation, no_command.error_exit);
    try testing.expectEqualStrings("", bare.out.items);
}

test "policy can switch both commands off, but not help" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();

    var no_flow = Capture.init();
    defer no_flow.deinit();
    const denied = try runCaptured(&no_flow, &.{"embed"}, world.deps(), .{ .flow_enabled = false });
    try testing.expectEqual(ExitCode.policy_denied, denied.error_exit);

    var no_model = Capture.init();
    defer no_model.deinit();
    const model_off = Policy{ .model_enabled = false };
    const disabled = try runCaptured(&no_model, &.{ "find", "x" }, world.deps(), model_off);
    try testing.expectEqual(ExitCode.model_disabled, disabled.error_exit);

    var help = Capture.init();
    defer help.deinit();
    const shown = try runCaptured(&help, &.{ "find", "--help" }, world.deps(), model_off);
    try testing.expect(shown == .handled);
    try testing.expect(std.mem.indexOf(u8, help.out.items, "am find") != null);
}

test "models that are not available are exit 4, never a made-up result" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    var refusing = view.RefusingModels{};
    var deps = world.deps();
    deps.embedder = refusing.embedder();
    deps.reranker = refusing.reranker();

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread" }, deps, allowed);
    try testing.expectEqual(ExitCode.model_disabled, result.error_exit);
    // Recorded as failed: only its id is printed.
    try testing.expectEqualStrings("find: 1\n", capture.out.items);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "not part of this build") != null);
}

test "find -n says what it would do and records, embeds and searches nothing" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour]");

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{ "find", "bread", "-n" }, world.deps(), allowed);
    try testing.expect(result == .handled);
    try testing.expectEqualStrings(
        "dry run: would embed entries: 1 (new or changed since the last embed, before searching)\n" ++
            "dry run: would search and record find: 'bread'\n",
        capture.out.items,
    );
    try testing.expectEqual(@as(u64, 0), world.finds_logged);
    try testing.expectEqual(@as(u64, 0), world.entry_embeds);

    _ = try retrieval.embedAll(testing.allocator, world.deps(), null);
    var after = Capture.init();
    defer after.deinit();
    _ = try runCaptured(&after, &.{ "find", "--dry-run", "bread" }, world.deps(), allowed);
    try testing.expectEqualStrings("dry run: would search and record find: 'bread'\n", after.out.items);
    try testing.expectEqualStrings("am: == start: am find (dry run)\nam: == done: am find (dry run)\n", after.err.items);

    // The same refusals as a find: an unknown project, an empty string.
    var unknown = Capture.init();
    defer unknown.deinit();
    const missing = try runCaptured(&unknown, &.{ "find", "bread", "-n", "-p", "nope" }, world.deps(), allowed);
    try testing.expectEqual(ExitCode.not_found, missing.error_exit);
    var blank = Capture.init();
    defer blank.deinit();
    const empty = try runCaptured(&blank, &.{ "find", "  ", "-n" }, world.deps(), allowed);
    try testing.expectEqual(ExitCode.validation, empty.error_exit);
    try testing.expectEqual(@as(u64, 0), world.finds_logged);
}

test "a stopped embed run is exit 130 and says what it kept" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water]");
    try world.addEntry(docs, "g00000002", "fix: bicycle chain", "note:\n\t[oil the chain]");

    // The stop arrives while the first entry is being embedded.
    var stop = std.atomic.Value(bool).init(false);
    world.raise_after_entry_embed = &stop;
    var deps = world.deps();
    deps.stop = &stop;

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{"embed"}, deps, allowed);
    try testing.expectEqual(ExitCode.interrupted, result.error_exit);
    // Recorded as stopped, with what it kept: only its id is printed.
    try testing.expectEqualStrings("embed: 1\n", capture.out.items);
    try testing.expectEqual(view.EmbedEnd.stopped, world.logged_embed.?.end.?);
    try testing.expectEqual(@as(u64, 1), world.logged_embed.?.totals.embedded);
    try testing.expectEqualStrings("stopped", world.logged_embed.?.message.?);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: error: stopped\n") != null);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: before stopping: embedded: 1") != null);
    try testing.expect(std.mem.endsWith(u8, capture.err.items, "am: == stopped: am embed\n"));
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "stopped at entry") == null);
    try testing.expectEqual(@as(u64, 1), world.entry_embeds);
}

test "a failed embed run names the entry and reports the work already saved" {
    var world = fixture.World.init(testing.allocator);
    defer world.deinit();
    const docs = try world.addProject("docs");
    try world.addEntry(docs, "g00000001", "how to bake bread", "note:\n\t[flour water]");
    try world.addEntry(docs, "g00000002", "...", "...:\n\t[...]"); // no words: the toy embedder rejects it

    var capture = Capture.init();
    defer capture.deinit();
    const result = try runCaptured(&capture, &.{"embed"}, world.deps(), allowed);
    try testing.expectEqual(ExitCode.validation, result.error_exit);
    try testing.expectEqualStrings("embed: 1\n", capture.out.items);
    try testing.expectEqual(view.EmbedEnd.failed, world.logged_embed.?.end.?);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: stopped at entry g00000002\n") != null);
    try testing.expect(std.mem.indexOf(u8, capture.err.items, "am: before stopping: embedded: 1") != null);
    try testing.expect(std.mem.endsWith(u8, capture.err.items, "am: == failed: am embed\n"));
}
