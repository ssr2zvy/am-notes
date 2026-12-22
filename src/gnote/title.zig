//! The title page for a new entry: the title is typed, the entry created
//! and its note opened. A title the project's prefixes refuse stays on the
//! page with the message.

const std = @import("std");
const gterminal = @import("gterminal");
const gstage = @import("gstage");
const gtext = @import("gtext");
const gid = @import("gid");
const handleEvent = @import("handleEvent");
const session = @import("session");
const note = @import("note.zig");
const prefix = @import("prefix.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

pub const NewEntry = enum {
    /// Ctrl+G on the title page.
    back,
    /// An entry was created and its note closed.
    opened,
};

/// The title page for a new entry in project `project_id` (`project_name`),
/// until Ctrl+G goes back or an entry is created and its note closed.
/// `correct` is passed to the note (see `note.open`).
pub fn create(
    allocator: std.mem.Allocator,
    screen: *Screen,
    term: *Terminal,
    gid_mgr: *gid.GidStore,
    project_id: i64,
    project_name: []const u8,
    info_dir: []const u8,
    correct: ?gtext.Correct,
) !NewEntry {
    // The title page edits in `input_buf`; a refused title is kept apart
    // from it in `kept_buf` until the page opens again.
    var input_buf: [4096]u8 = undefined;
    var kept_buf: [4096]u8 = undefined;
    var initial = gstage.Initial{};
    var events = handleEvent.EventTracker.init(info_dir, session.getSessionId());

    while (true) {
        try screen.clear();
        try screen.moveTo(1, 1);
        events.log(
            .{ .stage_id = .gstage, .mode_id = .gstage_input },
            .{ .event_id = .gstage_open, .context = .{} },
        );
        const result = try gstage.run(screen, term, &input_buf, gid_mgr, info_dir, initial);
        initial = .{};
        switch (result) {
            .back => return .back,
            .show_prefix => try prefix.show(screen, term, project_id, project_name),
            .submit => |text| {
                const new_gid = gid_mgr.create(text) catch |err| switch (err) {
                    gid.GidError.PrefixViolation => {
                        @memcpy(kept_buf[0..text.len], text);
                        initial = .{ .title = kept_buf[0..text.len], .notice = gid.PREFIX_REFUSED };
                        continue;
                    },
                    else => return err,
                };
                defer allocator.free(new_gid);

                // Log gentry_create event with the new gid
                events.log(
                    .{ .stage_id = .gstage, .mode_id = .gstage_input },
                    .{ .event_id = .gentry_create, .gid = new_gid, .context = .{
                        .keys_typed = "enter",
                    } },
                );
                // Log gtext_create event (new gtext file will be created)
                events.log(
                    .{ .stage_id = .gtext, .mode_id = .gtext_editing },
                    .{ .event_id = .gtext_create, .gid = new_gid, .context = .{} },
                );

                try note.open(screen, term, new_gid, text, info_dir, correct);
                return .opened;
            },
        }
    }
}
