//! The project menu: `new`, then the active projects, most recently
//! modified first. Enter on `new` opens a text field for the name of a
//! project to create. `/rename` and `/delete` act on the highlighted
//! project; `/find` searches every project; `/corrections` lists the latest
//! finds to correct. The same menu, without
//! commands, chooses where `/move` puts an entry (`chooseTarget`) and the
//! project to browse for a correction (`browse`).

const std = @import("std");
const gterminal = @import("gterminal");
const gmenu = @import("gmenu");
const sqlite = @import("sqlite");
const labels = @import("labels.zig");
const lines_mod = @import("lines.zig");
const commands = @import("commands.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

pub const Project = struct {
    id: i64,
    /// Owned by the allocator passed to `choose` / `chooseTarget`.
    name: []const u8,
};

pub const Choice = union(enum) {
    /// A project chosen or created; its name owned by the allocator passed
    /// to `choose`.
    chosen: Project,
    /// `/find` was typed.
    find,
    /// `/corrections` was typed.
    corrections,
    /// Ctrl+G.
    back,
};

/// Who the menu is shown for: the commands it takes and what refuses them.
const Mode = enum { full, moving, browsing };

/// Show the project menu until a project is chosen or created, `/find` or
/// `/corrections` is typed, or Ctrl+G is pressed.
pub fn choose(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal) !Choice {
    return run(allocator, screen, term, .full, AcceptAll{});
}

/// The project menu without commands, for choosing where an entry goes.
/// `check.refusal(project_id, project_name, buf)` returns null to accept a
/// project, or why it is refused (shown on the message line; may be written
/// into `buf`). A project created with `new` is checked too, after it is
/// created.
pub fn chooseTarget(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, check: anytype) !?Project {
    return chosenOrNull(try run(allocator, screen, term, .moving, check));
}

/// The project menu without commands (`new` still works), for browsing to
/// the node of a correction.
pub fn browse(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal) !?Project {
    return chosenOrNull(try run(allocator, screen, term, .browsing, AcceptAll{}));
}

fn chosenOrNull(choice: Choice) ?Project {
    return switch (choice) {
        .chosen => |project| project,
        .find, .corrections, .back => null,
    };
}

const AcceptAll = struct {
    pub fn refusal(_: AcceptAll, _: i64, _: []const u8, _: []u8) ?[]const u8 {
        return null;
    }
};

fn run(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, mode: Mode, check: anytype) !Choice {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();

    // Messages that quote a name are written here; they outlive one menu.
    var notice_buf: [commands.MESSAGE_MAX]u8 = undefined;
    var question_buf: [commands.MESSAGE_MAX]u8 = undefined;
    var highlight: usize = 0;
    var notice: ?[]const u8 = null;

    // Each pass shows the projects as they are now; a change starts a new pass.
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const projects = try sqlite.listProjectsByRecent(arena);
        const lines = try lines_mod.withNew(arena, projects, "name");

        var menu = gmenu.Menu{
            .header = labels.PROJECTS_HEADER,
            .lines = lines,
            .first_line_is_field = true,
            .highlight = @min(highlight, lines.len - 1),
            .notice = notice,
        };
        notice = null;
        var pending_delete: ?usize = null;

        pass: while (true) {
            switch (try gmenu.run(&menu, screen, term)) {
                .back => return .back,
                // Enter on `new` opens the text field instead; nothing to choose.
                .chosen => |line| if (line > 0) {
                    const project = projects[line - 1];
                    if (check.refusal(project.id, project.name, &notice_buf)) |why| {
                        menu.notice = why;
                        continue;
                    }
                    return .{ .chosen = .{ .id = project.id, .name = try allocator.dupe(u8, project.name) } };
                },
                .typed => |typed| {
                    if (typed.line == 0) {
                        // The `new` field: create the project.
                        if (try sqlite.projectNameProblem(typed.text)) |problem| {
                            menu.notice = refusal(problem);
                            continue;
                        }
                        const id = sqlite.insertProject(typed.text) catch |err| switch (err) {
                            // Another `am` took the name since the check.
                            error.ProjectExists => {
                                menu.notice = refusal(.active);
                                continue;
                            },
                            else => return err,
                        };
                        if (check.refusal(id, typed.text, &notice_buf)) |why| {
                            // It exists now: show it (most recent, under `new`).
                            notice = why;
                            highlight = 1;
                            break :pass;
                        }
                        return .{ .chosen = .{ .id = id, .name = try allocator.dupe(u8, typed.text) } };
                    }
                    // A `/rename` field.
                    switch (try sqlite.renameProject(projects[typed.line - 1].id, typed.text)) {
                        .refused => |problem| {
                            menu.notice = refusal(problem);
                            continue;
                        },
                        .renamed, .unchanged => {
                            highlight = typed.line;
                            break :pass;
                        },
                    }
                },
                .command => |command| {
                    switch (mode) {
                        .full => {},
                        .moving => {
                            menu.notice = labels.NO_COMMANDS_WHILE_MOVING;
                            continue;
                        },
                        .browsing => {
                            menu.notice = labels.NO_COMMANDS_WHILE_BROWSING;
                            continue;
                        },
                    }
                    // `/move` belongs to the entry menu.
                    const which = commands.parse(command.text) orelse {
                        menu.notice = commands.unknown(&notice_buf, command.text);
                        continue;
                    };
                    if (which == .move) {
                        menu.notice = commands.unknown(&notice_buf, command.text);
                        continue;
                    }
                    // On any line, `new` included.
                    if (which == .find) return .find;
                    if (which == .corrections) return .corrections;
                    if (command.line == 0) {
                        menu.notice = labels.CHOOSE_PROJECT_FIRST;
                        continue;
                    }
                    const project = projects[command.line - 1];
                    switch (which) {
                        .rename => menu.openField(command.line, labels.RENAME_PLACEHOLDER, gmenu.FIRST_LINE_FIELD_MAX),
                        .delete => {
                            pending_delete = command.line;
                            menu.askConfirm(commands.deleteQuestion(&question_buf, project.name));
                        },
                        .move, .find, .corrections => unreachable, // handled above
                    }
                },
                .answer => |yes| {
                    const line = pending_delete orelse continue;
                    pending_delete = null;
                    if (!yes) continue;
                    // The project and its entries, as `am project delete`.
                    try sqlite.softDeleteProjectCascade(projects[line - 1].id);
                    highlight = line;
                    break :pass;
                },
            }
        }
    }
}

fn refusal(problem: sqlite.ProjectNameProblem) []const u8 {
    return switch (problem) {
        .invalid => labels.NAME_INVALID,
        .reserved => labels.NAME_RESERVED,
        .active => labels.NAME_ACTIVE,
    };
}
