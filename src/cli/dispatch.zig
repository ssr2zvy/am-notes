const std = @import("std");
const sqlite = @import("sqlite");
const gtext_parser = @import("gtext_parser");
const structure = gtext_parser.structure;
const app_config = @import("config");
const flow = @import("flow");
const flow_retrieval = @import("flow_retrieval.zig");
const help = @import("help.zig");
const log_cmd = @import("log.zig");
const upaupa_cmd = @import("upaupa.zig");
/// The one output format of every command (see `report`).
const say = @import("report").For("am");

/// Outcome of CLI argument dispatch.
///
/// `run_tui` means the caller (main.zig) should proceed to the interactive
/// TUI, which starts at the project menu. `handled` means a subcommand ran
/// to completion and the process should exit 0 without entering the TUI.
/// `error_exit` carries the exit code; the dispatcher has already printed
/// an error message to stderr.
pub const DispatchResult = union(enum) {
    run_tui,
    handled,
    error_exit: u8,
};

/// Exit code conventions, matching `cli/help.zig`'s documented set.
const ExitCode = struct {
    const ok: u8 = 0;
    const validation: u8 = 1;
    const not_found: u8 = 2;
    const data_error: u8 = 3;
};

/// Parse argv, run any non-TUI subcommand, or tell the caller to run the TUI.
pub fn dispatch(allocator: std.mem.Allocator) !DispatchResult {
    // Import and mutation limits must agree with what the editor can open.
    CONTENT_MAX_BYTES = @min(@as(usize, app_config.gtextContentBytes()), CONTENT_HARD_MAX_BYTES);
    // Materialise args. The first arg is the program name; skip it.
    var args_iter = try std.process.argsWithAllocator(allocator);
    defer args_iter.deinit();
    _ = args_iter.next(); // program name

    var args = std.ArrayList([]const u8).init(allocator);
    defer {
        for (args.items) |a| allocator.free(a);
        args.deinit();
    }
    while (args_iter.next()) |a| {
        try args.append(try allocator.dupe(u8, a));
    }
    // main has already validated and loaded these leading global options.
    // Remove only leading options; never reinterpret entry text as config.
    while (args.items.len > 0) {
        const word = args.items[0];
        const spaced = std.mem.eql(u8, word, "--config") or std.mem.eql(u8, word, "-cf");
        if (!spaced and !std.mem.startsWith(u8, word, "--config=")) break;
        allocator.free(args.orderedRemove(0));
        if (spaced and args.items.len > 0) allocator.free(args.orderedRemove(0));
    }

    const stderr = std.io.getStdErr().writer();

    const command_word: []const u8 = if (args.items.len > 0) args.items[0] else "";
    const flow_family = std.mem.eql(u8, command_word, "embed") or std.mem.eql(u8, command_word, "find");

    // No args → the TUI, which starts at the project menu.
    if (args.items.len == 0) {
        if (!try initEntryDatabase(stderr)) return .{ .error_exit = ExitCode.data_error };
        return .run_tui;
    }

    const first = args.items[0];

    // Subcommand routing (these words are reserved project names; see
    // `sqlite.projectNameProblem`).
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "help")) {
        try std.io.getStdOut().writer().writeAll(help.HELP_TEXT);
        return .handled;
    }
    if (std.mem.eql(u8, first, "--upaupa") or std.mem.eql(u8, first, "-u")) {
        try std.io.getStdOut().writer().writeAll(help.FULL_HELP_TEXT);
        return .handled;
    }
    if (std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V")) {
        try std.io.getStdOut().writer().print("am {s}\n", .{help.AM_VERSION});
        return .handled;
    }
    // `--help` or `-h` after a command prints the help for that command and
    // does nothing else: no data is opened or changed. `am embed` and
    // `am find` answer their own. A word that is no command has no help: it
    // goes on to be refused as an unknown command.
    if (!flow_family and helpRequested(args.items[1..])) {
        if (help.forCommand(first)) |text| {
            try std.io.getStdOut().writer().writeAll(text);
            return .handled;
        }
    }
    if (std.mem.eql(u8, first, "upaupa")) {
        const code = upaupa_cmd.run(allocator, args.items[1..], stderr);
        return if (code == 0) .handled else .{ .error_exit = code };
    }
    // The flow commands open the data they need themselves (none for help).
    if (std.mem.eql(u8, first, "embed")) return try cmdFlow(allocator, args.items, stderr);
    if (std.mem.eql(u8, first, "find")) return try cmdFind(allocator, args.items, stderr);
    if (std.mem.eql(u8, first, "status") or std.mem.eql(u8, first, "uninstall")) {
        return try runAmconfig(allocator, args.items, stderr);
    }
    if (!try initEntryDatabase(stderr)) {
        return .{ .error_exit = ExitCode.data_error };
    }
    if (std.mem.eql(u8, first, "log")) {
        const code = log_cmd.run(allocator, args.items[1..], stderr);
        return if (code == 0) .handled else .{ .error_exit = code };
    }
    if (std.mem.eql(u8, first, "project")) return try cmdProject(allocator, args.items[1..], stderr);
    if (std.mem.eql(u8, first, "entry")) return try cmdEntry(allocator, args.items[1..], stderr);
    if (std.mem.eql(u8, first, "prefix")) return try cmdPrefix(allocator, args.items[1..], stderr);
    if (std.mem.eql(u8, first, "prune")) return try cmdPrune(allocator, args.items[1..], stderr);

    // Every other first word is an unknown option or command.
    if (std.mem.startsWith(u8, first, "-")) {
        say.unknownOption(stderr, first, "am");
    } else {
        say.unknownCommand(stderr, first, "am");
    }
    return .{ .error_exit = ExitCode.validation };
}

// ---------------------------------------------------------------------------
// Subcommand handlers
// ---------------------------------------------------------------------------

/// `am status` and `am uninstall` are amconfig's commands: run the amconfig
/// beside this am with the same words (`words[0]` is the command), in place
/// of this process, so amconfig checks the options, asks its g/n question on
/// this terminal and its exit code is am's. Works with or without the
/// ~/.local/bin/am wrapper, which does the same. Returns only when amconfig
/// cannot be run.
fn runAmconfig(allocator: std.mem.Allocator, words: []const []const u8, stderr: anytype) !DispatchResult {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExePath(&exe_buf) catch |err| {
        say.err(stderr, "cannot find where am is: {s}", .{@errorName(err)});
        return .{ .error_exit = ExitCode.data_error };
    };
    const dir = std.fs.path.dirname(exe) orelse {
        say.err(stderr, "cannot find the folder of am", .{});
        return .{ .error_exit = ExitCode.data_error };
    };
    const amconfig = try std.fs.path.join(allocator, &.{ dir, "amconfig" });
    defer allocator.free(amconfig);
    std.fs.cwd().access(amconfig, .{}) catch {
        say.err(stderr, "amconfig not found at {s}; `am {s}` runs the amconfig beside am", .{ amconfig, words[0] });
        return .{ .error_exit = ExitCode.not_found };
    };
    var argv = std.ArrayList([]const u8).init(allocator);
    defer argv.deinit();
    try argv.append(amconfig);
    try argv.appendSlice(words);
    const err = std.process.execv(allocator, argv.items);
    say.err(stderr, "cannot run {s}: {s}", .{ amconfig, @errorName(err) });
    return .{ .error_exit = ExitCode.data_error };
}

fn initEntryDatabase(stderr: anytype) !bool {
    if (!sqlite.initDb()) {
        say.err(stderr, "cannot open the entry database", .{});
        return false;
    }
    return true;
}

/// Options whose value is the next word (when not written `--name=value`).
const VALUE_OPTIONS = [_][]const u8{
    "-p",  "--project", "-t",  "--title",   "-c",  "--content",     "-g",  "--gid",
    "-l",  "--path",    "-y",  "--type",    "-s",  "--session",     "-lm", "--limit",
    "-dg", "--diagnostics", "-cf", "--config", "--id", "-cn", "--correct-nodes",
};

fn takesValue(word: []const u8) bool {
    return isOneOf(word, &VALUE_OPTIONS);
}

fn isOneOf(word: []const u8, words: []const []const u8) bool {
    for (words) |w| {
        if (std.mem.eql(u8, word, w)) return true;
    }
    return false;
}

/// Refuse `word`, which `am <command>` does not take: an unknown option
/// when it starts with '-', otherwise an unexpected argument.
fn refuseWord(stderr: anytype, word: []const u8, command: []const u8) !void {
    var buf: [64]u8 = undefined;
    const full = std.fmt.bufPrint(&buf, "am {s}", .{command}) catch "am";
    if (std.mem.startsWith(u8, word, "-")) {
        say.unknownOption(stderr, word, full);
    } else {
        say.unexpectedArgument(stderr, word, null, full);
    }
}

/// Say what is wrong with the name words `rest` of `am project <verb>`
/// (no name, or a word too many), then the command's usage.
fn projectNameProblem(stderr: anytype, rest: []const []const u8, verb: []const u8) void {
    var buf: [32]u8 = undefined;
    const command = std.fmt.bufPrint(&buf, "am project {s}", .{verb}) catch "am project";
    const named = rest.len > 0 and !(rest.len == 1 and std.mem.eql(u8, rest[0], "--"));
    if (!named) {
        say.err(stderr, "a project name is required for {s}", .{command});
    } else {
        const extra = if (std.mem.eql(u8, rest[0], "--") and rest.len > 2) rest[2] else rest[rest.len - 1];
        say.unexpectedArgument(stderr, extra, null, command);
    }
    say.usage(stderr, "{s} <name> [-n]", .{command});
}

/// How `am project` was used, for "does not go with" errors: `am project`
/// (the list), `am project create|delete|restore` or `am project <name>`.
fn projectCommand(buf: []u8, sub: []const []const u8) []const u8 {
    if (sub.len == 0) return "am project";
    if (isOneOf(sub[0], &.{ "create", "delete", "restore" })) {
        return std.fmt.bufPrint(buf, "am project {s}", .{sub[0]}) catch "am project";
    }
    return "am project <name>";
}

/// True when `word` is the option that takes no value, written `short`
/// or `long`.
fn isFlag(word: []const u8, short: []const u8, long: []const u8) bool {
    return std.mem.eql(u8, word, short) or std.mem.eql(u8, word, long);
}

/// True when `rest` (the words after the command) asks for help: `--help` or
/// `-h` standing where an option can stand. The word after an option that
/// takes a value (`VALUE_OPTIONS`) is that value, and every word after `--`
/// is a name, so neither is read as a request for help.
fn helpRequested(rest: []const []const u8) bool {
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        const a = rest[i];
        if (std.mem.eql(u8, a, "--")) return false;
        if (takesValue(a)) {
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return true;
    }
    return false;
}

/// The name given to `am project [delete|restore] <name>`: the one word, or
/// the one word after `--`. `--` lets through a name that starts with '-' or
/// is a subcommand word (a project created by hand in am.db, for example).
/// Null when `rest` is neither form.
fn projectNameOperand(rest: []const []const u8) ?[]const u8 {
    if (rest.len == 1) return rest[0];
    if (rest.len == 2 and std.mem.eql(u8, rest[0], "--")) return rest[1];
    return null;
}

const PROJECT_USAGE =
    "am: usage: am project [-i] [-d]  |  am project <name> [-i]  |  " ++
    "am project create|delete|restore <name> [-n]\n";

/// The presence options of `am project`.
const PROJECT_FLAGS = [_]struct { short: []const u8, long: []const u8 }{
    .{ .short = "-i", .long = "--inspect" },
    .{ .short = "-d", .long = "--deleted" },
    .{ .short = "-n", .long = "--dry-run" },
};

