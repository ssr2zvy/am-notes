//! The results of a find, in the menu UI: one line per result (project,
//! title, path), best first. Enter opens the result's node read-only, as it
//! was when the find ran. `/correction` opens the corrections page.
//!
//! After the corrections are confirmed the same list shows the findings,
//! the separator and the confirmed correct list; Enter opens any of them
//! read-only, and `/correction` is refused. Ctrl+G leaves either.

const std = @import("std");
const gterminal = @import("gterminal");
const gmenu = @import("gmenu");
const gtext = @import("gtext");
const sqlite = @import("sqlite");
const labels = @import("labels.zig");
const lines_mod = @import("lines.zig");
const commands = @import("commands.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

pub const Outcome = enum {
    /// Ctrl+G.
    back,
    /// `/correction` (never after the corrections were confirmed).
    correction,
};

/// Show `find`'s results (with its confirmed corrections when `confirmed`)
/// until Ctrl+G or `/correction`.
pub fn run(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, find: *const sqlite.Find, confirmed: bool) !Outcome {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const findings = try arena.alloc([]const u8, find.results.len);
    for (find.results, findings) |result, *line| {
        line.* = try lines_mod.nodeLine(arena, result.project_name, result.node.title, result.node.path);
    }
    var lines: []const []const u8 = findings;
    if (confirmed) {
        const items = try arena.alloc([]const u8, find.corrections.len);
        for (find.corrections, items) |item, *line| {
            line.* = try lines_mod.nodeLine(arena, item.project_name, item.node.title, item.node.path);
        }
        lines = try lines_mod.withSeparator(arena, findings, items);
    }

    var notice_buf: [commands.MESSAGE_MAX]u8 = undefined;
    var menu = gmenu.Menu{
        .header = labels.RESULTS_HEADER,
        .lines = lines,
        .separator = if (confirmed) findings.len else null,
        // With no findings, the first confirmed item.
        .highlight = if (confirmed and findings.len == 0 and lines.len > 1) 1 else 0,
        .notice = if (find.results.len == 0) labels.NO_RESULTS else null,
    };

    while (true) {
        switch (try gmenu.run(&menu, screen, term)) {
            .back => return .back,
            .chosen => |line| {
                const node = switch (lines_mod.kindOf(line, findings.len)) {
                    .finding => |i| find.results[i].node,
                    .item => |i| find.corrections[i].node,
                    .separator => continue,
                };
                try gtext.viewNode(screen, term, node.title, node.excerpt);
            },
            .command => |command| {
                const which = commands.parse(command.text);
                if (which != null and which.? == .correction) {
                    if (!confirmed) return .correction;
                    menu.notice = labels.NO_MORE_CORRECTIONS;
                } else {
                    menu.notice = commands.unknown(&notice_buf, command.text);
                }
            },
            // No field and no question on this list.
            .typed, .answer => {},
        }
    }
}
