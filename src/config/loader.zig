const std = @import("std");
const cfg_err = @import("error.zig");
const types = @import("types.zig");
const defaults = @import("defaults.zig");
const paths = @import("paths.zig");
const parse = @import("parse.zig");

pub const FileStatus = enum { missing, present, inaccessible };

pub fn probeFile(path: []const u8) FileStatus {
    std.fs.cwd().access(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .inaccessible,
    };
    return .present;
}

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) cfg_err.ConfigError![]u8 {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return cfg_err.ConfigError.IoFailure,
        else => return cfg_err.ConfigError.IoFailure,
    };
    defer file.close();
    return file.readToEndAlloc(allocator, 1024 * 1024) catch return cfg_err.ConfigError.IoFailure;
}

fn dupe(allocator: std.mem.Allocator, s: []const u8) cfg_err.ConfigError![]const u8 {
    return allocator.dupe(u8, s) catch return cfg_err.ConfigError.OutOfMemory;
}

fn resolveAll(allocator: std.mem.Allocator, package_root: []const u8, cfg: *types.EffectiveConfig) cfg_err.ConfigError!void {
    cfg.package_root = try dupe(allocator, package_root);
    cfg.resolved.vin_dir = try paths.joinRoot(allocator, package_root, cfg.paths.vin_dir);
    cfg.resolved.db_file = try paths.joinRoot(allocator, package_root, cfg.paths.db_file);
    cfg.resolved.models_dir = try paths.joinRoot(allocator, package_root, cfg.paths.models_dir);
    cfg.resolved.index_file = try paths.joinRoot(allocator, package_root, cfg.paths.index_file);
    cfg.resolved.embedder_package_dir = try paths.joinRoot(allocator, cfg.resolved.models_dir, cfg.model.embedder_id);
    cfg.resolved.reranker_package_dir = try paths.joinRoot(allocator, cfg.resolved.models_dir, cfg.model.reranker_id);
    cfg.resolved.nodepad = if (cfg.paths.nodepad.len == 0)
        try dupe(allocator, "")
    else
        try paths.joinRoot(allocator, package_root, cfg.paths.nodepad);
}

fn seedBase(arena: std.mem.Allocator) cfg_err.ConfigError!types.EffectiveConfig {
    var effective = defaults.baseEffective();
    var list = std.ArrayList([]const u8).init(arena);
    for (types.EMBEDDED_DEFAULT_PREFIXES) |p| {
        try list.append(try dupe(arena, p));
    }
    effective.project.default_prefixes = list.toOwnedSlice() catch return cfg_err.ConfigError.OutOfMemory;
    effective.project.default_name = try dupe(arena, effective.project.default_name);
    effective.tui.hint_text = try dupe(arena, effective.tui.hint_text);
    effective.paths.vin_dir = try dupe(arena, effective.paths.vin_dir);
    effective.paths.db_file = try dupe(arena, effective.paths.db_file);
    effective.paths.models_dir = try dupe(arena, effective.paths.models_dir);
    effective.paths.index_file = try dupe(arena, effective.paths.index_file);
    effective.paths.nodepad = try dupe(arena, effective.paths.nodepad);
    effective.model.embedder_id = try dupe(arena, effective.model.embedder_id);
    effective.model.reranker_id = try dupe(arena, effective.model.reranker_id);
    // parseAmOverlay already returns allocator-owned strings.
    const emb = try parse.parseAmOverlay(arena, defaults.embeddedDefaultJson());
    effective = try parse.applyOverlay(effective, emb);
    return effective;
}

fn applyFileOverlay(arena: std.mem.Allocator, effective: *types.EffectiveConfig, path: []const u8) cfg_err.ConfigError!void {
    switch (probeFile(path)) {
        .missing => return,
        .inaccessible => return cfg_err.ConfigError.IoFailure,
        .present => {},
    }
    const text = try readFileAlloc(arena, path);
    // parseAmOverlay clones strings to arena before freeing the JSON tree.
    const overlay = try parse.parseAmOverlay(arena, text);
    effective.* = try parse.applyOverlay(effective.*, overlay);
}

/// Where `am upaupa config <path>` (or a settings change while the default
/// is in force) makes the config: `vin/am.json` in the
/// folder of `am`. Fixed, whatever `paths.vin_dir` says, so finding it never
/// depends on a file.
pub fn installedPath(arena: std.mem.Allocator, package_root: []const u8) cfg_err.ConfigError![]const u8 {
    return std.fs.path.join(arena, &.{ package_root, "vin", "am.json" }) catch return cfg_err.ConfigError.OutOfMemory;
}

