const std = @import("std");
const types = @import("types.zig");
const lexer = @import("lexer.zig");

const Allocator = std.mem.Allocator;
const Node = types.Node;
const NodeType = types.NodeType;
const Token = lexer.Token;
const TokenType = lexer.TokenType;

/// Build a full tree from the current gtext content.
/// Returns a heap-allocated root node that owns all children.
pub fn buildTree(allocator: Allocator, content: []const u8) !*Node {
    const root = try allocator.create(Node);
    root.* = Node{
        .allocator = allocator,
        .node_type = .root,
        .start_offset = 0,
        .end_offset = content.len,
        .line_number = 0,
        .indent_level = 0,
        .name = "",
        .content = content,
        .children = std.ArrayList(*Node).init(allocator),
        .parent = null,
    };

    try rebuildOnNewline(root, content, 0);
    return root;
}

/// Rebuild the tree in-place after a newline.
/// For now this simply rebuilds from the entire content; `newline_pos` is unused
/// but kept for future incremental optimizations.
pub fn rebuildOnNewline(root: *Node, content: []const u8, newline_pos: usize) !void {
    _ = newline_pos;

    // Clear any existing children first.
    // We must manually free children without destroying the root itself.
    for (root.children.items) |child| {
        child.deinit();
    }
    root.children.clearRetainingCapacity();

    root.start_offset = 0;
    root.end_offset = content.len;
    root.line_number = 0;
    root.indent_level = 0;
    root.name = "";
    root.content = content;

    const allocator = root.allocator;

    // Stack of parents by indent level.
    // stack[0] is always the root (logical indent level -1).
    var stack = std.ArrayList(*Node).init(allocator);
    defer stack.deinit();
    try stack.append(root);

    var line_start: usize = 0;
    var line_number: usize = 1;

    while (line_start <= content.len) {
        var line_end = line_start;
        while (line_end < content.len and content[line_end] != '\n') : (line_end += 1) {}

        const line = content[line_start..line_end];
        const tok = lexer.tokenizeLine(line, line_start);

        if (tok.token_type != .empty) {
            try addNodeFromToken(allocator, root, &stack, tok, line_number, content);
        }

        if (line_end == content.len) break;
        line_start = line_end + 1;
        line_number += 1;
    }
}

fn addNodeFromToken(
    allocator: Allocator,
    root: *Node,
    stack: *std.ArrayList(*Node),
    tok: Token,
    line_number: usize,
    content: []const u8,
) !void {
    // Map token type to base node type
    var node_type: NodeType = switch (tok.token_type) {
        .upa_header => .upa,
        .sentence => .sentence,
        .connection => .connection,
        .invalid => .invalid,
        .empty => unreachable,
    };

    const indent = tok.indent;

    // Determine parent based on indent.
    // root is at logical level -1, stored at stack[0].
    var parent: *Node = root;
    var has_valid_parent = true;
    if (indent > 0) {
        const parent_level = indent; // child at indent N has parent at stack[N]
        if (parent_level < stack.items.len) {
            parent = stack.items[parent_level];
        } else {
            has_valid_parent = false;
        }
    }

    // Validate hierarchy rules if not already invalid
    if (node_type != .invalid) {
        const parent_type = parent.node_type;
        const rel_ok = switch (parent_type) {
            .root => node_type == .upa,
            .upa => node_type == .sentence or node_type == .connection,
            .connection => node_type == .upa,
            .sentence => false,
            .invalid => false,
        };

        if (!has_valid_parent or !rel_ok) {
            node_type = .invalid;
        }
    }

    const node = try allocator.create(Node);
    node.* = Node{
        .allocator = allocator,
        .node_type = node_type,
        .start_offset = tok.start,
        .end_offset = tok.end,
        .line_number = line_number,
        .indent_level = indent,
        .name = tok.name,
        .content = content[tok.start..tok.end],
        .children = std.ArrayList(*Node).init(allocator),
        .parent = parent,
    };

    try parent.children.append(node);

    // Update stack for this indent level (indent + 1 index, because root is 0).
    const level = indent + 1;
    if (level < stack.items.len) {
        stack.items[level] = node;
        // Truncate deeper levels
        stack.shrinkRetainingCapacity(level + 1);
    } else {
        // Skipped levels (a line more than one level deeper than any parent)
        // are filled with this node, which is invalid in that case, so lines
        // later placed under a skipped level are invalid too rather than
        // silently attaching to an unrelated ancestor.
        var i = stack.items.len;
        while (i < level) : (i += 1) {
            try stack.append(node);
        }
        try stack.append(node);
    }
}

/// Find the deepest node whose range contains `offset`.
pub fn findNodeAtOffset(root: *Node, offset: usize) ?*Node {
    return findNodeAtOffsetInner(root, offset, null);
}

fn findNodeAtOffsetInner(node: *Node, offset: usize, best: ?*Node) ?*Node {
    var current_best = best;

    if (offset >= node.start_offset and offset <= node.end_offset) {
        current_best = node;
    }

    for (node.children.items) |child| {
        if (offset < child.start_offset or offset > child.end_offset) continue;
        const candidate = findNodeAtOffsetInner(child, offset, current_best);
        if (candidate) |c| {
            current_best = c;
        }
    }

    return current_best;
}

/// Build a path of names from the root down to this node.
/// Root itself is not included; only named structural nodes.
pub fn getNodePath(node: *Node) [][]const u8 {
    var arena = std.heap.ArenaAllocator.init(node.allocator);
    const alloc = arena.allocator();

    var parts = std.ArrayList([]const u8).init(alloc);

    var cur: ?*Node = node;
    while (cur) |n| {
        if (n.node_type == .root) break;
        if (n.name.len != 0) {
            // Prepend later; for now push and reverse.
            parts.append(n.name) catch break;
        }
        cur = n.parent;
    }

    // Reverse to get root->...->node order
    var out = std.ArrayList([]const u8).init(node.allocator);
    var i: isize = @intCast(parts.items.len); // signed for reverse loop
    while (i > 0) : (i -= 1) {
        const idx: usize = @intCast(i - 1);
        out.append(parts.items[idx]) catch break;
    }

    // Arena is dropped here, but we only stored slices into the original
    // content buffer, not arena-owned memory, so this is safe.
    arena.deinit();
    return out.toOwnedSlice() catch &[_][]const u8{};
}
