//! Reaching a node to correct with: `/browse` goes through project
//! selection and entry selection (both with `new`, no other commands) to an
//! entry, editable as usual; `::correct` there adds the node the cursor's
//! line belongs to, as it is at that moment. Ctrl+G steps back one level at
//! a time: note, entry selection, project selection, corrections page.
//!
//! `/adjust-node` opens the entry of one correct-list item; `::correct`
//! there replaces that item's node. Leaving without it changes nothing.

const std = @import("std");
const gterminal = @import("gterminal");
const gselect = @import("gselect");
const gnote = @import("gnote");
const gtext = @import("gtext");
const gid = @import("gid");
const sqlite = @import("sqlite");
const labels = @import("labels.zig");
const capture = @import("capture.zig");
const corrections = @import("corrections.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

pub const List = corrections.List(sqlite.FindCorrection);

/// `/browse`, until Ctrl+G on project selection. Nodes taken with
/// `::correct` are added to `list`; their text belongs to `arena`.
pub fn run(
    allocator: std.mem.Allocator,
    screen: *Screen,
    term: *Terminal,
    info_dir: []const u8,
    list: *List,
    arena: std.mem.Allocator,
) !void {
    while (true) {
        const project = (try gselect.browseProject(allocator, screen, term)) orelse return;
        defer allocator.free(project.name);

        var gid_mgr = try gid.GidStore.init(allocator, info_dir, project.id);
        defer gid_mgr.deinit();
        var sink = Sink{
            .list = list,
            .arena = arena,
            .target = .add,
            .project_name = try arena.dupe(u8, project.name),
        };

        while (true) {
            switch (try gselect.browseEntry(allocator, screen, term, project.id)) {
                // Back to project selection.
                .back => break,
                // Not offered while browsing.
                .find, .corrections => {},
                .open => |entry_gid| {
                    defer allocator.free(entry_gid);
                    const entry = gid_mgr.get(entry_gid) orelse continue;
                    try gnote.open(screen, term, entry_gid, entry.text(), info_dir, sink.correct());
                },
                .new => _ = try gnote.create(allocator, screen, term, &gid_mgr, project.id, project.name, info_dir, sink.correct()),
            }
        }
    }
}

/// `/adjust-node` on item `index` of `list`: its entry opens, and
/// `::correct` replaces the item's node. Returns why it cannot open (the
/// entry was deleted), or null.
pub fn adjust(
    screen: *Screen,
    term: *Terminal,
    info_dir: []const u8,
    list: *List,
    index: usize,
    arena: std.mem.Allocator,
) !?[]const u8 {
    const item_gid = list.items.items[index].node.gid;
    const entry = (try sqlite.getGentryWithBody(arena, item_gid)) orelse return labels.ENTRY_DELETED;
    // The entry's project now (it may have moved since the node was taken).
    var project_name = list.items.items[index].project_name;
    if (entry.project_id) |project_id| {
        if (try sqlite.getProjectById(arena, project_id)) |project| project_name = project.name;
    }
    var sink = Sink{
        .list = list,
        .arena = arena,
        .target = .{ .replace = index },
        .project_name = project_name,
    };
    try gnote.open(screen, term, item_gid, entry.text, info_dir, sink.correct());
    return null;
}

/// What `::correct` does in a note opened from here.
const Sink = struct {
    list: *List,
    arena: std.mem.Allocator,
    target: union(enum) { add, replace: usize },
    /// The project of the entry the note belongs to.
    project_name: []const u8,

    fn correct(self: *Sink) gtext.Correct {
        return .{ .context = self, .select = select };
    }

    fn select(context: *anyopaque, entry_gid: []const u8, title: []const u8, body: []const u8, cursor: usize) []const u8 {
        const self: *Sink = @ptrCast(@alignCast(context));
        const item = self.take(entry_gid, title, body, cursor) catch return labels.NOT_ON_A_NODE;
        const node = item orelse return labels.NOT_ON_A_NODE;
        switch (self.target) {
            .add => return switch (self.list.add(node) catch return labels.NOT_ON_A_NODE) {
                .done => labels.NODE_SELECTED,
                .duplicate => labels.ALREADY_IN_LIST,
            },
            .replace => |index| return switch (self.list.replace(index, node)) {
                .done => labels.NODE_REPLACED,
                .duplicate => labels.ALREADY_IN_LIST,
            },
        }
    }

    /// The cursor's node as it is now, kept in `arena`.
    fn take(self: *Sink, entry_gid: []const u8, title: []const u8, body: []const u8, cursor: usize) !?sqlite.FindCorrection {
        const got = (try capture.nodeAt(self.arena, title, body, cursor)) orelse return null;
        return .{
            .node = .{
                .gid = try self.arena.dupe(u8, entry_gid),
                .node_index = got.node_index,
                .path = got.path,
                .title = try self.arena.dupe(u8, title),
                .excerpt = got.excerpt,
                .fingerprint = got.fingerprint,
            },
            .project_name = self.project_name,
        };
    }
};