/// The shipped defaults file beside `am`, in force while no config is installed.
pub fn defaultsPath(arena: std.mem.Allocator, package_root: []const u8) cfg_err.ConfigError![]const u8 {
    return std.fs.path.join(arena, &.{ package_root, "am.default.json" }) catch return cfg_err.ConfigError.OutOfMemory;
}

/// The built-in defaults with `config_path` applied (when it exists), its
/// relative paths taken from `root`. Not validated.
pub fn loadFile(
    arena: std.mem.Allocator,
    config_path: []const u8,
    source: types.Source,
    root: []const u8,
) cfg_err.ConfigError!types.EffectiveConfig {
    var effective = try seedBase(arena);
    try applyFileOverlay(arena, &effective, config_path);
    effective.config_path = try dupe(arena, config_path);
    effective.source = source;
    try resolveAll(arena, root, &effective);
    return effective;
}

/// The configuration of a run without `-cf`: `vin/am.json` when a config is
/// installed, otherwise `am.default.json`; relative paths from the folder
/// of `am`.
pub fn loadFromPackageRoot(arena: std.mem.Allocator, package_root: []const u8) cfg_err.ConfigError!types.EffectiveConfig {
    const installed = try installedPath(arena, package_root);
    return switch (probeFile(installed)) {
        .present => loadFile(arena, installed, .installed, package_root),
        .inaccessible => cfg_err.ConfigError.IoFailure,
        .missing => loadFile(arena, try defaultsPath(arena, package_root), .defaults, package_root),
    };
}

/// The configuration of a `-cf <path>` run: that file alone over the
/// built-in defaults, for this run only. The path and the relative paths in
/// the file are taken from the current folder. The file must exist.
pub fn loadFromExplicitFile(arena: std.mem.Allocator, config_file_path: []const u8) cfg_err.ConfigError!types.EffectiveConfig {
    switch (probeFile(config_file_path)) {
        .missing, .inaccessible => return cfg_err.ConfigError.IoFailure,
        .present => {},
    }
    const abs_path = std.fs.cwd().realpathAlloc(arena, config_file_path) catch return cfg_err.ConfigError.IoFailure;
    const cwd = std.fs.cwd().realpathAlloc(arena, ".") catch return cfg_err.ConfigError.IoFailure;
    return loadFile(arena, abs_path, .cf, cwd);
}

fn isSafeModelId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    if (std.mem.indexOfScalar(u8, id, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, id, '\\') != null) return false;
    if (std.mem.indexOfScalar(u8, id, ':') != null) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return false;
    if (std.mem.startsWith(u8, id, ".")) return false;
    for (id) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '_' or ch == '-' or ch == '.';
        if (!ok) return false;
    }
    return true;
}

/// The global prefix list built into `am`, whatever any file says: what
/// `am prefix reset` restores (a hand-edited `am.default.json` need not
/// keep the shipped list). Strings belong to `arena`.
pub fn builtInPrefixes(arena: std.mem.Allocator) cfg_err.ConfigError![]const []const u8 {
    const effective = try seedBase(arena);
    return effective.project.default_prefixes;
}

/// At least one phrase, each 1..64 bytes, no duplicates.
pub fn validatePrefixes(prefixes: []const []const u8) cfg_err.ConfigError!void {
    if (prefixes.len == 0) return cfg_err.ConfigError.UnsupportedValue;
    for (prefixes, 0..) |p, i| {
        if (p.len == 0 or p.len > 64) return cfg_err.ConfigError.UnsupportedValue;
        var j: usize = 0;
        while (j < i) : (j += 1) {
            if (std.mem.eql(u8, prefixes[j], p)) return cfg_err.ConfigError.UnsupportedValue;
        }
    }
}

