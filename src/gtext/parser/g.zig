const types = @import("types.zig");
const lexer = @import("lexer.zig");
const tree = @import("tree.zig");

/// Structural rules (what may be typed where, Enter, automatic repair).
pub const structure = @import("structure.zig");
/// A body written as a Markdown outline, for readers that do not know gtext.
pub const outline = @import("outline.zig");

// Re-exports
pub const Node = types.Node;
pub const NodeType = types.NodeType;
pub const Token = lexer.Token;
pub const TokenType = lexer.TokenType;

pub const buildTree = tree.buildTree;
pub const findNodeAtOffset = tree.findNodeAtOffset;
pub const getNodePath = tree.getNodePath;
pub const tokenizeLine = lexer.tokenizeLine;
pub const rebuildOnNewline = tree.rebuildOnNewline;

test {
    _ = @import("types.zig");
    _ = @import("lexer.zig");
    _ = @import("tree.zig");
    _ = @import("structure.zig");
    _ = @import("outline.zig");
}
