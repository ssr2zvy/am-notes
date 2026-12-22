const std = @import("std");
const gstage = @import("gstage");
const gselect = @import("gselect");
const gnote = @import("gnote");
const gfind = @import("gfind");
const gid = @import("gid");
const getLocation = @import("getLocation");
const sqlite = @import("sqlite");
const topRight = @import("topRight");
const handleEvent = @import("handleEvent");
const session = @import("session");
const trace = @import("trace");
const snapshot = @import("snapshot");
const cli = @import("cli");
const config = @import("config");
const flow = @import("flow");
/// The one output format of every command (see `report`).
const say = @import("report").For("am");

// Re-export for convenience
const Screen = gstage.Screen;
const Terminal = gstage.Terminal;

// Global flags for signal handling
var shutdown_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var resize_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Check and clear resize flag (called from stage loops)
pub fn checkResizeRequested() bool {
    if (resize_requested.load(.seq_cst)) {
        resize_requested.store(false, .seq_cst);
        return true;
    }
    return false;
}

/// Clear screen (for tests)
fn clearScreen(writer: anytype) !void {
    try writer.writeAll("\x1b[2J");
}

/// Get or create the info directory path used by gid store, gtext, and event tracking.
/// Delegates to the centralized location helper.
fn getInfoDir(allocator: std.mem.Allocator) ![]const u8 {
    return try getLocation.infoDir(allocator);
}

/// Show corruption detected screen - waits for recovery or Ctrl+G to exit
/// Returns true if corruption was cleared (recovery succeeded), false to exit
fn showCorruptionScreen(screen: *Screen, term: *Terminal) !bool {
    try screen.clear();
    try screen.moveTo(1, 1);
    
    // Calculate right column for header (match gstage margins)
    const right_col: u16 = if (screen.cols > 15) screen.cols - 10 else 70;
    
    // Render header with corruption message
    const header_text = "db corrupt - sync restoring";
    _ = try topRight.renderHeaderWithPipe(screen, 1, right_col, header_text, true);
    
    // Show hint at bottom
    try topRight.renderHint(screen, true, 1);
    
    try screen.flush();
    
    // Poll for recovery or Ctrl+G every 500ms
    while (true) {
        // Check if corruption marker was cleared (recovery succeeded)
        if (!sqlite.checkCorruptionMarker()) {
            sqlite.clearCorruption();
            return true; // Recovery succeeded, continue to app
        }
        
        if (try term.readKeyEx()) |key| {
            if (key == 0x07) { // Ctrl+G - exit
                return false;
            }
        }
        
        // Small sleep to avoid busy-waiting
        std.time.sleep(100 * std.time.ns_per_ms);
    }
}

/// Signal handler for graceful shutdown
fn handleSignal(sig: i32) callconv(.C) void {
    _ = sig;
    shutdown_requested.store(true, .seq_cst);
    flow.requestShutdown();
}

/// Signal handler for terminal resize (SIGWINCH)
fn handleWinch(sig: i32) callconv(.C) void {
    _ = sig;
    resize_requested.store(true, .seq_cst);
}

/// End the process with `code`. `std.process.exit` skips deferred calls, so
/// the entry database is closed here first; otherwise a command that fails
/// leaves am.db's WAL files behind.
fn exitWith(code: u8) noreturn {
    sqlite.closeDb();
    std.process.exit(code);
}