pub fn validateEffective(cfg: *const types.EffectiveConfig) cfg_err.ConfigError!void {
    try parse.validateLimits(cfg.limits);
    try parse.validateDatabase(cfg.database);
    try parse.validateTui(cfg.tui);
    try parse.validateProject(cfg.project);
    try parse.validateModel(cfg.model);
    if (parse.isReservedProjectName(cfg.project.default_name)) return cfg_err.ConfigError.UnsupportedValue;
    try validatePrefixes(cfg.project.default_prefixes);
    if (cfg.schema_version != types.SCHEMA_VERSION) return cfg_err.ConfigError.SchemaVersionUnsupported;
    if (cfg.package_root.len == 0) return cfg_err.ConfigError.ValidationFailed;
    if (!isSafeModelId(cfg.model.embedder_id)) return cfg_err.ConfigError.UnsupportedValue;
    if (!isSafeModelId(cfg.model.reranker_id)) return cfg_err.ConfigError.UnsupportedValue;
    // One folder cannot hold both models.
    if (std.mem.eql(u8, cfg.model.embedder_id, cfg.model.reranker_id)) return cfg_err.ConfigError.UnsupportedValue;
    if (cfg.paths.index_file.len == 0) return cfg_err.ConfigError.UnsupportedValue;
    // required_for_entry=true is not implemented — reject unsupported inert knob.
    if (cfg.model.required_for_entry) return cfg_err.ConfigError.UnsupportedValue;
}

pub fn writeInspect(writer: anytype, cfg: *const types.EffectiveConfig) !void {
    try writer.writeAll("am effective configuration\n");
    try writer.print("  schema_version          {d}\n", .{cfg.schema_version});
    try writer.print("  package_root            {s}\n", .{cfg.package_root});
    try writer.print("  config_file             {s} ({s})\n", .{ cfg.config_path, sourceText(cfg.source) });
    try writer.print("  resolved.db_file        {s}\n", .{cfg.resolved.db_file});
    try writer.print("  resolved.vin_dir        {s}\n", .{cfg.resolved.vin_dir});
    try writer.print("  resolved.models_dir     {s}\n", .{cfg.resolved.models_dir});
    try writer.print("  resolved.index_file     {s}\n", .{cfg.resolved.index_file});
    try writer.print("  resolved.embedder       {s}\n", .{cfg.resolved.embedder_package_dir});
    try writer.print("  resolved.reranker       {s}\n", .{cfg.resolved.reranker_package_dir});
    try writer.print("  resolved.nodepad        {s}\n", .{if (cfg.resolved.nodepad.len > 0) cfg.resolved.nodepad else "(not set)"});
    try writer.writeAll("\nlogging\n");
    try writer.print("  log_event               {s}\n", .{if (cfg.logging.log_event) "on" else "off"});
    try writer.print("  log_trace               {s}\n", .{if (cfg.logging.log_trace) "on" else "off"});
    try writer.print("  log_snapshot            {s}\n", .{if (cfg.logging.log_snapshot) "on" else "off"});
    try writer.writeAll("\npolicy (canonical policy.*)\n");
    try writer.print("  policy.flow_enabled     {}\n", .{cfg.policy.flow_enabled});
    try writer.print("  policy.model_enabled    {}\n", .{cfg.policy.model_enabled});
    try writer.writeAll("\nproject\n");
    try writer.print("  default_name            {s}\n", .{cfg.project.default_name});
    try writer.print("  default_prefixes        {d} entries\n", .{cfg.project.default_prefixes.len});
    try writer.writeAll("\ntui\n");
    try writer.print("  show_hints              {}\n", .{cfg.tui.show_hints});
    try writer.print("  hint_text               {s}\n", .{cfg.tui.hint_text});
    try writer.print("  hint_idle_ms            {d}\n", .{cfg.tui.hint_idle_ms});
    try writer.print("  hint_session_timeout_ms {d}\n", .{cfg.tui.hint_session_timeout_ms});
    try writer.writeAll("\nlimits\n");
    try writer.print("  undo_depth              {d}\n", .{cfg.limits.undo_depth});
    try writer.print("  gstage_buffer_bytes     {d}\n", .{cfg.limits.gstage_buffer_bytes});
    try writer.print("  gtext_content_bytes     {d}\n", .{cfg.limits.gtext_content_bytes});
    try writer.print("  undo_snapshot_bytes     {d}\n", .{cfg.limits.undo_snapshot_bytes});
    try writer.writeAll("\ndatabase\n");
    try writer.print("  busy_timeout_ms         {d}\n", .{cfg.database.busy_timeout_ms});
    try writer.print("  durability              {s}\n", .{cfg.database.durability.toSlice()});
    try writer.writeAll("\nmodel\n");
    try writer.print("  required_for_entry      {}\n", .{cfg.model.required_for_entry});
    try writer.print("  embedder_id             {s}\n", .{cfg.model.embedder_id});
    try writer.print("  reranker_id             {s}\n", .{cfg.model.reranker_id});
    try writer.print("  embed_threads           {d}\n", .{cfg.model.embed_threads});
    try writer.print("  find_threads            {d}\n", .{cfg.model.find_threads});
}

