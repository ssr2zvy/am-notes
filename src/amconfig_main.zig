const std = @import("std");
const prompt = @import("prompt");
/// The one output format of every am and amconfig command (see the `report` module).
const say = @import("report").For("amconfig");

/// viewer.html template; sql.js is inserted at `viewer_sqljs_marker` when the page is written.
const viewer_template = @embedFile("upa/viewer.html");
/// sql.js 1.15.2 single-file build (SQLite 3.54.0, wasm embedded), vendored with LICENSE/AUTHORS,
/// SHA256SUMS and dependency.txt in src/upa/vendor/sqljs/. The page loads nothing from the network.
const viewer_sqljs = @embedFile("upa/vendor/sqljs/sql-wasm-inline.js");
const viewer_sqljs_marker = "<!--am:sqljs-->";
/// Pinned digest of sql-wasm-inline.js (asserted by the test below; see dependency.txt).
const viewer_sqljs_sha256 = "35abf6bfd37f1fbb661976e04ea4cc21664e3ba7574e622f92ee4f1080d12330";
const viewer_sqljs_banner = "/* sql.js 1.15.2 (MIT, https://github.com/sql-js/sql.js) with SQLite 3.54.0 (public domain) */\n";

/// The two model packages `am embed` / `am find` load, at their default place: models/<name>/ beside am.
const MODEL_PACKAGES = [_][]const u8{ "embedder", "reranker" };
const MODEL_PACKAGE_FILES = [_][]const u8{ "manifest.json", "weights.bin", "tokenizer.json" };

/// Exit code for an unknown command or argument (as `am` uses it).
const EXIT_USAGE: u8 = 1;

/// The version line of the ~/.local/bin/am wrapper; `amconfig status` calls
/// a wrapper without it outdated.
const WRAPPER_MARKER = "amconfig-wrapper-v3";

/// amconfig - Installer for am TUI application
///
/// Sets up:
/// 1. ~/.local/bin/am wrapper script (CLI access from anywhere)
/// 2. ~/.config/am/install.path (tracks installation location)
/// 3. ~/.local/share/applications/am.desktop (Linux desktop integration)
///
/// Run from the upa/ folder after download/extraction.
/// Re-run after moving the folder to repair installation.
pub fn main() !u8 {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const stdout = std.io.getStdOut().writer();
    const stderr = std.io.getStdErr().writer();
    const stdin = std.io.getStdIn().reader();

    // Parse the command and options, in any order:
    //   -a, --all      uninstall: also wipe the data folder vin/ (asks g/n)
    //   -n, --dry-run  install and uninstall: say what would be done, do nothing
    // Each at most once; an option the command does not take is refused.
    var args = std.process.args();
    _ = args.skip(); // skip program name

    var cmd: ?[]const u8 = null;
    var wipe_vin = false;
    var dry_run = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "--all")) {
            if (wipe_vin) {
                say.givenTwice(stderr, "-a/--all");
                return EXIT_USAGE;
            }
            wipe_vin = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--dry-run")) {
            if (dry_run) {
                say.givenTwice(stderr, "-n/--dry-run");
                return EXIT_USAGE;
            }
            dry_run = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) {
            try printHelp(stdout);
            return 0;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            say.unknownOption(stderr, arg, "amconfig");
            return EXIT_USAGE;
        }
        if (cmd != null) {
            say.unexpectedArgument(stderr, arg, null, "amconfig");
            return EXIT_USAGE;
        }
        cmd = arg;
    }

    // Install, uninstall and prepare run in steps: their start and end are
    // marked on stderr. Status only reports.
    const c = cmd orelse {
        if (wipe_vin) {
            say.notTaken(stderr, "-a/--all", "amconfig (install)", "amconfig uninstall");
            return EXIT_USAGE;
        }
        say.stage(stderr, .start, "amconfig", dry_run);
        install(allocator, stdout, stderr, dry_run) catch |err| return failedStage(stderr, "amconfig", dry_run, err);
        say.stage(stderr, .done, "amconfig", dry_run);
        return 0;
    };
    if (std.mem.eql(u8, c, "uninstall")) {
        const command = if (wipe_vin) "amconfig uninstall -a" else "amconfig uninstall";
        say.stage(stderr, .start, command, dry_run);
        uninstall(allocator, stdout, stderr, stdin, wipe_vin, dry_run) catch |err| return failedStage(stderr, command, dry_run, err);
        say.stage(stderr, .done, command, dry_run);
        return 0;
    }
    if (!std.mem.eql(u8, c, "status") and !std.mem.eql(u8, c, "prepare")) {
        say.unknownCommand(stderr, c, "amconfig");
        return EXIT_USAGE;
    }
    var buf: [32]u8 = undefined;
    const command = std.fmt.bufPrint(&buf, "amconfig {s}", .{c}) catch "amconfig";
    if (wipe_vin) {
        say.notTaken(stderr, "-a/--all", command, "amconfig uninstall");
        return EXIT_USAGE;
    }
    if (dry_run) {
        say.notTaken(stderr, "-n/--dry-run", command, "amconfig (install) and amconfig uninstall");
        return EXIT_USAGE;
    }
    if (std.mem.eql(u8, c, "status")) {
        status(allocator, stdout, stderr) catch |err| return exitFor(stderr, err);
    } else {
        say.stage(stderr, .start, command, false);
        prepare(allocator, stdout, stderr) catch |err| return failedStage(stderr, command, false, err);
        say.stage(stderr, .done, command, false);
    }
    return 0;
}

