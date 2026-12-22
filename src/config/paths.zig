const std = @import("std");
const cfg_err = @import("error.zig");

var exe_path_buf: [std.fs.max_path_bytes]u8 = undefined;

/// Package/data root = directory containing the running executable.
/// No cwd walk / discovery.
pub fn packageRootFromExe() cfg_err.ConfigError![]const u8 {
    const exe_path = std.fs.selfExePath(&exe_path_buf) catch return cfg_err.ConfigError.IoFailure;
    return std.fs.path.dirname(exe_path) orelse cfg_err.ConfigError.PathRejected;
}

pub fn isAbsolute(path: []const u8) bool {
    return std.fs.path.isAbsolute(path);
}

/// Resolve `rel` against the directory containing `base_file_path`.
/// Result is written into `buf` (may be absolute).
pub fn resolveBeside(base_file_path: []const u8, rel: []const u8, buf: []u8) cfg_err.ConfigError![]const u8 {
    if (isAbsolute(rel)) {
        if (rel.len > buf.len) return cfg_err.ConfigError.PathRejected;
        @memcpy(buf[0..rel.len], rel);
        return buf[0..rel.len];
    }
    const base_dir = std.fs.path.dirname(base_file_path) orelse ".";
    const joined = std.fs.path.join(std.heap.page_allocator, &.{ base_dir, rel }) catch return cfg_err.ConfigError.OutOfMemory;
    defer std.heap.page_allocator.free(joined);
    if (joined.len > buf.len) return cfg_err.ConfigError.PathRejected;
    @memcpy(buf[0..joined.len], joined);
    return buf[0..joined.len];
}

/// Join package_root + rel (or return rel if absolute) into allocator-owned slice.
pub fn joinRoot(allocator: std.mem.Allocator, package_root: []const u8, rel_or_abs: []const u8) cfg_err.ConfigError![]u8 {
    if (isAbsolute(rel_or_abs)) {
        return allocator.dupe(u8, rel_or_abs) catch return cfg_err.ConfigError.OutOfMemory;
    }
    return std.fs.path.join(allocator, &.{ package_root, rel_or_abs }) catch return cfg_err.ConfigError.OutOfMemory;
}

pub fn joinRootZ(allocator: std.mem.Allocator, package_root: []const u8, rel_or_abs: []const u8) cfg_err.ConfigError![:0]u8 {
    const p = try joinRoot(allocator, package_root, rel_or_abs);
    defer allocator.free(p);
    return allocator.dupeZ(u8, p) catch return cfg_err.ConfigError.OutOfMemory;
}