/// Why the file in force is in force, in words.
pub fn sourceText(source: types.Source) []const u8 {
    return switch (source) {
        .cf => "-cf, this run only",
        .installed => "vin/am.json, made by `am upaupa config` or a settings change",
        .defaults => "the default: the shipped am.default.json",
    };
}

/// One setting a settings command changes.
pub const Patch = union(enum) {
    /// `logging.<key>`: log_event, log_trace or log_snapshot.
    logging: struct { key: []const u8, on: bool },
    /// `project.default_prefixes`.
    default_prefixes: []const []const u8,
    /// `paths.nodepad`; empty unsets it.
    nodepad: []const u8,
};

/// Change only the value `patch` names in the JSON config file at `path`;
/// everything else in the file stays as it is: its other keys, their order
/// and values. A missing section is added. Put in place only once complete.
pub fn patchFile(allocator: std.mem.Allocator, path: []const u8, patch: Patch) cfg_err.ConfigError!void {
    try copyPatched(allocator, path, path, patch);
}

/// Write to `to` the config file `from` with only the value `patch` names
/// changed (see `patchFile`). A missing `from` counts as `{}`. Put in
/// place only once complete; `from` is not changed unless it is `to`.
pub fn copyPatched(allocator: std.mem.Allocator, from: []const u8, to: []const u8, patch: Patch) cfg_err.ConfigError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = switch (probeFile(from)) {
        .present => try readFileAlloc(a, from),
        .missing => "{}",
        .inaccessible => return cfg_err.ConfigError.IoFailure,
    };
    var root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return cfg_err.ConfigError.InvalidJson;
    if (root != .object) return cfg_err.ConfigError.InvalidJson;
    switch (patch) {
        .logging => |l| {
            const logging = try section(a, &root.object, "logging");
            logging.put(l.key, .{ .bool = l.on }) catch return cfg_err.ConfigError.OutOfMemory;
        },
        .default_prefixes => |prefixes| {
            var list = std.json.Array.init(a);
            for (prefixes) |p| list.append(.{ .string = p }) catch return cfg_err.ConfigError.OutOfMemory;
            const project = try section(a, &root.object, "project");
            project.put("default_prefixes", .{ .array = list }) catch return cfg_err.ConfigError.OutOfMemory;
        },
        .nodepad => |nodepad| {
            const paths_section = try section(a, &root.object, "paths");
            paths_section.put("nodepad", .{ .string = nodepad }) catch return cfg_err.ConfigError.OutOfMemory;
        },
    }
    var out = std.ArrayList(u8).init(a);
    std.json.stringify(root, .{ .whitespace = .indent_2 }, out.writer()) catch return cfg_err.ConfigError.OutOfMemory;
    out.append('\n') catch return cfg_err.ConfigError.OutOfMemory;
    try writeAtomic(to, out.items);
}

/// The object `name` in `obj`, added (empty) when missing or not an object.
fn section(a: std.mem.Allocator, obj: *std.json.ObjectMap, name: []const u8) cfg_err.ConfigError!*std.json.ObjectMap {
    const slot = obj.getOrPut(name) catch return cfg_err.ConfigError.OutOfMemory;
    if (!slot.found_existing or slot.value_ptr.* != .object) {
        slot.value_ptr.* = .{ .object = std.json.ObjectMap.init(a) };
    }
    return &slot.value_ptr.object;
}

/// A relative `paths.*` value in a config file, and where it points when
/// read from the folder of `am`.
pub const RelativePath = struct {
    /// The key under `paths`, e.g. `db_file`.
    key: []const u8,
    /// The value as written in the file.
    value: []const u8,
    /// Where it points from the folder of `am`.
    resolved: []const u8,
};

const PATH_KEYS = [_][]const u8{ "vin_dir", "db_file", "models_dir", "index_file", "nodepad" };

/// The `paths.*` values the config file at `path` sets to a relative path
/// (empty values and absolute paths are left out), each with where it
/// points from `package_root`, so `am upaupa config <path>` can warn that
/// in `vin/am.json` they are read from the folder of `am`. Strings belong
/// to `arena`.
pub fn relativePaths(arena: std.mem.Allocator, path: []const u8, package_root: []const u8) cfg_err.ConfigError![]const RelativePath {
    const text = try readFileAlloc(arena, path);
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return cfg_err.ConfigError.InvalidJson;
    if (root != .object) return &.{};
    const section_value = root.object.get("paths") orelse return &.{};
    if (section_value != .object) return &.{};
    var list = std.ArrayList(RelativePath).init(arena);
    for (PATH_KEYS) |key| {
        const value = section_value.object.get(key) orelse continue;
        if (value != .string or value.string.len == 0 or paths.isAbsolute(value.string)) continue;
        list.append(.{
            .key = key,
            .value = value.string,
            .resolved = try paths.joinRoot(arena, package_root, value.string),
        }) catch return cfg_err.ConfigError.OutOfMemory;
    }
    return list.toOwnedSlice() catch return cfg_err.ConfigError.OutOfMemory;
}