/// End a staged command that failed with `err`: its exit code, after the
/// `== failed` line.
fn failedStage(stderr: anytype, command: []const u8, dry_run: bool, err: anyerror) u8 {
    const code = exitFor(stderr, err);
    say.stage(stderr, .failed, command, dry_run);
    return code;
}

/// A failure already said on stderr by `report`.
const Reported = error{
    /// The `am` binary is not beside amconfig (exit 2, as `am` uses for
    /// something not found).
    AmBinaryMissing,
    /// Anything else (exit 3).
    Reported,
    /// A g/n question was not answered g (exit 1, as `am embed reset`
    /// and `am upaupa config` use).
    NotConfirmed,
};

/// Say `amconfig: error: <message>` on stderr and return `err` to stop the command.
fn report(stderr: anytype, err: Reported, comptime message: []const u8, args: anytype) Reported {
    say.err(stderr, message, args);
    return err;
}

/// The exit code of a command that failed with `err`: 1 when a g/n
/// question was declined, 2 when `am` is missing, 3 otherwise. An error not
/// yet said on stderr is said here.
fn exitFor(stderr: anytype, err: anyerror) u8 {
    return switch (err) {
        error.NotConfirmed => EXIT_USAGE,
        error.AmBinaryMissing => 2,
        error.Reported => 3,
        else => blk: {
            say.failed(stderr, "amconfig", err);
            break :blk 3;
        },
    };
}

fn printHelp(writer: anytype) !void {
    try writer.writeAll(
        \\amconfig — installer / uninstaller for the am TUI binary
        \\
        \\Usage:
        \\  amconfig [-n]                    Install (creates ~/.local/bin/am wrapper,
        \\                                   ~/.config/am/install.path, .desktop file,
        \\                                   and writes viewer.html alongside am).
        \\                                   -n (--dry-run) says what it would do and
        \\                                   writes nothing.
        \\  amconfig prepare                 Prepare this folder only: write viewer.html and
        \\                                   make vin/. Writes no config and nothing
        \\                                   outside the folder.
        \\  amconfig status                  Show install status.
        \\  amconfig uninstall [-a] [-n]     Remove the wrapper, config, and desktop
        \\                                   entry. -a (--all) also wipes the data
        \\                                   folder vin/, after asking (g/n; any
        \\                                   answer but g keeps it, exit 1).
        \\                                   -n (--dry-run) says what it would do and
        \\                                   removes nothing.
        \\  amconfig --help | -h             This help.
        \\
        \\  Each option at most once, and only with the command that takes it.
        \\
        \\Exit codes: 0 done, 1 unknown command or option, or vin/ not removed
        \\because the g/n question was not answered g, 2 am is not beside
        \\amconfig, 3 any other failure.
        \\
        \\Output: results (`file created: <path>`, `file removed: <path>`, dry
        \\runs as `dry run: would ...`) go to stdout. On stderr: install,
        \\uninstall and prepare start with `amconfig: == start: <command>` and
        \\end with `amconfig: == done|failed: <command>`; errors read
        \\`amconfig: error: ...`, warnings `amconfig: warning: ...`, the g/n
        \\question and other notes `amconfig: ...`.
        \\
        \\Notes:
        \\  - `am status` and `am uninstall` run this amconfig (status, uninstall),
        \\    with or without the ~/.local/bin/am wrapper.
        \\  - If you move the upa/ folder, re-run ./amconfig from it to update paths.
        \\
    );
}

