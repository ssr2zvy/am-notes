const std = @import("std");
const config = @import("config");
const prompt = @import("prompt");
/// The one output format of every command (see `report`).
const say = @import("report").For("am");

// ============================================================================
// Config surface via `am upaupa`
//
// The file in force is the configuration: a `-cf` file (this run only),
// vin/am.json, or the shipped am.default.json (the default). Settings
// changes change only that value in it, except in the default, which is
// never written: the default is then copied to vin/am.json and the value
// changed there, in force from then on. `am upaupa config <path>` puts that
// file into vin/ as vin/am.json; `--default` removes it.
// Every switch of the file in force is said. Inspect/validate do NOT
// require a database.
// ============================================================================

const ValueType = enum { boolean };

const ConfigEntry = struct {
    key: []const u8,
    name: []const u8,
    description: []const u8,
    default_val: []const u8,
    value_type: ValueType,
};

/// Logging keys retained for compatibility with prior `am upaupa log_*`.
const CONFIG_ENTRIES = [_]ConfigEntry{
    .{ .key = "log_event", .name = "event logging", .description = "semantic events to events table", .default_val = "on", .value_type = .boolean },
    .{ .key = "log_trace", .name = "trace logging", .description = "raw ANSI + key bytes to screen_trace/key_trace", .default_val = "on", .value_type = .boolean },
    .{ .key = "log_snapshot", .name = "snapshot logging", .description = "cell-grid snapshots to screen_snapshots (trace already rebuilds the screen)", .default_val = "off", .value_type = .boolean },
};

/// Read a boolean logging value from effective config (fallback default).
pub fn isEnabled(key: []const u8, default: bool) bool {
    return config.loggingIsEnabled(key, default);
}

/// Run `am upaupa` (show effective config), validate, set logging keys
/// (`<key> on|off`), the nodepad, or install a config (`config <path>`);
/// the changes take -n/--dry-run. Returns exit code. Does not require SQLite.
pub fn run(allocator: std.mem.Allocator, all: [][]const u8, stderr: anytype) u8 {
    var words = std.ArrayList([]const u8).init(allocator);
    defer words.deinit();
    var dry_run = false;
    for (all) |word| {
        if (std.mem.eql(u8, word, "-n") or std.mem.eql(u8, word, "--dry-run")) {
            if (dry_run) {
                say.err(stderr, "-n/--dry-run given more than once", .{});
                return 1;
            }
            dry_run = true;
            continue;
        }
        words.append(word) catch return 3;
    }
    if (dry_run and words.items.len != 2) {
        var buf: [64]u8 = undefined;
        const command = if (words.items.len > 0)
            std.fmt.bufPrint(&buf, "am upaupa {s}", .{words.items[0]}) catch "am upaupa"
        else
            "am upaupa";
        say.notTaken(stderr, "-n/--dry-run", command, "am upaupa <key> on|off, nodepad <file> and config <path>|--default");
        return 1;
    }
    return runInner(allocator, words.items, dry_run, stderr) catch |err| {
        say.failed(stderr, "am upaupa", err);
        return 3;
    };
}

