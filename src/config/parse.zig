const std = @import("std");
const cfg_err = @import("error.zig");
const types = @import("types.zig");

/// Intermediate optional overlay used while merging defaults + user file.
/// All fields optional so partial user files are valid; unknown keys rejected
/// by scanning the JSON object keys against the allow-list.
pub const AmOverlay = struct {
    schema_version: ?u32 = null,
    paths: ?PathsOverlay = null,
    logging: ?LoggingOverlay = null,
    project: ?ProjectOverlay = null,
    tui: ?TuiOverlay = null,
    limits: ?LimitsOverlay = null,
    database: ?DatabaseOverlay = null,
    policy: ?PolicyOverlay = null,
    model: ?ModelOverlay = null,
};

/// Keys of features that no longer exist (workflows, tools, hooks, effects
/// and the single model package). They do nothing. They are still accepted,
/// with the type they had, because earlier versions of `am` wrote them into
/// every am.json they saved and those files must keep loading.
const RETIRED_PATH_KEYS = [_][]const u8{ "workflows_dir", "tools_file", "default_model_id" };
const RETIRED_POLICY_KEYS = [_][]const u8{ "hooks_enabled", "effects_enabled" };
const RETIRED_MODEL_KEYS = [_][]const u8{"package_id"};

pub const PathsOverlay = struct {
    vin_dir: ?[]const u8 = null,
    db_file: ?[]const u8 = null,
    models_dir: ?[]const u8 = null,
    index_file: ?[]const u8 = null,
    nodepad: ?[]const u8 = null,
};

pub const LoggingOverlay = struct {
    log_event: ?bool = null,
    log_trace: ?bool = null,
    log_snapshot: ?bool = null,
};

pub const ProjectOverlay = struct {
    default_name: ?[]const u8 = null,
    default_prefixes: ?[]const []const u8 = null,
};

pub const TuiOverlay = struct {
    show_hints: ?bool = null,
    hint_text: ?[]const u8 = null,
    hint_idle_ms: ?i64 = null,
    hint_session_timeout_ms: ?i64 = null,
};

pub const LimitsOverlay = struct {
    undo_depth: ?u32 = null,
    gstage_buffer_bytes: ?u32 = null,
    gtext_content_bytes: ?u32 = null,
    undo_snapshot_bytes: ?u32 = null,
};

pub const DatabaseOverlay = struct {
    busy_timeout_ms: ?u32 = null,
    durability: ?[]const u8 = null,
};

pub const PolicyOverlay = struct {
    flow_enabled: ?bool = null,
    model_enabled: ?bool = null,
};

pub const ModelOverlay = struct {
    required_for_entry: ?bool = null,
    embedder_id: ?[]const u8 = null,
    reranker_id: ?[]const u8 = null,
    embed_threads: ?u32 = null,
    find_threads: ?u32 = null,
};

const ParseDiag = struct {
    err: cfg_err.ConfigError = cfg_err.ConfigError.InvalidJson,
    message: []const u8 = "",
};

fn containsKey(keys: []const []const u8, key: []const u8) bool {
    for (keys) |k| {
        if (std.mem.eql(u8, key, k)) return true;
    }
    return false;
}

fn rejectUnknownObjectKeys(obj: std.json.ObjectMap, allowed: []const []const u8) cfg_err.ConfigError!void {
    return rejectUnknownKeys(obj, allowed, &.{});
}

/// Every key must be in `allowed` or in `retired`.
fn rejectUnknownKeys(
    obj: std.json.ObjectMap,
    allowed: []const []const u8,
    retired: []const []const u8,
) cfg_err.ConfigError!void {
    var it = obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!containsKey(allowed, key) and !containsKey(retired, key)) return cfg_err.ConfigError.UnknownField;
    }
}

/// A whole number that fits in 32 bits without a sign.
fn asU32(value: std.json.Value) cfg_err.ConfigError!u32 {
    const n = try asInt(value);
    if (n < 0 or n > std.math.maxInt(u32)) return cfg_err.ConfigError.UnsupportedValue;
    return @intCast(n);
}

fn asObject(value: std.json.Value) cfg_err.ConfigError!std.json.ObjectMap {
    return switch (value) {
        .object => |o| o,
        else => cfg_err.ConfigError.InvalidJson,
    };
}