/// Install. With `dry_run`, every check runs and each step says what it
/// would write; nothing is written or changed.
fn install(allocator: std.mem.Allocator, writer: anytype, stderr: anytype, dry_run: bool) !void {
    // Get the directory containing this executable (should be upa/)
    var exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = std.fs.selfExePath(&exe_path_buf) catch |err| {
        return report(stderr, error.Reported, "cannot find where amconfig is: {s}", .{@errorName(err)});
    };
    const upa_dir = std.fs.path.dirname(exe_path) orelse {
        return report(stderr, error.Reported, "cannot find the folder of amconfig", .{});
    };

    // Verify am binary exists alongside amconfig
    const am_path = try std.fs.path.join(allocator, &.{ upa_dir, "am" });
    defer allocator.free(am_path);

    std.fs.cwd().access(am_path, .{}) catch {
        return report(stderr, error.AmBinaryMissing, "'am' not found at {s}; amconfig and am must be in the same folder", .{am_path});
    };

    // Ensure am binary is executable (defensive - may have lost permissions during transfer).
    // Only a warning on failure (e.g. read-only filesystem, binary owned by another user): the rest
    // of the install (config, wrapper, viewer.html) must still run.
    if (dry_run) {
        try say.dryRun(writer, "make executable: {s} (0755)", .{am_path});
    } else chmod_am: {
        const am_file = std.fs.cwd().openFile(am_path, .{ .mode = .read_write }) catch |err| {
            say.warn(stderr, "cannot open {s} to make it executable: {s}", .{ am_path, @errorName(err) });
            break :chmod_am;
        };
        defer am_file.close();
        am_file.chmod(0o755) catch |err| {
            say.warn(stderr, "cannot make {s} executable: {s}", .{ am_path, @errorName(err) });
        };
    }

    // Get home directory
    const home = std.posix.getenv("HOME") orelse {
        return report(stderr, error.Reported, "HOME is not set", .{});
    };

    // Create directories
    const local_bin = try std.fs.path.join(allocator, &.{ home, ".local", "bin" });
    defer allocator.free(local_bin);
    const config_dir = try std.fs.path.join(allocator, &.{ home, ".config", "am" });
    defer allocator.free(config_dir);
    const applications_dir = try std.fs.path.join(allocator, &.{ home, ".local", "share", "applications" });
    defer allocator.free(applications_dir);
    if (!dry_run) {
        for ([_][]const u8{ local_bin, config_dir, applications_dir }) |dir| {
            std.fs.cwd().makePath(dir) catch |err| {
                return report(stderr, error.Reported, "cannot create {s}: {s}", .{ dir, @errorName(err) });
            };
        }
    }

    // 1. Compute relative path from HOME to upa_dir
    const rel_path = try std.fs.path.relative(allocator, home, upa_dir);
    defer allocator.free(rel_path);
    
    const install_path_file = try std.fs.path.join(allocator, &.{ config_dir, "install.path" });
    defer allocator.free(install_path_file);
    const wrapper_path = try std.fs.path.join(allocator, &.{ local_bin, "am" });
    defer allocator.free(wrapper_path);
    const desktop_path = try std.fs.path.join(allocator, &.{ applications_dir, "am.desktop" });
    defer allocator.free(desktop_path);

    if (dry_run) {
        try say.dryRun(writer, "write file: {s} ({s})", .{ install_path_file, rel_path });
        try say.dryRun(writer, "write file: {s} (the am wrapper)", .{wrapper_path});
        try say.dryRun(writer, "write file: {s}", .{desktop_path});
        try preparePackage(allocator, writer, stderr, upa_dir, true);
        return;
    }

    try writeNamedFile(writer, stderr, install_path_file, std.fs.File.default_mode, "{s}", .{rel_path});

    // 2. The wrapper script at ~/.local/bin/am. It only finds the installed
    // am and runs it with every argument; `am status` and `am uninstall` run
    // the amconfig beside am themselves, so nothing is routed here. Its
    // marker line lets `amconfig status` detect outdated wrappers from
    // earlier installs.
    try writeNamedFile(writer, stderr, wrapper_path, 0o755,
        \\#!/bin/sh
        \\# {s}
        \\# am wrapper - auto-generated by amconfig. Do not edit; re-run ./amconfig.
        \\REL_PATH=$(cat "{s}/.config/am/install.path" 2>/dev/null)
        \\if [ -z "$REL_PATH" ] || [ ! -f "{s}/$REL_PATH/am" ]; then
        \\    echo "am installation broken or moved. Run ./amconfig from your upa folder to repair." >&2
        \\    exit 1
        \\fi
        \\exec "{s}/$REL_PATH/am" "$@"
        \\
    , .{ WRAPPER_MARKER, home, home, home });

    // 3. The desktop entry.
    try writeNamedFile(writer, stderr, desktop_path, std.fs.File.default_mode,
        \\[Desktop Entry]
        \\Name=am
        \\Comment=am TUI application
        \\Exec={s}
        \\Icon=utilities-terminal
        \\Type=Application
        \\Terminal=true
        \\Categories=Utility;
        \\
    , .{am_path});

    // 4-6. viewer.html, model status, vin/ (shared with `amconfig prepare`).
    try preparePackage(allocator, writer, stderr, upa_dir, false);

    // What the user can do now.
    say.progress(stderr, "type 'am' in any terminal, open it from the applications menu, or double-click 'am' in {s}", .{upa_dir});
    say.progress(stderr, "data is kept in {s}/vin/", .{upa_dir});
    say.progress(stderr, "if you move this folder, run ./amconfig again to update paths", .{});
}

