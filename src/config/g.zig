const std = @import("std");
const cfg_err = @import("error.zig");
const types = @import("types.zig");
const defaults = @import("defaults.zig");
const paths_mod = @import("paths.zig");
const parse = @import("parse.zig");
const loader = @import("loader.zig");

pub const ConfigError = cfg_err.ConfigError;
pub const SCHEMA_VERSION = types.SCHEMA_VERSION;
pub const Bound = types.Bound;
pub const Durability = types.Durability;
pub const PathsConfig = types.PathsConfig;
pub const LoggingConfig = types.LoggingConfig;
pub const ProjectConfig = types.ProjectConfig;
pub const TuiConfig = types.TuiConfig;
pub const LimitsConfig = types.LimitsConfig;
pub const DatabaseConfig = types.DatabaseConfig;
pub const PolicyConfig = types.PolicyConfig;
pub const ModelConfig = types.ModelConfig;
pub const EffectiveConfig = types.EffectiveConfig;
pub const ResolvedPaths = types.ResolvedPaths;
pub const Source = types.Source;
pub const sourceText = loader.sourceText;
pub const EMBEDDED_DEFAULT_PREFIXES = types.EMBEDDED_DEFAULT_PREFIXES;

pub const embeddedDefaultJson = defaults.embeddedDefaultJson;
pub const resolveBeside = paths_mod.resolveBeside;
pub const isValidProjectName = parse.isValidProjectName;
pub const isReservedProjectName = parse.isReservedProjectName;

const Runtime = struct {
    arena: std.heap.ArenaAllocator,
    effective: EffectiveConfig,
    /// The `-cf` file the run was started with, absolute; null when the
    /// config was found beside the executable.
    explicit_path: ?[]const u8 = null,
};

var g_runtime: ?Runtime = null;

fn ensureUninit() ConfigError!void {
    if (g_runtime != null) return ConfigError.AlreadyInitialized;
}

/// Initialize process-scoped effective config from dirname(selfExe): the
/// installed `vin/am.json`, or `am.default.json` when none is installed.
/// No cwd discovery. Effective config is immutable for the run except
/// the settings commands change (`setLoggingKey`, `setDefaultPrefixes`,
/// `setNodepad`), which write it (see `persist`).
pub fn initFromExe(allocator: std.mem.Allocator) ConfigError!void {
    try ensureUninit();
    const root = try paths_mod.packageRootFromExe();
    var rt = Runtime{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .effective = undefined,
    };
    errdefer rt.arena.deinit();
    rt.effective = try loader.loadFromPackageRoot(rt.arena.allocator(), root);
    try loader.validateEffective(&rt.effective);
    g_runtime = rt;
}

/// Initialize from a `-cf <path>` file, for this run only: that file over
/// the built-in defaults, its path and relative paths taken from the current
/// folder. Nothing is copied anywhere. Duplicates must be rejected by the
/// CLI before the call.
pub fn initFromPath(allocator: std.mem.Allocator, explicit_path: []const u8) ConfigError!void {
    try ensureUninit();
    var rt = Runtime{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .effective = undefined,
    };
    errdefer rt.arena.deinit();
    rt.effective = try loader.loadFromExplicitFile(rt.arena.allocator(), explicit_path);
    try loader.validateEffective(&rt.effective);
    rt.explicit_path = rt.effective.config_path;
    g_runtime = rt;
}

/// The `-cf` file this run was started with (absolute), so a process it
/// starts (the TUI's `am find`) runs with the same configuration. Null when
/// the configuration was found beside the executable.
pub fn explicitPath() ?[]const u8 {
    if (g_runtime) |*rt| return rt.explicit_path;
    return null;
}

/// Release process-scoped config. Safe to call if not initialized.
pub fn deinit(allocator: std.mem.Allocator) void {
    _ = allocator;
    if (g_runtime) |*rt| {
        rt.arena.deinit();
        g_runtime = null;
    }
}

pub fn isInitialized() bool {
    return g_runtime != null;
}

pub fn get() *const EffectiveConfig {
    if (g_runtime) |*rt| return &rt.effective;
    @panic("config.get() called before initFromExe/initFromPath");
}

pub fn tryGet() ?*const EffectiveConfig {
    if (g_runtime) |*rt| return &rt.effective;
    return null;
}

fn runtime() ConfigError!*Runtime {
    if (g_runtime) |*rt| return rt;
    return ConfigError.NotInitialized;
}

/// Where the next settings change of this run is written (see `persist`).
pub const SettingsTarget = struct {
    /// The file the change is written to.
    path: []const u8,
    /// Set while the default is in force: its path. The change then makes
    /// `path` (`vin/am.json`), the config file from then on.
    switch_from_default: ?[]const u8,
};

