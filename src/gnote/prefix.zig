//! Prefix management screen (/gprefix on the title page).

const std = @import("std");
const gterminal = @import("gterminal");
const topRight = @import("topRight");
const sqlite = @import("sqlite");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

/// Shows the effective prefix list for the project. Behaviour depends on
/// whether this is the "upa" (default) project:
///   - upa project: user can add/remove prefixes (changes propagate as
///     the default set for all projects). No separate project section.
///   - other project: defaults from upa are shown read-only; user can
///     only add/remove project-specific prefixes.
/// No reset-defaults option in TUI (CLI --hard-reset-prefix only).
/// Ctrl+G returns to the title page.
pub fn show(screen: *Screen, term: *Terminal, project_id: i64, project_name: []const u8) !void {
    const is_default_project = std.mem.eql(u8, project_name, sqlite.DEFAULT_PROJECT_NAME);
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    while (true) {
        // Fetch current prefixes for this project
        const prefixes = sqlite.listPrefixes(alloc, project_id) catch &[_]sqlite.Prefix{};
        defer {
            for (prefixes) |p| alloc.free(p.phrase);
            alloc.free(prefixes);
        }

        // Also fetch upa defaults if this is NOT the default project
        var upa_prefixes: []sqlite.Prefix = &[_]sqlite.Prefix{};
        var upa_pid: ?i64 = null;
        if (!is_default_project) {
            upa_pid = sqlite.getProjectByName(sqlite.DEFAULT_PROJECT_NAME) catch null;
            if (upa_pid) |upid| {
                upa_prefixes = sqlite.listPrefixes(alloc, upid) catch &[_]sqlite.Prefix{};
            }
        }
        defer {
            if (!is_default_project) {
                for (upa_prefixes) |p| alloc.free(p.phrase);
                alloc.free(upa_prefixes);
            }
        }

        try screen.clear();
        const right_col: u16 = if (screen.cols > 15) screen.cols - 10 else 70;

        // Header: just "prefix list"
        _ = try topRight.renderHeaderWithPipe(screen, 1, right_col, "prefix list", true);

        var row: u16 = 3;

        // ===default=== section title
        try topRight.renderRightAlignedLine(screen, row, right_col, "===default===");
        row += 1;

        if (is_default_project) {
            // In upa project: all prefixes ARE the defaults
            for (prefixes) |p| {
                if (row >= screen.rows - 4) break;
                try topRight.renderRightAlignedLine(screen, row, right_col, p.phrase);
                row += 1;
            }
            if (prefixes.len == 0) {
                try topRight.renderRightAlignedLine(screen, row, right_col, "(no prefixes)");
                row += 1;
            }
        } else {
            // In non-upa project: show inherited upa defaults (read-only)
            for (upa_prefixes) |p| {
                if (row >= screen.rows - 4) break;
                try topRight.renderRightAlignedLine(screen, row, right_col, p.phrase);
                row += 1;
            }
            if (upa_prefixes.len == 0) {
                try topRight.renderRightAlignedLine(screen, row, right_col, "(none)");
                row += 1;
            }

            // ===<project>=== section for project-specific prefixes
            row += 1; // spacer
            var section_buf: [128]u8 = undefined;
            const section_title = std.fmt.bufPrint(&section_buf, "==={s}===", .{project_name}) catch "===project===";
            try topRight.renderRightAlignedLine(screen, row, right_col, section_title);
            row += 1;

            var project_count: usize = 0;
            for (prefixes) |p| {
                if (p.is_default) continue;
                if (row >= screen.rows - 4) break;
                try topRight.renderRightAlignedLine(screen, row, right_col, p.phrase);
                row += 1;
                project_count += 1;
            }
            if (project_count == 0) {
                try topRight.renderRightAlignedLine(screen, row, right_col, "(none)");
                row += 1;
            }
        }

        // Controls hint at bottom, right-aligned
        row = screen.rows - 2;
        try topRight.renderRightAlignedLine(screen, row, right_col, "a: add | r: remove | ctrl+g: back");

        try screen.cursorHide();
        try screen.flush();

        // Wait for input
        while (true) {
            if (try term.readKeyEx()) |key| {
                if (key == 0x07) return; // Ctrl+G - back to the title page

                if (key == 'a') {
                    // Add prefix: show inline prompt
                    try screen.moveTo(screen.rows - 1, 5);
                    try screen.clearLine();
                    try screen.write("add prefix: ");
                    try screen.cursorShow();
                    try screen.flush();

                    var phrase_buf: [64]u8 = undefined;
                    var phrase_len: usize = 0;
                    while (true) {
                        if (try term.readKeyEx()) |k| {
                            if (k == 0x07) break; // Ctrl+G cancel
                            if (k == '\r' or k == '\n') {
                                if (phrase_len > 0) {
                                    sqlite.insertPrefix(project_id, phrase_buf[0..phrase_len]) catch {};
                                }
                                break;
                            }
                            if ((k == 127 or k == 8) and phrase_len > 0) {
                                phrase_len -= 1;
                                try screen.write("\x1b[D \x1b[D");
                                try screen.flush();
                                continue;
                            }
                            if (k >= 32 and k <= 126 and phrase_len < 64) {
                                phrase_buf[phrase_len] = @intCast(k);
                                phrase_len += 1;
                                try screen.write(phrase_buf[phrase_len - 1 .. phrase_len]);
                                try screen.flush();
                            }
                        }
                    }
                    break; // Redraw
                }

                if (key == 'r') {
                    // Remove prefix: show inline prompt
                    try screen.moveTo(screen.rows - 1, 5);
                    try screen.clearLine();
                    try screen.write("remove prefix: ");
                    try screen.cursorShow();
                    try screen.flush();

                    var phrase_buf: [64]u8 = undefined;
                    var phrase_len: usize = 0;
                    while (true) {
                        if (try term.readKeyEx()) |k| {
                            if (k == 0x07) break;
                            if (k == '\r' or k == '\n') {
                                if (phrase_len > 0) {
                                    if (!is_default_project) {
                                        // Non-upa: only remove project-specific prefixes
                                        var is_seeded = false;
                                        for (prefixes) |p| {
                                            if (p.is_default and std.mem.eql(u8, p.phrase, phrase_buf[0..phrase_len])) {
                                                is_seeded = true;
                                                break;
                                            }
                                        }
                                        if (!is_seeded) {
                                            sqlite.deletePrefix(project_id, phrase_buf[0..phrase_len]) catch {};
                                        }
                                    } else {
                                        sqlite.deletePrefix(project_id, phrase_buf[0..phrase_len]) catch {};
                                    }
                                }
                                break;
                            }
                            if ((k == 127 or k == 8) and phrase_len > 0) {
                                phrase_len -= 1;
                                try screen.write("\x1b[D \x1b[D");
                                try screen.flush();
                                continue;
                            }
                            if (k >= 32 and k <= 126 and phrase_len < 64) {
                                phrase_buf[phrase_len] = @intCast(k);
                                phrase_len += 1;
                                try screen.write(phrase_buf[phrase_len - 1 .. phrase_len]);
                                try screen.flush();
                            }
                        }
                    }
                    break; // Redraw
                }
            }
        }
    }
}