/// Write `path` (created or replaced, with `mode`) with `format` filled in from `args`, then
/// say `file created: <path>`. A failure is said on stderr with the path and stops the
/// command (exit 3).
fn writeNamedFile(
    writer: anytype,
    stderr: anytype,
    path: []const u8,
    mode: std.fs.File.Mode,
    comptime format: []const u8,
    args: anytype,
) !void {
    const file = std.fs.cwd().createFile(path, .{ .mode = mode }) catch |err| {
        return report(stderr, error.Reported, "cannot write {s}: {s}", .{ path, @errorName(err) });
    };
    defer file.close();
    file.writer().print(format, args) catch |err| {
        return report(stderr, error.Reported, "cannot write {s}: {s}", .{ path, @errorName(err) });
    };
    try say.result(writer, "file created: {s}", .{path});
}

test "writeNamedFile writes the file, or names it when it cannot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);
    const good = try std.fs.path.join(std.testing.allocator, &.{ root, "install.path" });
    defer std.testing.allocator.free(good);
    const bad = try std.fs.path.join(std.testing.allocator, &.{ root, "missing", "am.desktop" });
    defer std.testing.allocator.free(bad);

    var out = std.ArrayList(u8).init(std.testing.allocator);
    defer out.deinit();
    var err = std.ArrayList(u8).init(std.testing.allocator);
    defer err.deinit();

    try writeNamedFile(out.writer(), err.writer(), good, std.fs.File.default_mode, "{s}", .{"upa"});
    const written = try tmp.dir.readFileAlloc(std.testing.allocator, "install.path", 64);
    defer std.testing.allocator.free(written);
    try std.testing.expectEqualStrings("upa", written);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "file created: "));

    try std.testing.expectError(error.Reported, writeNamedFile(out.writer(), err.writer(), bad, std.fs.File.default_mode, "x", .{}));
    try std.testing.expect(std.mem.startsWith(u8, err.items, "amconfig: error: cannot write "));
    try std.testing.expect(std.mem.indexOf(u8, err.items, "am.desktop") != null);
}

/// `amconfig prepare`: the package-folder part of the install only. Writes viewer.html
/// and creates vin/ without touching ~/.local/bin, ~/.config/am, or desktop entries.
/// Writes nothing outside the folder holding amconfig. A failure is said on stderr,
/// naming the path, and exits 3.
fn prepare(allocator: std.mem.Allocator, writer: anytype, stderr: anytype) !void {
    var exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = std.fs.selfExePath(&exe_path_buf) catch |err| {
        return report(stderr, error.Reported, "cannot find where amconfig is: {s}", .{@errorName(err)});
    };
    const upa_dir = std.fs.path.dirname(exe_path) orelse {
        return report(stderr, error.Reported, "cannot find the folder of amconfig", .{});
    };
    try preparePackage(allocator, writer, stderr, upa_dir, false);
}

