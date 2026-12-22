const std = @import("std");
const config = @import("config");

/// A change for the editor to apply in place: at `start`, the `remove_len`
/// bytes currently there are replaced by `insert`, and the cursor moves to
/// `cursor`. Returned by `UndoStack.undo` / `redo`; `insert` points into the
/// stack's pool and is valid until the next push.
pub const Edit = struct {
    start: usize,
    remove_len: usize,
    insert: []const u8,
    cursor: usize,
};

/// Linear undo/redo history. Each step stores only the region that changed
/// (the text before and after, minus their common prefix and suffix), so a
/// keystroke in a large body costs a few bytes, not two copies of the body.
/// Step bytes live in one fixed pool, oldest first; when the pool or the
/// depth limit is full, the oldest steps are dropped.
pub const UndoStack = struct {
    /// Compile-time capacity matches Bound.undo_depth_max; config may only lower it.
    const MAX_ENTRIES = 100;
    /// Bytes shared by all steps (the removed plus the inserted bytes of each).
    pub const POOL_BYTES: usize = 256 * 1024;

    const Step = struct {
        start: usize,
        /// Pool offset of the removed bytes; the inserted bytes follow them.
        data: usize,
        old_len: usize,
        new_len: usize,
        cursor_before: usize,
        cursor_after: usize,
    };

    steps: [MAX_ENTRIES]Step = undefined,
    /// Steps recorded. steps[0..undo_count] can be undone, the rest redone.
    count: usize = 0,
    undo_count: usize = 0,
    pool: [POOL_BYTES]u8 = undefined,

    pub fn init() UndoStack {
        return .{};
    }

    fn depthLimit(self: *const UndoStack) usize {
        _ = self;
        const configured = config.undoDepth();
        return @max(1, @min(@as(usize, configured), MAX_ENTRIES));
    }

    /// End of the pool bytes used by the first `n` steps.
    fn dataEnd(self: *const UndoStack, n: usize) usize {
        if (n == 0) return 0;
        const s = self.steps[n - 1];
        return s.data + s.old_len + s.new_len;
    }

    /// Record the change from `old_text` to `new_text` as one step and drop
    /// the redo steps. A change with no difference records nothing. A change
    /// larger than the whole pool cannot be recorded, so the history is
    /// cleared instead (undo must never restore a partial change).
    pub fn pushUndo(self: *UndoStack, old_text: []const u8, new_text: []const u8, cursor_before: usize, cursor_after: usize) void {
        self.count = self.undo_count;

        const prefix = commonPrefix(old_text, new_text);
        const suffix = commonSuffix(old_text[prefix..], new_text[prefix..]);
        const removed = old_text[prefix .. old_text.len - suffix];
        const inserted = new_text[prefix .. new_text.len - suffix];
        if (removed.len == 0 and inserted.len == 0) return;
        const need = removed.len + inserted.len;
        if (need > POOL_BYTES) {
            self.clear();
            return;
        }

        const limit = self.depthLimit();
        while (self.count > 0 and (self.count >= limit or self.dataEnd(self.count) + need > POOL_BYTES)) {
            self.dropOldest();
        }

        const data = self.dataEnd(self.count);
        @memcpy(self.pool[data..][0..removed.len], removed);
        @memcpy(self.pool[data + removed.len ..][0..inserted.len], inserted);
        self.steps[self.count] = .{
            .start = prefix,
            .data = data,
            .old_len = removed.len,
            .new_len = inserted.len,
            .cursor_before = cursor_before,
            .cursor_after = cursor_after,
        };
        self.count += 1;
        self.undo_count = self.count;
    }

    fn dropOldest(self: *UndoStack) void {
        const first = self.steps[0];
        const bytes = first.old_len + first.new_len;
        const end = self.dataEnd(self.count);
        std.mem.copyForwards(u8, self.pool[0 .. end - bytes], self.pool[bytes..end]);
        std.mem.copyForwards(Step, self.steps[0 .. self.count - 1], self.steps[1..self.count]);
        self.count -= 1;
        self.undo_count -|= 1;
        for (self.steps[0..self.count]) |*s| s.data -= bytes;
    }

    /// The edit that reverts the latest undoable step.
    pub fn undo(self: *UndoStack) ?Edit {
        if (self.undo_count == 0) return null;
        self.undo_count -= 1;
        const s = self.steps[self.undo_count];
        return .{
            .start = s.start,
            .remove_len = s.new_len,
            .insert = self.pool[s.data..][0..s.old_len],
            .cursor = s.cursor_before,
        };
    }

    /// The edit that re-applies the latest undone step.
    pub fn redo(self: *UndoStack) ?Edit {
        if (self.undo_count == self.count) return null;
        const s = self.steps[self.undo_count];
        self.undo_count += 1;
        return .{
            .start = s.start,
            .remove_len = s.old_len,
            .insert = self.pool[s.data + s.old_len ..][0..s.new_len],
            .cursor = s.cursor_after,
        };
    }

    pub fn clear(self: *UndoStack) void {
        self.count = 0;
        self.undo_count = 0;
    }

    pub fn canUndo(self: *const UndoStack) bool {
        return self.undo_count > 0;
    }

    pub fn canRedo(self: *const UndoStack) bool {
        return self.undo_count < self.count;
    }
};