/// Copy the file `from` to `to` byte for byte, put in place only once
/// complete (`am upaupa config <path>`).
pub fn copyFile(allocator: std.mem.Allocator, from: []const u8, to: []const u8) cfg_err.ConfigError!void {
    const bytes = try readFileAlloc(allocator, from);
    defer allocator.free(bytes);
    try writeAtomic(to, bytes);
}

/// Write `bytes` to `path` through a temporary file beside it (randomly
/// named, so two writes never collide), synced and then renamed into place
/// once complete. A failed write leaves `path` as it was and removes the
/// temporary file.
fn writeAtomic(path: []const u8, bytes: []const u8) cfg_err.ConfigError!void {
    if (std.fs.path.dirname(path)) |dir| {
        std.fs.cwd().makePath(dir) catch return cfg_err.ConfigError.IoFailure;
    }
    var file = std.fs.cwd().atomicFile(path, .{}) catch return cfg_err.ConfigError.IoFailure;
    defer file.deinit();
    file.file.writeAll(bytes) catch return cfg_err.ConfigError.IoFailure;
    file.file.sync() catch return cfg_err.ConfigError.IoFailure;
    file.finish() catch return cfg_err.ConfigError.IoFailure;
}

test "explicit custom file is applied" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const custom =
        \\{"schema_version":1,"logging":{"log_event":false},"policy":{"effects_enabled":false,"hooks_enabled":false,"flow_enabled":true,"model_enabled":false}}
    ;
    try tmp.dir.writeFile(.{ .sub_path = "custom.json", .data = custom });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realpathAlloc(arena.allocator(), ".");
    const cfg_path = try std.fs.path.join(arena.allocator(), &.{ root, "custom.json" });
    const cfg = try loadFromExplicitFile(arena.allocator(), cfg_path);
    try std.testing.expect(!cfg.logging.log_event);
    try std.testing.expect(!cfg.policy.model_enabled);
    try std.testing.expectEqual(types.Source.cf, cfg.source);
    try std.testing.expectEqualStrings(cfg_path, cfg.config_path);
    // Relative paths in a -cf file come from the current folder.
    const cwd = try std.fs.cwd().realpathAlloc(arena.allocator(), ".");
    try std.testing.expectEqualStrings(cwd, cfg.package_root);
    try std.testing.expectError(cfg_err.ConfigError.IoFailure, loadFromExplicitFile(arena.allocator(), "no-such-am-config.json"));
}

test "patchFile changes only the one value in a -cf file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(.{ .sub_path = "mine.json", .data = "{\"schema_version\":1,\"x_unknown\":7,\"logging\":{\"log_event\":false}}" });
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realpathAlloc(a, "."), "mine.json" });

    try patchFile(std.testing.allocator, path, .{ .logging = .{ .key = "log_trace", .on = false } });
    try patchFile(std.testing.allocator, path, .{ .nodepad = "/tmp/np.txt" });

    const text = try tmp.dir.readFileAlloc(a, "mine.json", 4096);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    try std.testing.expectEqual(@as(i64, 7), root.object.get("x_unknown").?.integer);
    const logging = root.object.get("logging").?.object;
    try std.testing.expect(!logging.get("log_event").?.bool);
    try std.testing.expect(!logging.get("log_trace").?.bool);
    try std.testing.expect(logging.get("log_snapshot") == null);
    try std.testing.expectEqualStrings("/tmp/np.txt", root.object.get("paths").?.object.get("nodepad").?.string);
    // Sections the file did not have and the change did not need stay absent.
    try std.testing.expect(root.object.get("tui") == null);
    try std.testing.expect(root.object.get("project") == null);
}