/// Steps shared by `install` and `prepare`. Writes only inside upa_dir: viewer.html (always
/// overwritten) and the vin/ folder; reports the two model packages. No config is written:
/// am.default.json is in force until `am upaupa config <path>` or a settings change makes
/// vin/am.json. With `dry_run` it writes nothing and says what it would write. A file or folder
/// that cannot be written is said on stderr with its path, and stops the command (exit 3).
fn preparePackage(allocator: std.mem.Allocator, writer: anytype, stderr: anytype, upa_dir: []const u8, dry_run: bool) !void {
    // 4. Write viewer.html alongside am/amconfig (always overwrite)
    const viewer_path = try std.fs.path.join(allocator, &.{ upa_dir, "viewer.html" });
    defer allocator.free(viewer_path);
    if (dry_run) {
        try say.dryRun(writer, "write file: {s}", .{viewer_path});
    } else {
        const file = std.fs.cwd().createFile(viewer_path, .{ .truncate = true }) catch |err| {
            return report(stderr, error.Reported, "cannot write {s}: {s}", .{ viewer_path, @errorName(err) });
        };
        defer file.close();
        writeViewer(file.writer()) catch |err| {
            return report(stderr, error.Reported, "cannot write {s}: {s}", .{ viewer_path, @errorName(err) });
        };
        try say.result(writer, "file created: {s}", .{viewer_path});
    }

    // 5. Model package status. Presence only: am verifies a package when it loads it.
    // A missing package does not switch the model off; only the configuration does.
    for (MODEL_PACKAGES) |package| {
        if (try modelPackagePresent(allocator, upa_dir, package)) {
            say.progress(stderr, "model package found: models/{s}/ (am verifies it when it is loaded)", .{package});
        } else {
            say.warn(stderr, "model package models/{s}/ is missing or incomplete; `am embed` and `am find` fail until it is there, unless the model is switched off in the configuration", .{package});
        }
    }

    // 6. The vin/ folder (am's data). No config is seeded: am.default.json is
    // in force until `am upaupa config <path>` or a settings change makes
    // vin/am.json, and an existing vin/am.json is never touched.
    const vin_dir = try std.fs.path.join(allocator, &.{ upa_dir, "vin" });
    defer allocator.free(vin_dir);
    if (dry_run) {
        try say.dryRun(writer, "create folder: {s} (when missing)", .{vin_dir});
    } else {
        std.fs.cwd().makePath(vin_dir) catch |err| {
            return report(stderr, error.Reported, "cannot create {s}: {s}", .{ vin_dir, @errorName(err) });
        };
    }
}

/// True when every file of the model package models/<package>/ exists beside am.
fn modelPackagePresent(allocator: std.mem.Allocator, upa_dir: []const u8, package: []const u8) !bool {
    for (MODEL_PACKAGE_FILES) |name| {
        const path = try std.fs.path.join(allocator, &.{ upa_dir, "models", package, name });
        defer allocator.free(path);
        std.fs.cwd().access(path, .{}) catch return false;
    }
    return true;
}

/// Write viewer.html: the template with its single sql.js marker replaced by one inline <script>.
fn writeViewer(writer: anytype) !void {
    const at = std.mem.indexOf(u8, viewer_template, viewer_sqljs_marker) orelse return error.ViewerSqljsMarkerMissing;
    try writer.writeAll(viewer_template[0..at]);
    try writer.writeAll("<script>\n");
    try writer.writeAll(viewer_sqljs_banner);
    try writer.writeAll(viewer_sqljs);
    try writer.writeAll("\n</script>");
    try writer.writeAll(viewer_template[at + viewer_sqljs_marker.len ..]);
}