fn asBool(value: std.json.Value) cfg_err.ConfigError!bool {
    return switch (value) {
        .bool => |b| b,
        else => cfg_err.ConfigError.InvalidJson,
    };
}

fn asInt(value: std.json.Value) cfg_err.ConfigError!i64 {
    return switch (value) {
        .integer => |i| i,
        else => cfg_err.ConfigError.InvalidJson,
    };
}

fn asString(value: std.json.Value) cfg_err.ConfigError![]const u8 {
    return switch (value) {
        .string => |s| s,
        else => cfg_err.ConfigError.InvalidJson,
    };
}

fn asStringArray(allocator: std.mem.Allocator, value: std.json.Value) cfg_err.ConfigError![]const []const u8 {
    const arr = switch (value) {
        .array => |a| a,
        else => return cfg_err.ConfigError.InvalidJson,
    };
    var list = std.ArrayList([]const u8).init(allocator);
    errdefer list.deinit();
    for (arr.items) |item| {
        const s = try asString(item);
        const owned = allocator.dupe(u8, s) catch return cfg_err.ConfigError.OutOfMemory;
        try list.append(owned);
    }
    return list.toOwnedSlice() catch return cfg_err.ConfigError.OutOfMemory;
}

fn parsePaths(obj: std.json.ObjectMap) cfg_err.ConfigError!PathsOverlay {
    try rejectUnknownKeys(obj, &.{ "vin_dir", "db_file", "models_dir", "index_file", "nodepad" }, &RETIRED_PATH_KEYS);
    for (RETIRED_PATH_KEYS) |key| {
        if (obj.get(key)) |v| _ = try asString(v);
    }
    var out: PathsOverlay = .{};
    if (obj.get("vin_dir")) |v| out.vin_dir = try asString(v);
    if (obj.get("db_file")) |v| out.db_file = try asString(v);
    if (obj.get("models_dir")) |v| out.models_dir = try asString(v);
    if (obj.get("index_file")) |v| out.index_file = try asString(v);
    if (obj.get("nodepad")) |v| out.nodepad = try asString(v);
    return out;
}

fn parseLogging(obj: std.json.ObjectMap) cfg_err.ConfigError!LoggingOverlay {
    try rejectUnknownObjectKeys(obj, &.{ "log_event", "log_trace", "log_snapshot" });
    var out: LoggingOverlay = .{};
    if (obj.get("log_event")) |v| out.log_event = try asBool(v);
    if (obj.get("log_trace")) |v| out.log_trace = try asBool(v);
    if (obj.get("log_snapshot")) |v| out.log_snapshot = try asBool(v);
    return out;
}

fn parseProject(obj: std.json.ObjectMap, allocator: std.mem.Allocator) cfg_err.ConfigError!ProjectOverlay {
    try rejectUnknownObjectKeys(obj, &.{ "default_name", "default_prefixes" });
    var out: ProjectOverlay = .{};
    if (obj.get("default_name")) |v| out.default_name = try asString(v);
    if (obj.get("default_prefixes")) |v| out.default_prefixes = try asStringArray(allocator, v);
    return out;
}

fn parseTui(obj: std.json.ObjectMap) cfg_err.ConfigError!TuiOverlay {
    try rejectUnknownObjectKeys(obj, &.{ "show_hints", "hint_text", "hint_idle_ms", "hint_session_timeout_ms" });
    var out: TuiOverlay = .{};
    if (obj.get("show_hints")) |v| out.show_hints = try asBool(v);
    if (obj.get("hint_text")) |v| out.hint_text = try asString(v);
    if (obj.get("hint_idle_ms")) |v| out.hint_idle_ms = try asInt(v);
    if (obj.get("hint_session_timeout_ms")) |v| out.hint_session_timeout_ms = try asInt(v);
    return out;
}

fn parseLimits(obj: std.json.ObjectMap) cfg_err.ConfigError!LimitsOverlay {
    try rejectUnknownObjectKeys(obj, &.{
        "undo_depth", "gstage_buffer_bytes", "gtext_content_bytes", "undo_snapshot_bytes",
    });
    var out: LimitsOverlay = .{};
    if (obj.get("undo_depth")) |v| out.undo_depth = try asU32(v);
    if (obj.get("gstage_buffer_bytes")) |v| out.gstage_buffer_bytes = try asU32(v);
    if (obj.get("gtext_content_bytes")) |v| out.gtext_content_bytes = try asU32(v);
    if (obj.get("undo_snapshot_bytes")) |v| out.undo_snapshot_bytes = try asU32(v);
    return out;
}