fn runInner(allocator: std.mem.Allocator, args: []const []const u8, dry_run: bool, stderr: anytype) !u8 {
    const out = std.io.getStdOut().writer();

    if (args.len == 0) {
        if (config.tryGet()) |cfg| {
            try config.writeInspect(out, cfg);
            try out.writeAll("\nLogging keys (writable):\n");
            for (CONFIG_ENTRIES) |entry| {
                const current = if (isEnabled(entry.key, true)) "on" else "off";
                try out.print("  {s: <16} {s: <5}  {s}\n", .{ entry.key, current, entry.description });
            }
            try out.print("\nnodepad (writable): {s}\n", .{config.nodepadPath() orelse "(not set)"});
            try out.writeAll("\nUsage: am upaupa <key> on|off [-n]\n" ++
                "       am upaupa nodepad [<file> [-n]]\n" ++
                "       am upaupa config [<path> | --default] [-n]\n" ++
                "       am upaupa validate\n");
            return 0;
        }
        say.err(stderr, "configuration not initialized", .{});
        return 3;
    }

    if (std.mem.eql(u8, args[0], NODEPAD_KEY)) return runNodepad(allocator, args[1..], dry_run, stderr, out);
    if (std.mem.eql(u8, args[0], CONFIG_WORD)) return runConfig(allocator, args[1..], dry_run, std.io.getStdIn().reader(), stderr, out);

    if (args.len == 1) {
        // A scalar JSON boolean is intentional: packaging must query the
        // validated effective policy, not grep configuration text.
        if (policyValue(args[0])) |enabled| {
            try out.print("{}\n", .{enabled});
            return 0;
        }
        if (std.mem.eql(u8, args[0], "validate")) {
            if (config.tryGet()) |cfg| {
                config.validateEffective(cfg) catch |err| {
                    say.err(stderr, "config validation failed: {s}", .{@errorName(err)});
                    return 1;
                };
                try say.result(out, "configuration validated: {s}", .{cfg.config_path});
                return 0;
            }
            say.err(stderr, "configuration not initialized", .{});
            return 3;
        }

        const key = args[0];
        const entry = findEntry(key);
        if (entry) |e| {
            const current = if (isEnabled(e.key, true)) "on" else "off";
            try out.print("{s}: {s}  ({s})\n", .{ e.key, current, e.description });
            return 0;
        }
        say.err(stderr, "unknown config key '{s}'. See `am upaupa --help`.", .{key});
        return 1;
    }

    if (args.len == 2) {
        const key = args[0];
        const val = args[1];
        const entry = findEntry(key);
        if (entry == null) {
            say.err(stderr, "unknown config key '{s}'. See `am upaupa --help`.", .{key});
            return 1;
        }
        const e = entry.?;
        switch (e.value_type) {
            .boolean => {
                if (!std.mem.eql(u8, val, "on") and !std.mem.eql(u8, val, "off")) {
                    say.err(stderr, "value must be 'on' or 'off' for {s}", .{e.key});
                    return 1;
                }
            },
        }
        const on = std.mem.eql(u8, val, "on");
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const target = try config.settingsTarget(arena.allocator());
        if (dry_run) {
            try say.dryRun(out, "set setting: {s} {s}", .{ e.key, val });
            try writeSettingsSwitch(out, target, true);
            return 0;
        }
        config.setLoggingKey(allocator, e.key, on) catch |err| {
            say.err(stderr, "cannot save setting '{s}': {s}", .{ e.key, @errorName(err) });
            return 3;
        };
        try say.result(out, "setting set: {s} {s}", .{ e.key, val });
        try writeSettingsSwitch(out, target, false);
        return 0;
    }

    say.unexpectedArgument(stderr, args[2], null, "am upaupa");
    say.usage(stderr, "am upaupa [validate | <key> | <key> on|off [-n] | nodepad [<file> [-n]] | config [<path> | --default] [-n]]", .{});
    return 1;
}

/// After a settings change (or, on a dry run, instead of it): when the
/// default is in force, say that the change makes vin/am.json the config
/// file. Nothing otherwise. Shared with the global `am prefix` changes.
pub fn writeSettingsSwitch(out: anytype, target: config.SettingsTarget, dry_run: bool) !void {
    const default_path = target.switch_from_default orelse return;
    try writeSwitch(out, dry_run, default_path, target.path, "a copy of the default with this change; the default is not changed");
}

/// The result line of a switch of the config file in force, or its dry run:
/// `config file switched: <from> -> <to> (<details>)`.
fn writeSwitch(out: anytype, dry_run: bool, from: []const u8, to: []const u8, details: []const u8) !void {
    if (dry_run) {
        try say.dryRun(out, "switch config file: {s} -> {s} ({s})", .{ from, to, details });
    } else {
        try say.result(out, "config file switched: {s} -> {s} ({s})", .{ from, to, details });
    }
}

/// The word of `am upaupa config`, which sets the config file.
const CONFIG_WORD = "config";
/// `am upaupa config --default`: back to the default.
const DEFAULT_OPTION = "--default";