/// Uninstall, with the `-n` dry-run flag. `-a`/`--all` also deletes the
/// `vin/` data folder, which asks the shared g/n question first (as every
/// command that deletes data does); any answer but g keeps vin/ and exits 1
/// after the rest is removed.
fn uninstall(allocator: std.mem.Allocator, writer: anytype, stderr: anytype, reader: anytype, delete_db: bool, dry_run: bool) !void {
    const home = std.posix.getenv("HOME") orelse {
        return report(stderr, error.Reported, "HOME is not set", .{});
    };

    // Remove wrapper script
    const wrapper_path = try std.fs.path.join(allocator, &.{ home, ".local", "bin", "am" });
    defer allocator.free(wrapper_path);
    // False once a removal failed; the rest still runs, then exit 3.
    var all_removed = try removePath(writer, stderr, wrapper_path, .file, dry_run);

    // Remove desktop file
    const desktop_path = try std.fs.path.join(allocator, &.{ home, ".local", "share", "applications", "am.desktop" });
    defer allocator.free(desktop_path);
    if (!try removePath(writer, stderr, desktop_path, .file, dry_run)) all_removed = false;

    // Remove config directory
    const config_dir = try std.fs.path.join(allocator, &.{ home, ".config", "am" });
    defer allocator.free(config_dir);
    if (!try removePath(writer, stderr, config_dir, .tree, dry_run)) all_removed = false;

    // Remove the vin/ data folder when -a/--all was given (asks g/n first)
    if (delete_db) {
        // Get upa_dir from executable path
        var exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe_path = std.fs.selfExePath(&exe_path_buf) catch |err| {
            return report(stderr, error.Reported, "cannot find where amconfig is, so vin/ was not removed: {s}", .{@errorName(err)});
        };
        const upa_dir = std.fs.path.dirname(exe_path) orelse {
            return report(stderr, error.Reported, "cannot find the folder of amconfig, so vin/ was not removed", .{});
        };

        const vin_dir = try std.fs.path.join(allocator, &.{ upa_dir, "vin" });
        defer allocator.free(vin_dir);

        if (dry_run) {
            try say.dryRun(writer, "remove folder: {s} (after asking g/n)", .{vin_dir});
        } else {
            say.warn(stderr, "this permanently deletes all data in {s}", .{vin_dir});
            if (prompt.ask(reader, stderr, "amconfig: delete it?", null) == .go) {
                if (!try removePath(writer, stderr, vin_dir, .tree, false)) all_removed = false;
            } else if (all_removed) {
                // Exit 1, as every declined g/n question; a failed removal
                // above makes it exit 3 instead (below).
                return report(stderr, error.NotConfirmed, "not confirmed; {s} was not removed", .{vin_dir});
            } else {
                say.progress(stderr, "{s} was not removed (not confirmed)", .{vin_dir});
            }
        }
    } else if (!dry_run and all_removed) {
        say.progress(stderr, "your data in vin/ was not removed (-a/--all removes it)", .{});
    }

    if (!all_removed) return report(stderr, error.Reported, "uninstall did not remove everything (see above)", .{});
}

const RemovalKind = enum { file, tree };

/// Remove `path` (a file, or a folder with everything in it), or with
/// `dry_run` say what would be removed. `file removed:` (or `folder
/// removed:`) is printed only for what was there and is gone; something
/// missing is `file not there:`. A failed removal is said on stderr and
/// returns false.
fn removePath(writer: anytype, stderr: anytype, path: []const u8, kind: RemovalKind, dry_run: bool) !bool {
    const object: []const u8 = if (kind == .tree) "folder" else "file";
    std.fs.cwd().access(path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            if (dry_run) {
                try say.dryRun(writer, "skip {s}: {s} (not there)", .{ object, path });
            } else {
                try say.result(writer, "{s} not there: {s}", .{ object, path });
            }
            return true;
        },
        // Anything else: try to remove it; the removal says what is wrong.
        else => {},
    };
    if (dry_run) {
        try say.dryRun(writer, "remove {s}: {s}", .{ object, path });
        return true;
    }
    switch (kind) {
        .file => std.fs.cwd().deleteFile(path) catch |err| return removalFailed(stderr, path, err),
        .tree => std.fs.cwd().deleteTree(path) catch |err| return removalFailed(stderr, path, err),
    }
    try say.result(writer, "{s} removed: {s}", .{ object, path });
    return true;
}

fn removalFailed(stderr: anytype, path: []const u8, err: anyerror) !bool {
    say.err(stderr, "cannot remove {s}: {s}", .{ path, @errorName(err) });
    return false;
}