fn commonPrefix(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) i += 1;
    return i;
}

fn commonSuffix(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[a.len - 1 - i] == b[b.len - 1 - i]) i += 1;
    return i;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

/// Apply `e` to `text` (held in `buf`), returning the new text.
fn applyEdit(buf: []u8, text_len: usize, e: Edit) []const u8 {
    const end = e.start + e.remove_len;
    const tail = text_len - end;
    const new_end = e.start + e.insert.len;
    if (new_end > end) {
        std.mem.copyBackwards(u8, buf[new_end .. new_end + tail], buf[end .. end + tail]);
    } else {
        std.mem.copyForwards(u8, buf[new_end .. new_end + tail], buf[end .. end + tail]);
    }
    @memcpy(buf[e.start..new_end], e.insert);
    return buf[0 .. new_end + tail];
}

test "UndoStack init" {
    const stack = UndoStack.init();
    try testing.expect(!stack.canUndo());
    try testing.expect(!stack.canRedo());
}

test "a step stores only the changed region" {
    var stack = UndoStack.init();
    stack.pushUndo("hello world", "hello brave world", 6, 12);
    const e = stack.undo().?;
    try testing.expectEqual(@as(usize, 6), e.start);
    try testing.expectEqual(@as(usize, 6), e.remove_len); // "brave "
    try testing.expectEqualStrings("", e.insert);
    try testing.expectEqual(@as(usize, 6), e.cursor);
}

test "undo and redo restore the texts" {
    var stack = UndoStack.init();
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..2], "ab");
    stack.pushUndo("a", "ab", 1, 2);
    var text = applyEdit(&buf, 2, stack.undo().?);
    try testing.expectEqualStrings("a", text);
    try testing.expect(stack.canRedo());
    text = applyEdit(&buf, text.len, stack.redo().?);
    try testing.expectEqualStrings("ab", text);
    try testing.expect(!stack.canRedo());
}

test "several steps undo in reverse order" {
    var stack = UndoStack.init();
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..7], "t:\n\t[x]");
    stack.pushUndo("", "t:", 0, 2);
    stack.pushUndo("t:", "t:\n\t", 2, 4);
    stack.pushUndo("t:\n\t", "t:\n\t[x]", 4, 7);
    var text: []const u8 = buf[0..7];
    text = applyEdit(&buf, text.len, stack.undo().?);
    try testing.expectEqualStrings("t:\n\t", text);
    text = applyEdit(&buf, text.len, stack.undo().?);
    try testing.expectEqualStrings("t:", text);
    text = applyEdit(&buf, text.len, stack.undo().?);
    try testing.expectEqualStrings("", text);
    try testing.expect(stack.undo() == null);
}

test "a new edit clears redo" {
    var stack = UndoStack.init();
    stack.pushUndo("a", "ab", 1, 2);
    _ = stack.undo();
    try testing.expect(stack.canRedo());
    stack.pushUndo("a", "ac", 1, 2);
    try testing.expect(!stack.canRedo());
    try testing.expect(stack.canUndo());
}

test "no change records nothing" {
    var stack = UndoStack.init();
    stack.pushUndo("same", "same", 0, 4);
    try testing.expect(!stack.canUndo());
}

test "large bodies cost only the change" {
    var stack = UndoStack.init();
    var old: [60000]u8 = undefined;
    @memset(&old, 'x');
    var new: [60001]u8 = undefined;
    @memset(&new, 'x');
    new[30000] = 'y';
    var i: usize = 0;
    while (i < 100) : (i += 1) stack.pushUndo(&old, &new, 0, 0);
    try testing.expect(stack.canUndo());
    try testing.expectEqual(@as(usize, 1), stack.dataEnd(1));
}

test "a change larger than the pool clears history" {
    var stack = UndoStack.init();
    stack.pushUndo("small", "small!", 5, 6);
    const big = try testing.allocator.alloc(u8, UndoStack.POOL_BYTES + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    stack.pushUndo("", big, 0, big.len);
    try testing.expect(!stack.canUndo());
    try testing.expect(!stack.canRedo());
}

test "the oldest steps are dropped when the pool is full" {
    var stack = UndoStack.init();
    const chunk = try testing.allocator.alloc(u8, UndoStack.POOL_BYTES / 2);
    defer testing.allocator.free(chunk);
    @memset(chunk, 'a');
    stack.pushUndo("", chunk, 0, 0); // step 1: half the pool
    stack.pushUndo("", "b", 0, 1); // step 2: one byte
    stack.pushUndo("", chunk, 0, 0); // step 3: needs step 1 dropped
    try testing.expectEqual(@as(usize, 2), stack.count);
    const e = stack.undo().?;
    try testing.expectEqual(chunk.len, e.remove_len);
    const e2 = stack.undo().?;
    try testing.expectEqual(@as(usize, 1), e2.remove_len);
    try testing.expect(stack.undo() == null);
}
