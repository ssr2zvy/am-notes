//! Test root for the visual line layout (wrapping, cursor columns,
//! indentation from the right edge, folding) and the undo history. It sits in
//! topRight/ because `visual/lines.zig` imports `../types.zig` and
//! `../utils/chars.zig`, and a test root may not import files above its own
//! directory.

test {
    _ = @import("visual/lines.zig");
    _ = @import("input/undo.zig");
}
