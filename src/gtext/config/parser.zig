const std = @import("std");
const types = @import("types.zig");

const GtextConfig = types.GtextConfig;

/// Result of parsing config header from gtext content.
pub const ParseResult = struct {
    config: GtextConfig,
    /// Byte offset where actual content begins (after config lines).
    content_start: usize,
};

/// Parse optional config header from gtext content.
/// Config lines start with "#am:" prefix.
/// Example: "#am:wrap=80" or "#am:cushion=2"
/// Returns parsed config and byte offset where actual content begins.
pub fn parseConfigHeader(content: []const u8) ParseResult {
    var config = GtextConfig{};
    var pos: usize = 0;

    while (pos < content.len) {
        // Find end of current line
        var line_end = pos;
        while (line_end < content.len and content[line_end] != '\n') {
            line_end += 1;
        }

        const line = content[pos..line_end];

        // Check if this is a config line
        if (line.len >= 4 and std.mem.eql(u8, line[0..4], "#am:")) {
            parseConfigLine(line[4..], &config);
            // Move past newline
            pos = if (line_end < content.len) line_end + 1 else line_end;
        } else {
            // Not a config line, content starts here
            break;
        }
    }

    return .{
        .config = config,
        .content_start = pos,
    };
}

/// Parse a single config directive (after "#am:" prefix).
fn parseConfigLine(directive: []const u8, config: *GtextConfig) void {
    // Parse key=value pairs
    const eq_idx = std.mem.indexOf(u8, directive, "=") orelse return;
    if (eq_idx == 0 or eq_idx >= directive.len - 1) return;

    const key = directive[0..eq_idx];
    const value = directive[eq_idx + 1 ..];

    if (std.mem.eql(u8, key, "wrap")) {
        if (std.fmt.parseInt(u16, value, 10)) |n| {
            config.wrap_length = n;
        } else |_| {}
    } else if (std.mem.eql(u8, key, "cushion")) {
        if (std.fmt.parseInt(u8, value, 10)) |n| {
            config.cushion_gap = n;
        } else |_| {}
    } else if (std.mem.eql(u8, key, "sentence")) {
        parseMarkers(value, &config.sentence_markers);
    } else if (std.mem.eql(u8, key, "connection")) {
        parseMarkers(value, &config.connection_markers);
    }
}

/// Parse marker pair from "[X,Y]" format.
fn parseMarkers(value: []const u8, markers: *[2]u8) void {
    // Expected format: [X,Y] where X and Y are single chars
    if (value.len < 5) return;
    if (value[0] != '[' or value[value.len - 1] != ']') return;

    const inner = value[1 .. value.len - 1];
    const comma_idx = std.mem.indexOf(u8, inner, ",") orelse return;

    if (comma_idx == 1 and inner.len == 3) {
        markers[0] = inner[0];
        markers[1] = inner[2];
    }
}

// ============================================================================
// Tests
// ============================================================================

test "parseConfigHeader no config" {
    const result = parseConfigHeader("upa:test:\n  content here");
    try std.testing.expectEqual(@as(?u16, null), result.config.wrap_length);
    try std.testing.expectEqual(@as(usize, 0), result.content_start);
}

test "parseConfigHeader with wrap" {
    const result = parseConfigHeader("#am:wrap=80\nupa:test:");
    try std.testing.expectEqual(@as(?u16, 80), result.config.wrap_length);
    try std.testing.expectEqual(@as(usize, 12), result.content_start);
}

test "parseConfigHeader with multiple options" {
    const result = parseConfigHeader("#am:wrap=60\n#am:cushion=2\nupa:test:");
    try std.testing.expectEqual(@as(?u16, 60), result.config.wrap_length);
    try std.testing.expectEqual(@as(u8, 2), result.config.cushion_gap);
    try std.testing.expectEqual(@as(usize, 26), result.content_start);
}

test "parseConfigHeader with markers" {
    const result = parseConfigHeader("#am:sentence=[{,}]\nupa:test:");
    try std.testing.expectEqual(@as(u8, '{'), result.config.sentence_markers[0]);
    try std.testing.expectEqual(@as(u8, '}'), result.config.sentence_markers[1]);
}

test "parseConfigHeader empty content" {
    const result = parseConfigHeader("");
    try std.testing.expectEqual(@as(usize, 0), result.content_start);
}