test "an installed vin/am.json is in force alone; without it, am.default.json" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realpathAlloc(a, ".");
    try tmp.dir.writeFile(.{ .sub_path = "am.default.json", .data = "{\"schema_version\":1,\"logging\":{\"log_trace\":false}}" });

    const shipped = try loadFromPackageRoot(a, root);
    try std.testing.expectEqual(types.Source.defaults, shipped.source);
    try std.testing.expectEqualStrings(try defaultsPath(a, root), shipped.config_path);
    try std.testing.expect(!shipped.logging.log_trace);

    try tmp.dir.makePath("vin");
    try tmp.dir.writeFile(.{ .sub_path = "vin/am.json", .data = "{\"schema_version\":1,\"logging\":{\"log_event\":false}}" });
    const installed = try loadFromPackageRoot(a, root);
    try std.testing.expectEqual(types.Source.installed, installed.source);
    try std.testing.expectEqualStrings(try installedPath(a, root), installed.config_path);
    try std.testing.expect(!installed.logging.log_event);
    // am.default.json is not merged under it: log_trace is the built-in default.
    try std.testing.expect(installed.logging.log_trace);
    const expected_db = try std.fs.path.join(a, &.{ root, "vin", "am.db" });
    try std.testing.expectEqualStrings(expected_db, installed.resolved.db_file);
}

test "copyFile puts the file into vin/ byte for byte" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const mine = "{ \"schema_version\": 1, \"logging\": { \"log_event\": true } }\n";
    try tmp.dir.writeFile(.{ .sub_path = "mine.json", .data = mine });
    try copyFile(std.testing.allocator, try std.fs.path.join(a, &.{ root, "mine.json" }), try installedPath(a, root));
    try std.testing.expectEqualStrings(mine, try tmp.dir.readFileAlloc(a, "vin/am.json", 4096));
}

test "relativePaths lists only the relative paths the file sets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const absolute = try std.fs.path.join(a, &.{ root, "abs", "am.db" });
    var text = std.ArrayList(u8).init(a);
    try text.appendSlice("{\"schema_version\":1,\"paths\":{\"models_dir\":\"data/models\",\"nodepad\":\"\",\"db_file\":");
    try std.json.encodeJsonString(absolute, .{}, text.writer());
    try text.appendSlice("}}");
    try tmp.dir.writeFile(.{ .sub_path = "mine.json", .data = text.items });

    const found = try relativePaths(a, try std.fs.path.join(a, &.{ root, "mine.json" }), "/opt/am");
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("models_dir", found[0].key);
    try std.testing.expectEqualStrings("data/models", found[0].value);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ "/opt/am", "data/models" }), found[0].resolved);

    try tmp.dir.writeFile(.{ .sub_path = "none.json", .data = "{\"schema_version\":1}" });
    try std.testing.expectEqual(@as(usize, 0), (try relativePaths(a, try std.fs.path.join(a, &.{ root, "none.json" }), "/opt/am")).len);
}

test "the built-in prefixes ignore every file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prefixes = try builtInPrefixes(arena.allocator());
    try std.testing.expect(prefixes.len > 0);
    try validatePrefixes(prefixes);
}

test "reject required_for_entry true" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bad =
        \\{"schema_version":1,"model":{"package_id":"default","required_for_entry":true}}
    ;
    try tmp.dir.writeFile(.{ .sub_path = "bad.json", .data = bad });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realpathAlloc(arena.allocator(), ".");
    const cfg_path = try std.fs.path.join(arena.allocator(), &.{ root, "bad.json" });
    // Loading only merges files; validateEffective (run by every config.init*/reload caller) rejects it.
    const cfg = try loadFromExplicitFile(arena.allocator(), cfg_path);
    try std.testing.expectError(cfg_err.ConfigError.UnsupportedValue, validateEffective(&cfg));
}

test "model packages resolve under models_dir" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realpathAlloc(arena.allocator(), ".");
    const cfg = try loadFromPackageRoot(arena.allocator(), root);
    const embedder = try std.fs.path.join(arena.allocator(), &.{ root, "models", "embedder" });
    const reranker = try std.fs.path.join(arena.allocator(), &.{ root, "models", "reranker" });
    try std.testing.expectEqualStrings(embedder, cfg.resolved.embedder_package_dir);
    try std.testing.expectEqualStrings(reranker, cfg.resolved.reranker_package_dir);
}

test "probeFile missing vs present" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ root, "nope.json" });
    defer std.testing.allocator.free(missing);
    try std.testing.expect(probeFile(missing) == .missing);
    try tmp.dir.writeFile(.{ .sub_path = "x.json", .data = "{}" });
    const present = try std.fs.path.join(std.testing.allocator, &.{ root, "x.json" });
    defer std.testing.allocator.free(present);
    try std.testing.expect(probeFile(present) == .present);
}