/// `am project [-i] [-d]` (list) / `am project <name> [-i]` (show) /
/// `am project create|delete|restore <name> [-n]`. The options may stand
/// anywhere before `--`.
fn cmdProject(allocator: std.mem.Allocator, all: [][]const u8, stderr: anytype) !DispatchResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var kept = std.ArrayList([]const u8).init(arena.allocator());
    var set = [_]bool{false} ** PROJECT_FLAGS.len;
    var after_dashes = false;
    words: for (all) |word| {
        if (!after_dashes) {
            for (PROJECT_FLAGS, 0..) |flag, n| {
                if (!isFlag(word, flag.short, flag.long)) continue;
                if (set[n]) {
                    say.err(stderr, "{s}/{s} given more than once", .{ flag.short, flag.long });
                    return .{ .error_exit = ExitCode.validation };
                }
                set[n] = true;
                continue :words;
            }
        }
        if (std.mem.eql(u8, word, "--")) after_dashes = true;
        try kept.append(word);
    }
    const inspect = set[0];
    const deleted = set[1];
    const dry_run = set[2];
    const sub = kept.items;

    const is_change = sub.len > 0 and isOneOf(sub[0], &.{ "create", "delete", "restore" });
    var cmd_buf: [32]u8 = undefined;
    const project_cmd = projectCommand(&cmd_buf, sub);
    if (dry_run and !is_change) {
        say.notTaken(stderr, "-n/--dry-run", project_cmd, "am project create, delete and restore");
        return .{ .error_exit = ExitCode.validation };
    }
    if (sub.len == 0) return try listProjects(allocator, inspect, deleted);
    if (deleted) {
        say.notTaken(stderr, "-d/--deleted", project_cmd, "am project, the list");
        return .{ .error_exit = ExitCode.validation };
    }
    if (inspect and is_change) {
        say.notTaken(stderr, "-i/--inspect", project_cmd, "am project and am project <name>");
        return .{ .error_exit = ExitCode.validation };
    }
    const out = std.io.getStdOut().writer();
    if (std.mem.eql(u8, sub[0], "create")) {
        if (sub.len != 2) {
            projectNameProblem(stderr, sub[1..], "create");
            return .{ .error_exit = ExitCode.validation };
        }
        return try createProject(sub[1], dry_run, stderr);
    }
    if (std.mem.eql(u8, sub[0], "delete")) {
        const name = projectNameOperand(sub[1..]) orelse {
            projectNameProblem(stderr, sub[1..], "delete");
            return .{ .error_exit = ExitCode.validation };
        };
        const pid = (try sqlite.getProjectByName(name)) orelse {
            say.notFound(stderr, "project", name);
            return .{ .error_exit = ExitCode.not_found };
        };
        if (dry_run) {
            try say.dryRun(out, "delete project: {s} (and its {d} entries)", .{
                name, try sqlite.countGentriesInProject(pid),
            });
            return .handled;
        }
        try sqlite.softDeleteProjectCascade(pid);
        try say.result(out, "project deleted: {s}", .{name});
        return .handled;
    }
    if (std.mem.eql(u8, sub[0], "restore")) {
        const name = projectNameOperand(sub[1..]) orelse {
            projectNameProblem(stderr, sub[1..], "restore");
            return .{ .error_exit = ExitCode.validation };
        };
        if (dry_run) return try restoreProjectDryRun(arena.allocator(), name, stderr);
        const restored = sqlite.restoreProject(name) catch |err| switch (err) {
            error.ProjectExists => {
                say.err(stderr, "an active project named '{s}' exists; delete it before restoring the old one", .{name});
                return .{ .error_exit = ExitCode.validation };
            },
            error.ProjectNotFound => {
                say.err(stderr, "no deleted project named '{s}'", .{name});
                return .{ .error_exit = ExitCode.not_found };
            },
            else => return err,
        };
        try say.result(out, "project restored: {s} (id={d}, entries restored: {d})", .{
            name, restored.project_id, restored.entries_restored,
        });
        return .handled;
    }
    // A project cannot be called this (without `--`), so it was meant as an option.
    if (sub.len == 1 and std.mem.startsWith(u8, sub[0], "-")) {
        say.unknownOption(stderr, sub[0], "am project");
        return .{ .error_exit = ExitCode.validation };
    }
    const name = projectNameOperand(sub) orelse {
        const extra = if (std.mem.eql(u8, sub[0], "--") and sub.len > 2) sub[2] else sub[1];
        say.unexpectedArgument(stderr, extra, null, "am project");
        try stderr.writeAll(PROJECT_USAGE);
        return .{ .error_exit = ExitCode.validation };
    };
    return try showProject(allocator, name, stderr, inspect);
}

/// `am project restore <name> -n`: what restoring would find, changing
/// nothing. The same refusals as the restore itself.
fn restoreProjectDryRun(arena: std.mem.Allocator, name: []const u8, stderr: anytype) !DispatchResult {
    if ((try sqlite.getProjectByName(name)) != null) {
        say.err(stderr, "an active project named '{s}' exists; delete it before restoring the old one", .{name});
        return .{ .error_exit = ExitCode.validation };
    }
    for (try sqlite.listProjects(arena, true)) |p| {
        if (p.deleted_at != null and std.mem.eql(u8, p.name, name)) {
            try say.dryRun(std.io.getStdOut().writer(), "restore project: {s}", .{name});
            return .handled;
        }
    }
    say.err(stderr, "no deleted project named '{s}'", .{name});
    return .{ .error_exit = ExitCode.not_found };
}

/// `am project create <name>`: a new project with the default prefixes.
/// With `dry_run`, only the checks.
fn createProject(name: []const u8, dry_run: bool, stderr: anytype) !DispatchResult {
    if (try sqlite.projectNameProblem(name)) |problem| {
        switch (problem) {
            .invalid => say.err(stderr, "invalid project name '{s}' (1..64 of a-z, 0-9, '_' and '-', not starting with '-')", .{name}),
            .reserved => say.err(stderr, "'{s}' is a reserved name", .{name}),
            .active => say.err(stderr, "project '{s}' already exists", .{name}),
        }
        return .{ .error_exit = ExitCode.validation };
    }
    if (dry_run) {
        try say.dryRun(std.io.getStdOut().writer(), "create project: {s}", .{name});
        return .handled;
    }
    const new_id = sqlite.insertProject(name) catch |err| switch (err) {
        error.ProjectExists => {
            say.err(stderr, "project '{s}' already exists", .{name});
            return .{ .error_exit = ExitCode.validation };
        },
        else => return err,
    };
    try say.result(std.io.getStdOut().writer(), "project created: {s} (id={d})", .{ name, new_id });
    return .handled;
}

