const std = @import("std");
const types = @import("../types.zig");
const SelectionRange = types.SelectionRange;

/// Compute the effective selection range given start/end marks.
/// Semantics:
/// - No marks -> null.
/// - One mark (start only) -> 1-char selection if in range.
/// - Two marks -> inclusive of both endpoints (second Alt+N mark is included),
///   returned as [min, max+1) clamped to input_len.
pub fn computeSelectionRange(selection_start: ?usize, selection_end: ?usize, input_len: usize) ?SelectionRange {
    if (selection_start == null and selection_end == null) return null;

    // Single-mark selection: treat as one character under the mark
    if (selection_start != null and selection_end == null) {
        const s = selection_start.?;
        if (s >= input_len) return null;
        return SelectionRange{ .start = s, .end = s + 1 };
    }

    // Two marks set (normal Alt+N selection). Treat the higher index as inclusive.
    if (selection_start != null and selection_end != null) {
        const a = selection_start.?;
        const b = selection_end.?;
        const lo: usize = if (a < b) a else b;
        var hi: usize = if (a < b) b else a;

        if (lo >= input_len) return null;
        if (hi >= input_len) hi = input_len - 1;

        const end = @min(hi + 1, input_len);
        if (end <= lo) return null;

        return SelectionRange{ .start = lo, .end = end };
    }

    return null;
}

// ============================================================================
// Tests
// ============================================================================

test "computeSelectionRange null marks" {
    try std.testing.expect(computeSelectionRange(null, null, 10) == null);
}

test "computeSelectionRange single mark" {
    const result = computeSelectionRange(5, null, 10);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 5), result.?.start);
    try std.testing.expectEqual(@as(usize, 6), result.?.end);
}

test "computeSelectionRange single mark at end" {
    const result = computeSelectionRange(10, null, 10);
    try std.testing.expect(result == null);
}

test "computeSelectionRange two marks ascending" {
    const result = computeSelectionRange(2, 7, 10);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 2), result.?.start);
    try std.testing.expectEqual(@as(usize, 8), result.?.end);
}

test "computeSelectionRange two marks descending" {
    const result = computeSelectionRange(7, 2, 10);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 2), result.?.start);
    try std.testing.expectEqual(@as(usize, 8), result.?.end);
}

test "computeSelectionRange clamp to input_len" {
    const result = computeSelectionRange(5, 15, 10);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 5), result.?.start);
    try std.testing.expectEqual(@as(usize, 10), result.?.end);
}