/// Where the next settings change goes, so the command can say so (also
/// on a dry run). Strings belong to `arena` or to the config.
pub fn settingsTarget(arena: std.mem.Allocator) ConfigError!SettingsTarget {
    const rt = try runtime();
    if (rt.effective.source != .defaults) {
        return .{ .path = rt.effective.config_path, .switch_from_default = null };
    }
    return .{
        .path = try loader.installedPath(arena, rt.effective.package_root),
        .switch_from_default = rt.effective.config_path,
    };
}

/// Write one settings change where settings changes go, changing only that
/// value in the file (the rest of it is kept as it is):
/// - a `-cf` run: the `-cf` file; the default and `vin/am.json` are not
///   touched;
/// - otherwise `vin/am.json`;
/// - when there is none (the default is in force): `vin/am.json` is made, a
///   copy of the default with the change, in force from then on. The default
///   (`am.default.json`) is never written. Both take relative paths from the
///   folder of `am`, so the copy means the same.
/// The caller applies the change only after this succeeds.
fn persist(allocator: std.mem.Allocator, rt: *Runtime, patch: loader.Patch) ConfigError!void {
    switch (rt.effective.source) {
        .cf, .installed => return loader.patchFile(allocator, rt.effective.config_path, patch),
        .defaults => {
            const target = try loader.installedPath(rt.arena.allocator(), rt.effective.package_root);
            try loader.copyPatched(allocator, rt.effective.config_path, target, patch);
            rt.effective.config_path = target;
            rt.effective.source = .installed;
        },
    }
}

pub fn validateEffective(cfg: *const EffectiveConfig) ConfigError!void {
    return loader.validateEffective(cfg);
}

pub fn writeInspect(writer: anytype, cfg: *const EffectiveConfig) !void {
    return loader.writeInspect(writer, cfg);
}

/// Persist and apply a single logging key change (upaupa), see `persist`;
/// the effective config changes only after a successful write.
pub fn setLoggingKey(allocator: std.mem.Allocator, key: []const u8, on: bool) ConfigError!void {
    const rt = try runtime();
    var pending_logging = rt.effective.logging;
    if (std.mem.eql(u8, key, "log_event")) {
        pending_logging.log_event = on;
    } else if (std.mem.eql(u8, key, "log_trace")) {
        pending_logging.log_trace = on;
    } else if (std.mem.eql(u8, key, "log_snapshot")) {
        pending_logging.log_snapshot = on;
    } else return ConfigError.UnsupportedValue;

    try persist(allocator, rt, .{ .logging = .{ .key = key, .on = on } });
    rt.effective.logging = pending_logging;
}

/// Persist and apply a new global prefix list (`project.default_prefixes`,
/// what `am prefix` changes without -p), see `persist`; the effective
/// config changes only after a successful write. New projects, and a project
/// reset with `am prefix reset -p`, get this list; existing projects keep
/// their own.
pub fn setDefaultPrefixes(allocator: std.mem.Allocator, prefixes: []const []const u8) ConfigError!void {
    const rt = try runtime();
    try loader.validatePrefixes(prefixes);
    const arena = rt.arena.allocator();
    const owned = arena.alloc([]const u8, prefixes.len) catch return ConfigError.OutOfMemory;
    for (prefixes, owned) |phrase, *slot| {
        slot.* = arena.dupe(u8, phrase) catch return ConfigError.OutOfMemory;
    }

    try persist(allocator, rt, .{ .default_prefixes = owned });
    rt.effective.project.default_prefixes = owned;
}

/// Persist and apply the nodepad file (`paths.nodepad`). `path` is absolute,
/// or empty to unset it. See `persist`; the effective config changes only
/// after a successful write.
pub fn setNodepad(allocator: std.mem.Allocator, path: []const u8) ConfigError!void {
    const rt = try runtime();
    if (path.len > 0 and !paths_mod.isAbsolute(path)) return ConfigError.PathRejected;
    const owned = rt.arena.allocator().dupe(u8, path) catch return ConfigError.OutOfMemory;

    try persist(allocator, rt, .{ .nodepad = owned });
    rt.effective.paths.nodepad = owned;
    rt.effective.resolved.nodepad = owned;
}

pub const InstallError = ConfigError || error{
    /// The file to install does not exist.
    ConfigFileMissing,
};

/// The config file in force without `-cf` before and after `am upaupa
/// config`. Paths belong to the arena given.
pub const ConfigSwitch = struct {
    /// `vin/am.json`.
    installed: []const u8,
    /// The shipped `am.default.json`.
    defaults: []const u8,
    /// A `vin/am.json` was in force before; otherwise the default was.
    was_installed: bool,
    /// `am upaupa config <path>`: the relative `paths.*` values in the
    /// file, which in `vin/am.json` are read from the folder of `am`.
    relative: []const RelativePath = &.{},
};