fn parseDatabase(obj: std.json.ObjectMap) cfg_err.ConfigError!DatabaseOverlay {
    try rejectUnknownObjectKeys(obj, &.{ "busy_timeout_ms", "durability" });
    var out: DatabaseOverlay = .{};
    if (obj.get("busy_timeout_ms")) |v| out.busy_timeout_ms = try asU32(v);
    if (obj.get("durability")) |v| out.durability = try asString(v);
    return out;
}

fn parsePolicy(obj: std.json.ObjectMap) cfg_err.ConfigError!PolicyOverlay {
    try rejectUnknownKeys(obj, &.{ "flow_enabled", "model_enabled" }, &RETIRED_POLICY_KEYS);
    for (RETIRED_POLICY_KEYS) |key| {
        if (obj.get(key)) |v| _ = try asBool(v);
    }
    var out: PolicyOverlay = .{};
    if (obj.get("flow_enabled")) |v| out.flow_enabled = try asBool(v);
    if (obj.get("model_enabled")) |v| out.model_enabled = try asBool(v);
    return out;
}

fn parseModel(obj: std.json.ObjectMap) cfg_err.ConfigError!ModelOverlay {
    try rejectUnknownKeys(
        obj,
        &.{ "required_for_entry", "embedder_id", "reranker_id", "embed_threads", "find_threads" },
        &RETIRED_MODEL_KEYS,
    );
    for (RETIRED_MODEL_KEYS) |key| {
        if (obj.get(key)) |v| _ = try asString(v);
    }
    var out: ModelOverlay = .{};
    if (obj.get("required_for_entry")) |v| out.required_for_entry = try asBool(v);
    if (obj.get("embedder_id")) |v| out.embedder_id = try asString(v);
    if (obj.get("reranker_id")) |v| out.reranker_id = try asString(v);
    if (obj.get("embed_threads")) |v| out.embed_threads = try asU32(v);
    if (obj.get("find_threads")) |v| out.find_threads = try asU32(v);
    return out;
}

/// Parse am.json / am.default.json text into an overlay.
/// All returned strings are owned by `allocator` (cloned before JSON tree free).
pub fn parseAmOverlay(allocator: std.mem.Allocator, text: []const u8) cfg_err.ConfigError!AmOverlay {
    // Temporary arena holds the JSON value tree and any intermediate slices.
    // Caller allocator receives only the final owned clone — never borrows from
    // the parse tree (escaped JSON strings die with parsed.deinit).
    var tmp_arena = std.heap.ArenaAllocator.init(allocator);
    defer tmp_arena.deinit();
    const tmp = tmp_arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, tmp, text, .{}) catch return cfg_err.ConfigError.InvalidJson;
    defer parsed.deinit();

    const root = try asObject(parsed.value);
    try rejectUnknownObjectKeys(root, &.{
        "schema_version", "paths", "logging", "project", "tui", "limits", "database", "policy", "model",
    });

    var raw: AmOverlay = .{};
    if (root.get("schema_version")) |v| raw.schema_version = try asU32(v);
    if (root.get("paths")) |v| raw.paths = try parsePaths(try asObject(v));
    if (root.get("logging")) |v| raw.logging = try parseLogging(try asObject(v));
    if (root.get("project")) |v| raw.project = try parseProject(try asObject(v), tmp);
    if (root.get("tui")) |v| raw.tui = try parseTui(try asObject(v));
    if (root.get("limits")) |v| raw.limits = try parseLimits(try asObject(v));
    if (root.get("database")) |v| raw.database = try parseDatabase(try asObject(v));
    if (root.get("policy")) |v| raw.policy = try parsePolicy(try asObject(v));
    if (root.get("model")) |v| raw.model = try parseModel(try asObject(v));

    // Clone into caller allocator while tmp/parse tree still alive.
    return try cloneOverlay(allocator, raw);
}

test "parseAmOverlay owned strings survive after return" {
    // Escaped JSON string lives only in the parse tree until cloned.
    const text = "{\"schema_version\":1,\"tui\":{\"hint_text\":\"hello \\\"world\\\"\"}}";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const overlay = try parseAmOverlay(arena.allocator(), text);
    try std.testing.expectEqualStrings("hello \"world\"", overlay.tui.?.hint_text.?);
}

