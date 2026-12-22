//! The corrections page of one find: its findings, a separator that cannot
//! be highlighted, then the correct list (empty when the page opens, or the
//! confirmed list of a find corrected before; confirming again replaces it).
//!
//!   /correct      on a finding: adds its node as it was found
//!   /remove       on a correct-list item: takes it out
//!   /adjust-node  on a correct-list item: opens its entry; `::correct`
//!                 there replaces the item's node
//!   /browse       project selection → entry selection → an entry, where
//!                 `::correct` adds a node
//!   /confirm      asks g/n; g saves the list to the find log and ends
//!                 correcting (refused while the list is empty)
//!
//! Enter opens the highlighted node read-only: a finding as it was found, a
//! correct-list item as it was when it was taken.
//!
//! A node is in the list once. Ctrl+G goes back to the results; with
//! changes not saved it asks g/n first. Errors and refusals go on the
//! message line. Nothing here writes to the events table.

const std = @import("std");
const gterminal = @import("gterminal");
const gmenu = @import("gmenu");
const gtext = @import("gtext");
const sqlite = @import("sqlite");
const labels = @import("labels.zig");
const lines_mod = @import("lines.zig");
const commands = @import("commands.zig");
const browse = @import("browse.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

pub const Outcome = enum {
    /// Ctrl+G; nothing saved.
    back,
    /// The corrections were saved.
    confirmed,
};

/// What a g/n question on this page is about.
const Question = enum { confirm, leave };

pub fn run(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, info_dir: []const u8, find: *const sqlite.Find) !Outcome {
    // Nodes taken while correcting, and each pass's lines.
    var items_arena = std.heap.ArenaAllocator.init(allocator);
    defer items_arena.deinit();
    var pass_arena = std.heap.ArenaAllocator.init(allocator);
    defer pass_arena.deinit();

    var list = browse.List.init(allocator);
    defer list.deinit();
    // A find corrected before starts from what was confirmed; that is not a
    // change until something is added, removed or replaced.
    for (find.corrections) |item| _ = try list.add(item);
    list.changed = false;

    const findings = find.results.len;
    var notice_buf: [commands.MESSAGE_MAX]u8 = undefined;
    var highlight: usize = 0;
    var notice: ?[]const u8 = null;

    // Each pass shows the list as it is now; a change starts a new pass.
    while (true) {
        _ = pass_arena.reset(.retain_capacity);
        const lines = try pageLines(pass_arena.allocator(), find, list.items.items);
        var menu = gmenu.Menu{
            .header = labels.CORRECTIONS_HEADER,
            .lines = lines,
            .separator = findings,
            .highlight = settle(@min(highlight, lines.len - 1), findings, lines.len),
            .notice = notice,
        };
        notice = null;
        var question: ?Question = null;

        pass: while (true) {
            switch (try gmenu.run(&menu, screen, term)) {
                .back => {
                    if (!list.changed) return .back;
                    question = .leave;
                    menu.askConfirm(labels.LEAVE_QUESTION);
                },
                .answer => |yes| {
                    const asked = question orelse continue;
                    question = null;
                    if (!yes) continue;
                    switch (asked) {
                        .leave => return .back,
                        .confirm => {
                            try sqlite.saveFindCorrections(find.id, list.items.items);
                            return .confirmed;
                        },
                    }
                },
                .command => |command| {
                    const which = commands.parse(command.text) orelse {
                        menu.notice = commands.unknown(&notice_buf, command.text);
                        continue;
                    };
                    const line = lines_mod.kindOf(command.line, findings);
                    switch (which) {
                        .correct => switch (line) {
                            .finding => |i| {
                                const result = find.results[i];
                                const added = try list.add(.{ .node = result.node, .project_name = result.project_name });
                                if (added == .duplicate) {
                                    menu.notice = labels.ALREADY_IN_LIST;
                                    continue;
                                }
                                highlight = command.line;
                                break :pass;
                            },
                            .separator, .item => menu.notice = labels.CHOOSE_FINDING,
                        },
                        .remove => switch (line) {
                            .item => |i| {
                                list.remove(i);
                                highlight = command.line;
                                break :pass;
                            },
                            .finding, .separator => menu.notice = labels.CHOOSE_CORRECT_ITEM,
                        },
                        .adjust_node => switch (line) {
                            .item => |i| {
                                notice = try browse.adjust(screen, term, info_dir, &list, i, items_arena.allocator());
                                highlight = command.line;
                                break :pass;
                            },
                            .finding, .separator => menu.notice = labels.CHOOSE_CORRECT_ITEM,
                        },
                        .browse => {
                            try browse.run(allocator, screen, term, info_dir, &list, items_arena.allocator());
                            highlight = command.line;
                            break :pass;
                        },
                        .confirm => {
                            if (list.items.items.len == 0) {
                                menu.notice = labels.LIST_EMPTY;
                                continue;
                            }
                            question = .confirm;
                            menu.askConfirm(labels.CONFIRM_QUESTION);
                        },
                        // Typed on the results list, not here.
                        .correction => menu.notice = commands.unknown(&notice_buf, command.text),
                    }
                },
                .chosen => |line| {
                    const node = switch (lines_mod.kindOf(line, findings)) {
                        .finding => |i| find.results[i].node,
                        .item => |i| list.items.items[i].node,
                        .separator => continue,
                    };
                    try gtext.viewNode(screen, term, node.title, node.excerpt);
                },
                // No field on this page.
                .typed => {},
            }
        }
    }
}

/// The findings, the separator and the correct list, one line each.
fn pageLines(arena: std.mem.Allocator, find: *const sqlite.Find, items: []const sqlite.FindCorrection) ![]const []const u8 {
    const findings = try arena.alloc([]const u8, find.results.len);
    for (find.results, findings) |result, *line| {
        line.* = try lines_mod.nodeLine(arena, result.project_name, result.node.title, result.node.path);
    }
    const listed = try arena.alloc([]const u8, items.len);
    for (items, listed) |item, *line| {
        line.* = try lines_mod.nodeLine(arena, item.project_name, item.node.title, item.node.path);
    }
    return lines_mod.withSeparator(arena, findings, listed);
}

/// A highlight that is not on the separator: the line after it, or before
/// it when it is the last line.
fn settle(highlight: usize, separator: usize, len: usize) usize {
    if (highlight != separator) return highlight;
    if (separator + 1 < len) return separator + 1;
    return separator -| 1;
}
