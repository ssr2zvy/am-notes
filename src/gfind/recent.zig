//! The list `/corrections` opens: the latest finds in the find log, newest
//! first, whatever they searched (every project or one) and wherever
//! `/corrections` was typed. One line each: id, string, project, when, and
//! how it ended or whether it was corrected (see `lines.findLine`). Enter
//! on a find that finished chooses it; a find that did not finish has
//! nothing to correct and says so. Ctrl+G leaves. An empty list says so on
//! the message line.

const std = @import("std");
const gterminal = @import("gterminal");
const gmenu = @import("gmenu");
const sqlite = @import("sqlite");
const labels = @import("labels.zig");
const lines_mod = @import("lines.zig");
const commands = @import("commands.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

/// How many of the latest finds are listed (`am log -y find -lm <n>` lists
/// any number).
pub const LIMIT: usize = 10;

/// Show the latest finds until one that finished is chosen (its id) or
/// Ctrl+G (null). `highlight` is where the list starts and, on return,
/// the line chosen, so coming back to the list keeps the place.
pub fn run(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, highlight: *usize) !?i64 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Read each time the list opens: a find corrected meanwhile shows it.
    const finds = try sqlite.recentFinds(arena, LIMIT);
    const lines = try arena.alloc([]const u8, finds.len);
    for (finds, lines) |f, *line| {
        line.* = try lines_mod.findLine(arena, f.id, f.query, f.project, f.started_at, @tagName(f.status), f.corrected);
    }

    var notice_buf: [commands.MESSAGE_MAX]u8 = undefined;
    var menu = gmenu.Menu{
        .header = labels.RECENT_HEADER,
        .lines = lines,
        .highlight = if (lines.len == 0) 0 else @min(highlight.*, lines.len - 1),
        .notice = if (lines.len == 0) labels.NO_FINDS else null,
    };

    while (true) {
        switch (try gmenu.run(&menu, screen, term)) {
            .back => return null,
            .chosen => |line| {
                const f = finds[line];
                if (f.status != .done) {
                    menu.notice = labels.FIND_NOT_DONE;
                    continue;
                }
                highlight.* = line;
                return f.id;
            },
            // No commands on this list.
            .command => |command| menu.notice = commands.unknown(&notice_buf, command.text),
            // No field and no question on this list.
            .typed, .answer => {},
        }
    }
}