test "removePath says what it removed, what was not there, and what a dry run would do" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);
    try tmp.dir.writeFile(.{ .sub_path = "wrapper", .data = "x" });
    try tmp.dir.makePath("cfg/inner");
    const file = try std.fs.path.join(std.testing.allocator, &.{ root, "wrapper" });
    defer std.testing.allocator.free(file);
    const dir = try std.fs.path.join(std.testing.allocator, &.{ root, "cfg" });
    defer std.testing.allocator.free(dir);

    var out = std.ArrayList(u8).init(std.testing.allocator);
    defer out.deinit();
    var err = std.ArrayList(u8).init(std.testing.allocator);
    defer err.deinit();

    try std.testing.expect(try removePath(out.writer(), err.writer(), file, .file, true));
    try tmp.dir.access("wrapper", .{}); // a dry run removes nothing
    try std.testing.expect(try removePath(out.writer(), err.writer(), file, .file, false));
    try std.testing.expect(try removePath(out.writer(), err.writer(), dir, .tree, false));
    try std.testing.expect(try removePath(out.writer(), err.writer(), file, .file, false));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("wrapper", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("cfg", .{}));

    try std.testing.expect(std.mem.indexOf(u8, out.items, "dry run: would remove file: ") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "file removed: "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "folder removed: "));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "file not there: ") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "wrapper\n"));
    try std.testing.expectEqualStrings("", err.items);
}

fn status(allocator: std.mem.Allocator, writer: anytype, stderr: anytype) !void {
    const home = std.posix.getenv("HOME") orelse {
        return report(stderr, error.Reported, "HOME is not set", .{});
    };

    try writer.writeAll("am installation status:\n\n");

    var all_installed = true;

    // Check wrapper script
    const wrapper_path = try std.fs.path.join(allocator, &.{ home, ".local", "bin", "am" });
    defer allocator.free(wrapper_path);
    const wrapper_exists = std.fs.cwd().access(wrapper_path, .{}) != error.FileNotFound;
    var wrapper_outdated = false;
    if (wrapper_exists) {
        // Detect wrappers from earlier installs (no current marker). Read up
        // to 4 KB — wrappers are tiny and this is cheaper than a full file.
        var buf: [4096]u8 = undefined;
        if (std.fs.cwd().openFile(wrapper_path, .{})) |f| {
            defer f.close();
            const n = f.read(&buf) catch 0;
            if (n > 0 and std.mem.indexOf(u8, buf[0..n], WRAPPER_MARKER) == null) {
                wrapper_outdated = true;
            }
        } else |_| {}

        if (wrapper_outdated) {
            try writer.print("  [!] {s} (outdated — re-run ./amconfig to upgrade)\n", .{wrapper_path});
        } else {
            try writer.print("  [x] {s}\n", .{wrapper_path});
        }
    } else {
        try writer.print("  [ ] {s}\n", .{wrapper_path});
        all_installed = false;
    }

    // Check config file
    const config_path = try std.fs.path.join(allocator, &.{ home, ".config", "am", "install.path" });
    defer allocator.free(config_path);
    const config_exists = std.fs.cwd().access(config_path, .{}) != error.FileNotFound;
    if (config_exists) {
        try writer.print("  [x] {s}\n", .{config_path});
    } else {
        try writer.print("  [ ] {s}\n", .{config_path});
        all_installed = false;
    }

    // Check desktop file
    const desktop_path = try std.fs.path.join(allocator, &.{ home, ".local", "share", "applications", "am.desktop" });
    defer allocator.free(desktop_path);
    const desktop_exists = std.fs.cwd().access(desktop_path, .{}) != error.FileNotFound;
    if (desktop_exists) {
        try writer.print("  [x] {s}\n", .{desktop_path});
    } else {
        try writer.print("  [ ] {s}\n", .{desktop_path});
        all_installed = false;
    }

    // Check viewer.html (relative to amconfig location)
    var exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path = std.fs.selfExePath(&exe_path_buf) catch {
        try writer.writeAll("  [?] viewer.html (could not determine path)\n");
        all_installed = false;
        return;
    };
    const upa_dir = std.fs.path.dirname(exe_path) orelse {
        try writer.writeAll("  [?] viewer.html (could not determine path)\n");
        all_installed = false;
        return;
    };
    const viewer_path = try std.fs.path.join(allocator, &.{ upa_dir, "viewer.html" });
    defer allocator.free(viewer_path);
    const viewer_exists = std.fs.cwd().access(viewer_path, .{}) != error.FileNotFound;
    if (viewer_exists) {
        try writer.print("  [x] {s}\n", .{viewer_path});
    } else {
        try writer.print("  [ ] {s}\n", .{viewer_path});
        all_installed = false;
    }

    // Model packages: presence only (am verifies a package when it loads it). Not part of
    // the install status: am works without them, only `am embed` / `am find` need them.
    for (MODEL_PACKAGES) |package| {
        if (try modelPackagePresent(allocator, upa_dir, package)) {
            try writer.print("  [x] models/{s}/ (files present)\n", .{package});
        } else {
            try writer.print("  [!] models/{s}/ missing or incomplete (`am embed` / `am find` fail unless the configuration switches the model off)\n", .{package});
        }
    }

    // Summary
    try writer.writeAll("\n");
    if (all_installed and !wrapper_outdated) {
        try writer.writeAll("Status: Installed\n");
    } else if (all_installed and wrapper_outdated) {
        try writer.writeAll("Status: Installed (wrapper outdated)\n");
        try writer.writeAll("Run ./amconfig from your upa folder to upgrade the wrapper.\n");
    } else {
        try writer.writeAll("Status: Not fully installed\n");
        try writer.writeAll("Run ./amconfig to complete installation.\n");
    }
}

