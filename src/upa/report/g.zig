//! The one output format of every `am` and `amconfig` command.
//!
//! stdout carries results only: data, the one result line of a change
//! (`<object> <past verb>: <subject>[ (<details>)]`) and dry-run lines
//! (`dry run: would <verb> <object>: <subject>`). Everything else goes to
//! stderr, each kind with its own tag:
//!
//!   <prog>: error: <message>
//!   <prog>: warning: <message>
//!   <prog>: <message>                       progress between stages
//!   <prog>: usage: <usage>
//!   <prog>: == start: <command>[ (dry run)] a command that runs in steps
//!   <prog>: == done|failed|stopped: <command>[ (dry run)]
//!
//! `For("am")` and `For("amconfig")` give the functions with the program
//! name filled in. Writes to stderr never fail a command: a broken stderr
//! only loses the message.

const std = @import("std");

/// How a command that runs in steps ended (or that it started).
pub const Stage = enum {
    start,
    done,
    failed,
    stopped,
};

/// The functions of the format for program `prog` (`am` or `amconfig`).
pub fn For(comptime prog: []const u8) type {
    return struct {
        /// `<prog>: error: <message>` on stderr.
        pub fn err(stderr: anytype, comptime message: []const u8, args: anytype) void {
            stderr.print(prog ++ ": error: " ++ message ++ "\n", args) catch {};
        }

        /// `<prog>: warning: <message>` on stderr.
        pub fn warn(stderr: anytype, comptime message: []const u8, args: anytype) void {
            stderr.print(prog ++ ": warning: " ++ message ++ "\n", args) catch {};
        }

        /// `<prog>: <message>` on stderr: what a command is doing between
        /// its stages.
        pub fn progress(stderr: anytype, comptime message: []const u8, args: anytype) void {
            stderr.print(prog ++ ": " ++ message ++ "\n", args) catch {};
        }

        /// `<prog>: usage: <usage>` on stderr, after the error that says
        /// what was wrong.
        pub fn usage(stderr: anytype, comptime text: []const u8, args: anytype) void {
            stderr.print(prog ++ ": usage: " ++ text ++ "\n", args) catch {};
        }

        /// `<prog>: == <stage>: <command>[ (dry run)]` on stderr: where a
        /// command that runs in steps starts and how it ends.
        pub fn stage(stderr: anytype, which: Stage, command: []const u8, dry_run: bool) void {
            const dry: []const u8 = if (dry_run) " (dry run)" else "";
            stderr.print(prog ++ ": == {s}: {s}{s}\n", .{ @tagName(which), command, dry }) catch {};
        }

        /// A result line on stdout: `<object> <past verb>: <subject>[ (<details>)]`.
        pub fn result(stdout: anytype, comptime line: []const u8, args: anytype) !void {
            try stdout.print(line ++ "\n", args);
        }

        /// A dry-run line on stdout: `dry run: would <verb> <object>: <subject>`.
        /// `line` starts at the verb.
        pub fn dryRun(stdout: anytype, comptime line: []const u8, args: anytype) !void {
            try stdout.print("dry run: would " ++ line ++ "\n", args);
        }

        // ------------------------------------------------------------------
        // One text per error case
        // ------------------------------------------------------------------

        /// `unknown option '<word>'. See `<command> --help`.`
        pub fn unknownOption(stderr: anytype, word: []const u8, command: []const u8) void {
            err(stderr, "unknown option '{s}'. See `{s} --help`.", .{ word, command });
        }

        /// `unknown command '<word>'. See `<command> --help`.`
        pub fn unknownCommand(stderr: anytype, word: []const u8, command: []const u8) void {
            err(stderr, "unknown command '{s}'. See `{s} --help`.", .{ word, command });
        }

        /// `unexpected argument '<word>'[ (<hint>)]. See `<command> --help`.`
        pub fn unexpectedArgument(stderr: anytype, word: []const u8, hint: ?[]const u8, command: []const u8) void {
            if (hint) |h| {
                err(stderr, "unexpected argument '{s}' ({s}). See `{s} --help`.", .{ word, h, command });
            } else {
                err(stderr, "unexpected argument '{s}'. See `{s} --help`.", .{ word, command });
            }
        }

        /// `<option> needs <thing>` (`option` written `-x/--long`).
        pub fn needsValue(stderr: anytype, option: []const u8, thing: []const u8) void {
            err(stderr, "{s} needs {s}", .{ option, thing });
        }

        /// `<option> given more than once`.
        pub fn givenTwice(stderr: anytype, option: []const u8) void {
            err(stderr, "{s} given more than once", .{option});
        }

        /// `<option> <value> is required for <command>`.
        pub fn required(stderr: anytype, option_and_value: []const u8, command: []const u8) void {
            err(stderr, "{s} is required for {s}", .{ option_and_value, command });
        }

        /// `<option> does not go with <command> (it goes with <where>)`.
        pub fn notTaken(stderr: anytype, option: []const u8, command: []const u8, where: []const u8) void {
            err(stderr, "{s} does not go with {s} (it goes with {s})", .{ option, command, where });
        }

        /// `<object> '<name>' not found`.
        pub fn notFound(stderr: anytype, object: []const u8, name: []const u8) void {
            err(stderr, "{s} '{s}' not found", .{ object, name });
        }

        /// `<what> failed: <ErrorName>`: an unexpected failure.
        pub fn failed(stderr: anytype, what: []const u8, e: anyerror) void {
            err(stderr, "{s} failed: {s}", .{ what, @errorName(e) });
        }
    };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const am = For("am");

test "stderr lines carry the program name and their tag" {
    var buf: [512]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();
    am.err(w, "project '{s}' not found", .{"x"});
    am.warn(w, "careful", .{});
    am.progress(w, "embedding 3 new or changed entries first", .{});
    am.usage(w, "am prune [-n]", .{});
    try testing.expectEqualStrings(
        "am: error: project 'x' not found\n" ++
            "am: warning: careful\n" ++
            "am: embedding 3 new or changed entries first\n" ++
            "am: usage: am prune [-n]\n",
        fbs.getWritten(),
    );
}

test "stage lines name the command and say dry run" {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const cfg = For("amconfig");
    cfg.stage(fbs.writer(), .start, "amconfig uninstall", true);
    cfg.stage(fbs.writer(), .done, "amconfig uninstall", true);
    am.stage(fbs.writer(), .stopped, "am embed", false);
    try testing.expectEqualStrings(
        "amconfig: == start: amconfig uninstall (dry run)\n" ++
            "amconfig: == done: amconfig uninstall (dry run)\n" ++
            "am: == stopped: am embed\n",
        fbs.getWritten(),
    );
}

test "results and dry runs on stdout" {
    var buf: [256]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try am.result(fbs.writer(), "project created: {s} (id={d})", .{ "notes", 3 });
    try am.dryRun(fbs.writer(), "create project: {s}", .{"notes"});
    try testing.expectEqualStrings(
        "project created: notes (id=3)\ndry run: would create project: notes\n",
        fbs.getWritten(),
    );
}

test "one text per error case" {
    var buf: [1024]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    const w = fbs.writer();
    am.unknownOption(w, "-x", "am prune");
    am.unexpectedArgument(w, "b", "find takes one text; quote it", "am find");
    am.unexpectedArgument(w, "b", null, "am status");
    am.needsValue(w, "-p/--project", "a project name");
    am.givenTwice(w, "-n/--dry-run");
    am.required(w, "-g/--gid <gid>", "am entry delete");
    am.notTaken(w, "-p/--project", "am entry delete", "create and combine");
    am.notFound(w, "entry", "g00000001");
    am.failed(w, "am log", error.OutOfMemory);
    try testing.expectEqualStrings(
        "am: error: unknown option '-x'. See `am prune --help`.\n" ++
            "am: error: unexpected argument 'b' (find takes one text; quote it). See `am find --help`.\n" ++
            "am: error: unexpected argument 'b'. See `am status --help`.\n" ++
            "am: error: -p/--project needs a project name\n" ++
            "am: error: -n/--dry-run given more than once\n" ++
            "am: error: -g/--gid <gid> is required for am entry delete\n" ++
            "am: error: -p/--project does not go with am entry delete (it goes with create and combine)\n" ++
            "am: error: entry 'g00000001' not found\n" ++
            "am: error: am log failed: OutOfMemory\n",
        fbs.getWritten(),
    );
}