/// Main entry point
pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Global configuration options precede the command. Do not inspect body
    // chunks or tool arguments for flags: those values belong to the command.
    var config_args = try std.process.argsWithAllocator(allocator);
    defer config_args.deinit();
    _ = config_args.next();
    // `-cf <path>`, `--config <path>` or `--config=<path>`. A problem here
    // ends the run with exit code 1.
    const stderr = std.io.getStdErr().writer();
    var explicit_config: ?[]const u8 = null;
    while (config_args.next()) |arg| {
        const spaced = std.mem.eql(u8, arg, "-cf") or std.mem.eql(u8, arg, "--config");
        if (!spaced and !std.mem.startsWith(u8, arg, "--config=")) break;
        const path: []const u8 = if (spaced) (config_args.next() orelse "") else arg["--config=".len..];
        if (explicit_config != null) {
            say.givenTwice(stderr, "-cf/--config");
            std.process.exit(1);
        }
        if (path.len == 0) {
            say.needsValue(stderr, "-cf/--config", "a path");
            std.process.exit(1);
        }
        explicit_config = path;
    }
    if (explicit_config) |path| {
        config.initFromPath(allocator, path) catch |err| {
            say.err(stderr, "cannot load configuration '{s}': {s}", .{ path, @errorName(err) });
            std.process.exit(1);
        };
    } else {
        config.initFromExe(allocator) catch |err| {
            say.err(stderr, "cannot load configuration: {s}", .{@errorName(err)});
            std.process.exit(1);
        };
    }
    defer config.deinit(allocator);

    // Tell flow which model packages to use. Nothing is loaded here; a
    // package is read only when `am embed` or `am find` needs it.
    const cfg = config.get();
    flow.setPolicy(.{
        .flow_enabled = cfg.policy.flow_enabled,
        .model_enabled = cfg.policy.model_enabled,
    });
    flow.useNativeModels(.{
        .embedder_dir = cfg.resolved.embedder_package_dir,
        .reranker_dir = cfg.resolved.reranker_package_dir,
        .embed_threads = cfg.model.embed_threads,
        .find_threads = cfg.model.find_threads,
    });
    defer flow.releaseModels();

    // A long `am embed` must be stoppable, so the handlers are set
    // before dispatch, not only once the interactive editor opens.
    const cli_signal_action = std.posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &cli_signal_action, null);
    std.posix.sigaction(std.posix.SIG.INT, &cli_signal_action, null);
    std.posix.sigaction(std.posix.SIG.HUP, &cli_signal_action, null);

    // Help and configuration inspection do not need the entry database. The
    // dispatcher opens it only for data, flow and TUI commands.
    defer sqlite.closeDb();

    // Dispatch CLI args. Every command other than bare `am` prints and
    // returns here without touching the TTY.
    const dispatch_result = cli.dispatch(allocator) catch |err| {
        say.failed(stderr, "am", err);
        exitWith(3);
    };
    switch (dispatch_result) {
        .handled => return,
        .error_exit => |code| exitWith(code),
        .run_tui => {},
    }

    // From here on, this process is committed to running the TUI.

    // Set up signal handlers for graceful shutdown
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.HUP, &act, null);
    
    // Set up SIGWINCH handler for terminal resize
    const winch_act = std.posix.Sigaction{
        .handler = .{ .handler = handleWinch },
        .mask = std.posix.empty_sigset,
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.WINCH, &winch_act, null);

    var screen = try Screen.init();
    var term = try Terminal.init();
    defer term.disableRawMode();

    try term.enableRawMode();
    try screen.clear();
    try screen.moveTo(1, 1);

    // Initialize gid store
    const info_dir = try getInfoDir(allocator);
    defer allocator.free(info_dir);
    
    // Check for corruption marker from previous run
    // Shows a waiting screen while external recovery clears the marker
    if (sqlite.checkCorruptionMarker()) {
        const recovered = try showCorruptionScreen(&screen, &term);
        if (!recovered) {
            return; // User chose to exit
        }
        // Recovery succeeded - clear screen and continue
        try screen.clear();
        try screen.moveTo(1, 1);
    }
    
    // Initialize session and trace/snapshot modules
    // Must be after DB init. Session is anchor for all three modes.
    _ = session.init(screen.rows, screen.cols);
    defer session.deinit();
    trace.init();
    defer trace.deinit();
    snapshot.init(screen.rows, screen.cols);
    defer snapshot.deinit();

    // Check if previous session closed properly
    var initial_events = handleEvent.EventTracker.init(info_dir, session.getSessionId());
    const last_event = try sqlite.getLastEvent(allocator);
    defer if (last_event) |evt| {
        if (evt.event) |e| allocator.free(e);
        if (evt.stage) |s| allocator.free(s);
    };
    
    // If last event wasn't 'upa', previous session didn't close properly
    if (last_event) |evt| {
        if (evt.event) |event_json| {
            // Check if event_id is 'upa'
            const is_upa = std.mem.indexOf(u8, event_json, "\"upa\"") != null;
            if (!is_upa) {
                // Log upaPatch to close previous unclosed session
                initial_events.log(
                    .{ .stage_id = .gstage, .mode_id = .gstage_input },
                    .{ .event_id = .upaPatch, .context = .{ 
                        .keys_typed = "crash_recovery",
                    } },
                );
            }
        }
    }
    
    // Log amupa (app start)
    initial_events.log(
        .{ .stage_id = .gstage, .mode_id = .gstage_input },
        .{ .event_id = .amupa, .context = .{} },
    );

    try runStages(allocator, &screen, &term, info_dir);

    // Log upa (app closing)
    var exit_events = handleEvent.EventTracker.init(info_dir, session.getSessionId());
    exit_events.log(
        .{ .stage_id = .gstage, .mode_id = .gstage_input },
        .{ .event_id = .upa, .context = .{ .keys_typed = "graceful_exit" } },
    );
    
    // Exit (closeDb is called via defer)
    try screen.clear();
    try screen.moveTo(1, 1);
    try screen.write("am exited.\r\n");
}

