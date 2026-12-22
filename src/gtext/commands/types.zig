const std = @import("std");

/// High-level commands accepted by gtext via the :: command line or /g.
pub const Command = enum {
    nn,
    no,
    ni,
    go,
    gi,
    v,
    vv,     // toggle structure verification (color delimiters)
    gg,     // delete current block and children
    correct, // select the cursor's node for a correction (only while correcting a find)
    np,     // add the cursor's node path to the nodepad file
    help,
    invalid,
};

/// Parse a raw command string into a Command enum.
pub fn parseCommand(input: []const u8) Command {
    if (std.mem.eql(u8, input, "nn")) return .nn;
    if (std.mem.eql(u8, input, "no")) return .no;
    if (std.mem.eql(u8, input, "ni")) return .ni;
    if (std.mem.eql(u8, input, "go")) return .go;
    if (std.mem.eql(u8, input, "gi")) return .gi;
    if (std.mem.eql(u8, input, "v")) return .v;
    if (std.mem.eql(u8, input, "vv")) return .vv;
    if (std.mem.eql(u8, input, "gg")) return .gg;
    if (std.mem.eql(u8, input, "correct")) return .correct;
    if (std.mem.eql(u8, input, "np")) return .np;
    if (std.mem.eql(u8, input, "/g")) return .help;
    return .invalid;
}

// ============================================================================
// Tests
// ============================================================================

test "parseCommand basic" {
    try std.testing.expect(parseCommand("nn") == .nn);
    try std.testing.expect(parseCommand("no") == .no);
    try std.testing.expect(parseCommand("ni") == .ni);
    try std.testing.expect(parseCommand("go") == .go);
    try std.testing.expect(parseCommand("gi") == .gi);
    try std.testing.expect(parseCommand("v") == .v);
    try std.testing.expect(parseCommand("vv") == .vv);
    try std.testing.expect(parseCommand("gg") == .gg);
    try std.testing.expect(parseCommand("correct") == .correct);
    try std.testing.expect(parseCommand("np") == .np);
    try std.testing.expect(parseCommand("/g") == .help);
    try std.testing.expect(parseCommand("xxx") == .invalid);
}
