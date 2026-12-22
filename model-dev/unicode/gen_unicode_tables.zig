//! Writes `enc_unicode_tables.h` for the encoder's tokenizer from the Unicode
//! Character Database files in `ucd-16.0.0/` (downloaded unchanged from
//! unicode.org; see `ucd-16.0.0/SOURCE.txt`).
//!
//! Run with `zig build unicode-tables`; the header lands in
//! `zig-out/gen/enc_unicode_tables.h` and is copied by hand to
//! `src/upa/encoder/native/`. Nothing here is linked into `am`.
//!
//! Tables written:
//!   - letter / number / space-separator ranges (general categories L*, N*, Z*)
//!   - canonical combining classes
//!   - canonical decompositions (one level; the reader applies them recursively)
//!   - primary composites, i.e. the pairs NFC recombines

const std = @import("std");

const CP_COUNT: usize = 0x110000;

const Category = enum(u8) { other, letter, number, separator };

const Tables = struct {
    category: []Category,
    ccc: []u8,
    /// First and second code point of the canonical decomposition; `first`
    /// is 0 when there is none, `second` is 0 for a one-character mapping.
    first: []u32,
    second: []u32,
    excluded: []bool,

    fn init(a: std.mem.Allocator) !Tables {
        const t = Tables{
            .category = try a.alloc(Category, CP_COUNT),
            .ccc = try a.alloc(u8, CP_COUNT),
            .first = try a.alloc(u32, CP_COUNT),
            .second = try a.alloc(u32, CP_COUNT),
            .excluded = try a.alloc(bool, CP_COUNT),
        };
        @memset(t.category, .other);
        @memset(t.ccc, 0);
        @memset(t.first, 0);
        @memset(t.second, 0);
        @memset(t.excluded, false);
        return t;
    }
};

fn categoryOf(gc: []const u8) Category {
    if (gc.len != 2) return .other;
    return switch (gc[0]) {
        'L' => .letter,
        'N' => .number,
        'Z' => .separator,
        else => .other,
    };
}

fn parseCodePoint(text: []const u8) !u32 {
    const cp = try std.fmt.parseInt(u32, text, 16);
    if (cp >= CP_COUNT) return error.CodePointOutOfRange;
    return cp;
}

/// One line of UnicodeData.txt: 15 fields separated by ';'.
fn readUnicodeData(text: []const u8, t: *Tables) !void {
    var range_start: ?u32 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimRight(u8, raw, "\r");
        if (line.len == 0) continue;

        var fields: [15][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, line, ';');
        while (it.next()) |field| {
            if (count == fields.len) return error.TooManyFields;
            fields[count] = field;
            count += 1;
        }
        if (count != fields.len) return error.TooFewFields;

        const cp = try parseCodePoint(fields[0]);
        const name = fields[1];
        const category = categoryOf(fields[2]);
        const ccc = try std.fmt.parseInt(u8, fields[3], 10);

        // Large blocks are given as a "<..., First>" line and a "<..., Last>" line.
        if (std.mem.endsWith(u8, name, ", First>")) {
            if (range_start != null) return error.UnclosedRange;
            range_start = cp;
            continue;
        }
        var lo = cp;
        if (std.mem.endsWith(u8, name, ", Last>")) {
            lo = range_start orelse return error.RangeWithoutStart;
            range_start = null;
        } else if (range_start != null) {
            return error.UnclosedRange;
        }
        var c = lo;
        while (c <= cp) : (c += 1) {
            t.category[c] = category;
            t.ccc[c] = ccc;
        }

        // Canonical decompositions have no "<tag>" prefix.
        const mapping = fields[5];
        if (mapping.len == 0 or mapping[0] == '<') continue;
        var parts = std.mem.tokenizeScalar(u8, mapping, ' ');
        const first = try parseCodePoint(parts.next() orelse return error.EmptyDecomposition);
        var second: u32 = 0;
        if (parts.next()) |more| second = try parseCodePoint(more);
        if (parts.next() != null) return error.DecompositionTooLong;
        if (first == 0) return error.UnexpectedNulDecomposition;
        t.first[cp] = first;
        t.second[cp] = second;
    }
    if (range_start != null) return error.UnclosedRange;
}

/// CompositionExclusions.txt: one code point per line, '#' starts a comment.
fn readExclusions(text: []const u8, t: *Tables) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = raw;
        if (std.mem.indexOfScalar(u8, line, '#')) |hash| line = line[0..hash];
        line = std.mem.trim(u8, line, " \t\r");
        if (line.len == 0) continue;
        t.excluded[try parseCodePoint(line)] = true;
    }
}

const Composite = struct { first: u32, second: u32, composed: u32 };

fn compositeLess(_: void, a: Composite, b: Composite) bool {
    if (a.first != b.first) return a.first < b.first;
    return a.second < b.second;
}

/// The pairs NFC recombines: two-character canonical decompositions that are
/// not excluded and whose composite and first character are both starters.
fn collectComposites(a: std.mem.Allocator, t: *const Tables) ![]Composite {
    var list = std.ArrayList(Composite).init(a);
    for (0..CP_COUNT) |cp| {
        const first = t.first[cp];
        const second = t.second[cp];
        if (first == 0 or second == 0) continue;
        if (t.excluded[cp]) continue;
        if (t.ccc[cp] != 0 or t.ccc[first] != 0) continue;
        try list.append(.{ .first = first, .second = second, .composed = @intCast(cp) });
    }
    std.mem.sort(Composite, list.items, {}, compositeLess);
    return list.items;
}

