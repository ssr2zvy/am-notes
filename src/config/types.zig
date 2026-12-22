const std = @import("std");

pub const SCHEMA_VERSION: u32 = 1;

/// Hard bounds enforced by current fixed buffers. Values outside these
/// ranges are rejected (never silently truncated).
pub const Bound = struct {
    pub const undo_depth_max: u32 = 100;
    pub const undo_snapshot_bytes: u32 = 4096;
    pub const gstage_buffer_bytes: u32 = 4096;
    pub const gtext_content_bytes: u32 = 65536;
    pub const busy_timeout_ms_max: u32 = 60_000;
    /// Most threads one model run may use (the engine's own limit).
    pub const model_threads_max: u32 = 64;
};

pub const Durability = enum {
    normal,
    full,
    extra,

    pub fn fromSlice(s: []const u8) ?Durability {
        if (std.mem.eql(u8, s, "normal")) return .normal;
        if (std.mem.eql(u8, s, "full")) return .full;
        if (std.mem.eql(u8, s, "extra")) return .extra;
        // "off" intentionally unsupported — do not weaken durability via config.
        return null;
    }

    pub fn toSlice(self: Durability) []const u8 {
        return switch (self) {
            .normal => "normal",
            .full => "full",
            .extra => "extra",
        };
    }

    /// Value for `PRAGMA synchronous=...`
    pub fn pragmaSynchronous(self: Durability) []const u8 {
        return switch (self) {
            .normal => "NORMAL",
            .full => "FULL",
            .extra => "EXTRA",
        };
    }
};

pub const PathsConfig = struct {
    /// Directory for user state (relative to package root unless absolute).
    vin_dir: []const u8 = "vin",
    /// SQLite database path relative to package root.
    db_file: []const u8 = "vin/am.db",
    /// Folder holding the model packages.
    models_dir: []const u8 = "models",
    /// Stored embeddings for `am embed` / `am find`. Derived from the
    /// entries and rebuildable, so it lives in its own file, not in db_file.
    index_file: []const u8 = "vin/am.index.db",
    /// The file `::np` in the editor adds node paths to. Empty: not set,
    /// and `::np` does nothing. `am upaupa nodepad <file>` always writes it
    /// absolute; a relative path written by hand resolves against the
    /// package root.
    nodepad: []const u8 = "",
};

pub const LoggingConfig = struct {
    log_event: bool = true,
    log_trace: bool = true,
    /// Off by default: screen_trace already rebuilds every screen, and
    /// snapshots were about 97% of the logged bytes.
    log_snapshot: bool = false,
};

pub const ProjectConfig = struct {
    /// Migration-sink / legacy default project name (not auto-created on fresh DBs).
    default_name: []const u8 = "upa",
    default_prefixes: []const []const u8 = &.{},
};

pub const TuiConfig = struct {
    show_hints: bool = true,
    hint_text: []const u8 = "type /g + enter for help (works in gstage and gtext)",
    /// Cumulative screen-time threshold before repeating the idle hint.
    hint_idle_ms: i64 = 600_000,
    /// Per-session window during which the hint may still show.
    hint_session_timeout_ms: i64 = 14_000,
};

pub const LimitsConfig = struct {
    undo_depth: u32 = Bound.undo_depth_max,
    /// gstage title/input fixed buffer — must equal Bound.gstage_buffer_bytes until refactor.
    gstage_buffer_bytes: u32 = Bound.gstage_buffer_bytes,
    /// gtext content + CLI -c combined body max — must be <= Bound.gtext_content_bytes.
    gtext_content_bytes: u32 = Bound.gtext_content_bytes,
    /// No longer limits anything: undo now stores only the changed region of
    /// each step in a fixed pool (topRight/input/undo.zig). Still accepted
    /// (and must equal Bound.undo_snapshot_bytes) so existing am.json files,
    /// which earlier versions of `am` wrote with this key, keep validating.
    undo_snapshot_bytes: u32 = Bound.undo_snapshot_bytes,
};

pub const DatabaseConfig = struct {
    busy_timeout_ms: u32 = 1000,
    durability: Durability = .normal,
};

/// The global switches. No command-line option can turn on what these turn off.
pub const PolicyConfig = struct {
    /// Off: `am embed` and `am find` (by meaning) refuse to run.
    flow_enabled: bool = true,
    /// Off: no model package is loaded.
    model_enabled: bool = true,
};

pub const ModelConfig = struct {
    /// When false, missing model package must not block TUI/entry commands.
    required_for_entry: bool = false,
    /// Package folder (under models_dir) of the embedding model used by
    /// `am embed` / `am find`.
    embedder_id: []const u8 = "embedder",
    /// Package folder (under models_dir) of the reranking model used by `am find`.
    reranker_id: []const u8 = "reranker",
    /// Threads `am embed` uses. One by default: it is bulk work that
    /// should leave the machine usable.
    embed_threads: u32 = 1,
    /// Threads `am find` uses for the search string and for reranking.
    find_threads: u32 = 2,
};

/// Why a configuration file is the one in force.
pub const Source = enum {
    /// Given with `-cf <path>`, for this run only.
    cf,
    /// `vin/am.json`, made by `am upaupa config <path>` or by a settings
    /// change while the default was in force.
    installed,
    /// `am.default.json` beside `am`: no config is installed. Never written.
    defaults,
};

/// Immutable effective configuration for one process run (after init).
pub const EffectiveConfig = struct {
    schema_version: u32 = SCHEMA_VERSION,
    /// Absolute root that relative paths resolve against: the folder of the
    /// executable, or the current folder for a `-cf` file.
    package_root: []const u8 = "",
    /// Absolute path of the file in force (see `Source`), applied over the
    /// built-in defaults. A settings change changes only that value in it,
    /// except in `am.default.json`: it is then copied to `vin/am.json` and
    /// the value changed there, which becomes the file in force. It may not
    /// exist when it is `am.default.json`.
    config_path: []const u8 = "",
    source: Source = .defaults,
    /// Absolute resolved paths derived from package_root + relative fields.
    resolved: ResolvedPaths = .{},
    paths: PathsConfig = .{},
    logging: LoggingConfig = .{},
    project: ProjectConfig = .{},
    tui: TuiConfig = .{},
    limits: LimitsConfig = .{},
    database: DatabaseConfig = .{},
    policy: PolicyConfig = .{},
    model: ModelConfig = .{},
};

pub const ResolvedPaths = struct {
    vin_dir: []const u8 = "",
    db_file: []const u8 = "",
    models_dir: []const u8 = "",
    index_file: []const u8 = "",
    embedder_package_dir: []const u8 = "",
    reranker_package_dir: []const u8 = "",
    /// Empty when `paths.nodepad` is not set.
    nodepad: []const u8 = "",
};

/// Default title-prefix phrases (same order as historical sqlite seed list).
pub const EMBEDDED_DEFAULT_PREFIXES = [_][]const u8{
    "explain",
    "explaining",
    "describe",
    "describing",
    "what is",
    "how is",
    "why is",
    "how to",
    "decision:",
    "change:",
    "fix:",
    "investigate:",
};
