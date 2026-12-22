//! Where `::correct` hands the cursor's node while a find is being
//! corrected. The editor knows nothing about finds: it passes the entry,
//! its body and the cursor, and shows the message it gets back on the
//! message line. Without a sink, `::correct` is not a command.

pub const Correct = struct {
    context: *anyopaque,
    /// Take the node the line at `cursor` belongs to. Returns the message to
    /// show (a confirmation or why nothing was taken); it must outlive the
    /// next redraw (a constant, or a buffer the sink owns).
    select: *const fn (context: *anyopaque, gid: []const u8, title: []const u8, body: []const u8, cursor: usize) []const u8,

    pub fn call(self: Correct, gid: []const u8, title: []const u8, body: []const u8, cursor: usize) []const u8 {
        return self.select(self.context, gid, title, body, cursor);
    }
};