fn writeCategoryRanges(w: anytype, t: *const Tables, wanted: Category, name: []const u8) !void {
    try w.print("static const uint32_t {s}[][2] = {{\n", .{name});
    var count: usize = 0;
    var cp: usize = 0;
    while (cp < CP_COUNT) {
        if (t.category[cp] != wanted) {
            cp += 1;
            continue;
        }
        const lo = cp;
        while (cp < CP_COUNT and t.category[cp] == wanted) cp += 1;
        try w.print("    {{0x{X:0>4}, 0x{X:0>4}}},\n", .{ lo, cp - 1 });
        count += 1;
    }
    try w.print("}};\n#define {s}_COUNT {d}\n\n", .{ name, count });
}

fn writeCombiningClasses(w: anytype, t: *const Tables) !void {
    try w.writeAll("static const am_uni_ccc_range AM_UNI_CCC[] = {\n");
    var count: usize = 0;
    var cp: usize = 0;
    while (cp < CP_COUNT) {
        const class = t.ccc[cp];
        if (class == 0) {
            cp += 1;
            continue;
        }
        const lo = cp;
        while (cp < CP_COUNT and t.ccc[cp] == class) cp += 1;
        try w.print("    {{0x{X:0>4}, 0x{X:0>4}, {d}}},\n", .{ lo, cp - 1, class });
        count += 1;
    }
    try w.print("}};\n#define AM_UNI_CCC_COUNT {d}\n\n", .{count});
}

fn writeDecompositions(w: anytype, t: *const Tables) !void {
    try w.writeAll("static const am_uni_decomp AM_UNI_DECOMP[] = {\n");
    var count: usize = 0;
    for (0..CP_COUNT) |cp| {
        if (t.first[cp] == 0) continue;
        try w.print("    {{0x{X:0>4}, 0x{X:0>4}, 0x{X:0>4}}},\n", .{ cp, t.first[cp], t.second[cp] });
        count += 1;
    }
    try w.print("}};\n#define AM_UNI_DECOMP_COUNT {d}\n\n", .{count});
}

fn writeComposites(w: anytype, composites: []const Composite) !void {
    try w.writeAll("static const am_uni_composite AM_UNI_COMPOSE[] = {\n");
    for (composites) |c| {
        try w.print("    {{0x{X:0>4}, 0x{X:0>4}, 0x{X:0>4}}},\n", .{ c.first, c.second, c.composed });
    }
    try w.print("}};\n#define AM_UNI_COMPOSE_COUNT {d}\n\n", .{composites.len});
}

const HEADER =
    \\/* enc_unicode_tables.h — GENERATED by model-dev/unicode/gen_unicode_tables.zig
    \\ * from UnicodeData.txt and CompositionExclusions.txt of Unicode 16.0.0.
    \\ * Do not edit by hand; run `zig build unicode-tables` and copy the result here. */
    \\#ifndef AM_ENC_UNICODE_TABLES_H
    \\#define AM_ENC_UNICODE_TABLES_H
    \\
    \\#include <stdint.h>
    \\
    \\#define AM_UNI_VERSION "16.0.0"
    \\
    \\/* Inclusive range of code points sharing one canonical combining class. */
    \\typedef struct am_uni_ccc_range { uint32_t lo, hi; uint8_t ccc; } am_uni_ccc_range;
    \\/* Canonical decomposition of cp, one level; second is 0 for a single character. */
    \\typedef struct am_uni_decomp { uint32_t cp, first, second; } am_uni_decomp;
    \\/* first + second recombine into composed under NFC. Sorted by (first, second). */
    \\typedef struct am_uni_composite { uint32_t first, second, composed; } am_uni_composite;
    \\
    \\
;

pub fn main() !void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const args = try std.process.argsAlloc(a);
    if (args.len != 4) {
        try std.io.getStdErr().writeAll(
            "usage: gen-unicode-tables <UnicodeData.txt> <CompositionExclusions.txt> <out.h>\n",
        );
        std.process.exit(2);
    }

    var tables = try Tables.init(a);
    try readUnicodeData(try std.fs.cwd().readFileAlloc(a, args[1], 32 << 20), &tables);
    try readExclusions(try std.fs.cwd().readFileAlloc(a, args[2], 4 << 20), &tables);
    const composites = try collectComposites(a, &tables);

    var file = try std.fs.cwd().createFile(args[3], .{});
    defer file.close();
    var buffered = std.io.bufferedWriter(file.writer());
    const w = buffered.writer();

    try w.writeAll(HEADER);
    try writeCategoryRanges(w, &tables, .letter, "AM_UNI_LETTER");
    try writeCategoryRanges(w, &tables, .number, "AM_UNI_NUMBER");
    try writeCategoryRanges(w, &tables, .separator, "AM_UNI_SEPARATOR");
    try writeCombiningClasses(w, &tables);
    try writeDecompositions(w, &tables);
    try writeComposites(w, composites);
    try w.writeAll("#endif /* AM_ENC_UNICODE_TABLES_H */\n");
    try buffered.flush();
}
