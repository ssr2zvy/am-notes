//! The entry menu of one project: `new`, then the project's active entries
//! by title, most recently modified first. `/rename`, `/delete` and `/move`
//! act on the highlighted entry; `/find` searches the project;
//! `/corrections` lists the latest finds to correct. The same
//! menu without commands is the one browsed for a correction (`browse`).

const std = @import("std");
const gterminal = @import("gterminal");
const gmenu = @import("gmenu");
const sqlite = @import("sqlite");
const gid = @import("gid");
const labels = @import("labels.zig");
const lines_mod = @import("lines.zig");
const commands = @import("commands.zig");
const project = @import("project.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

pub const Choice = union(enum) {
    /// Enter on `new`.
    new,
    /// Enter on an entry: its gid, owned by the allocator passed to `choose`.
    open: []const u8,
    /// `/find` was typed.
    find,
    /// `/corrections` was typed.
    corrections,
    /// Ctrl+G.
    back,
};

/// Show the entry menu of `project_id` until `new` or an entry is chosen,
/// `/find` or `/corrections` is typed, or Ctrl+G is pressed.
pub fn choose(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, project_id: i64) !Choice {
    return run(allocator, screen, term, project_id, true);
}

/// The entry menu without commands (`new` still works), for browsing to the
/// node of a correction. Never returns `.find` or `.corrections`.
pub fn browse(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, project_id: i64) !Choice {
    return run(allocator, screen, term, project_id, false);
}

fn run(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, project_id: i64, with_commands: bool) !Choice {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    // Messages that quote a title are written here; they outlive one menu.
    var notice_buf: [commands.MESSAGE_MAX]u8 = undefined;
    var question_buf: [commands.MESSAGE_MAX]u8 = undefined;
    var highlight: usize = 0;

    // Each pass shows the entries as they are now; a change starts a new pass.
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const entries = try sqlite.listEntriesByRecent(arena, project_id);
        const lines = try lines_mod.withNew(arena, entries, "title");

        var menu = gmenu.Menu{
            .header = labels.ENTRIES_HEADER,
            .lines = lines,
            .highlight = @min(highlight, lines.len - 1),
        };
        var pending_delete: ?usize = null;

        pass: while (true) {
            switch (try gmenu.run(&menu, screen, term)) {
                .back => return .back,
                .chosen => |line| return if (line == 0) .new else .{ .open = try allocator.dupe(u8, entries[line - 1].gid) },
                // Only `/rename` opens a field in this menu.
                .typed => |typed| {
                    if (!gid.titleFits(project_id, typed.text)) {
                        menu.notice = gid.PREFIX_REFUSED;
                        continue;
                    }
                    try sqlite.renameEntry(entries[typed.line - 1].gid, typed.text);
                    highlight = typed.line;
                    break :pass;
                },
                .command => |command| {
                    if (!with_commands) {
                        menu.notice = labels.NO_COMMANDS_WHILE_BROWSING;
                        continue;
                    }
                    const which = commands.parse(command.text) orelse {
                        menu.notice = commands.unknown(&notice_buf, command.text);
                        continue;
                    };
                    // On any line, `new` included.
                    if (which == .find) return .find;
                    if (which == .corrections) return .corrections;
                    if (command.line == 0) {
                        menu.notice = labels.CHOOSE_ENTRY_FIRST;
                        continue;
                    }
                    const entry = entries[command.line - 1];
                    switch (which) {
                        .rename => menu.openField(command.line, labels.RENAME_PLACEHOLDER, gmenu.FIELD_MAX),
                        .delete => {
                            pending_delete = command.line;
                            menu.askConfirm(commands.deleteQuestion(&question_buf, entry.title));
                        },
                        .move => {
                            try moveEntry(allocator, screen, term, project_id, entry);
                            highlight = command.line;
                            break :pass;
                        },
                        .find, .corrections => unreachable, // handled above
                    }
                },
                .answer => |yes| {
                    const line = pending_delete orelse continue;
                    pending_delete = null;
                    if (!yes) continue;
                    // As `am delete`.
                    try sqlite.deleteGentry(entries[line - 1].gid);
                    highlight = line;
                    break :pass;
                },
            }
        }
    }
}

/// `/move`: choose a project (or create one) and move `entry` there. Ctrl+G
/// or choosing its own project moves nothing.
fn moveEntry(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, from: i64, entry: sqlite.RecentEntry) !void {
    const target = (try project.chooseTarget(allocator, screen, term, MoveCheck{ .from = from, .title = entry.title })) orelse return;
    defer allocator.free(target.name);
    if (target.id != from) try sqlite.moveEntry(entry.gid, target.id);
}

/// A project can take the entry when its title starts with one of that
/// project's prefixes. Its own project is accepted (nothing moves).
const MoveCheck = struct {
    from: i64,
    title: []const u8,

    pub fn refusal(self: MoveCheck, project_id: i64, project_name: []const u8, buf: []u8) ?[]const u8 {
        if (project_id == self.from or gid.titleFits(project_id, self.title)) return null;
        return commands.prefixRefusedFor(buf, project_name);
    }
};