test "preparePackage writes only viewer.html and vin/, no config, and keeps an installed am.json" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);

    try preparePackage(std.testing.allocator, std.io.null_writer, std.io.null_writer, root, false);
    try tmp.dir.access("viewer.html", .{});
    try tmp.dir.access("vin", .{});
    // No config is seeded: am.default.json stays in force.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access("vin/am.json", .{}));

    const custom = "{\"schema_version\":1,\"kept\":true}";
    try tmp.dir.writeFile(.{ .sub_path = "vin/am.json", .data = custom });
    try preparePackage(std.testing.allocator, std.io.null_writer, std.io.null_writer, root, false);
    const kept = try tmp.dir.readFileAlloc(std.testing.allocator, "vin/am.json", 1024);
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings(custom, kept);

    // Nothing else in the folder: exactly viewer.html and vin/.
    var entries: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next()) |entry| {
        entries += 1;
        try std.testing.expect(std.mem.eql(u8, entry.name, "viewer.html") or std.mem.eql(u8, entry.name, "vin"));
    }
    try std.testing.expectEqual(@as(usize, 2), entries);
}

test "preparePackage with dry_run writes nothing and says what it would write" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);

    var out = std.ArrayList(u8).init(std.testing.allocator);
    defer out.deinit();
    try preparePackage(std.testing.allocator, out.writer(), std.io.null_writer, root, true);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "dry run: would write file: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "viewer.html") != null);
    var it = tmp.dir.iterate();
    try std.testing.expect((try it.next()) == null);
}

test "preparePackage says on stderr which path it cannot create, and fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);
    // A file where vin/ should be: the folder cannot be made.
    try tmp.dir.writeFile(.{ .sub_path = "vin", .data = "not a folder" });

    var err = std.ArrayList(u8).init(std.testing.allocator);
    defer err.deinit();
    try std.testing.expectError(error.Reported, preparePackage(std.testing.allocator, std.io.null_writer, err.writer(), root, false));
    try std.testing.expect(std.mem.indexOf(u8, err.items, "amconfig: error: cannot create ") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.items, "vin") != null);
}

test "embedded sql.js matches the pinned digest" {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(viewer_sqljs, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings(viewer_sqljs_sha256, &hex);
    try std.testing.expect(std.ascii.indexOfIgnoreCase(viewer_sqljs, "</script") == null);
}

test "viewer template: one sql.js marker after a no-network CSP, no remote resources" {
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, viewer_template, viewer_sqljs_marker));
    const csp = std.mem.indexOf(u8, viewer_template, "http-equiv=\"Content-Security-Policy\"") orelse return error.MissingCsp;
    const marker = std.mem.indexOf(u8, viewer_template, viewer_sqljs_marker).?;
    try std.testing.expect(csp < marker);
    try std.testing.expect(std.mem.indexOf(u8, viewer_template, "default-src 'none'") != null);
    try std.testing.expect(std.mem.indexOf(u8, viewer_template, "https://") == null);
    try std.testing.expect(std.mem.indexOf(u8, viewer_template, "<script src") == null);
}

test "writeViewer inlines sql.js exactly once in place of the marker" {
    var out = std.ArrayList(u8).init(std.testing.allocator);
    defer out.deinit();
    try writeViewer(out.writer());
    try std.testing.expectEqual(viewer_template.len - viewer_sqljs_marker.len + "<script>\n".len + viewer_sqljs_banner.len + viewer_sqljs.len + "\n</script>".len, out.items.len);
    try std.testing.expect(std.mem.indexOf(u8, out.items, viewer_sqljs_marker) == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, viewer_sqljs));
}
