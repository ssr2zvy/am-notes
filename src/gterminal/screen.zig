const std = @import("std");
const trace = @import("trace");
const snapshot = @import("snapshot");

/// Screen abstraction for TUI rendering
pub const Screen = struct {
    cols: u16,
    rows: u16,
    out: std.fs.File,
    /// Internal buffer for batching output
    buffer: [8192]u8 = undefined,
    buffer_pos: usize = 0,

    pub fn init() !Screen {
        const out = std.io.getStdOut();
        var cols: u16 = 80;
        var rows: u16 = 24;

        // Try to get actual terminal size via ioctl
        if (@hasDecl(std.posix, "winsize") and @hasDecl(std.posix, "T")) {
            var size: std.posix.winsize = undefined;
            const rc = std.posix.system.ioctl(out.handle, std.posix.T.IOCGWINSZ, @intFromPtr(&size));
            if (rc == 0) {
                if (size.col > 0) cols = size.col;
                if (size.row > 0) rows = size.row;
            }
        }

        return Screen{
            .cols = cols,
            .rows = rows,
            .out = out,
        };
    }

    /// Write bytes to internal buffer (call flush() to send to gterminal)
    /// Atomic per call: entire input lands in a single flush, preventing
    /// escape sequences or UTF-8 chars from being split across trace entries.
    pub fn write(self: *Screen, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        // Flush if bytes won't fit, ensuring no sequence is split across traces
        if (self.buffer_pos + bytes.len > self.buffer.len) {
            try self.flush();
        }
        // If input exceeds entire buffer (unlikely), write+log directly
        if (bytes.len > self.buffer.len) {
            trace.logScreen(bytes, self.rows, self.cols);
            snapshot.processFlush(bytes, self.rows, self.cols);
            _ = try self.out.write(bytes);
            return;
        }
        @memcpy(self.buffer[self.buffer_pos..][0..bytes.len], bytes);
        self.buffer_pos += bytes.len;
    }

    /// Flush buffered output to gterminal
    pub fn flush(self: *Screen) !void {
        if (self.buffer_pos > 0) {
            const data = self.buffer[0..self.buffer_pos];
            // Log to trace module (raw ANSI bytes)
            trace.logScreen(data, self.rows, self.cols);
            // Process for snapshot module (cell grid)
            snapshot.processFlush(data, self.rows, self.cols);
            // Write to terminal
            _ = try self.out.write(data);
            self.buffer_pos = 0;
        }
    }

    /// Write escape sequence to move cursor
    pub fn moveTo(self: *Screen, row: u16, col: u16) !void {
        var buf: [32]u8 = undefined;
        const seq = std.fmt.bufPrint(&buf, "\x1b[{d};{d}H", .{ row, col }) catch return;
        try self.write(seq);
    }

    /// Clear entire screen
    pub fn clear(self: *Screen) !void {
        try self.write("\x1b[2J");
    }

    /// Clear current line
    pub fn clearLine(self: *Screen) !void {
        try self.write("\x1b[2K");
    }

    /// Bold text on
    pub fn boldOn(self: *Screen) !void {
        try self.write("\x1b[1m");
    }

    /// Bold text off (reset)
    pub fn boldOff(self: *Screen) !void {
        try self.write("\x1b[0m");
    }

    /// Reverse video on (for selection highlight)
    pub fn reverseOn(self: *Screen) !void {
        try self.write("\x1b[7m");
    }

    /// Reverse video off
    pub fn reverseOff(self: *Screen) !void {
        try self.write("\x1b[27m");
    }

    /// Hide the gterminal cursor
    pub fn cursorHide(self: *Screen) !void {
        try self.write("\x1b[?25l");
    }

    /// Show the gterminal cursor
    pub fn cursorShow(self: *Screen) !void {
        try self.write("\x1b[?25h");
    }

    /// Grey background on (for border-adjacent spaces)
    pub fn greyBgOn(self: *Screen) !void {
        // 100 = bright black background (subtle grey)
        try self.write("\x1b[100m");
    }

    /// Reset background colour to default
    pub fn bgReset(self: *Screen) !void {
        try self.write("\x1b[49m");
    }

    /// Re-query terminal size via ioctl (handles late PTY setup)
    pub fn refreshSize(self: *Screen) void {
        if (@hasDecl(std.posix, "winsize") and @hasDecl(std.posix, "T")) {
            var size: std.posix.winsize = undefined;
            const rc = std.posix.system.ioctl(self.out.handle, std.posix.T.IOCGWINSZ, @intFromPtr(&size));
            if (rc == 0) {
                if (size.col > 0) self.cols = size.col;
                if (size.row > 0) self.rows = size.row;
            }
        }
    }

    /// Check if terminal size changed. Returns new dimensions if changed, null otherwise.
    /// Updates internal cols/rows if changed.
    pub fn checkResize(self: *Screen) ?struct { cols: u16, rows: u16 } {
        const old_cols = self.cols;
        const old_rows = self.rows;
        self.refreshSize();
        if (self.cols != old_cols or self.rows != old_rows) {
            return .{ .cols = self.cols, .rows = self.rows };
        }
        return null;
    }

    /// Overlay text at N lines from bottom, right-aligned.
    /// Uses terminal's native save/restore cursor. Does not cause scrolling.
    pub fn overlayFromBottom(self: *Screen, lines_from_bottom: u16, text: []const u8) !void {
        // Re-query size to handle race conditions with PTY setup
        self.refreshSize();

        // Sanity: require reasonable screen size
        if (self.rows < 5 or self.cols < 20) return;
        if (lines_from_bottom == 0 or lines_from_bottom > self.rows) return;

        const target_row = self.rows - lines_from_bottom + 1;
        const text_len: u16 = @intCast(@min(text.len, self.cols));
        if (text_len == 0) return;
        const start_col: u16 = if (self.cols > text_len) self.cols - text_len + 1 else 1;

        // Use terminal's native save/restore cursor (DEC sequences)
        try self.write("\x1b7"); // Save cursor + attributes
        try self.moveTo(target_row, 1);
        try self.clearLine();
        try self.moveTo(target_row, start_col);
        try self.write(text);
        try self.write("\x1b8"); // Restore cursor + attributes
    }

    /// Clear overlay at N lines from bottom.
    pub fn clearOverlayFromBottom(self: *Screen, lines_from_bottom: u16) !void {
        self.refreshSize();

        if (self.rows < 5 or self.cols < 20) return;
        if (lines_from_bottom == 0 or lines_from_bottom > self.rows) return;

        const target_row = self.rows - lines_from_bottom + 1;

        try self.write("\x1b7"); // Save cursor
        try self.moveTo(target_row, 1);
        try self.clearLine();
        try self.write("\x1b8"); // Restore cursor
    }
};

// ============================================================================
// Tests
// ============================================================================

test "Screen can be initialized" {
    const screen = try Screen.init();
    // Basic sanity: terminal size must be positive
    try std.testing.expect(screen.cols > 0);
    try std.testing.expect(screen.rows > 0);
}
