const std = @import("std");
const config = @import("config");

/// Helpers for resolving canonical filesystem locations for the am project.
///
/// Package/data root is dirname(selfExe). When the config module is
/// initialized, resolved paths from effective config take precedence.
/// No cwd discovery of configuration files.

var path_buf: [std.fs.max_path_bytes]u8 = undefined;
var cached_root: ?[]const u8 = null;

/// Check if a directory looks like the am root (has shv/ and upa/ subdirs)
fn isNgRoot(dir: std.fs.Dir) bool {
    dir.access("shv", .{}) catch return false;
    dir.access("upa", .{}) catch return false;
    return true;
}

/// Get the base data directory for am at runtime.
///
/// Design invariant (from build layout):
///   - The final binary lives in `<data_root>/am` (flat structure).
///   - All persistent data (vin/) lives under `<data_root>`.
///
/// This function derives `<data_root>` purely from the executable location:
///   exe_path  = /path/to/.../upa/am
///   data_root = parent(exe_path) = /path/to/.../upa
pub fn amRoot() []const u8 {
    if (config.tryGet()) |cfg| {
        if (cfg.package_root.len > 0) return cfg.package_root;
    }
    if (cached_root) |root| return root;

    // Resolve the absolute path of the running executable using Zig's cross-platform API.
    const exe_path = std.fs.selfExePath(&path_buf) catch return ".";

    // Data root is the directory containing the executable (upa/).
    const data_root = std.fs.path.dirname(exe_path) orelse return ".";
    cached_root = data_root;
    return data_root;
}

/// Return `<root>/vin` as a heap-allocated string, ensuring the directory
/// exists. All long-lived managers (gid store, gtext, event tracker) should call
/// this once at startup and own the returned slice.
///
/// Since amRoot() returns the data_root (parent of build/), which is already
/// .../upa, we just append "vin" directly.
pub fn infoDir(allocator: std.mem.Allocator) ![]const u8 {
    if (config.resolvedVinDir()) |vin| {
        const path = try allocator.dupe(u8, vin);
        std.fs.cwd().makePath(path) catch {};
        return path;
    }
    const root = amRoot();
    const path = try std.fs.path.join(allocator, &.{ root, "vin" });
    // Try to create the directory; ignore if it already exists.
    std.fs.cwd().makePath(path) catch {};
    return path;
}

/// Return path to the single am.db SQLite database; every table lives in it.
pub fn dbPathZ(buf: []u8) ![:0]const u8 {
    if (config.resolvedDbFile()) |db| {
        return try std.fmt.bufPrintZ(buf, "{s}", .{db});
    }
    const root = amRoot();
    return try std.fmt.bufPrintZ(buf, "{s}/vin/am.db", .{root});
}