/// The TUI: project menu → entry menu → title page (new entries only) →
/// note. Ctrl+G quits on the project menu and in the note, and goes back
/// one stage on the entry menu and the title page. `/find` in either menu
/// opens the search (`gfind`): from the project menu over every project,
/// from an entry menu over that project; leaving `find|` comes back to the
/// menu, leaving the results goes to the project menu. `/corrections` in
/// either lists the latest finds to correct; leaving it comes back to the
/// menu it was typed in. Returns when `am` should quit.
fn runStages(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, info_dir: []const u8) !void {
    while (!shutdown_requested.load(.seq_cst)) {
        try resetScreen(screen);
        const project = switch (try gselect.chooseProject(allocator, screen, term)) {
            .back => return,
            .find => {
                // Either way out leads back to the project menu.
                _ = try gfind.run(allocator, screen, term, info_dir, .{});
                continue;
            },
            .corrections => {
                try gfind.corrections(allocator, screen, term, info_dir);
                continue;
            },
            .chosen => |chosen| chosen,
        };
        defer allocator.free(project.name);

        var gid_mgr = try gid.GidStore.init(allocator, info_dir, project.id);
        defer gid_mgr.deinit();

        while (!shutdown_requested.load(.seq_cst)) {
            try resetScreen(screen);
            switch (try gselect.chooseEntry(allocator, screen, term, project.id)) {
                // Back to the project menu.
                .back => break,
                .find => switch (try gfind.run(allocator, screen, term, info_dir, .{ .project = project.name })) {
                    .to_menu => continue,
                    .to_projects => break,
                },
                // Back to this entry menu.
                .corrections => try gfind.corrections(allocator, screen, term, info_dir),
                .open => |entry_gid| {
                    defer allocator.free(entry_gid);
                    const entry = gid_mgr.get(entry_gid) orelse continue;
                    try gnote.open(screen, term, entry_gid, entry.text(), info_dir, null);
                    return;
                },
                .new => switch (try gnote.create(allocator, screen, term, &gid_mgr, project.id, project.name, info_dir, null)) {
                    .back => continue,
                    .opened => return,
                },
            }
        }
    }
}

fn resetScreen(screen: *Screen) !void {
    try screen.clear();
    try screen.moveTo(1, 1);
}

// ============================================================================
// Tests
// ============================================================================

test "Terminal type is valid" {
    // Terminal.init requires a real TTY which isn't available in tests.
    // Just verify the type compiles and has non-zero size.
    try std.testing.expect(@sizeOf(Terminal) > 0);
}

test "clearScreen writes correct escape sequence" {
    var buf: [32]u8 = undefined;
    var fbs = std.io.fixedBufferStream(&buf);
    try clearScreen(fbs.writer());
    try std.testing.expectEqualStrings("\x1b[2J", fbs.getWritten());
}

test "backspace sequence is correct" {
    // Backspace should: move left, write space, move left
    const backspace_seq = "\x1b[D \x1b[D";
    try std.testing.expectEqual(@as(usize, 7), backspace_seq.len);
    // ESC [ D = cursor left, space = overwrite, ESC [ D = cursor left again
    try std.testing.expectEqual(@as(u8, 0x1b), backspace_seq[0]);
    try std.testing.expectEqual(@as(u8, '['), backspace_seq[1]);
    try std.testing.expectEqual(@as(u8, 'D'), backspace_seq[2]);
    try std.testing.expectEqual(@as(u8, ' '), backspace_seq[3]);
}
