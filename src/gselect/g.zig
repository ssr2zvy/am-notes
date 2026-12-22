//! `gselect`: the two menus `am` opens with. The project menu chooses or
//! creates a project; the entry menu of that project chooses `new` or an
//! entry. Both are the same `gmenu` menu (one UI); they differ only in the
//! rows they show and what a choice leads to. `/find` in either hands over
//! to the search, `/corrections` to the latest finds. Without commands,
//! both are browsed for a correction.
//! Neither writes to the events table.

const project = @import("project.zig");
const entry = @import("entry.zig");

pub const Project = project.Project;
pub const ProjectChoice = project.Choice;
pub const chooseProject = project.choose;
pub const browseProject = project.browse;

pub const EntryChoice = entry.Choice;
pub const chooseEntry = entry.choose;
pub const browseEntry = entry.browse;