pub const RelativePath = loader.RelativePath;

fn configSwitch(arena: std.mem.Allocator, root: []const u8) ConfigError!ConfigSwitch {
    const installed = try loader.installedPath(arena, root);
    const was_installed = switch (loader.probeFile(installed)) {
        .present => true,
        .missing => false,
        .inaccessible => return ConfigError.IoFailure,
    };
    return .{
        .installed = installed,
        .defaults = try loader.defaultsPath(arena, root),
        .was_installed = was_installed,
    };
}

/// `am upaupa config <path>`: put the file at `source_path` into `vin/` as
/// `vin/am.json`, byte for byte. It is first validated as it will be read
/// there (over the built-in defaults, relative paths from the folder of
/// `am`), and replaces any earlier `vin/am.json` only once complete (unless
/// `dry_run`). The default is not changed. It is the config file from the
/// next run on.
pub fn installConfig(arena: std.mem.Allocator, source_path: []const u8, dry_run: bool) InstallError!ConfigSwitch {
    switch (loader.probeFile(source_path)) {
        .missing => return error.ConfigFileMissing,
        .inaccessible => return ConfigError.IoFailure,
        .present => {},
    }
    const root = try paths_mod.packageRootFromExe();
    const candidate = try loader.loadFile(arena, source_path, .installed, root);
    try loader.validateEffective(&candidate);
    var change = try configSwitch(arena, root);
    change.relative = try loader.relativePaths(arena, source_path, root);
    if (!dry_run) try loader.copyFile(arena, source_path, change.installed);
    return change;
}

/// `am upaupa config --default`: remove `vin/am.json` (unless `dry_run`), so
/// the default (`am.default.json`) is in force again from the next run on.
/// Nothing to do when the default already is.
pub fn useDefaultConfig(arena: std.mem.Allocator, dry_run: bool) InstallError!ConfigSwitch {
    const change = try configSwitch(arena, try paths_mod.packageRootFromExe());
    if (change.was_installed and !dry_run) {
        std.fs.cwd().deleteFile(change.installed) catch return ConfigError.IoFailure;
    }
    return change;
}

/// The nodepad file `::np` adds node paths to, absolute; null when it is
/// not set.
pub fn nodepadPath() ?[]const u8 {
    const cfg = tryGet() orelse return null;
    if (cfg.resolved.nodepad.len == 0) return null;
    return cfg.resolved.nodepad;
}

/// The global prefix list built into `am`: what `am prefix reset` restores.
/// Strings belong to `arena`.
pub fn builtInPrefixes(arena: std.mem.Allocator) ConfigError![]const []const u8 {
    return loader.builtInPrefixes(arena);
}

pub fn loggingIsEnabled(key: []const u8, default_val: bool) bool {
    const cfg = tryGet() orelse return default_val;
    if (std.mem.eql(u8, key, "log_event")) return cfg.logging.log_event;
    if (std.mem.eql(u8, key, "log_trace")) return cfg.logging.log_trace;
    if (std.mem.eql(u8, key, "log_snapshot")) return cfg.logging.log_snapshot;
    return default_val;
}

/// PRAGMA helpers for sqlite consumer.
pub fn databaseBusyTimeoutMs() u32 {
    if (tryGet()) |c| return c.database.busy_timeout_ms;
    return 1000;
}

pub fn databaseSynchronousPragma() []const u8 {
    if (tryGet()) |c| return c.database.durability.pragmaSynchronous();
    return "NORMAL";
}

pub fn defaultProjectName() []const u8 {
    if (tryGet()) |c| return c.project.default_name;
    return "upa";
}

pub fn defaultPrefixes() []const []const u8 {
    if (tryGet()) |c| return c.project.default_prefixes;
    return EMBEDDED_DEFAULT_PREFIXES[0..];
}

pub fn gtextContentBytes() u32 {
    if (tryGet()) |c| return c.limits.gtext_content_bytes;
    return Bound.gtext_content_bytes;
}

pub fn undoDepth() u32 {
    if (tryGet()) |c| return c.limits.undo_depth;
    return Bound.undo_depth_max;
}

pub fn hintText() []const u8 {
    if (tryGet()) |c| return c.tui.hint_text;
    return "type /g + enter for help (works in gstage and gtext)";
}

pub fn showHints() bool {
    if (tryGet()) |c| return c.tui.show_hints;
    return true;
}

pub fn hintIdleMs() i64 {
    if (tryGet()) |c| return c.tui.hint_idle_ms;
    return 600_000;
}

pub fn hintSessionTimeoutMs() i64 {
    if (tryGet()) |c| return c.tui.hint_session_timeout_ms;
    return 14_000;
}

pub fn resolvedDbFile() ?[]const u8 {
    if (tryGet()) |c| return c.resolved.db_file;
    return null;
}

