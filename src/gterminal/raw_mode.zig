const std = @import("std");
const keys = @import("keys.zig");
const Key = keys.Key;
const trace = @import("trace");

/// Gterminal raw mode handling
pub const Terminal = struct {
    original_termios: std.posix.termios,
    tty: std.fs.File,

    pub fn init() !Terminal {
        const tty = std.io.getStdIn();
        const original = try std.posix.tcgetattr(tty.handle);
        return Terminal{
            .original_termios = original,
            .tty = tty,
        };
    }

    pub fn enableRawMode(self: *Terminal) !void {
        var raw = self.original_termios;

        // Input flags
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;

        // Control
        raw.cflag.CSIZE = .CS8;

        // Local
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        // Timing
        raw.cc[@intFromEnum(std.posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(std.posix.V.TIME)] = 1;

        try std.posix.tcsetattr(self.tty.handle, .FLUSH, raw);
    }

    pub fn disableRawMode(self: *Terminal) void {
        std.posix.tcsetattr(self.tty.handle, .FLUSH, self.original_termios) catch {};
    }

    pub fn readKey(self: *Terminal) !?u8 {
        var buf: [1]u8 = undefined;
        const n = self.tty.read(&buf) catch |err| {
            if (err == error.WouldBlock) return null;
            return err;
        };
        if (n == 0) return null;
        return buf[0];
    }

    /// Read escape sequence (for arrow keys etc)
    /// Returns special key codes: 0x80 = up, 0x81 = down, 0x82 = right, 0x83 = left
    /// Extended: 0x84 = shift+right, 0x85 = shift+left, 0x86 = alt+g (clear entry)
    pub fn readKeyEx(self: *Terminal) !?u8 {
        const first = try self.readKey() orelse return null;
        
        // Ctrl+C, Ctrl+V, Ctrl+X, Ctrl+Z, Ctrl+Y in raw mode
        if (first == 0x03) { // Ctrl+C
            logKeyTrace(&[_]u8{first}, Key.COPY);
            return Key.COPY;
        }
        if (first == 0x16) { // Ctrl+V
            logKeyTrace(&[_]u8{first}, Key.PASTE);
            return Key.PASTE;
        }
        if (first == 0x18) { // Ctrl+X
            logKeyTrace(&[_]u8{first}, Key.CUT);
            return Key.CUT;
        }
        if (first == 0x1A) { // Ctrl+Z
            logKeyTrace(&[_]u8{first}, Key.UNDO);
            return Key.UNDO;
        }
        if (first == 0x19) { // Ctrl+Y
            logKeyTrace(&[_]u8{first}, Key.REDO);
            return Key.REDO;
        }
        
        // Check for escape sequence
        if (first == 0x1b) {
            // Try to read next char
            const second = try self.readKey() orelse {
                logKeyTrace(&[_]u8{first}, first);
                return first;
            };
            if (second == '[') {
                const third = try self.readKey() orelse {
                    logKeyTrace(&[_]u8{ first, second }, first);
                    return first;
                };
                // Check for modifier sequences like \x1b[1;2C (Shift+Right)
                if (third == '1') {
                    const fourth = try self.readKey() orelse {
                        logKeyTrace(&[_]u8{ first, second, third }, first);
                        return first;
                    };
                    if (fourth == ';') {
                        const modifier = try self.readKey() orelse {
                            logKeyTrace(&[_]u8{ first, second, third, fourth }, first);
                            return first;
                        };
                        const key_char = try self.readKey() orelse {
                            logKeyTrace(&[_]u8{ first, second, third, fourth, modifier }, first);
                            return first;
                        };
                        if (modifier == '2') { // Shift modifier
                            const result = switch (key_char) {
                                'C' => @as(u8, 0x84), // Shift+Right
                                'D' => @as(u8, 0x85), // Shift+Left
                                else => first,
                            };
                            logKeyTrace(&[_]u8{ first, second, third, fourth, modifier, key_char }, result);
                            return result;
                        }
                    }
                    logKeyTrace(&[_]u8{ first, second, third, fourth }, first);
                    return first;
                }
                // Check for Delete key (ESC[3~)
                if (third == '3') {
                    const fourth = try self.readKey() orelse {
                        logKeyTrace(&[_]u8{ first, second, third }, first);
                        return first;
                    };
                    if (fourth == '~') {
                        logKeyTrace(&[_]u8{ first, second, third, fourth }, Key.DELETE);
                        return Key.DELETE;
                    }
                    logKeyTrace(&[_]u8{ first, second, third, fourth }, first);
                    return first;
                }
                const result = switch (third) {
                    'A' => @as(u8, 0x80), // Up
                    'B' => @as(u8, 0x81), // Down
                    'C' => @as(u8, 0x82), // Right
                    'D' => @as(u8, 0x83), // Left
                    else => first,
                };
                logKeyTrace(&[_]u8{ first, second, third }, result);
                return result;
            }
            // Alt+g or Alt+G for clear entry
            if (second == 'g' or second == 'G') {
                logKeyTrace(&[_]u8{ first, second }, @as(u8, 0x86));
                return @as(u8, 0x86); // Clear entry
            }
            // Alt+k or Alt+K for selection mark
            if (second == 'k' or second == 'K') {
                logKeyTrace(&[_]u8{ first, second }, @as(u8, 0x87));
                return @as(u8, 0x87); // Selection mark
            }
            // Alt+e or Alt+E for jump to end of file
            if (second == 'e' or second == 'E') {
                logKeyTrace(&[_]u8{ first, second }, Key.GOTO_END);
                return Key.GOTO_END;
            }
            logKeyTrace(&[_]u8{ first, second }, first);
            return first;
        }
        logKeyTrace(&[_]u8{first}, first);
        return first;
    }
};

/// Helper function to log key trace with decoded key name
fn logKeyTrace(raw_bytes: []const u8, key_code: u8) void {
    const decoded = trace.keyCodeToString(key_code);
    trace.logKey(raw_bytes, decoded, key_code);
}

// ============================================================================
// Tests
// ============================================================================

test "Terminal type is valid" {
    // Terminal.init requires a real TTY which isn't available in tests.
    // Just verify the type compiles and has non-zero size.
    try std.testing.expect(@sizeOf(Terminal) > 0);
}