/// `am upaupa config` shows the file in force and why; `am upaupa config
/// <path>` validates the file and puts a copy of it into vin/ as vin/am.json
/// (the configuration from the next run on); `am upaupa config --default`
/// removes vin/am.json after asking (g/n), so the default is in
/// force again. Each says which file is in force before and after. Exit 2
/// when <path> is missing; 1 when the removal is not confirmed.
fn runConfig(allocator: std.mem.Allocator, rest: []const []const u8, dry_run: bool, stdin: anytype, stderr: anytype, out: anytype) !u8 {
    if (rest.len == 0) {
        const cfg = config.tryGet() orelse {
            say.err(stderr, "configuration not initialized", .{});
            return 3;
        };
        try out.print("config: {s} ({s})\n", .{ cfg.config_path, config.sourceText(cfg.source) });
        return 0;
    }
    if (rest.len > 1 or rest[0].len == 0) {
        if (rest.len > 1) {
            say.unexpectedArgument(stderr, rest[1], null, "am upaupa config");
        } else {
            say.err(stderr, "a path or --default is required for am upaupa config", .{});
        }
        say.usage(stderr, "am upaupa config [<path> | --default] [-n]", .{});
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const when: []const u8 = if (dry_run) "" else "; in force from the next run";

    if (std.mem.eql(u8, rest[0], DEFAULT_OPTION)) {
        // Look first (nothing is deleted), then ask before deleting.
        const before = config.useDefaultConfig(a, true) catch |err| return configFailure(stderr, err, "");
        if (before.was_installed and !dry_run and !confirm(stdin, stderr, .remove, before.installed)) {
            say.err(stderr, "not confirmed; nothing was deleted", .{});
            return 1;
        }
        var change = before;
        if (!dry_run) change = config.useDefaultConfig(a, false) catch |err| return configFailure(stderr, err, "");
        if (!change.was_installed) {
            try say.result(out, "config file unchanged: {s} (already the default)", .{change.defaults});
        } else {
            const details = try std.fmt.allocPrint(a, "the default; {s} {s}{s}", .{
                change.installed, if (dry_run) "would be removed" else "removed", when,
            });
            try writeSwitch(out, dry_run, change.installed, change.defaults, details);
        }
        return 0;
    }
    if (std.mem.startsWith(u8, rest[0], "-")) {
        say.unknownOption(stderr, rest[0], "am upaupa config");
        return 1;
    }

    const source = if (std.fs.path.isAbsolute(rest[0]))
        try std.fs.path.resolve(a, &.{rest[0]})
    else
        try std.fs.path.resolve(a, &.{ try std.process.getCwdAlloc(a), rest[0] });
    // Validate and look first (nothing is written), then ask before
    // replacing an existing vin/am.json.
    var change = config.installConfig(a, source, true) catch |err| return configFailure(stderr, err, source);
    try warnRelative(stderr, source, change.relative);
    if (!dry_run) {
        if (change.was_installed and !confirm(stdin, stderr, .replace, change.installed)) {
            say.err(stderr, "not confirmed; {s} was not replaced", .{change.installed});
            return 1;
        }
        change = config.installConfig(a, source, false) catch |err| return configFailure(stderr, err, source);
    }
    if (change.was_installed) {
        const details = try std.fmt.allocPrint(a, "a new copy of {s}{s}", .{ source, when });
        try writeSwitch(out, dry_run, change.installed, change.installed, details);
    } else {
        const details = try std.fmt.allocPrint(a, "a copy of {s}{s}", .{ source, when });
        try writeSwitch(out, dry_run, change.defaults, change.installed, details);
    }
    return 0;
}

/// Warn (stderr) about the relative paths in a file going into vin/: there
/// they are read from the folder of `am`, not from the current folder as
/// with `-cf`. Each line says where the path will point.
fn warnRelative(stderr: anytype, source: []const u8, relative: []const config.RelativePath) !void {
    for (relative) |r| {
        say.warn(stderr, "paths.{s} '{s}' in {s} is relative; in vin/am.json it is read from the am folder, not the current folder: {s}", .{
            r.key, r.value, source, r.resolved,
        });
    }
}

/// What is about to happen to an existing vin/am.json.
const Loss = enum {
    remove,
    replace,

    fn verb(self: Loss) []const u8 {
        return switch (self) {
            .remove => "delete",
            .replace => "replace",
        };
    }
};

/// Say on stderr that `installed` (vin/am.json) is about to be deleted or
/// replaced, then ask the shared g/n question; only `g` goes on.
fn confirm(stdin: anytype, stderr: anytype, loss: Loss, installed: []const u8) bool {
    say.progress(stderr, "this {s}s {s}; settings changed in it are lost (there is no backup)", .{ loss.verb(), installed });
    var question_buf: [32]u8 = undefined;
    const question = std.fmt.bufPrint(&question_buf, "am: {s} it?", .{loss.verb()}) catch "am: go on?";
    return prompt.ask(stdin, stderr, question, null) == .go;
}

test "deleting or replacing vin/am.json goes on only on g" {
    var err_buf: [512]u8 = undefined;
    var in = std.io.fixedBufferStream("g\n");
    var err = std.io.fixedBufferStream(&err_buf);
    try std.testing.expect(confirm(in.reader(), err.writer(), .replace, "/x/vin/am.json"));
    try std.testing.expect(std.mem.indexOf(u8, err.getWritten(), "replaces /x/vin/am.json") != null);
    try std.testing.expect(std.mem.endsWith(u8, err.getWritten(), "am: replace it? g/n: "));

    var no = std.io.fixedBufferStream("yes\n");
    var err2 = std.io.fixedBufferStream(&err_buf);
    try std.testing.expect(!confirm(no.reader(), err2.writer(), .remove, "/x/vin/am.json"));
    try std.testing.expect(std.mem.endsWith(u8, err2.getWritten(), "am: delete it? g/n: "));
}

/// Say why setting the config file failed; returns the exit code.
fn configFailure(stderr: anytype, err: config.InstallError, source: []const u8) !u8 {
    switch (err) {
        error.ConfigFileMissing => {
            say.notFound(stderr, "config file", source);
            return 2;
        },
        error.IoFailure, error.OutOfMemory, error.PathRejected => {
            say.err(stderr, "cannot install or remove the config: {s}", .{@errorName(err)});
            return 3;
        },
        else => {
            say.err(stderr, "'{s}' is not a valid configuration: {s}", .{ source, @errorName(err) });
            return 1;
        },
    }
}

/// The key of the nodepad file (`paths.nodepad`), which `::np` in the
/// editor adds node paths to.
const NODEPAD_KEY = "nodepad";

/// `am upaupa nodepad` shows the nodepad file; `am upaupa nodepad <file>`
/// sets it, always written absolute (a relative <file> is taken from the
/// current folder); `am upaupa nodepad ""` unsets it.
fn runNodepad(allocator: std.mem.Allocator, rest: []const []const u8, dry_run: bool, stderr: anytype, out: anytype) !u8 {
    if (rest.len == 0) {
        try out.print("nodepad: {s}\n", .{config.nodepadPath() orelse "(not set)"});
        return 0;
    }
    if (rest.len > 1) {
        say.unexpectedArgument(stderr, rest[1], null, "am upaupa nodepad");
        say.usage(stderr, "am upaupa nodepad [<file> [-n]]  (\"\" unsets it)", .{});
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const path: []const u8 = if (rest[0].len == 0)
        ""
    else
        (try absoluteNodepad(arena.allocator(), rest[0], stderr)) orelse return 1;
    const shown: []const u8 = if (path.len == 0) "(not set)" else path;
    const target = try config.settingsTarget(arena.allocator());
    if (dry_run) {
        try say.dryRun(out, "set setting: nodepad {s}", .{shown});
        try writeSettingsSwitch(out, target, true);
        return 0;
    }
    config.setNodepad(allocator, path) catch |err| {
        say.err(stderr, "cannot save setting 'nodepad': {s}", .{@errorName(err)});
        return 3;
    };
    try say.result(out, "setting set: nodepad {s}", .{shown});
    try writeSettingsSwitch(out, target, false);
    return 0;
}

/// `text` as an absolute path (a relative one taken from the current
/// folder), when it can be the nodepad: a file, new or not, in a folder
/// that exists. Null after printing why it cannot.
fn absoluteNodepad(a: std.mem.Allocator, text: []const u8, stderr: anytype) !?[]const u8 {
    const abs = if (std.fs.path.isAbsolute(text))
        try std.fs.path.resolve(a, &.{text})
    else
        try std.fs.path.resolve(a, &.{ try std.process.getCwdAlloc(a), text });
    if (std.fs.cwd().statFile(abs)) |st| {
        if (st.kind == .directory) {
            say.err(stderr, "'{s}' is a folder; the nodepad is a file", .{abs});
            return null;
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.IsDir => {
            say.err(stderr, "'{s}' is a folder; the nodepad is a file", .{abs});
            return null;
        },
        else => {
            say.err(stderr, "cannot use '{s}' as the nodepad: {s}", .{ abs, @errorName(err) });
            return null;
        },
    }
    const folder = std.fs.path.dirname(abs) orelse abs;
    var dir = std.fs.cwd().openDir(folder, .{}) catch {
        say.err(stderr, "the folder of the nodepad, '{s}', does not exist", .{folder});
        return null;
    };
    dir.close();
    return abs;
}

test "a relative nodepad path is made absolute from the current folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const cwd = try std.process.getCwdAlloc(a);
    const got = (try absoluteNodepad(a, "am-nodepad-test.txt", fbs.writer())).?;
    try std.testing.expect(std.fs.path.isAbsolute(got));
    try std.testing.expectEqualStrings(try std.fs.path.resolve(a, &.{ cwd, "am-nodepad-test.txt" }), got);
    // A folder is not a nodepad; nor is a file in a folder that is missing.
    try std.testing.expect((try absoluteNodepad(a, ".", fbs.writer())) == null);
    try std.testing.expect((try absoluteNodepad(a, "no-such-am-folder/nodepad.txt", fbs.writer())) == null);
}

fn findEntry(key: []const u8) ?ConfigEntry {
    for (CONFIG_ENTRIES) |e| {
        if (std.mem.eql(u8, e.key, key)) return e;
    }
    return null;
}

fn policyValue(key: []const u8) ?bool {
    const cfg = config.tryGet() orelse return null;
    if (std.mem.eql(u8, key, "policy.flow_enabled")) return cfg.policy.flow_enabled;
    if (std.mem.eql(u8, key, "policy.model_enabled")) return cfg.policy.model_enabled;
    return null;
}