pub fn resolvedVinDir() ?[]const u8 {
    if (tryGet()) |c| return c.resolved.vin_dir;
    return null;
}

// Re-export parse helpers for tests
pub const parseAmOverlay = parse.parseAmOverlay;

test {
    _ = parse;
    _ = loader;
}

test "a setting change while am.default.json is in force goes to a new vin/am.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const shipped = "{\"schema_version\":1,\"logging\":{\"log_trace\":false}}";
    try tmp.dir.writeFile(.{ .sub_path = "am.default.json", .data = shipped });

    var rt = Runtime{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .effective = undefined };
    defer rt.arena.deinit();
    const a = rt.arena.allocator();
    const root = try tmp.dir.realpathAlloc(a, ".");
    rt.effective = try loader.loadFromPackageRoot(a, root);
    try std.testing.expectEqual(Source.defaults, rt.effective.source);

    try persist(std.testing.allocator, &rt, .{ .logging = .{ .key = "log_event", .on = false } });
    try std.testing.expectEqual(Source.installed, rt.effective.source);
    try std.testing.expectEqualStrings(try loader.installedPath(a, root), rt.effective.config_path);

    // The shipped file is untouched.
    const after = try tmp.dir.readFileAlloc(a, "am.default.json", 4096);
    try std.testing.expectEqualStrings(shipped, after);

    // vin/am.json is the defaults with the change, and in force from now on.
    const reloaded = try loader.loadFromPackageRoot(a, root);
    try std.testing.expectEqual(Source.installed, reloaded.source);
    try std.testing.expect(!reloaded.logging.log_event);
    try std.testing.expect(!reloaded.logging.log_trace);
    // The copy holds the default's keys plus the change, nothing more.
    const copied = try tmp.dir.readFileAlloc(a, "vin/am.json", 4096);
    const copied_json = try std.json.parseFromSliceLeaky(std.json.Value, a, copied, .{});
    try std.testing.expectEqual(@as(usize, 2), copied_json.object.count());
    try std.testing.expectEqual(@as(usize, 2), copied_json.object.get("logging").?.object.count());

    // A later change changes only that value in vin/am.json.
    try persist(std.testing.allocator, &rt, .{ .logging = .{ .key = "log_snapshot", .on = true } });
    const again = try loader.loadFromPackageRoot(a, root);
    try std.testing.expect(again.logging.log_snapshot);
    try std.testing.expect(!again.logging.log_event);
    try std.testing.expectEqualStrings(shipped, try tmp.dir.readFileAlloc(a, "am.default.json", 4096));
}

test "a setting change in a -cf run changes only that value in the -cf file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const shipped = "{\"schema_version\":1}";
    try tmp.dir.writeFile(.{ .sub_path = "am.default.json", .data = shipped });
    try tmp.dir.writeFile(.{ .sub_path = "mine.json", .data = "{\"schema_version\":1,\"logging\":{\"log_event\":false}}" });

    var rt = Runtime{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .effective = undefined };
    defer rt.arena.deinit();
    const a = rt.arena.allocator();
    const root = try tmp.dir.realpathAlloc(a, ".");
    rt.effective = try loader.loadFromExplicitFile(a, try std.fs.path.join(a, &.{ root, "mine.json" }));

    try persist(std.testing.allocator, &rt, .{ .logging = .{ .key = "log_trace", .on = false } });
    try std.testing.expectEqual(Source.cf, rt.effective.source);

    // Only logging.log_trace was added; no other key of the config was written.
    const text = try tmp.dir.readFileAlloc(a, "mine.json", 4096);
    const json = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    try std.testing.expectEqual(@as(usize, 2), json.object.count());
    try std.testing.expectEqual(@as(usize, 2), json.object.get("logging").?.object.count());
    // The default is untouched and no vin/am.json was made.
    try std.testing.expectEqualStrings(shipped, try tmp.dir.readFileAlloc(a, "am.default.json", 4096));
    try std.testing.expectEqual(loader.FileStatus.missing, loader.probeFile(try loader.installedPath(a, root)));
}

test "singleton lifecycle" {
    const a = std.testing.allocator;
    // Use tmp dir as explicit path parent by writing am.default.json
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "am.default.json", .data = defaults.embeddedDefaultJson() });
    const root = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(root);
    const cfg_path = try std.fs.path.join(a, &.{ root, "am.default.json" });
    defer a.free(cfg_path);

    try initFromPath(a, cfg_path);
    defer deinit(a);
    try std.testing.expect(isInitialized());
    const cfg = get();
    try std.testing.expect(cfg.policy.flow_enabled);
    try validateEffective(cfg);
    try std.testing.expect(gtextContentBytes() == Bound.gtext_content_bytes);
}
