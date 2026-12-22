//! `gfind`: `/find` in the TUI. The search string is typed on `find|`; the
//! search runs as its own `am find` process (recorded in the find log
//! like any find); its results are listed, each openable read-only; and
//! `/correction` records which nodes the find should have returned.
//!
//!   find|  ── Enter ──▶ results ── /correction ──▶ corrections page
//!     │                   │  ▲                         │      │
//!   Ctrl+G              Ctrl+G └──────── Ctrl+G ───────┘   /confirm g
//!     ▼                   ▼                                    ▼
//!   the menu /find      project selection ◀── Ctrl+G ── findings view
//!   was typed in                                         (confirmed)
//!
//! `/corrections` in a menu lists the latest finds, whatever they searched
//! and wherever it is typed; Enter on one opens its corrections page
//! directly (its results stand above the separator there). A find that was
//! corrected before opens with its correct list, to be changed.
//!
//!   recent finds ── Enter ──▶ corrections page ── /confirm g ──▶ findings view
//!     │    ▲                         │                               │
//!   Ctrl+G └──────── Ctrl+G ─────────┴─────────── Ctrl+G ────────────┘
//!     ▼
//!   the menu /corrections was typed in
//!
//! None of these screens writes to the events table; notes edited while
//! browsing for a correction are logged as usual.

const std = @import("std");
const gterminal = @import("gterminal");
const sqlite = @import("sqlite");
const search = @import("search.zig");
const query = @import("query.zig");
const results = @import("results.zig");
const correct_page = @import("correct_page.zig");
const recent = @import("recent.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;

pub const Scope = search.Scope;

pub const Exit = enum {
    /// Ctrl+G on `find|`: back to the menu `/find` was typed in.
    to_menu,
    /// Ctrl+G on the results: to project selection.
    to_projects,
};

/// `/find` from a menu, searching `scope`.
pub fn run(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, info_dir: []const u8, scope: Scope) !Exit {
    switch (try query.run(allocator, screen, term, scope)) {
        .back => return .to_menu,
        .found => |find_id| {
            try showFind(allocator, screen, term, info_dir, find_id, .results);
            return .to_projects;
        },
    }
}

/// `/corrections` from a menu: the latest finds, until Ctrl+G goes back to
/// that menu. Each one chosen opens its corrections; leaving them comes
/// back to the list.
pub fn corrections(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, info_dir: []const u8) !void {
    var highlight: usize = 0;
    while (try recent.run(allocator, screen, term, &highlight)) |find_id| {
        try showFind(allocator, screen, term, info_dir, find_id, .correcting);
    }
}

/// Where `showFind` starts.
const Start = enum {
    /// The results list (`/find`); `/correction` opens the corrections.
    results,
    /// The corrections page (`/corrections`); leaving it ends.
    correcting,
};

/// Find `find_id` from `start`: its results, its corrections, and after
/// they are confirmed the findings view, until Ctrl+G leaves.
fn showFind(allocator: std.mem.Allocator, screen: *Screen, term: *Terminal, info_dir: []const u8, find_id: i64, start: Start) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const find = (try sqlite.loadFind(arena_state.allocator(), find_id)) orelse return;

    var correcting = start == .correcting;
    while (true) {
        if (!correcting) {
            switch (try results.run(allocator, screen, term, &find, false)) {
                .back => return,
                .correction => {},
            }
        }
        switch (try correct_page.run(allocator, screen, term, info_dir, &find)) {
            // Back to the results, or (started on the corrections) out.
            .back => if (start == .correcting) return,
            .confirmed => {
                // As saved: the findings, then the confirmed list.
                const corrected = (try sqlite.loadFind(arena_state.allocator(), find_id)) orelse return;
                _ = try results.run(allocator, screen, term, &corrected, true);
                return;
            },
        }
        correcting = false;
    }
}