/// `am project <name>`: an active project's id, name, created time (ms),
/// title prefixes and its active entries (gid and title, newest first).
/// With `inspect`, also when each prefix was added and each entry's created
/// and updated times.
fn showProject(allocator: std.mem.Allocator, name: []const u8, stderr: anytype, inspect: bool) !DispatchResult {
    const pid = (try sqlite.getProjectByName(name)) orelse {
        say.notFound(stderr, "project", name);
        return .{ .error_exit = ExitCode.not_found };
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = (try sqlite.getProjectById(a, pid)) orelse {
        say.notFound(stderr, "project", name);
        return .{ .error_exit = ExitCode.not_found };
    };
    const entries = try sqlite.listGentriesByProject(a, pid);
    const prefixes = try sqlite.listPrefixes(a, pid);

    const out = std.io.getStdOut().writer();
    try out.print("name: {s}\nid: {d}\ncreated: {d}\nprefixes:\n", .{
        project.name, project.id, project.created_at,
    });
    if (prefixes.len == 0) try out.writeAll("  (none)\n");
    for (prefixes) |p| {
        const tag: []const u8 = if (p.is_default) "  (default)" else "";
        try out.print("  {s}{s}", .{ p.phrase, tag });
        if (inspect) try out.print("  added={d}", .{p.added_at});
        try out.writeByte('\n');
    }
    try out.print("entries: {d}\n", .{entries.len});
    if (entries.len == 0) try out.writeAll("  (none)\n");
    for (entries) |e| {
        try out.print("  {s}  {s}", .{ e.id, e.text });
        if (inspect) try out.print("  created={d}  updated={d}", .{ e.created_at, e.updated_at });
        try out.writeByte('\n');
    }
    return .handled;
}

/// `am project [-i] [-d]`: the active projects by name; with `deleted` the
/// soft-deleted ones too, marked; with `inspect` each one's id, created
/// time and (when deleted) deleted time.
fn listProjects(allocator: std.mem.Allocator, inspect: bool, deleted: bool) !DispatchResult {
    const projects = try sqlite.listProjects(allocator, deleted);
    defer {
        for (projects) |p| allocator.free(p.name);
        allocator.free(projects);
    }

    const out = std.io.getStdOut().writer();
    if (projects.len == 0) {
        try out.writeAll("(no projects)\n");
        return .handled;
    }
    for (projects) |p| {
        try out.writeAll(p.name);
        if (inspect) try out.print("  id={d}  created={d}", .{ p.id, p.created_at });
        if (p.deleted_at) |at| {
            if (inspect) try out.print("  deleted={d}", .{at}) else try out.writeAll("  (deleted)");
        }
        try out.writeByte('\n');
    }
    return .handled;
}

/// One view of `am entry <entry-path>`: an entry, or one line of its body
/// and what is under it.
const EntryView = struct {
    id: []const u8,
    /// The entry's project; null for an entry that has none.
    project: ?[]const u8 = null,
    title: []const u8,
    /// The entry path of what is shown, written from the matched lines
    /// (`<gid>` or `<gid>/<path>`).
    path: []const u8,
    /// Canonical text; null for an entry that has no body.
    content: ?[]const u8,
    created_at: i64,
    updated_at: i64,
    /// With -i/--inspect: the TUI sessions whose logged events name the
    /// entry (see `am log`); null without it.
    sessions: ?[]const i64 = null,
};

/// `am entry <entry-path> [<entry-path> ...] [-i]`
///
/// Entries of any project. An entry path is a gid, which shows the whole
/// entry, or a gid followed by
/// '/' and a path inside its body, which shows that line and everything
/// under it, moved to the top level (the chunk shape `rewrite` takes, so it
/// can be edited and written back at the same path). Every view starts with
///   === title: <title>
///   === path: <entry path>
/// followed by the body in canonical form; views are separated by a blank
/// line. A line starting with "===" is never a valid body line, so the
/// headers can always be told apart. Every path is resolved before anything
/// is written. -i/--inspect adds the entry's project, created and updated
/// times and sessions to each view.
fn cmdEntryView(a: std.mem.Allocator, sub: []const []const u8, stderr: anytype) !DispatchResult {
    const usage = "am: usage: am entry <gid>[/<path>] [<gid>[/<path>] ...] [-i]\n";
    var paths = std.ArrayList([]const u8).init(a);
    var inspect = false;
    for (sub) |arg| {
        if (isFlag(arg, "-i", "--inspect")) {
            if (inspect) {
                say.err(stderr, "-i/--inspect given more than once", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            inspect = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try refuseWord(stderr, arg, "entry");
            return .{ .error_exit = ExitCode.validation };
        } else {
            try paths.append(arg);
        }
    }
    if (paths.items.len == 0) {
        say.err(stderr, "an entry path is required for am entry", .{});
        try stderr.writeAll(usage);
        return .{ .error_exit = ExitCode.validation };
    }

    var views = std.ArrayList(EntryView).init(a);
    for (paths.items) |text| {
        const ep = structure.splitEntryPath(text) catch |err| {
            say.err(stderr, "invalid path '{s}': {s}", .{ text, entryPathErrorText(err) });
            return .{ .error_exit = ExitCode.validation };
        };
        const entry = (try sqlite.getGentryWithBody(a, ep.gid)) orelse {
            say.notFound(stderr, "entry", ep.gid);
            return .{ .error_exit = ExitCode.not_found };
        };
        const project: ?[]const u8 = if (entry.project_id) |pid|
            (if (try sqlite.getProjectById(a, pid)) |p| p.name else null)
        else
            null;
        var view = EntryView{
            .id = entry.id,
            .project = project,
            .title = entry.text,
            .path = entry.id,
            .content = null,
            .created_at = entry.created_at,
            .updated_at = entry.updated_at,
            .sessions = if (inspect) try sqlite.findSessionsForGid(a, entry.id) else null,
        };
        if (ep.path) |path_text| {
            const body = try structure.canonicalize(a, entry.content orelse "");
            const target = switch (try resolveCliPath(a, body, path_text, stderr)) {
                .ok => |t| t,
                .err => |e| return e,
            };
            var chain_buf: [structure.max_depth]structure.Line = undefined;
            const chain = structure.ancestors(body, target.line.start, &chain_buf);
            const formatted = try a.alloc(u8, 2 * body.len + chain.len + 1);
            view.path = try std.fmt.allocPrint(a, "{s}/{s}", .{
                entry.id,
                structure.formatPath(body, chain, formatted) orelse path_text,
            });
            view.content = try structure.extractAt(a, body, target);
        } else if (entry.content) |c| {
            view.content = try structure.canonicalize(a, c);
        }
        try views.append(view);
    }

    try writeViews(std.io.getStdOut().writer(), views.items);
    return .handled;
}

/// The text form of `am entry <entry-path>`: per view, the two header lines
/// (with -i/--inspect four more: project, created, updated, sessions) and the
/// body, with a blank line between views.
fn writeViews(out: anytype, views: []const EntryView) !void {
    for (views, 0..) |v, idx| {
        if (idx > 0) try out.writeByte('\n');
        try out.print("=== title: {s}\n=== path: {s}\n", .{ v.title, v.path });
        if (v.sessions) |ids| {
            try out.print("=== project: {s}\n=== created: {d}\n=== updated: {d}\n=== sessions:", .{
                v.project orelse "(none)", v.created_at, v.updated_at,
            });
            if (ids.len == 0) try out.writeAll(" (none)");
            for (ids) |id| try out.print(" {d}", .{id});
            try out.writeByte('\n');
        }
        if (v.content) |c| {
            if (c.len > 0) {
                try out.writeAll(c);
                try out.writeByte('\n');
            }
        }
    }
}

fn entryPathErrorText(err: structure.EntryPathError) []const u8 {
    return switch (err) {
        error.EmptyPath => "the path is empty",
        error.BadGid => "a path starts with the entry's gid, e.g. g00000012 or g00000012/topic:",
        error.EmptyStep => "nothing after '/': name a line, or give the gid alone for the whole entry",
    };
}

/// `am embed` / `am find`. Help, a malformed command and a command
/// that policy refuses are answered without opening any data.
fn cmdFlow(
    allocator: std.mem.Allocator,
    sub: [][]const u8,
    stderr: anytype,
) !DispatchResult {
    if (!flow.needsEntryData(sub)) return flowResult(try flow.run(allocator, sub, stderr));

    if (!try initEntryDatabase(stderr)) return .{ .error_exit = ExitCode.data_error };
    var session = flow_retrieval.Session.open(allocator) catch |err| {
        say.err(stderr, "cannot open the embedding store: {s}", .{@errorName(err)});
        return .{ .error_exit = ExitCode.data_error };
    };
    defer session.close();
    flow.useEntryData(session.entries(), session.vectorStore());
    flow.useFindLog(session.findLog());
    flow.useEmbedLog(session.embedLog());
    flow.useCorrections(session.corrections());
    defer flow.clearEntryData();
    return flowResult(try flow.run(allocator, sub, stderr));
}

fn flowResult(outcome: flow.RunOutcome) DispatchResult {
    return switch (outcome) {
        .handled => .handled,
        .error_exit => |code| .{ .error_exit = code },
    };
}

// ---------------------------------------------------------------------------
// `am entry ...` — view, create, append, rewrite, combine, delete
// ---------------------------------------------------------------------------

const ENTRY_USAGE =
    "am: usage: am entry <gid>[/<path>] [<gid>[/<path>] ...] [-i]\n" ++
    "           am entry create -p <project> -t \"<title>\" -c <chunk> [-c ...] [-n]\n" ++
    "           am entry append|rewrite -g <gid> [-l \"<path>\"] -c <chunk> [-c ...] [-n]\n" ++
    "           am entry combine -p <project> -g <gid> [-g ...] -t \"<new-title>\" [-n]\n" ++
    "           am entry delete -g <gid> [-n]\n";

/// An option of `am entry`.
const EntryOption = enum { project, title, content, gid, path };

/// How each `am entry` option is written: a one-letter name and a long one.
const ENTRY_OPTION_NAMES = [_]struct { short: []const u8, long: []const u8, option: EntryOption }{
    .{ .short = "-p", .long = "--project", .option = .project },
    .{ .short = "-t", .long = "--title", .option = .title },
    .{ .short = "-c", .long = "--content", .option = .content },
    .{ .short = "-g", .long = "--gid", .option = .gid },
    .{ .short = "-l", .long = "--path", .option = .path },
};

fn entryOptionLong(option: EntryOption) []const u8 {
    for (ENTRY_OPTION_NAMES) |names| {
        if (names.option == option) return names.long;
    }
    unreachable;
}

fn entryOptionShort(option: EntryOption) []const u8 {
    for (ENTRY_OPTION_NAMES) |names| {
        if (names.option == option) return names.short;
    }
    unreachable;
}

/// The `am entry` commands that take `option`, for "does not go with".
fn entryOptionWhere(option: EntryOption) []const u8 {
    return switch (option) {
        .project, .title => "am entry create and combine",
        .content => "am entry create, append and rewrite",
        .gid => "am entry append, rewrite, combine and delete",
        .path => "am entry append and rewrite",
    };
}

/// The options given to one `am entry` command. `-c` may be repeated (always)
/// and `-g` (combine); the others at most once.
const EntryArgs = struct {
    project: ?[]const u8 = null,
    title: ?[]const u8 = null,
    path: ?[]const u8 = null,
    contents: std.ArrayListUnmanaged([]const u8) = .{},
    gids: std.ArrayListUnmanaged([]const u8) = .{},
    /// -n/--dry-run: every check, then say what would be done.
    dry_run: bool = false,
};

/// Read the words of `am entry <command>`. Each option is `-x <value>`,
/// `--name <value>` or `--name=<value>`; an option that is the last word
/// (e.g. PowerShell dropped an empty quoted value) has an empty value, so
/// the checks after can say what is wrong. Only `allowed` options are
/// accepted, and -n/--dry-run (every entry command that takes options
/// changes something). Returns null after printing what is wrong.
fn parseEntryArgs(
    arena: std.mem.Allocator,
    words: []const []const u8,
    command: []const u8,
    allowed: []const EntryOption,
    stderr: anytype,
) !?EntryArgs {
    var parsed = EntryArgs{};
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const word = words[i];
        if (isFlag(word, "-n", "--dry-run")) {
            if (parsed.dry_run) {
                say.err(stderr, "-n/--dry-run given more than once", .{});
                return null;
            }
            parsed.dry_run = true;
            continue;
        }
        var found: ?EntryOption = null;
        var value: []const u8 = "";
        for (ENTRY_OPTION_NAMES) |names| {
            if (std.mem.eql(u8, word, names.short) or std.mem.eql(u8, word, names.long)) {
                found = names.option;
                if (i + 1 < words.len) {
                    value = words[i + 1];
                    i += 1;
                }
                break;
            }
            if (std.mem.startsWith(u8, word, names.long) and word.len > names.long.len and word[names.long.len] == '=') {
                found = names.option;
                value = word[names.long.len + 1 ..];
                break;
            }
        }
        const option = found orelse {
            try refuseWord(stderr, word, "entry");
            return null;
        };
        if (std.mem.indexOfScalar(EntryOption, allowed, option) == null) {
            var buf: [32]u8 = undefined;
            const both = std.fmt.bufPrint(&buf, "{s}/{s}", .{ entryOptionShort(option), entryOptionLong(option) }) catch entryOptionLong(option);
            say.notTaken(stderr, both, command, entryOptionWhere(option));
            return null;
        }
        switch (option) {
            .content => try parsed.contents.append(arena, value),
            .gid => try parsed.gids.append(arena, value),
            .project, .title, .path => {
                const slot = switch (option) {
                    .project => &parsed.project,
                    .title => &parsed.title,
                    else => &parsed.path,
                };
                if (slot.* != null) {
                    say.err(stderr, "{s}/{s} given more than once", .{ entryOptionShort(option), entryOptionLong(option) });
                    return null;
                }
                slot.* = value;
            },
        }
    }
    return parsed;
}

/// The one `-g` of append, rewrite and delete, or null after printing
/// what is wrong.
fn singleGid(parsed: EntryArgs, command: []const u8, stderr: anytype) !?[]const u8 {
    if (parsed.gids.items.len == 0) {
        say.err(stderr, "-g/--gid <gid> is required for {s}", .{command});
        return null;
    }
    if (parsed.gids.items.len > 1) {
        say.givenTwice(stderr, "-g/--gid");
        return null;
    }
    const gid = parsed.gids.items[0];
    if (gid.len == 0) {
        say.err(stderr, "-g/--gid needs a gid", .{});
        return null;
    }
    return gid;
}

/// The `-p` project's id, or null after printing why there is none.
fn entryProject(parsed: EntryArgs, command: []const u8, stderr: anytype) !?struct { id: i64, name: []const u8 } {
    const name = parsed.project orelse {
        say.err(stderr, "-p/--project <project> is required for {s}", .{command});
        return null;
    };
    if (name.len == 0) {
        say.err(stderr, "-p/--project needs a project name", .{});
        return null;
    }
    const id = (try sqlite.getProjectByName(name)) orelse {
        say.notFound(stderr, "project", name);
        return null;
    };
    return .{ .id = id, .name = name };
}

/// `am entry ...`: one of create, append, rewrite, combine, delete;
/// otherwise view (the words are entry paths).
fn cmdEntry(allocator: std.mem.Allocator, sub: [][]const u8, stderr: anytype) !DispatchResult {
    if (sub.len == 0) {
        say.err(stderr, "a subcommand or an entry path is required for am entry", .{});
        try stderr.writeAll(ENTRY_USAGE);
        return .{ .error_exit = ExitCode.validation };
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const verb = sub[0];
    if (std.mem.eql(u8, verb, "create")) return try cmdEntryCreate(allocator, a, sub[1..], stderr);
    if (std.mem.eql(u8, verb, "append")) return try cmdEntryEdit(allocator, a, sub[1..], .append, stderr);
    if (std.mem.eql(u8, verb, "rewrite")) return try cmdEntryEdit(allocator, a, sub[1..], .rewrite, stderr);
    if (std.mem.eql(u8, verb, "combine")) return try cmdEntryCombine(allocator, a, sub[1..], stderr);
    if (std.mem.eql(u8, verb, "delete")) return try cmdEntryDelete(a, sub[1..], stderr);
    return try cmdEntryView(a, sub, stderr);
}

/// `am entry create -p <project> -t "<title>" -c <chunk> [-c ...]`: a new
/// entry in an existing project.
fn cmdEntryCreate(allocator: std.mem.Allocator, arena: std.mem.Allocator, words: []const []const u8, stderr: anytype) !DispatchResult {
    const command = "am entry create";
    const parsed = (try parseEntryArgs(arena, words, command, &.{ .project, .title, .content }, stderr)) orelse
        return .{ .error_exit = ExitCode.validation };
    if (parsed.project == null or parsed.project.?.len == 0) {
        _ = try entryProject(parsed, command, stderr);
        return .{ .error_exit = ExitCode.validation };
    }
    const title = parsed.title orelse {
        say.err(stderr, "-t/--title <title> is required for am entry create", .{});
        return .{ .error_exit = ExitCode.validation };
    };
    if (title.len == 0) {
        say.err(stderr, "-t/--title needs a title", .{});
        return .{ .error_exit = ExitCode.validation };
    }
    if (parsed.contents.items.len == 0) {
        say.err(stderr, "-c/--content <chunk> is required for am entry create (-c <text>, -c @<file> or -c -)", .{});
        return .{ .error_exit = ExitCode.validation };
    }
    const project = (try entryProject(parsed, command, stderr)) orelse return .{ .error_exit = ExitCode.not_found };
    return try createEntryNonInteractive(allocator, project.id, project.name, title, parsed.contents.items, parsed.dry_run, stderr);
}

/// `am entry append|rewrite -g <gid> [-l "<path>"] -c <chunk> [-c ...]`
///
/// Without -l/--path the whole entry is meant; the path names one line in
/// its body, written as the steps from the top level down (see `cmdEntryView`).
fn cmdEntryEdit(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    words: []const []const u8,
    mode: EditMode,
    stderr: anytype,
) !DispatchResult {
    const command = if (mode == .append) "am entry append" else "am entry rewrite";
    const parsed = (try parseEntryArgs(arena, words, command, &.{ .gid, .path, .content }, stderr)) orelse
        return .{ .error_exit = ExitCode.validation };
    const gid = (try singleGid(parsed, command, stderr)) orelse return .{ .error_exit = ExitCode.validation };
    if (parsed.path) |p| {
        if (p.len == 0) {
            say.err(stderr, "-l/--path needs a path (leave it out to {s} the whole entry)", .{@tagName(mode)});
            return .{ .error_exit = ExitCode.validation };
        }
    }
    if (parsed.contents.items.len == 0) {
        say.err(stderr, "-c/--content <chunk> is required for {s} (-c <text>, -c @<file> or -c -)", .{command});
        return .{ .error_exit = ExitCode.validation };
    }
    return try editEntryNonInteractive(allocator, gid, parsed.path, parsed.contents.items, mode, parsed.dry_run, stderr);
}

/// `am entry combine -p <project> -g <gid> [-g ...] -t "<new-title>"`
///
/// The sources may be in any project; the new entry goes to -p and its
/// title must start with one of that project's prefixes. With a single
/// source this is a rename into -p (the source is soft-deleted and a new
/// entry is created with the new title and the same body).
fn cmdEntryCombine(allocator: std.mem.Allocator, arena: std.mem.Allocator, words: []const []const u8, stderr: anytype) !DispatchResult {
    const command = "am entry combine";
    const parsed = (try parseEntryArgs(arena, words, command, &.{ .project, .gid, .title }, stderr)) orelse
        return .{ .error_exit = ExitCode.validation };
    if (parsed.project == null or parsed.project.?.len == 0) {
        _ = try entryProject(parsed, command, stderr);
        return .{ .error_exit = ExitCode.validation };
    }
    if (parsed.gids.items.len == 0) {
        say.err(stderr, "-g/--gid <gid> is required for am entry combine", .{});
        return .{ .error_exit = ExitCode.validation };
    }
    const title = parsed.title orelse {
        say.err(stderr, "-t/--title <new-title> is required for am entry combine", .{});
        return .{ .error_exit = ExitCode.validation };
    };
    if (title.len == 0) {
        say.err(stderr, "-t/--title needs a title", .{});
        return .{ .error_exit = ExitCode.validation };
    }
    const project = (try entryProject(parsed, command, stderr)) orelse return .{ .error_exit = ExitCode.not_found };
    return try combineEntries(allocator, project.id, project.name, parsed.gids.items, title, parsed.dry_run, stderr);
}

/// `am entry delete -g <gid>` — soft-delete one active entry.
fn cmdEntryDelete(arena: std.mem.Allocator, words: []const []const u8, stderr: anytype) !DispatchResult {
    const command = "am entry delete";
    const parsed = (try parseEntryArgs(arena, words, command, &.{.gid}, stderr)) orelse
        return .{ .error_exit = ExitCode.validation };
    const gid = (try singleGid(parsed, command, stderr)) orelse return .{ .error_exit = ExitCode.validation };
    if ((try sqlite.getGentryWithBody(arena, gid)) == null) {
        say.notFound(stderr, "entry", gid);
        return .{ .error_exit = ExitCode.not_found };
    }
    if (parsed.dry_run) {
        try say.dryRun(std.io.getStdOut().writer(), "delete entry: {s}", .{gid});
        return .handled;
    }
    try sqlite.deleteGentry(gid);
    try say.result(std.io.getStdOut().writer(), "entry deleted: {s}", .{gid});
    return .handled;
}

/// Configured bound, with a non-configurable hard ceiling for all CLI inputs.
const CONTENT_HARD_MAX_BYTES: usize = 16 * 1024 * 1024;
var CONTENT_MAX_BYTES: usize = 65536;

const ResolvedContent = struct {
    body: []const u8,
    owned_alloc: ?[]u8,
};

/// Resolve the raw `-c` token into actual body bytes.
///
/// Conventions:
///   * `@<path>` reads content from a file.
///   * `-` reads content from stdin.
///   * anything else is stored as literal content.
///
/// File/stdin content is CRLF-normalized to LF so Windows-authored files match
/// the gtext parser's newline expectations.
fn resolveContent(
    allocator: std.mem.Allocator,
    raw: []const u8,
    stderr: anytype,
) !ResolvedContent {
    if (raw.len == 0) return .{ .body = raw, .owned_alloc = null };

    var source: []u8 = undefined;

    if (raw[0] == '@') {
        const path = raw[1..];
        if (path.len == 0) {
            say.err(stderr, "-c/--content @<file> needs a file name", .{});
            return error.ContentReadFailed;
        }
        const file = std.fs.cwd().openFile(path, .{}) catch |err| {
            say.err(stderr, "cannot open content file '{s}': {s}", .{ path, @errorName(err) });
            return error.ContentReadFailed;
        };
        defer file.close();
        source = file.readToEndAlloc(allocator, CONTENT_MAX_BYTES) catch |err| {
            say.err(stderr, "cannot read content file '{s}': {s}", .{ path, @errorName(err) });
            return error.ContentReadFailed;
        };
    } else if (std.mem.eql(u8, raw, "-")) {
        source = std.io.getStdIn().readToEndAlloc(allocator, CONTENT_MAX_BYTES) catch |err| {
            say.err(stderr, "cannot read content from stdin: {s}", .{@errorName(err)});
            return error.ContentReadFailed;
        };
    } else {
        return .{ .body = raw, .owned_alloc = null };
    }

    var write_idx: usize = 0;
    for (source) |b| {
        if (b != '\r') {
            source[write_idx] = b;
            write_idx += 1;
        }
    }

    return .{ .body = source[0..write_idx], .owned_alloc = source };
}

/// Outcome of `resolveAndValidateContent`: either the combined gtext body
/// (owned by the caller) or a pre-printed error result to return immediately.
const BodyResult = union(enum) {
    ok: []u8,
    err: DispatchResult,
};

/// Resolve one or more `-c` values (joined by newlines) into a single body in
/// canonical form (see `structure.canonicalize`). An empty result is always
/// rejected; with `validate`, every line must also be valid where it stands
/// in the body on its own (off for a chunk written at a path, whose first
/// line may be a sentence or connection). Errors are printed to stderr and
/// surfaced as a `DispatchResult` so the caller can return them directly.
fn resolveAndValidateContent(
    allocator: std.mem.Allocator,
    content_args: [][]const u8,
    stderr: anytype,
    validate: bool,
) !BodyResult {
    if (content_args.len == 0) {
        say.err(stderr, "-c/--content <chunk> is required (-c <text>, -c @<file> or -c -)", .{});
        return BodyResult{ .err = .{ .error_exit = ExitCode.validation } };
    }

    var owned_chunks = std.ArrayList([]u8).init(allocator);
    defer {
        for (owned_chunks.items) |buf| allocator.free(buf);
        owned_chunks.deinit();
    }

    var chunks = std.ArrayList([]const u8).init(allocator);
    defer chunks.deinit();

    var total_len: usize = 0;
    for (content_args, 0..) |raw, idx| {
        const resolved = resolveContent(allocator, raw, stderr) catch {
            return BodyResult{ .err = .{ .error_exit = ExitCode.data_error } };
        };
        if (resolved.owned_alloc) |buf| try owned_chunks.append(buf);

        if (resolved.body.len == 0) {
            say.err(stderr, "-c/--content needs text, @<file> or - (value #{d} is empty)", .{idx + 1});
            return BodyResult{ .err = .{ .error_exit = ExitCode.validation } };
        }

        const delim_len: usize = if (idx == 0) 0 else 1;
        const with_delim = std.math.add(usize, total_len, delim_len) catch {
            say.err(stderr, "combined -c content exceeds {d} bytes", .{CONTENT_MAX_BYTES});
            return BodyResult{ .err = .{ .error_exit = ExitCode.validation } };
        };
        total_len = std.math.add(usize, with_delim, resolved.body.len) catch {
            say.err(stderr, "combined -c content exceeds {d} bytes", .{CONTENT_MAX_BYTES});
            return BodyResult{ .err = .{ .error_exit = ExitCode.validation } };
        };
        if (total_len > CONTENT_MAX_BYTES) {
            say.err(stderr, "combined -c content exceeds {d} bytes", .{CONTENT_MAX_BYTES});
            return BodyResult{ .err = .{ .error_exit = ExitCode.validation } };
        }

        try chunks.append(resolved.body);
    }

    const joined = try std.mem.join(allocator, "\n", chunks.items);
    defer allocator.free(joined);
    const body = try structure.canonicalize(allocator, joined);

    if (body.len == 0 or (validate and structure.firstInvalid(body) != null)) {
        // The message quotes a slice of body: free it only after printing.
        defer allocator.free(body);
        try printBodyProblem(body, "combined -c content", stderr);
        return BodyResult{ .err = .{ .error_exit = ExitCode.validation } };
    }
    return BodyResult{ .ok = body };
}

/// Non-interactive entry creation: title (required, prefix-validated), body
/// (required via one or more `-c` values).
fn createEntryNonInteractive(
    allocator: std.mem.Allocator,
    project_id: i64,
    project_name: []const u8,
    title: []const u8,
    content_args: [][]const u8,
    dry_run: bool,
    stderr: anytype,
) !DispatchResult {
    const ok = try sqlite.isPrefixAllowed(project_id, title);
    if (!ok) {
        prefixRefused(stderr, title, project_name);
        return .{ .error_exit = ExitCode.validation };
    }

    const body_result = try resolveAndValidateContent(allocator, content_args, stderr, true);
    const body = switch (body_result) {
        .ok => |b| b,
        .err => |e| return e,
    };
    defer allocator.free(body);

    // Allocate next gid the same way GidStore does, but inline so we don't need
    // a full store instance just for one create.
    const next_n = sqlite.getNextGidNumber() catch 1;
    const gid = try std.fmt.allocPrint(allocator, "g{d:0>8}", .{next_n});
    defer allocator.free(gid);
    if (dry_run) {
        try say.dryRun(std.io.getStdOut().writer(), "create entry: {s} (in {s})", .{ gid, project_name });
        return .handled;
    }
    const now = std.time.milliTimestamp();
    try sqlite.insertGentry(gid, title, now, now, project_id);
    try sqlite.saveGtextAt(gid, body, now);

    try say.result(std.io.getStdOut().writer(), "entry created: {s} (in {s})", .{ gid, project_name });
    return .handled;
}

/// A title that does not start with one of `project`'s prefixes.
fn prefixRefused(stderr: anytype, title: []const u8, project: []const u8) void {
    say.err(stderr, "title '{s}' does not start with an allowed prefix of project '{s}' (`am prefix list -p {s}` lists them)", .{
        title, project, project,
    });
}

/// Print why `body` cannot be saved: it has no lines, or the first line that
/// is invalid where it stands, with the reason.
fn printBodyProblem(body: []const u8, what: []const u8, stderr: anytype) !void {
    if (structure.firstInvalid(body)) |bad| {
        say.err(stderr, "{s} rejected: line {d} is invalid: '{s}' ({s})", .{
            what,
            bad.number,
            structure.lineText(body, bad.line),
            structure.invalidReason(body, bad.line),
        });
    } else {
        say.err(stderr, "{s} has no gtext lines (expected a topic (upa) 'name:' with [sentence] and |connection| lines under it)", .{what});
    }
}

/// Check a final (canonical) body before saving: it must have at least one
/// line, and every line must be valid where it stands (`structure.Scanner`,
/// the same rules the TUI enforces). Returns null when it may be saved, or a
/// pre-printed error result.
fn validateGtextBody(body: []const u8, stderr: anytype) !?DispatchResult {
    if (body.len > 0 and structure.firstInvalid(body) == null) return null;
    try printBodyProblem(body, "gtext body", stderr);
    return DispatchResult{ .error_exit = ExitCode.validation };
}

const EditMode = enum {
    append,
    rewrite,

    fn done(self: EditMode) []const u8 {
        return switch (self) {
            .append => "appended",
            .rewrite => "rewritten",
        };
    }

    fn would(self: EditMode) []const u8 {
        return switch (self) {
            .append => "append to",
            .rewrite => "rewrite",
        };
    }
};

/// Change an existing entry's body. The gid must exist and be active (not
/// soft-deleted); its project does not matter. The title is unchanged.
///
/// Without a path, append adds the chunks after the existing body (they must
/// form a valid body on their own, so they start with topics (upas)) and
/// rewrite replaces the whole body. With a path, the chunk starts with the
/// target line, restated or renamed; append keeps the target's children and
/// adds the chunk's after them, rewrite replaces them (see
/// `structure.appendAt` / `structure.rewriteAt`).
///
/// The result is canonical and validated as a whole before saving; on any
/// error the stored body is left untouched.
fn editEntryNonInteractive(
    allocator: std.mem.Allocator,
    gid: []const u8,
    path_text: ?[]const u8,
    content_args: [][]const u8,
    mode: EditMode,
    dry_run: bool,
    stderr: anytype,
) !DispatchResult {
    // Resolve the gid via getGentryWithBody so soft-deleted rows are excluded
    // (the underlying query filters `deleted_at IS NULL`).
    const entry = (try sqlite.getGentryWithBody(allocator, gid)) orelse {
        say.notFound(stderr, "entry", gid);
        return .{ .error_exit = ExitCode.not_found };
    };
    defer {
        allocator.free(entry.id);
        allocator.free(entry.text);
        if (entry.content) |c| allocator.free(c);
    }

    const chunk_result = try resolveAndValidateContent(allocator, content_args, stderr, path_text == null);
    const chunk = switch (chunk_result) {
        .ok => |b| b,
        .err => |e| return e,
    };
    defer allocator.free(chunk);

    const existing = try structure.canonicalize(allocator, entry.content orelse "");
    defer allocator.free(existing);

    const new_body: []u8 = blk: {
        if (path_text) |pt| {
            switch (try editAtPath(allocator, existing, pt, chunk, mode, stderr)) {
                .ok => |b| break :blk b,
                .err => |e| return e,
            }
        }
        break :blk switch (mode) {
            .rewrite => try allocator.dupe(u8, chunk),
            .append => if (existing.len == 0)
                try allocator.dupe(u8, chunk)
            else
                try std.mem.concat(allocator, u8, &.{ existing, "\n", chunk }),
        };
    };
    defer allocator.free(new_body);

    if (new_body.len > CONTENT_MAX_BYTES) {
        say.err(stderr, "body for '{s}' would exceed {d} bytes", .{ gid, CONTENT_MAX_BYTES });
        return .{ .error_exit = ExitCode.validation };
    }
    if (try validateGtextBody(new_body, stderr)) |err_result| return err_result;

    if (dry_run) {
        try say.dryRun(std.io.getStdOut().writer(), "{s} entry: {s}", .{ mode.would(), gid });
        return .handled;
    }
    try sqlite.saveGtext(gid, new_body);
    try say.result(std.io.getStdOut().writer(), "entry {s}: {s}", .{ mode.done(), gid });
    return .handled;
}

const PathTarget = union(enum) {
    ok: structure.Target,
    err: DispatchResult,
};

/// Parse the path text that follows an entry path's gid and find the line it
/// names in the canonical `body`, printing a specific error when it names
/// none or several. Steps are counted from 1, the first after the gid.
fn resolveCliPath(
    allocator: std.mem.Allocator,
    body: []const u8,
    path_text: []const u8,
    stderr: anytype,
) !PathTarget {
    const buf = try allocator.alloc(u8, path_text.len);
    defer allocator.free(buf);
    const path = structure.parsePath(path_text, buf) catch |err| {
        say.err(stderr, "invalid path '{s}': {s}", .{ path_text, pathErrorText(err) });
        return .{ .err = .{ .error_exit = ExitCode.validation } };
    };

    var failed_step: usize = 0;
    const target = structure.resolvePathAt(body, &path, &failed_step) catch |err| {
        const step = path.steps[failed_step];
        switch (err) {
            error.PathNotFound => {
                say.err(stderr, "path step {d} '{s}' matches no line {s}", .{
                    failed_step + 1,
                    step,
                    if (failed_step == 0) "at the top level" else "under the previous step",
                });
                return .{ .err = .{ .error_exit = ExitCode.not_found } };
            },
            error.PathAmbiguous => {
                say.err(stderr, "path step {d} '{s}' matches more than one line; rename one so each step is unique among its siblings", .{
                    failed_step + 1, step,
                });
                return .{ .err = .{ .error_exit = ExitCode.validation } };
            },
        }
    };
    return .{ .ok = target };
}

const PathEdit = union(enum) {
    ok: []u8,
    err: DispatchResult,
};

/// Apply an append or rewrite at `path_text` to the canonical `body`. The
/// result is canonical (owned by the caller) but not yet validated.
fn editAtPath(
    allocator: std.mem.Allocator,
    body: []const u8,
    path_text: []const u8,
    chunk: []const u8,
    mode: EditMode,
    stderr: anytype,
) !PathEdit {
    const target = switch (try resolveCliPath(allocator, body, path_text, stderr)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    const edited = (switch (mode) {
        .append => structure.appendAt(allocator, body, target, chunk),
        .rewrite => structure.rewriteAt(allocator, body, target, chunk),
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        say.err(stderr, "{s} at '{s}' rejected: {s}", .{ @tagName(mode), path_text, editErrorText(err, target.line.line_type) });
        return .{ .err = .{ .error_exit = ExitCode.validation } };
    };
    defer allocator.free(edited);
    return .{ .ok = try structure.canonicalize(allocator, edited) };
}

fn pathErrorText(err: structure.PathError) []const u8 {
    return switch (err) {
        error.EmptyPath => "the path is empty",
        error.EmptyStep => "a step is empty ('/' at the start or end, or two in a row); write a literal '/' as \\/",
        error.BadEscape => "the only escapes are \\/ (a literal '/') and \\\\ (a literal '\\')",
        error.BadStep => "every step must be a whole line: 'name:', '[sentence]' or '|connection|'",
        error.BadChain => "steps must follow the nesting: a topic (upa), then a [sentence] or |connection|, then a topic (upa), and so on; a [sentence] can only be the last step",
        error.TooDeep => "the path is deeper than the deepest supported level",
        error.NoSpace => "the path is too long",
    };
}

fn editErrorText(err: structure.EditError, target_kind: structure.LineType) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.EmptyChunk => "the chunk is empty",
        error.ChunkRootMissing => "the chunk must start with the target line itself, not indented",
        error.ChunkHasSiblings => "only the chunk's first line may be unindented; every other line goes under it, indented",
        error.ChunkKindMismatch => switch (target_kind) {
            .topic => "the path names a topic (upa), so the chunk's first line must be a topic (upa) 'name:'",
            .sentence => "the path names a sentence, so the chunk must be a single '[sentence]' line",
            .connection => "the path names a connection, so the chunk's first line must be a '|connection|'",
            .empty, .invalid => "the chunk's first line must be the same kind as the target line",
        },
    };
}

/// Merge the bodies of `source_gids` (active entries of any project) into a
/// single new entry in `project_id` with `title`, then soft-delete each
/// source. Bodies are concatenated at top-level node boundaries (canonical
/// form + single newline between sources) and the result is gtext-validated
/// before any DB write. The title is prefix-validated against `project_id`'s
/// allowed prefixes.
fn combineEntries(
    allocator: std.mem.Allocator,
    project_id: i64,
    project_name: []const u8,
    source_gids: [][]const u8,
    title: []const u8,
    dry_run: bool,
    stderr: anytype,
) !DispatchResult {
    const prefix_ok = try sqlite.isPrefixAllowed(project_id, title);
    if (!prefix_ok) {
        prefixRefused(stderr, title, project_name);
        return .{ .error_exit = ExitCode.validation };
    }

    // Fetch every source up front. We free everything via defer regardless of
    // outcome to avoid double frees and to keep cleanup uniform across the
    // success/error branches.
    var entries = std.ArrayList(sqlite.GentryWithBody).init(allocator);
    defer {
        for (entries.items) |e| {
            allocator.free(e.id);
            allocator.free(e.text);
            if (e.content) |c| allocator.free(c);
        }
        entries.deinit();
    }

    // Detect duplicate gids in the source list so we don't silently merge a
    // body twice or attempt to soft-delete the same row twice.
    for (source_gids, 0..) |gid, idx| {
        if (gid.len == 0) {
            say.err(stderr, "-g/--gid #{d} needs a gid", .{idx + 1});
            return .{ .error_exit = ExitCode.validation };
        }
        for (source_gids[0..idx]) |earlier| {
            if (std.mem.eql(u8, earlier, gid)) {
                say.err(stderr, "-g/--gid '{s}' given more than once", .{gid});
                return .{ .error_exit = ExitCode.validation };
            }
        }

        const entry = (try sqlite.getGentryWithBody(allocator, gid)) orelse {
            say.notFound(stderr, "entry", gid);
            return .{ .error_exit = ExitCode.not_found };
        };
        // Append before any further failure so the deferred cleanup owns it.
        try entries.append(entry);
    }

    // Build the combined body: each source in canonical form, joined by a
    // single "\n" so their top-level topics (upas) stay at the top level.
    var combined_list = std.ArrayList(u8).init(allocator);
    defer combined_list.deinit();
    for (entries.items, 0..) |e, idx| {
        const body = try structure.canonicalize(allocator, e.content orelse "");
        defer allocator.free(body);
        if (body.len == 0) {
            say.err(stderr, "entry '{s}' has no body to combine", .{e.id});
            return .{ .error_exit = ExitCode.validation };
        }
        if (idx != 0) try combined_list.append('\n');
        try combined_list.appendSlice(body);
        if (combined_list.items.len > CONTENT_MAX_BYTES) {
            say.err(stderr, "combined body exceeds {d} bytes", .{CONTENT_MAX_BYTES});
            return .{ .error_exit = ExitCode.validation };
        }
    }
    const combined = combined_list.items;

    if (try validateGtextBody(combined, stderr)) |err_result| return err_result;

    // Build the per-source gid slice for the atomic helper. The combine write
    // (new gentry + new gtext + source soft-deletes) runs in a single
    // transaction so a mid-flight failure rolls back cleanly.
    var src_gid_slice = try allocator.alloc([]const u8, entries.items.len);
    defer allocator.free(src_gid_slice);
    for (entries.items, 0..) |e, idx| src_gid_slice[idx] = e.id;

    const next_n = sqlite.getNextGidNumber() catch 1;
    const new_gid = try std.fmt.allocPrint(allocator, "g{d:0>8}", .{next_n});
    defer allocator.free(new_gid);
    if (dry_run) {
        try say.dryRun(std.io.getStdOut().writer(), "combine entry: {s} (in {s}, from {d} entries)", .{
            new_gid, project_name, src_gid_slice.len,
        });
        return .handled;
    }
    try sqlite.combineGentriesAtomic(new_gid, title, combined, project_id, src_gid_slice);

    try say.result(std.io.getStdOut().writer(), "entry combined: {s} (in {s}, from {d} entries)", .{
        new_gid, project_name, src_gid_slice.len,
    });
    return .handled;
}

/// `am prune [-n]`: remove every line that is invalid where it stands
/// from every active entry in every active project, repeating until none
/// remain, and store the bodies in canonical form. Entries are kept even when
/// their body ends up empty, and keep their updated time (this is
/// maintenance, not an edit). With -n/--dry-run, nothing is saved.
fn cmdPrune(allocator: std.mem.Allocator, sub: [][]const u8, stderr: anytype) !DispatchResult {
    var dry_run = false;
    for (sub) |a| {
        if (isFlag(a, "-n", "--dry-run")) {
            if (dry_run) {
                say.givenTwice(stderr, "-n/--dry-run");
            } else {
                dry_run = true;
                continue;
            }
        } else {
            try refuseWord(stderr, a, "prune");
        }
        say.usage(stderr, "am prune [-n]", .{});
        return .{ .error_exit = ExitCode.validation };
    }

    const command = "am prune";
    say.stage(stderr, .start, command, dry_run);
    errdefer say.stage(stderr, .failed, command, dry_run);
    const out = std.io.getStdOut().writer();
    const projects = try sqlite.listProjects(allocator, false);
    defer {
        for (projects) |p| allocator.free(p.name);
        allocator.free(projects);
    }

    var scanned: usize = 0;
    var changed: usize = 0;
    var removed_total: usize = 0;
    var log = std.ArrayList(u8).init(allocator);
    defer log.deinit();

    for (projects) |p| {
        const entries = try sqlite.listGentriesByProject(allocator, p.id);
        defer {
            for (entries) |e| {
                allocator.free(e.id);
                allocator.free(e.text);
            }
            allocator.free(entries);
        }
        for (entries) |e| {
            scanned += 1;
            const body = (try sqlite.loadGtext(allocator, e.id)) orelse continue;
            defer allocator.free(body);
            log.clearRetainingCapacity();
            const pruned = try structure.pruneInvalid(allocator, body, &log);
            defer allocator.free(pruned.body);
            if (std.mem.eql(u8, pruned.body, body)) continue;

            changed += 1;
            removed_total += pruned.removed;
            if (dry_run) {
                if (pruned.removed == 0) {
                    try say.dryRun(out, "prune entry: {s} (in {s}, reformatted)", .{ e.id, p.name });
                } else {
                    try say.dryRun(out, "prune entry: {s} (in {s}, {d} invalid lines removed)", .{ e.id, p.name, pruned.removed });
                }
            } else if (pruned.removed == 0) {
                try say.result(out, "entry pruned: {s} (in {s}, reformatted)", .{ e.id, p.name });
            } else {
                try say.result(out, "entry pruned: {s} (in {s}, {d} invalid lines removed)", .{ e.id, p.name, pruned.removed });
            }
            if (pruned.removed > 0) {
                var lines = std.mem.splitScalar(u8, std.mem.trimRight(u8, log.items, "\n"), '\n');
                while (lines.next()) |l| try out.print("    - {s}\n", .{l});
            }
            // Saving with the entry's own updated time leaves it unchanged.
            if (!dry_run) try sqlite.saveGtextAt(e.id, pruned.body, e.updated_at);
        }
    }

    if (dry_run) {
        try say.dryRun(out, "prune entries: {d} of {d} ({d} invalid lines removed)", .{ changed, scanned, removed_total });
    } else {
        try say.result(out, "entries pruned: {d} of {d} ({d} invalid lines removed)", .{ changed, scanned, removed_total });
    }
    say.stage(stderr, .done, command, dry_run);
    return .handled;
}

// ---------------------------------------------------------------------------
// `am find` — by meaning (flow), or by exact text with -e/--exact
// ---------------------------------------------------------------------------

/// Options of `am find` that only the search by meaning takes (the exact
/// search writes nothing, so it has no dry run), and those that only the
/// exact search takes.
const MEANING_ONLY_OPTIONS = [_][]const u8{ "-dg", "--diagnostics", "-n", "--dry-run" };
const EXACT_ONLY_OPTIONS = [_][]const u8{ "-b", "--body", "-cs", "--case-sensitive" };

/// The first option of `words` (before `--`) named in `names`, written
/// `<name>` or `<name>=...`, or null.
fn firstOptionOf(words: []const []const u8, names: []const []const u8) ?[]const u8 {
    for (words) |word| {
        if (std.mem.eql(u8, word, "--")) return null;
        for (names) |name| {
            if (!std.mem.startsWith(u8, word, name)) continue;
            if (word.len == name.len or word[name.len] == '=') return name;
        }
    }
    return null;
}

/// `am find "<string>" ...`: -e/--exact picks the search. Without it: by
/// meaning (`am embed`/`am find` in the flow module, with -p/--project,
/// -dg/--diagnostics, -n/--dry-run). With it: the entries whose title
/// (or body) contains the text (`cmdExactFind`, with -p/--project,
/// -b/--body and -cs/--case-sensitive). `args` starts with `find`. Help is
/// the flow module's.
fn cmdFind(allocator: std.mem.Allocator, args: [][]const u8, stderr: anytype) !DispatchResult {
    // `am find correct ...`; the word `correct` itself is searched for
    // after `--` (`am find -- correct`).
    if (args.len > 1 and std.mem.eql(u8, args[1], "correct")) {
        if (helpRequested(args[2..])) {
            var help_argv = [_][]const u8{ "find", "--help" };
            return try cmdFlow(allocator, &help_argv, stderr);
        }
        return try cmdFindCorrect(allocator, args[2..], stderr);
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var rest = std.ArrayList([]const u8).init(arena.allocator());
    try rest.append(args[0]);

    var exact = false;
    var after_dashes = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const word = args[i];
        if (!after_dashes) {
            if (std.mem.eql(u8, word, "--")) {
                after_dashes = true;
            } else if (isFlag(word, "-e", "--exact")) {
                if (exact) {
                    say.err(stderr, "-e/--exact given more than once", .{});
                    return .{ .error_exit = ExitCode.validation };
                }
                exact = true;
                continue;
            } else if (takesValue(word) and i + 1 < args.len) {
                // An option's value stays with it, whatever it looks like.
                try rest.append(word);
                i += 1;
            }
        }
        try rest.append(args[i]);
    }

    if (helpRequested(rest.items[1..])) {
        var help_argv = [_][]const u8{ "find", "--help" };
        return try cmdFlow(allocator, &help_argv, stderr);
    }

    if (!exact) {
        if (firstOptionOf(rest.items[1..], &EXACT_ONLY_OPTIONS)) |name| {
            say.notTaken(stderr, name, "am find (by meaning)", "am find -e");
            return .{ .error_exit = ExitCode.validation };
        }
        return try cmdFlow(allocator, rest.items, stderr);
    }

    if (firstOptionOf(rest.items[1..], &MEANING_ONLY_OPTIONS)) |name| {
        say.notTaken(stderr, name, "am find -e", "am find by meaning");
        return .{ .error_exit = ExitCode.validation };
    }
    if (!try initEntryDatabase(stderr)) return .{ .error_exit = ExitCode.data_error };
    return try cmdExactFind(allocator, rest.items[1..], stderr);
}

/// What `am find -e` was asked for.
const ExactFindArgs = struct {
    text: []const u8,
    project: ?[]const u8 = null,
    kind: sqlite.ExactFindKind = .title,
    case_sensitive: bool = false,
};

/// Read the words of `am find -e` (without `-e`): one text, `-p <name>`
/// (`--project <name>`, `--project=<name>`), -b/--body and
/// -cs/--case-sensitive, each at most once. After `--` the text may start
/// with '-'. Returns null after printing what is wrong.
fn parseExactFindArgs(sub: []const []const u8, stderr: anytype) !?ExactFindArgs {
    var text: ?[]const u8 = null;
    var parsed = ExactFindArgs{ .text = "" };
    var after_dashes = false;

    var i: usize = 0;
    while (i < sub.len) : (i += 1) {
        const a = sub[i];
        if (!after_dashes) {
            if (std.mem.eql(u8, a, "--")) {
                after_dashes = true;
                continue;
            }
            if (optionValue(sub, &i, "--project") orelse optionValue(sub, &i, "-p")) |match| {
                if (parsed.project != null) {
                    say.err(stderr, "-p/--project given more than once", .{});
                    return null;
                }
                const value = match.value orelse "";
                if (value.len == 0) {
                    say.err(stderr, "-p/--project needs a project name", .{});
                    return null;
                }
                parsed.project = value;
                continue;
            }
            if (isFlag(a, "-b", "--body")) {
                if (parsed.kind == .content) {
                    say.err(stderr, "-b/--body given more than once", .{});
                    return null;
                }
                parsed.kind = .content;
                continue;
            }
            if (isFlag(a, "-cs", "--case-sensitive")) {
                if (parsed.case_sensitive) {
                    say.err(stderr, "-cs/--case-sensitive given more than once", .{});
                    return null;
                }
                parsed.case_sensitive = true;
                continue;
            }
            if (std.mem.startsWith(u8, a, "-")) {
                try refuseWord(stderr, a, "find");
                return null;
            }
        }
        if (text != null) {
            say.unexpectedArgument(stderr, a, "find takes one text; quote it", "am find");
            return null;
        }
        text = a;
    }

    parsed.text = text orelse "";
    if (parsed.text.len == 0) {
        say.err(stderr, "a search string is required for am find", .{});
        say.usage(stderr, "am find \"<text>\" -e [-p <project>] [-b] [-cs]", .{});
        return null;
    }
    return parsed;
}

const OptionValue = struct {
    name: []const u8,
    /// Null when the option is the last word and has no `=`.
    value: ?[]const u8,
};

/// `sub[i.*]` as `<name>=<value>` or `<name> <value>` (moving `i` past the
/// value); null when it is not option `name`.
fn optionValue(sub: []const []const u8, i: *usize, name: []const u8) ?OptionValue {
    const a = sub[i.*];
    if (!std.mem.startsWith(u8, a, name)) return null;
    const rest = a[name.len..];
    if (rest.len > 0) {
        if (rest[0] != '=') return null;
        return .{ .name = name, .value = rest[1..] };
    }
    if (i.* + 1 >= sub.len) return .{ .name = name, .value = null };
    i.* += 1;
    return .{ .name = name, .value = sub[i.*] };
}

/// `am find "<text>" -e [-p <project>] [-b] [-cs]`: entries whose title
/// (with -b, title or body) contains the text, newest first.
/// Case-insensitive unless -cs. Plain text search: no model, so
/// policy.flow_enabled does not apply.
fn cmdExactFind(allocator: std.mem.Allocator, sub: []const []const u8, stderr: anytype) !DispatchResult {
    const parsed = (try parseExactFindArgs(sub, stderr)) orelse return .{ .error_exit = ExitCode.validation };

    var project_id: ?i64 = null;
    if (parsed.project) |name| {
        project_id = (try sqlite.getProjectByName(name)) orelse {
            say.notFound(stderr, "project", name);
            return .{ .error_exit = ExitCode.not_found };
        };
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const matches = try sqlite.exactFind(arena.allocator(), project_id, parsed.text, parsed.kind, parsed.case_sensitive);

    const out = std.io.getStdOut().writer();
    if (matches.len == 0) try out.writeAll("(no matches)\n");
    for (matches) |m| try out.print("{s}  {s}  {s}\n", .{ m.project, m.id, m.title });
    return .handled;
}

const FIND_CORRECT_USAGE =
    "am: usage: am find correct --id <find id> -cn <entry path> [-cn <entry path> ...] [-n]\n";

/// `am find correct --id <find id> -cn <entry path> [-cn ...] [-n]`: the
/// nodes find <find id> should have returned, saved to the find log as
/// confirmed corrections, what `/correction` and `/confirm` in the TUI do.
/// Each entry path names a line (`<gid>/<path>`); its node is the topic the
/// line belongs to. A node the find returned is saved as it was found (as
/// `/correct` on a finding), any other as it is now (as `::correct`). The
/// find must have finished; a node is listed once. A find corrected before
/// has its corrections replaced. The next `am find` learns from them.
fn cmdFindCorrect(allocator: std.mem.Allocator, words: []const []const u8, stderr: anytype) !DispatchResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var id_text: ?[]const u8 = null;
    var paths = std.ArrayList([]const u8).init(a);
    var dry_run = false;
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const word = words[i];
        if (isFlag(word, "-n", "--dry-run")) {
            if (dry_run) {
                say.err(stderr, "-n/--dry-run given more than once", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            dry_run = true;
        } else if (optionValue(words, &i, "--id")) |found| {
            if (id_text != null) {
                say.err(stderr, "--id given more than once", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            id_text = found.value orelse "";
        } else if (optionValue(words, &i, "--correct-nodes") orelse optionValue(words, &i, "-cn")) |found| {
            const value = found.value orelse "";
            if (value.len == 0) {
                say.err(stderr, "-cn/--correct-nodes needs an entry path (<gid>/<path>)", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            try paths.append(value);
        } else if (std.mem.startsWith(u8, word, "-")) {
            try refuseWord(stderr, word, "find");
            return .{ .error_exit = ExitCode.validation };
        } else {
            say.unexpectedArgument(stderr, word, "each node is its own -cn <entry path>", "am find correct");
            return .{ .error_exit = ExitCode.validation };
        }
    }
    const text = id_text orelse {
        say.err(stderr, "--id <find id> is required for am find correct", .{});
        try stderr.writeAll(FIND_CORRECT_USAGE);
        return .{ .error_exit = ExitCode.validation };
    };
    const find_id = std.fmt.parseInt(i64, text, 10) catch {
        say.err(stderr, "--id needs a find id (a number; `am log -y find` lists them), not '{s}'", .{text});
        return .{ .error_exit = ExitCode.validation };
    };
    if (paths.items.len == 0) {
        say.err(stderr, "-cn/--correct-nodes <entry path> is required for am find correct (one per node)", .{});
        try stderr.writeAll(FIND_CORRECT_USAGE);
        return .{ .error_exit = ExitCode.validation };
    }

    if (!try initEntryDatabase(stderr)) return .{ .error_exit = ExitCode.data_error };
    const find = (try sqlite.loadFind(a, find_id)) orelse {
        say.err(stderr, "find '{d}' not found", .{find_id});
        return .{ .error_exit = ExitCode.not_found };
    };
    if (find.status != .done) {
        say.err(stderr, "find '{d}' did not finish (status: {s}); only a finished find can be corrected", .{
            find_id, @tagName(find.status),
        });
        return .{ .error_exit = ExitCode.validation };
    }
    var items = std.ArrayList(sqlite.FindCorrection).init(a);
    var as_found = std.ArrayList(bool).init(a);
    for (paths.items) |path_text| {
        const taken = switch (try correctionNode(a, path_text, find.results, stderr)) {
            .ok => |c| c,
            .err => |e| return e,
        };
        const item = taken.item;
        for (items.items) |earlier| {
            if (earlier.node.sameNode(item.node)) {
                say.err(stderr, "'{s}' names a node that is in the list already ({s}/{s})", .{
                    path_text, item.node.gid, item.node.path,
                });
                return .{ .error_exit = ExitCode.validation };
            }
        }
        try items.append(item);
        try as_found.append(taken.as_found);
    }

    const out = std.io.getStdOut().writer();
    // A find corrected before: its corrections are replaced.
    const again: []const u8 = if (find.corrected) ", replacing its earlier corrections" else "";
    if (dry_run) {
        try say.dryRun(out, "correct find: {d} ({d} nodes{s})", .{ find_id, items.items.len, again });
    } else {
        try sqlite.saveFindCorrections(find_id, items.items);
        try say.result(out, "find corrected: {d} ({d} nodes{s})", .{ find_id, items.items.len, again });
    }
    for (items.items, as_found.items) |item, found| {
        const tag: []const u8 = if (found) "  (as found)" else "";
        try out.print("  {s}  {s}/{s}  {s}{s}\n", .{ item.project_name, item.node.gid, item.node.path, item.node.title, tag });
    }
    return .handled;
}

const CorrectionNode = union(enum) {
    ok: struct {
        item: sqlite.FindCorrection,
        /// One of the find's results, kept as it was found.
        as_found: bool,
    },
    err: DispatchResult,
};

/// The node the entry path `text` names, the way the TUI's corrections
/// page takes it: a node the find returned (one of `results`) as it was
/// found, like `/correct` on a finding, so it holds even when its entry
/// was changed or deleted since; any other node as `::correct` takes it,
/// from the entry as it is now: the topic the line belongs to (a sentence
/// or connection belongs to its topic), with the path, excerpt and
/// fingerprint `am find` gives it. Everything belongs to `a`.
fn correctionNode(a: std.mem.Allocator, text: []const u8, results: []const sqlite.FindResult, stderr: anytype) !CorrectionNode {
    const ep = structure.splitEntryPath(text) catch |err| {
        say.err(stderr, "invalid path '{s}': {s}", .{ text, entryPathErrorText(err) });
        return .{ .err = .{ .error_exit = ExitCode.validation } };
    };
    const path_text = ep.path orelse {
        say.err(stderr, "'{s}' names a whole entry; name a line in it: <gid>/<path>", .{text});
        return .{ .err = .{ .error_exit = ExitCode.validation } };
    };
    // Written as the find printed it: the result itself.
    for (results) |r| {
        if (std.mem.eql(u8, r.node.gid, ep.gid) and std.mem.eql(u8, r.node.path, path_text)) {
            return .{ .ok = .{ .item = .{ .node = r.node, .project_name = r.project_name }, .as_found = true } };
        }
    }
    const entry = (try sqlite.getGentryWithBody(a, ep.gid)) orelse {
        say.err(stderr, "entry '{s}' not found (and '{s}' is none of the find's results)", .{ ep.gid, text });
        return .{ .err = .{ .error_exit = ExitCode.not_found } };
    };
    const body = try structure.canonicalize(a, entry.content orelse "");
    const target = switch (try resolveCliPath(a, body, path_text, stderr)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    const texts = try flow.retrieval.nodeTexts(a, entry.text, body);
    const index = (try gtext_parser.outline.nodeIndexAt(a, body, target.line.start)) orelse texts.len;
    if (index >= texts.len) {
        say.err(stderr, "'{s}' is on a line that belongs to no topic", .{text});
        return .{ .err = .{ .error_exit = ExitCode.validation } };
    }
    const node_text = texts[index];
    const project: []const u8 = if (entry.project_id) |pid|
        (if (try sqlite.getProjectById(a, pid)) |p| p.name else "")
    else
        "";
    const now = sqlite.FindCorrection{
        .node = .{
            .gid = entry.id,
            .node_index = @intCast(index),
            .path = node_text.path,
            .title = entry.text,
            .excerpt = node_text.excerpt,
            .fingerprint = flow.retrieval.contentHash(node_text.text),
        },
        .project_name = project,
    };
    // A line of a topic the find returned (written another way, or a
    // sentence under it): that result, as it was found.
    for (results) |r| {
        if (r.node.sameNode(now.node)) {
            return .{ .ok = .{ .item = .{ .node = r.node, .project_name = r.project_name }, .as_found = true } };
        }
    }
    return .{ .ok = .{ .item = now, .as_found = false } };
}

// ---------------------------------------------------------------------------
// `am prefix ...` — the global prefixes, or one project's with -p
// ---------------------------------------------------------------------------

const PREFIX_USAGE =
    "am: usage: am prefix list [-p <project>] [-i]\n" ++
    "           am prefix add \"<phrase>\" [-p <project>] [-n]\n" ++
    "           am prefix remove \"<phrase>\" [-p <project>] [-n]\n" ++
    "           am prefix reset [-p <project>] [-n]\n";

const PrefixVerb = enum { list, add, remove, reset };

/// `am prefix list|add|remove|reset ["<phrase>"] [-p <project>]`. Without
/// -p/--project it works on the global prefixes (`project.default_prefixes`
/// in the config file in force): what a new project starts with and what
/// `am prefix reset -p <project>` gives a project back. With -p it works on
/// that project's own list, which titles of its entries are checked against.
/// `list` takes -i/--inspect; the others -n/--dry-run.
fn cmdPrefix(allocator: std.mem.Allocator, sub: [][]const u8, stderr: anytype) !DispatchResult {
    if (sub.len == 0) {
        say.err(stderr, "a subcommand (list, add, remove or reset) is required for am prefix", .{});
        try stderr.writeAll(PREFIX_USAGE);
        return .{ .error_exit = ExitCode.validation };
    }
    const verb = std.meta.stringToEnum(PrefixVerb, sub[0]) orelse {
        say.unknownCommand(stderr, sub[0], "am prefix");
        return .{ .error_exit = ExitCode.validation };
    };
    var cmd_buf: [24]u8 = undefined;
    const command = std.fmt.bufPrint(&cmd_buf, "am prefix {s}", .{@tagName(verb)}) catch "am prefix";
    const takes_phrase = verb == .add or verb == .remove;

    var project: ?[]const u8 = null;
    var phrase_word: ?[]const u8 = null;
    var inspect = false;
    var dry_run = false;
    var i: usize = 1;
    while (i < sub.len) : (i += 1) {
        const word = sub[i];
        if (isFlag(word, "-i", "--inspect")) {
            if (verb != .list) {
                say.notTaken(stderr, "-i/--inspect", command, "am prefix list");
                return .{ .error_exit = ExitCode.validation };
            }
            if (inspect) {
                say.err(stderr, "-i/--inspect given more than once", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            inspect = true;
        } else if (isFlag(word, "-n", "--dry-run")) {
            if (verb == .list) {
                say.notTaken(stderr, "-n/--dry-run", command, "am prefix add, remove and reset");
                return .{ .error_exit = ExitCode.validation };
            }
            if (dry_run) {
                say.err(stderr, "-n/--dry-run given more than once", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            dry_run = true;
        } else if (optionValue(sub, &i, "--project") orelse optionValue(sub, &i, "-p")) |found| {
            if (project != null) {
                say.err(stderr, "-p/--project given more than once", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            const value = found.value orelse "";
            if (value.len == 0) {
                say.err(stderr, "-p/--project needs a project name", .{});
                return .{ .error_exit = ExitCode.validation };
            }
            project = value;
        } else if (takes_phrase and phrase_word == null and !std.mem.startsWith(u8, word, "-")) {
            phrase_word = word;
        } else {
            try refuseWord(stderr, word, "prefix");
            return .{ .error_exit = ExitCode.validation };
        }
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var phrase: []const u8 = "";
    if (takes_phrase) {
        const raw = phrase_word orelse {
            say.err(stderr, "a phrase is required for {s}", .{command});
            say.usage(stderr, "{s} \"<phrase>\" [-p <project>] [-n]", .{command});
            return .{ .error_exit = ExitCode.validation };
        };
        phrase = try normalisePhrase(a, raw);
        if (verb == .add and (phrase.len == 0 or phrase.len > 64)) {
            say.err(stderr, "prefix phrase must be 1..64 characters after trimming", .{});
            return .{ .error_exit = ExitCode.validation };
        }
    }

    const change = PrefixChange{ .verb = verb, .phrase = phrase, .dry_run = dry_run };
    const name = project orelse return try globalPrefix(a, change, stderr);
    const project_id = (try sqlite.getProjectByName(name)) orelse {
        say.notFound(stderr, "project", name);
        return .{ .error_exit = ExitCode.not_found };
    };
    return try projectPrefix(a, change, project_id, name, inspect, stderr);
}

/// What one `am prefix` command asks for.
const PrefixChange = struct {
    verb: PrefixVerb,
    /// The trimmed phrase of add and remove; empty otherwise.
    phrase: []const u8,
    /// -n/--dry-run: every check, then say what would change.
    dry_run: bool,
};

/// `am prefix ...` without -p: the global list, kept in the config file in force
/// (a change made while am.default.json is in force goes to a new vin/am.json).
fn globalPrefix(a: std.mem.Allocator, change: PrefixChange, stderr: anytype) !DispatchResult {
    const verb = change.verb;
    const phrase = change.phrase;
    const current = app_config.defaultPrefixes();
    const out = std.io.getStdOut().writer();
    var next = std.ArrayList([]const u8).init(a);
    switch (verb) {
        .list => {
            for (current) |p| try out.print("{s}\n", .{p});
            return .handled;
        },
        .add => {
            for (current) |p| {
                if (std.mem.eql(u8, p, phrase)) {
                    say.err(stderr, "prefix '{s}' already exists (global)", .{phrase});
                    return .{ .error_exit = ExitCode.validation };
                }
            }
            try next.appendSlice(current);
            try next.append(phrase);
        },
        .remove => {
            var found = false;
            for (current) |p| {
                if (std.mem.eql(u8, p, phrase)) {
                    found = true;
                } else {
                    try next.append(p);
                }
            }
            if (!found) {
                say.err(stderr, "prefix '{s}' not found (global)", .{phrase});
                return .{ .error_exit = ExitCode.not_found };
            }
            if (next.items.len == 0) {
                say.err(stderr, "the global prefix list cannot be empty; add another phrase first", .{});
                return .{ .error_exit = ExitCode.validation };
            }
        },
        .reset => {
            const built_in = app_config.builtInPrefixes(a) catch |err| {
                say.err(stderr, "cannot read the built-in prefixes: {s}", .{@errorName(err)});
                return .{ .error_exit = ExitCode.data_error };
            };
            try next.appendSlice(built_in);
        },
    }
    const target = app_config.settingsTarget(a) catch |err| {
        say.err(stderr, "cannot read the configuration: {s}", .{@errorName(err)});
        return .{ .error_exit = ExitCode.data_error };
    };
    if (change.dry_run) {
        switch (verb) {
            .list => unreachable,
            .add => try say.dryRun(out, "add prefix: {s} (global)", .{phrase}),
            .remove => try say.dryRun(out, "remove prefix: {s} (global)", .{phrase}),
            .reset => try say.dryRun(out, "reset prefixes: global (to the built-in list)", .{}),
        }
        try upaupa_cmd.writeSettingsSwitch(out, target, true);
        return .handled;
    }
    app_config.setDefaultPrefixes(a, next.items) catch |err| {
        say.err(stderr, "cannot save the global prefixes: {s}", .{@errorName(err)});
        return .{ .error_exit = ExitCode.data_error };
    };
    switch (verb) {
        .list => unreachable,
        .add => try say.result(out, "prefix added: {s} (global)", .{phrase}),
        .remove => try say.result(out, "prefix removed: {s} (global)", .{phrase}),
        .reset => try say.result(out, "prefixes reset: global (to the built-in list)", .{}),
    }
    try upaupa_cmd.writeSettingsSwitch(out, target, false);
    return .handled;
}

/// `am prefix ... -p <project>`: that project's own list. `list` with
/// `inspect` also shows when each phrase was added.
fn projectPrefix(
    allocator: std.mem.Allocator,
    change: PrefixChange,
    project_id: i64,
    project_name: []const u8,
    inspect: bool,
    stderr: anytype,
) !DispatchResult {
    const verb = change.verb;
    const phrase = change.phrase;
    const prefixes = try sqlite.listPrefixes(allocator, project_id);
    defer {
        for (prefixes) |p| allocator.free(p.phrase);
        allocator.free(prefixes);
    }
    if (verb == .list) {
        const out = std.io.getStdOut().writer();
        if (prefixes.len == 0) try out.writeAll("(no prefixes)\n");
        for (prefixes) |p| {
            const tag: []const u8 = if (p.is_default) "  (default)" else "";
            try out.print("{s}{s}", .{ p.phrase, tag });
            if (inspect) try out.print("  added={d}", .{p.added_at});
            try out.writeByte('\n');
        }
        return .handled;
    }

    if (change.dry_run) {
        var listed = false;
        for (prefixes) |p| {
            if (std.mem.eql(u8, p.phrase, phrase)) listed = true;
        }
        const out = std.io.getStdOut().writer();
        switch (verb) {
            .list => unreachable,
            .add => {
                if (listed) {
                    say.err(stderr, "prefix '{s}' already exists ({s})", .{ phrase, project_name });
                    return .{ .error_exit = ExitCode.validation };
                }
                try say.dryRun(out, "add prefix: {s} ({s})", .{ phrase, project_name });
            },
            .remove => {
                if (!listed) {
                    say.err(stderr, "prefix '{s}' not found ({s})", .{ phrase, project_name });
                    return .{ .error_exit = ExitCode.not_found };
                }
                try say.dryRun(out, "remove prefix: {s} ({s})", .{ phrase, project_name });
            },
            .reset => try say.dryRun(out, "reset prefixes: {s} (to the global prefixes)", .{project_name}),
        }
        return .handled;
    }

    if (verb == .add) {
        sqlite.insertPrefix(project_id, phrase) catch |err| switch (err) {
            error.PrefixExists => {
                say.err(stderr, "prefix '{s}' already exists ({s})", .{ phrase, project_name });
                return .{ .error_exit = ExitCode.validation };
            },
            else => return err,
        };
        try say.result(std.io.getStdOut().writer(), "prefix added: {s} ({s})", .{ phrase, project_name });
        return .handled;
    }

    if (verb == .remove) {
        sqlite.deletePrefix(project_id, phrase) catch |err| switch (err) {
            error.PrefixNotFound => {
                say.err(stderr, "prefix '{s}' not found ({s})", .{ phrase, project_name });
                return .{ .error_exit = ExitCode.not_found };
            },
            else => return err,
        };
        try say.result(std.io.getStdOut().writer(), "prefix removed: {s} ({s})", .{ phrase, project_name });
        return .handled;
    }

    // reset: the project's list becomes the global prefixes again.
    try sqlite.resetPrefixes(project_id);
    try say.result(std.io.getStdOut().writer(), "prefixes reset: {s} (to the global prefixes)", .{project_name});
    return .handled;
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

/// Trim leading/trailing whitespace from a phrase. Caller frees the returned
/// slice with the same allocator.
fn normalisePhrase(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var start: usize = 0;
    while (start < raw.len and (raw[start] == ' ' or raw[start] == '\t')) : (start += 1) {}
    var end: usize = raw.len;
    while (end > start and (raw[end - 1] == ' ' or raw[end - 1] == '\t' or raw[end - 1] == '\r' or raw[end - 1] == '\n')) : (end -= 1) {}
    return try allocator.dupe(u8, raw[start..end]);
}

// ============================================================================
// Tests
// ============================================================================

test "normalisePhrase trims edges" {
    const allocator = std.testing.allocator;
    {
        const out = try normalisePhrase(allocator, "  hello  ");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("hello", out);
    }
    {
        const out = try normalisePhrase(allocator, "\thello world\n");
        defer allocator.free(out);
        try std.testing.expectEqualStrings("hello world", out);
    }
}

test "DispatchResult is non-zero-sized" {
    try std.testing.expect(@sizeOf(DispatchResult) > 0);
}

test {
    _ = help;
    _ = log_cmd;
}

test "--help and -h ask for help wherever an option can stand" {
    try std.testing.expect(helpRequested(&.{"--help"}));
    try std.testing.expect(helpRequested(&.{"-h"}));
    try std.testing.expect(helpRequested(&.{ "delete", "--help" }));
    try std.testing.expect(helpRequested(&.{ "prefix", "add", "-h" }));
    try std.testing.expect(helpRequested(&.{ "-t", "fix: x", "--help" }));
    try std.testing.expect(helpRequested(&.{ "g00000001", "-i", "-h" }));

    try std.testing.expect(!helpRequested(&.{}));
    try std.testing.expect(!helpRequested(&.{"notes"}));
    try std.testing.expect(!helpRequested(&.{"help"}));
    try std.testing.expect(!helpRequested(&.{"--helpful"}));
}

test "an option's value and a name after -- are not a request for help" {
    try std.testing.expect(!helpRequested(&.{ "-t", "--help", "-c", "-h" }));
    try std.testing.expect(!helpRequested(&.{ "-g", "g00000001", "--path", "--help" }));
    try std.testing.expect(!helpRequested(&.{ "delete", "--", "--help" }));
    // A flag left without its value is not help either.
    try std.testing.expect(!helpRequested(&.{"-c"}));
}

test "find: each search's own options" {
    try std.testing.expectEqualStrings("-dg", firstOptionOf(&.{ "x", "-dg", "f" }, &MEANING_ONLY_OPTIONS).?);
    try std.testing.expect(firstOptionOf(&.{ "x", "-ps" }, &MEANING_ONLY_OPTIONS) == null);
    try std.testing.expectEqualStrings("--diagnostics", firstOptionOf(&.{ "x", "--diagnostics=f" }, &MEANING_ONLY_OPTIONS).?);
    try std.testing.expectEqualStrings("-b", firstOptionOf(&.{ "x", "-b" }, &EXACT_ONLY_OPTIONS).?);
    try std.testing.expectEqualStrings("--case-sensitive", firstOptionOf(&.{"--case-sensitive"}, &EXACT_ONLY_OPTIONS).?);
    try std.testing.expect(firstOptionOf(&.{ "x", "--bodies" }, &EXACT_ONLY_OPTIONS) == null);
    try std.testing.expect(firstOptionOf(&.{ "x", "-p", "notes" }, &EXACT_ONLY_OPTIONS) == null);
    try std.testing.expect(firstOptionOf(&.{ "--", "-b" }, &EXACT_ONLY_OPTIONS) == null);

    // The value of -dg is not a request for help.
    try std.testing.expect(!helpRequested(&.{ "x", "-dg", "--help" }));
    try std.testing.expect(helpRequested(&.{ "x", "-e", "-h" }));
}

test "the value of an entry option is not a request for help" {
    try std.testing.expect(!helpRequested(&.{ "-p", "--help", "-t", "x" }));
    try std.testing.expect(helpRequested(&.{ "-p", "notes", "-t", "x", "--help" }));
    try std.testing.expect(!helpRequested(&.{ "x", "--project", "-h" }));
    try std.testing.expect(!helpRequested(&.{ "append", "--gid", "g1", "--path", "--help", "--content", "-h" }));
    try std.testing.expect(helpRequested(&.{ "delete", "--gid", "g1", "-h" }));
    try std.testing.expect(!helpRequested(&.{ "append", "-g", "--help", "-l", "-h" }));
}

test "entry options: short and long forms, repeats, and what is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();
    const all = [_]EntryOption{ .project, .title, .content, .gid, .path };

    const create = (try parseEntryArgs(a, &.{ "-p", "notes", "--title=fix: x", "-c", "a:", "--content", "b:" }, "am entry", &all, w)).?;
    try std.testing.expectEqualStrings("notes", create.project.?);
    try std.testing.expectEqualStrings("fix: x", create.title.?);
    try std.testing.expectEqual(@as(usize, 2), create.contents.items.len);
    try std.testing.expectEqualStrings("b:", create.contents.items[1]);

    const edit = (try parseEntryArgs(a, &.{ "--gid", "g00000001", "--path=topic:/|see|", "-c" }, "am entry append", &all, w)).?;
    try std.testing.expectEqualStrings("g00000001", edit.gids.items[0]);
    try std.testing.expectEqualStrings("topic:/|see|", edit.path.?);
    const short = (try parseEntryArgs(a, &.{ "-g", "g00000002", "-l", "topic:", "-c", "topic:" }, "am entry rewrite", &all, w)).?;
    try std.testing.expectEqualStrings("g00000002", short.gids.items[0]);
    try std.testing.expectEqualStrings("topic:", short.path.?);
    try std.testing.expect((try parseEntryArgs(a, &.{ "-l", "a:", "--path", "b:" }, "am entry append", &all, w)) == null);
    // A trailing option has an empty value.
    try std.testing.expectEqualStrings("", edit.contents.items[0]);

    const combine = (try parseEntryArgs(a, &.{ "--gid", "g1", "--gid=g2" }, "am entry combine", &all, w)).?;
    try std.testing.expectEqual(@as(usize, 2), combine.gids.items.len);

    try std.testing.expect((try parseEntryArgs(a, &.{ "-t", "x", "--title", "y" }, "am entry", &all, w)) == null);
    try std.testing.expect((try parseEntryArgs(a, &.{ "--path", "a:", "--path=b:" }, "am entry rewrite", &all, w)) == null);
    try std.testing.expect((try parseEntryArgs(a, &.{"-x"}, "am entry", &all, w)) == null);
    try std.testing.expect((try parseEntryArgs(a, &.{"--gidx=1"}, "am entry delete", &all, w)) == null);
    try std.testing.expect((try parseEntryArgs(a, &.{"g00000001"}, "am entry delete", &all, w)) == null);
    try std.testing.expect((try parseEntryArgs(a, &.{ "-p", "notes" }, "am entry delete", &.{.gid}, w)) == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        fbs.getWritten(),
        "am: error: -p/--project does not go with am entry delete (it goes with am entry create and combine)\n",
    ) != null);
    try std.testing.expect((try parseEntryArgs(a, &.{ "-t", "x", "-t", "y" }, "am entry create", &all, w)) == null);
    try std.testing.expect(std.mem.indexOf(u8, fbs.getWritten(), "am: error: -t/--title given more than once\n") != null);

    // -n/--dry-run goes with every one of them, once.
    try std.testing.expect((try parseEntryArgs(a, &.{ "-g", "g1", "-n" }, "am entry delete", &.{.gid}, w)).?.dry_run);
    try std.testing.expect((try parseEntryArgs(a, &.{ "--dry-run", "-g", "g1" }, "am entry delete", &.{.gid}, w)).?.dry_run);
    try std.testing.expect(!create.dry_run);
    try std.testing.expect((try parseEntryArgs(a, &.{ "-n", "-g", "g1", "--dry-run" }, "am entry delete", &.{.gid}, w)) == null);
}

test "exact find options: both forms, defaults, and what is refused" {
    var buf: [4096]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();

    const plain = (try parseExactFindArgs(&.{"Fix"}, w)).?;
    try std.testing.expectEqualStrings("Fix", plain.text);
    try std.testing.expect(plain.project == null);
    try std.testing.expectEqual(sqlite.ExactFindKind.title, plain.kind);
    try std.testing.expect(!plain.case_sensitive);

    const full = (try parseExactFindArgs(&.{ "--project", "notes", "fix", "--body", "--case-sensitive" }, w)).?;
    try std.testing.expectEqualStrings("notes", full.project.?);
    try std.testing.expectEqualStrings("fix", full.text);
    try std.testing.expectEqual(sqlite.ExactFindKind.content, full.kind);
    try std.testing.expect(full.case_sensitive);

    try std.testing.expectEqualStrings("notes", (try parseExactFindArgs(&.{ "x", "--project=notes" }, w)).?.project.?);
    const short = (try parseExactFindArgs(&.{ "-p", "notes", "x", "-b", "-cs" }, w)).?;
    try std.testing.expectEqualStrings("notes", short.project.?);
    try std.testing.expectEqual(sqlite.ExactFindKind.content, short.kind);
    try std.testing.expect(short.case_sensitive);

    // After `--` the text may start with '-'.
    try std.testing.expectEqualStrings("-b", (try parseExactFindArgs(&.{ "-cs", "--", "-b" }, w)).?.text);

    try std.testing.expect((try parseExactFindArgs(&.{ "a", "-b", "--body" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "-cs", "-cs" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "--case-sensitive=true" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "-p", "x", "--project=y" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "-ps" }, w)) == null);

    try std.testing.expect((try parseExactFindArgs(&.{}, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{""}, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "b" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "--kind=content" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "--project=" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "--project" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "--projects=x" }, w)) == null);
    try std.testing.expect((try parseExactFindArgs(&.{ "a", "--exact" }, w)) == null);
}

test "no short option means two things" {
    // Every short and long option of every command, as help documents them.
    const pairs = [_][2][]const u8{
        .{ "-h", "--help" },      .{ "-V", "--version" },        .{ "-u", "--upaupa" },     .{ "-cf", "--config" },
        .{ "-p", "--project" },   .{ "-t", "--title" },
        .{ "-c", "--content" },   .{ "-g", "--gid" },            .{ "-l", "--path" },       .{ "-i", "--inspect" },
        .{ "-d", "--deleted" },   .{ "-n", "--dry-run" },        .{ "-y", "--type" },       .{ "-s", "--session" },
        .{ "-lm", "--limit" },    .{ "-e", "--exact" },          .{ "-b", "--body" },       .{ "-cs", "--case-sensitive" },
        .{ "-dg", "--diagnostics" }, .{ "-a", "--all" },
        .{ "-cn", "--correct-nodes" },
    };
    for (pairs, 0..) |pair, n| {
        for (pairs[0..n]) |earlier| {
            try std.testing.expect(!std.mem.eql(u8, pair[0], earlier[0]));
            try std.testing.expect(!std.mem.eql(u8, pair[1], earlier[1]));
        }
        try std.testing.expect(std.mem.indexOf(u8, help.FULL_HELP_TEXT, pair[0]) != null);
        try std.testing.expect(std.mem.indexOf(u8, help.FULL_HELP_TEXT, pair[1]) != null);
    }
}

test "project delete and restore take one name, or one name after --" {
    try std.testing.expectEqualStrings("notes", projectNameOperand(&.{"notes"}).?);
    try std.testing.expectEqualStrings("--help", projectNameOperand(&.{ "--", "--help" }).?);
    try std.testing.expect(projectNameOperand(&.{}) == null);
    try std.testing.expect(projectNameOperand(&.{ "a", "b" }) == null);
    try std.testing.expect(projectNameOperand(&.{ "--", "a", "b" }) == null);
}

test "rejected -c line is quoted intact" {
    // The message quotes a slice of the combined body; it must be printed before the body is freed
    // (std.testing.allocator overwrites freed memory, so a use-after-free shows up as garbage).
    var buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var args = [_][]const u8{"plain words"};
    const result = try resolveAndValidateContent(std.testing.allocator, &args, fbs.writer(), true);
    try std.testing.expect(result == .err);
    try std.testing.expect(std.mem.indexOf(u8, fbs.getWritten(), "is invalid: 'plain words'") != null);
}

test "-c content is stored in canonical form" {
    var buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var args = [_][]const u8{ "  \ntopic:  ", "        [s]\t\n\n" };
    const result = try resolveAndValidateContent(std.testing.allocator, &args, fbs.writer(), true);
    defer if (result == .ok) std.testing.allocator.free(result.ok);
    try std.testing.expectEqualStrings("topic:\n\t[s]", result.ok);
}

test "empty names and blank content are rejected" {
    var buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var blank = [_][]const u8{" \n\t "};
    try std.testing.expect((try resolveAndValidateContent(std.testing.allocator, &blank, fbs.writer(), true)) == .err);
    var empty_name = [_][]const u8{"t:\n\t[ ]"};
    try std.testing.expect((try resolveAndValidateContent(std.testing.allocator, &empty_name, fbs.writer(), true)) == .err);
}

test "view text: title and path headers, body, blank line between views" {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const views = [_]EntryView{
        .{ .id = "g00000001", .title = "explain a", .path = "g00000001", .content = "a:\n\t[x]", .created_at = 0, .updated_at = 0 },
        .{ .id = "g00000002", .title = "explain b", .path = "g00000002/b:", .content = null, .created_at = 0, .updated_at = 0 },
    };
    try writeViews(fbs.writer(), &views);
    try std.testing.expectEqualStrings(
        "=== title: explain a\n=== path: g00000001\na:\n\t[x]\n\n=== title: explain b\n=== path: g00000002/b:\n",
        fbs.getWritten(),
    );
}

test "a chunk written at a path may start with a sentence" {
    var buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    var args = [_][]const u8{"[replacement]"};
    const result = try resolveAndValidateContent(std.testing.allocator, &args, fbs.writer(), false);
    defer if (result == .ok) std.testing.allocator.free(result.ok);
    try std.testing.expectEqualStrings("[replacement]", result.ok);
}
