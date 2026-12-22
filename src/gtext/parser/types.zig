const std = @import("std");

/// Type of structural node in gtext
pub const NodeType = enum {
    root,
    upa,
    connection,
    sentence,
    invalid,
};

/// Node in the structured text tree
pub const Node = struct {
    allocator: std.mem.Allocator,
    node_type: NodeType,
    start_offset: usize,
    end_offset: usize,
    line_number: usize,
    indent_level: usize,
    name: []const u8,
    content: []const u8,
    children: std.ArrayList(*Node),
    parent: ?*Node,

    /// Recursively free all children and then this node.
    pub fn deinit(self: *Node) void {
        // Free children depth-first
        for (self.children.items) |child| {
            child.deinit();
        }
        self.children.deinit();
        self.allocator.destroy(self);
    }
};

// ============================================================================
// Tests
// ============================================================================

test "NodeType enum" {
    const node_type: NodeType = .upa;
    try std.testing.expect(node_type == .upa);
}

test "Node creation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var children = std.ArrayList(*Node).init(alloc);
    defer children.deinit();

    const node = Node{
        .allocator = alloc,
        .node_type = .upa,
        .start_offset = 0,
        .end_offset = 10,
        .line_number = 1,
        .indent_level = 0,
        .name = "test",
        .content = "test:",
        .children = children,
        .parent = null,
    };

    try std.testing.expectEqual(NodeType.upa, node.node_type);
    try std.testing.expectEqualStrings("test", node.name);
}