fn dupeOpt(allocator: std.mem.Allocator, s: ?[]const u8) cfg_err.ConfigError!?[]const u8 {
    if (s) |v| {
        return allocator.dupe(u8, v) catch return cfg_err.ConfigError.OutOfMemory;
    }
    return null;
}

/// Copy overlay strings into `arena` so source JSON buffers can be freed.
pub fn cloneOverlay(arena: std.mem.Allocator, src: AmOverlay) cfg_err.ConfigError!AmOverlay {
    var out = src;
    if (src.paths) |p| {
        var np = p;
        np.vin_dir = try dupeOpt(arena, p.vin_dir);
        np.db_file = try dupeOpt(arena, p.db_file);
        np.models_dir = try dupeOpt(arena, p.models_dir);
        np.index_file = try dupeOpt(arena, p.index_file);
        np.nodepad = try dupeOpt(arena, p.nodepad);
        out.paths = np;
    }
    if (src.project) |p| {
        var np = p;
        np.default_name = try dupeOpt(arena, p.default_name);
        if (p.default_prefixes) |prefs| {
            var list = std.ArrayList([]const u8).init(arena);
            for (prefs) |item| {
                const d = arena.dupe(u8, item) catch return cfg_err.ConfigError.OutOfMemory;
                try list.append(d);
            }
            np.default_prefixes = list.toOwnedSlice() catch return cfg_err.ConfigError.OutOfMemory;
        }
        out.project = np;
    }
    if (src.tui) |t| {
        var nt = t;
        nt.hint_text = try dupeOpt(arena, t.hint_text);
        out.tui = nt;
    }
    if (src.database) |d| {
        var nd = d;
        nd.durability = try dupeOpt(arena, d.durability);
        out.database = nd;
    }
    if (src.model) |m| {
        var nm = m;
        nm.embedder_id = try dupeOpt(arena, m.embedder_id);
        nm.reranker_id = try dupeOpt(arena, m.reranker_id);
        out.model = nm;
    }
    return out;
}

pub fn validateLimits(limits: types.LimitsConfig) cfg_err.ConfigError!void {
    if (limits.undo_depth == 0 or limits.undo_depth > types.Bound.undo_depth_max)
        return cfg_err.ConfigError.UnsupportedValue;
    // Fixed-buffer surfaces: reject anything the current code cannot honor without silent truncation.
    if (limits.gstage_buffer_bytes != types.Bound.gstage_buffer_bytes)
        return cfg_err.ConfigError.UnsupportedValue;
    if (limits.undo_snapshot_bytes != types.Bound.undo_snapshot_bytes)
        return cfg_err.ConfigError.UnsupportedValue;
    if (limits.gtext_content_bytes == 0 or limits.gtext_content_bytes > types.Bound.gtext_content_bytes)
        return cfg_err.ConfigError.UnsupportedValue;
}

pub fn validateDatabase(db: types.DatabaseConfig) cfg_err.ConfigError!void {
    if (db.busy_timeout_ms > types.Bound.busy_timeout_ms_max)
        return cfg_err.ConfigError.UnsupportedValue;
}

pub fn validateTui(tui: types.TuiConfig) cfg_err.ConfigError!void {
    if (tui.hint_idle_ms < 0 or tui.hint_session_timeout_ms < 0)
        return cfg_err.ConfigError.UnsupportedValue;
    if (tui.hint_text.len == 0)
        return cfg_err.ConfigError.UnsupportedValue;
}

/// The one rule for a project name, used for `am project create <name>` and for
/// `project.default_name`: 1..64 of a-z, 0-9, '_' and '-', not starting with
/// '-'. A name that starts with '-' would read as an option on the command
/// line (`am project --help` once created a project called `--help`).
pub fn isValidProjectName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (name[0] == '-') return false;
    for (name) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

/// Project names that collide with a CLI command word (the commands, and the
/// `am project` subcommands, which stand where a project name stands),
/// refused for new projects and for `project.default_name`.
const RESERVED_PROJECT_NAMES = [_][]const u8{
    "project", "entry",  "prefix",  "embed",     "find",
    "log",     "prune",  "upaupa",  "status",    "uninstall",
    "help",    "create", "delete",  "restore",
};

