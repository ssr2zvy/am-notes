const std = @import("std");
const sqlite = @import("sqlite");

/// Gentry: a g: prompt entry (identified by gid)
/// Now backed by SQLite gentries table in am.db
/// Uses static buffers to avoid allocation/deallocation complexity.
pub const Gentry = struct {
    id_buf: [16]u8 = undefined,    // Static buffer for gid (e.g. "g00000001")
    id_len: usize = 0,
    text_buf: [4096]u8 = undefined, // Static buffer for text
    text_len: usize = 0,
    created_at: i64 = 0,
    updated_at: i64 = 0,
    project_id: ?i64 = null,

    pub fn id(self: *const Gentry) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn text(self: *const Gentry) []const u8 {
        return self.text_buf[0..self.text_len];
    }
};

/// Errors specific to gentry create. `PrefixViolation` is raised when
/// the title (first line of `text`) does not begin with any phrase in the
/// project's `allowed_prefixes` list. Catch it at the call site to render a
/// rejection hint without crashing the TUI.
pub const GidError = error{
    PrefixViolation,
};

/// What the TUI shows (on the shared message line) when a title does not
/// start with one of its project's allowed prefixes.
pub const PREFIX_REFUSED = "invalid prefix. type /gprefix + enter to manage.";

/// True when the title (the first line of `text`) starts with one of
/// `project_id`'s allowed prefixes. A database error counts as no.
pub fn titleFits(project_id: i64, text: []const u8) bool {
    const newline = std.mem.indexOfScalar(u8, text, '\n');
    const title = if (newline) |n| text[0..n] else text;
    return sqlite.isPrefixAllowed(project_id, title) catch false;
}

/// GidStore: manager for storing and retrieving gentry records by gid.
///
/// The store is bound to one project (`project_id`): `create` puts entries
/// in it and checks titles against its prefixes, and `count` counts its
/// entries. Gids themselves are numbered across all projects.
/// Uses SQLite backend (am.db gentries table) for persistence.
pub const GidStore = struct {
    allocator: std.mem.Allocator,
    next_id: u64,
    project_id: i64,

    pub fn init(allocator: std.mem.Allocator, info_dir: []const u8, project_id: i64) !GidStore {
        _ = info_dir; // No longer needed - SQLite handles path via getLocation

        // Get next ID from database. The gid namespace is global, not
        // per-project, so two projects never produce the same gid.
        const next_id = sqlite.getNextGidNumber() catch 1;

        return GidStore{
            .allocator = allocator,
            .next_id = next_id,
            .project_id = project_id,
        };
    }

    pub fn deinit(self: *GidStore) void {
        _ = self; // Nothing to clean up - SQLite handles everything
    }

    /// Generate a new unique gid starting with 'g'
    fn generateId(self: *GidStore) ![]const u8 {
        const id = try std.fmt.allocPrint(self.allocator, "g{d:0>8}", .{self.next_id});
        self.next_id += 1;
        return id;
    }

    /// Validate the title against the project's prefix allowlist. Returns
    /// `error.PrefixViolation` when the title doesn't satisfy any allowed
    /// prefix. The first newline-terminated line is treated as the title;
    /// the rest is body content and is not validated here.
    fn validateTitle(self: *GidStore, text: []const u8) !void {
        if (!titleFits(self.project_id, text)) return GidError.PrefixViolation;
    }

    /// Create a new gentry in this store's project, returns its gid.
    /// Returns `error.PrefixViolation` when the title doesn't match an
    /// allowed prefix; callers should show why and let the user retry.
    pub fn create(self: *GidStore, text: []const u8) ![]const u8 {
        try self.validateTitle(text);

        const now = std.time.milliTimestamp();
        const id = try self.generateId();

        try sqlite.insertGentry(id, text, now, now, self.project_id);
        return id;
    }

    /// Get gentry by gid. Returns Gentry with static buffers (no allocation).
    pub fn get(self: *GidStore, gid_str: []const u8) ?Gentry {
        const result = sqlite.getGentry(self.allocator, gid_str) catch return null;
        if (result) |g| {
            defer self.allocator.free(g.id);
            defer self.allocator.free(g.text);
            
            var entry = Gentry{};
            const id_len = @min(g.id.len, entry.id_buf.len);
            @memcpy(entry.id_buf[0..id_len], g.id[0..id_len]);
            entry.id_len = id_len;
            const text_len = @min(g.text.len, entry.text_buf.len);
            @memcpy(entry.text_buf[0..text_len], g.text[0..text_len]);
            entry.text_len = text_len;
            entry.created_at = g.created_at;
            entry.updated_at = g.updated_at;
            entry.project_id = g.project_id;
            return entry;
        }
        return null;
    }

    /// Get number of non-deleted entries in this store's project.
    pub fn count(self: *GidStore) usize {
        return sqlite.countGentriesInProject(self.project_id) catch 0;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "Gentry basic values" {
    var entry = Gentry{};
    const id_str = "g00000001";
    const text_str = "test entry";
    @memcpy(entry.id_buf[0..id_str.len], id_str);
    entry.id_len = id_str.len;
    @memcpy(entry.text_buf[0..text_str.len], text_str);
    entry.text_len = text_str.len;
    entry.created_at = 1;
    entry.updated_at = 2;
    try std.testing.expectEqualStrings("g00000001", entry.id());
    try std.testing.expectEqualStrings("test entry", entry.text());
    try std.testing.expect(entry.created_at <= entry.updated_at);
}

test "GidStore type is non-zero-sized" {
    try std.testing.expect(@sizeOf(GidStore) > 0);
}

test "GidStore carries project_id" {
    // Construct directly to avoid touching sqlite during the unit test.
    const store = GidStore{
        .allocator = std.testing.allocator,
        .next_id = 1,
        .project_id = 42,
    };
    try std.testing.expectEqual(@as(i64, 42), store.project_id);
}
test "generateId format" {
    // Test that IDs start with 'g' and have 8 digits
    const id_format = "g{d:0>8}";
    var buf: [16]u8 = undefined;
    const result = try std.fmt.bufPrint(&buf, id_format, .{@as(u64, 1)});
    try std.testing.expectEqualStrings("g00000001", result);

    const result2 = try std.fmt.bufPrint(&buf, id_format, .{@as(u64, 12345)});
    try std.testing.expectEqualStrings("g00012345", result2);
}

test "Gentry field types" {
    var entry = Gentry{};
    const id_str = "g00000001";
    const text_str = "test entry";
    @memcpy(entry.id_buf[0..id_str.len], id_str);
    entry.id_len = id_str.len;
    @memcpy(entry.text_buf[0..text_str.len], text_str);
    entry.text_len = text_str.len;
    entry.created_at = 1234567890;
    entry.updated_at = 1234567890;
    try std.testing.expectEqualStrings("g00000001", entry.id());
    try std.testing.expectEqualStrings("test entry", entry.text());
    try std.testing.expect(entry.created_at > 0);
}
