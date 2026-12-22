//! `gnote`: opening an entry's note, and the title page that creates a new
//! entry and opens its note. Shared by the TUI's menus (`main.zig`) and by
//! browsing for a correction (`gfind`). The note editor is `gtext`; while a
//! find is corrected, its `::correct` sink is passed through.

const note = @import("note.zig");
const title = @import("title.zig");

pub const open = note.open;
pub const NewEntry = title.NewEntry;
pub const create = title.create;