/// True when `name` collides with a CLI command word.
pub fn isReservedProjectName(name: []const u8) bool {
    for (RESERVED_PROJECT_NAMES) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return true;
    }
    return false;
}

pub fn validateProject(project: types.ProjectConfig) cfg_err.ConfigError!void {
    if (!isValidProjectName(project.default_name)) return cfg_err.ConfigError.UnsupportedValue;
}

test "a project name may not start with '-' or hold other characters" {
    try std.testing.expect(isValidProjectName("upa"));
    try std.testing.expect(isValidProjectName("notes-2_b"));
    try std.testing.expect(isValidProjectName("_x"));
    try std.testing.expect(!isValidProjectName(""));
    try std.testing.expect(!isValidProjectName("--help"));
    try std.testing.expect(!isValidProjectName("-h"));
    try std.testing.expect(!isValidProjectName("-"));
    try std.testing.expect(!isValidProjectName("Notes"));
    try std.testing.expect(!isValidProjectName("a b"));
    try std.testing.expect(!isValidProjectName("a" ** 65));
    try std.testing.expectError(
        cfg_err.ConfigError.UnsupportedValue,
        validateProject(.{ .default_name = "--help", .default_prefixes = &.{} }),
    );
}

pub fn validateModel(model: types.ModelConfig) cfg_err.ConfigError!void {
    for ([_]u32{ model.embed_threads, model.find_threads }) |threads| {
        if (threads == 0 or threads > types.Bound.model_threads_max)
            return cfg_err.ConfigError.UnsupportedValue;
    }
}

/// Apply overlay onto a base effective config (strings must already live in arena).
pub fn applyOverlay(base: types.EffectiveConfig, overlay: AmOverlay) cfg_err.ConfigError!types.EffectiveConfig {
    var out = base;
    if (overlay.schema_version) |sv| {
        if (sv != types.SCHEMA_VERSION) return cfg_err.ConfigError.SchemaVersionUnsupported;
        out.schema_version = sv;
    }
    if (overlay.paths) |p| {
        if (p.vin_dir) |v| out.paths.vin_dir = v;
        if (p.db_file) |v| out.paths.db_file = v;
        if (p.models_dir) |v| out.paths.models_dir = v;
        if (p.index_file) |v| out.paths.index_file = v;
        if (p.nodepad) |v| out.paths.nodepad = v;
    }
    if (overlay.logging) |l| {
        if (l.log_event) |v| out.logging.log_event = v;
        if (l.log_trace) |v| out.logging.log_trace = v;
        if (l.log_snapshot) |v| out.logging.log_snapshot = v;
    }
    if (overlay.project) |p| {
        if (p.default_name) |v| out.project.default_name = v;
        if (p.default_prefixes) |v| out.project.default_prefixes = v;
    }
    if (overlay.tui) |t| {
        if (t.show_hints) |v| out.tui.show_hints = v;
        if (t.hint_text) |v| out.tui.hint_text = v;
        if (t.hint_idle_ms) |v| out.tui.hint_idle_ms = v;
        if (t.hint_session_timeout_ms) |v| out.tui.hint_session_timeout_ms = v;
    }
    if (overlay.limits) |l| {
        if (l.undo_depth) |v| out.limits.undo_depth = v;
        if (l.gstage_buffer_bytes) |v| out.limits.gstage_buffer_bytes = v;
        if (l.gtext_content_bytes) |v| out.limits.gtext_content_bytes = v;
        if (l.undo_snapshot_bytes) |v| out.limits.undo_snapshot_bytes = v;
    }
    if (overlay.database) |d| {
        if (d.busy_timeout_ms) |v| out.database.busy_timeout_ms = v;
        if (d.durability) |s| {
            out.database.durability = types.Durability.fromSlice(s) orelse return cfg_err.ConfigError.UnsupportedValue;
        }
    }
    if (overlay.policy) |p| {
        if (p.flow_enabled) |v| out.policy.flow_enabled = v;
        if (p.model_enabled) |v| out.policy.model_enabled = v;
    }
    if (overlay.model) |m| {
        if (m.required_for_entry) |v| out.model.required_for_entry = v;
        if (m.embedder_id) |v| out.model.embedder_id = v;
        if (m.reranker_id) |v| out.model.reranker_id = v;
        if (m.embed_threads) |v| out.model.embed_threads = v;
        if (m.find_threads) |v| out.model.find_threads = v;
    }
    try validateLimits(out.limits);
    try validateDatabase(out.database);
    try validateTui(out.tui);
    try validateProject(out.project);
    try validateModel(out.model);
    return out;
}

