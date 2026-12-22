//! The correct list of one find while it is corrected: what is in it, and
//! whether it changed since the corrections page opened. Pure, so it is
//! tested here. A node is in the list at most once (`sameNode`: same entry,
//! same place among its topics, same path).

const std = @import("std");

pub const Outcome = enum {
    done,
    /// The node is in the list already; nothing changed.
    duplicate,
};

/// A list of `Item`s, each with a field `node` that has `sameNode`.
/// The items' text belongs to the caller.
pub fn List(comptime Item: type) type {
    return struct {
        const Self = @This();

        items: std.ArrayList(Item),
        /// Something was added, removed or replaced since `init`.
        changed: bool = false,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .items = std.ArrayList(Item).init(allocator) };
        }

        pub fn deinit(self: *Self) void {
            self.items.deinit();
        }

        /// Add `item` at the end, unless its node is in the list already.
        pub fn add(self: *Self, item: Item) !Outcome {
            if (self.indexOf(item, null) != null) return .duplicate;
            try self.items.append(item);
            self.changed = true;
            return .done;
        }

        pub fn remove(self: *Self, index: usize) void {
            _ = self.items.orderedRemove(index);
            self.changed = true;
        }

        /// Put `item` in place of item `index`, unless another item holds
        /// its node already. Its own node may be taken again (as it is now).
        pub fn replace(self: *Self, index: usize, item: Item) Outcome {
            if (self.indexOf(item, index) != null) return .duplicate;
            self.items.items[index] = item;
            self.changed = true;
            return .done;
        }

        fn indexOf(self: *const Self, item: Item, except: ?usize) ?usize {
            for (self.items.items, 0..) |existing, i| {
                if (except) |skip| {
                    if (i == skip) continue;
                }
                if (existing.node.sameNode(item.node)) return i;
            }
            return null;
        }
    };
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const TestNode = struct {
    gid: []const u8,
    index: u32,
    text: []const u8 = "",

    pub fn sameNode(self: TestNode, other: TestNode) bool {
        return self.index == other.index and std.mem.eql(u8, self.gid, other.gid);
    }
};
const TestItem = struct { node: TestNode };

test "a node is added once" {
    var list = List(TestItem).init(testing.allocator);
    defer list.deinit();
    try testing.expect(!list.changed);
    try testing.expectEqual(Outcome.done, try list.add(.{ .node = .{ .gid = "g1", .index = 0 } }));
    try testing.expect(list.changed);
    try testing.expectEqual(Outcome.done, try list.add(.{ .node = .{ .gid = "g1", .index = 1 } }));
    // The same node with other text is still the same node.
    try testing.expectEqual(Outcome.duplicate, try list.add(.{ .node = .{ .gid = "g1", .index = 0, .text = "edited" } }));
    try testing.expectEqual(@as(usize, 2), list.items.items.len);
}

test "an item is removed, and replaced unless another item holds the node" {
    var list = List(TestItem).init(testing.allocator);
    defer list.deinit();
    _ = try list.add(.{ .node = .{ .gid = "g1", .index = 0 } });
    _ = try list.add(.{ .node = .{ .gid = "g2", .index = 3 } });
    list.changed = false;

    // Another item holds g2/3: refused, nothing changes.
    try testing.expectEqual(Outcome.duplicate, list.replace(0, .{ .node = .{ .gid = "g2", .index = 3 } }));
    try testing.expect(!list.changed);
    try testing.expectEqualStrings("g1", list.items.items[0].node.gid);

    // Its own node, as it is now: taken.
    try testing.expectEqual(Outcome.done, list.replace(0, .{ .node = .{ .gid = "g1", .index = 0, .text = "now" } }));
    try testing.expectEqualStrings("now", list.items.items[0].node.text);
    try testing.expectEqual(Outcome.done, list.replace(0, .{ .node = .{ .gid = "g1", .index = 2 } }));
    try testing.expectEqual(@as(u32, 2), list.items.items[0].node.index);
    try testing.expect(list.changed);

    list.remove(0);
    try testing.expectEqual(@as(usize, 1), list.items.items.len);
    try testing.expectEqualStrings("g2", list.items.items[0].node.gid);
}
