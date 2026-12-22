//! The fixed texts of the project and entry menus.

/// First line of both menus.
pub const NEW = "new";

pub const PROJECTS_HEADER = "projects";
pub const ENTRIES_HEADER = "entries";

/// Why a typed project name was refused (see `sqlite.ProjectNameProblem`).
pub const NAME_INVALID = "use 1..64 of a-z 0-9 _ -, not starting with -";
pub const NAME_RESERVED = "reserved name";
pub const NAME_ACTIVE = "name already used by an active project";

/// Shown in a `/rename` field until the first key replaces it.
pub const RENAME_PLACEHOLDER = "...";

/// A command typed with the highlight on `new`.
pub const CHOOSE_PROJECT_FIRST = "choose a project first";
pub const CHOOSE_ENTRY_FIRST = "choose an entry first";

/// A command typed while choosing where `/move` puts an entry.
pub const NO_COMMANDS_WHILE_MOVING = "no commands while moving an entry";

/// A command typed while browsing for a correction (`/browse`).
pub const NO_COMMANDS_WHILE_BROWSING = "no commands while browsing";