test "paths.nodepad is read; unset by default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const base = @import("defaults.zig").baseEffective();
    try std.testing.expectEqualStrings("", base.paths.nodepad);
    const overlay = try parseAmOverlay(arena.allocator(), "{\"paths\":{\"nodepad\":\"/home/me/nodepad.txt\"}}");
    const effective = try applyOverlay(base, overlay);
    try std.testing.expectEqualStrings("/home/me/nodepad.txt", effective.paths.nodepad);
    try std.testing.expectError(cfg_err.ConfigError.InvalidJson, parseAmOverlay(arena.allocator(), "{\"paths\":{\"nodepad\":true}}"));
}

test "reject unknown top-level field" {
    const text =
        \\{"schema_version":1,"not_a_real_key":true}
    ;
    try std.testing.expectError(cfg_err.ConfigError.UnknownField, parseAmOverlay(std.testing.allocator, text));
}

test "reject durability off" {
    const text =
        \\{"schema_version":1,"database":{"durability":"off"}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const overlay = try parseAmOverlay(arena.allocator(), text);
    const base = @import("defaults.zig").baseEffective();
    try std.testing.expectError(cfg_err.ConfigError.UnsupportedValue, applyOverlay(base, overlay));
}

test "accept minimal defaults document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const overlay = try parseAmOverlay(arena.allocator(), @import("defaults.zig").embeddedDefaultJson());
    const base = @import("defaults.zig").baseEffective();
    const effective = try applyOverlay(base, overlay);
    try std.testing.expect(effective.policy.flow_enabled);
    try std.testing.expect(effective.policy.model_enabled);
    try std.testing.expect(effective.logging.log_event);
    try std.testing.expect(effective.logging.log_trace);
    // Snapshots are off by default: screen_trace rebuilds the same screens.
    try std.testing.expect(!effective.logging.log_snapshot);
    try std.testing.expectEqual(@as(u32, 1), effective.model.embed_threads);
    try std.testing.expectEqual(@as(u32, 2), effective.model.find_threads);
}

test "keys of removed features are accepted and ignored, with their old type" {
    const old_file =
        \\{"schema_version":1,
        \\ "paths":{"workflows_dir":"vin/workflows","tools_file":"vin/tools.json","default_model_id":"default"},
        \\ "policy":{"flow_enabled":true,"model_enabled":false,"hooks_enabled":true,"effects_enabled":true},
        \\ "model":{"package_id":"default","embedder_id":"mine"}}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const overlay = try parseAmOverlay(arena.allocator(), old_file);
    const effective = try applyOverlay(@import("defaults.zig").baseEffective(), overlay);
    try std.testing.expect(!effective.policy.model_enabled);
    try std.testing.expectEqualStrings("mine", effective.model.embedder_id);

    const wrong_type =
        \\{"schema_version":1,"policy":{"hooks_enabled":"yes"}}
    ;
    try std.testing.expectError(cfg_err.ConfigError.InvalidJson, parseAmOverlay(arena.allocator(), wrong_type));
}

test "thread counts must be 1 to 64" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const base = @import("defaults.zig").baseEffective();

    const good = try parseAmOverlay(arena.allocator(), "{\"model\":{\"embed_threads\":8,\"find_threads\":64}}");
    const effective = try applyOverlay(base, good);
    try std.testing.expectEqual(@as(u32, 8), effective.model.embed_threads);
    try std.testing.expectEqual(@as(u32, 64), effective.model.find_threads);

    const zero = try parseAmOverlay(arena.allocator(), "{\"model\":{\"embed_threads\":0}}");
    try std.testing.expectError(cfg_err.ConfigError.UnsupportedValue, applyOverlay(base, zero));
    const many = try parseAmOverlay(arena.allocator(), "{\"model\":{\"find_threads\":65}}");
    try std.testing.expectError(cfg_err.ConfigError.UnsupportedValue, applyOverlay(base, many));
    try std.testing.expectError(
        cfg_err.ConfigError.UnsupportedValue,
        parseAmOverlay(arena.allocator(), "{\"model\":{\"find_threads\":-1}}"),
    );
}
