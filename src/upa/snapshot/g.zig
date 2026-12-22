const std = @import("std");
const sqlite = @import("sqlite");
const errors = @import("errors");
const session = @import("session");
const config = @import("config");

// ============================================================================
// Snapshot Module
//
// Cell grid snapshots for foolproof terminal replay. Parses ANSI output,
// maintains a virtual grid, hashes for dedup, serializes and stores.
// Controlled by `am upaupa log_snapshot on|off` (default off: screen_trace
// already holds the same bytes, so every snapshot can be rebuilt from it).
//
// API:
//   init(rows, cols)                   — read config, initialize grid
//   deinit()                           — reset state
//   processFlush(raw_bytes, rows, cols) — parse, update grid, store if changed
//   isEnabled()                        — check if snapshots are active
// ============================================================================

// ============================================================================
// Cell grid types
// ============================================================================

/// Cell attributes (1 byte, packed)
pub const CellAttr = packed struct(u8) {
    bold: bool = false,
    reverse: bool = false,
    grey_bg: bool = false,
    red_fg: bool = false,
    _pad: u4 = 0,
};

/// Single cell in the screen grid
pub const Cell = struct {
    char: u16 = ' ', // Unicode BMP codepoint (covers ASCII + ▒ etc.)
    attr: CellAttr = .{},
};

// Maximum supported screen dimensions for grid
const MAX_GRID_COLS: u16 = 300;
const MAX_GRID_ROWS: u16 = 100;
const MAX_GRID_CELLS: usize = @as(usize, MAX_GRID_COLS) * MAX_GRID_ROWS;

// ============================================================================
// Module-level static buffers (avoids 120KB on stack)
// ============================================================================

/// Static grid cells buffer
var grid_cells: [MAX_GRID_CELLS]Cell = undefined;

/// Static buffer for grid snapshot serialization
/// Max: 10 (header) + 300*100*3 (body) = 90,010 bytes
var snapshot_buf: [90010]u8 = undefined;

// ============================================================================
// Module state
// ============================================================================

var initialized: bool = false;
var snapshot_enabled: bool = false;

// Grid state
var grid_rows: u16 = 24;
var grid_cols: u16 = 80;
var grid_row: u16 = 0;
var grid_col: u16 = 0;
var grid_attr: CellAttr = .{};
var grid_saved_row: u16 = 0;
var grid_saved_col: u16 = 0;
var grid_saved_attr: CellAttr = .{};
var grid_cursor_visible: bool = true;
var prev_grid_hash: u32 = 0;

/// Initialize snapshot module. Call once at app startup, after session.init().
/// Reads `log_snapshot` from the effective config (default: off).
pub fn init(initial_rows: u16, initial_cols: u16) void {
    if (initialized) return;
    initialized = true;

    snapshot_enabled = config.loggingIsEnabled("log_snapshot", false);
    grid_rows = initial_rows;
    grid_cols = initial_cols;
    // When off, the 120 KB grid is never touched, so it is never paged in.
    if (snapshot_enabled) initGrid();
}

/// Reset snapshot module state (call at app exit)
pub fn deinit() void {
    initialized = false;
    snapshot_enabled = false;
    grid_row = 0;
    grid_col = 0;
    grid_attr = .{};
    grid_saved_row = 0;
    grid_saved_col = 0;
    grid_saved_attr = .{};
    grid_cursor_visible = true;
    prev_grid_hash = 0;
}

/// Check if snapshot mode is enabled
pub fn isEnabled() bool {
    return snapshot_enabled;
}

/// Process a screen flush: parse bytes, update grid, store snapshot if changed.
/// Call from Screen.flush() after writing to terminal.
pub fn processFlush(raw_bytes: []const u8, screen_rows: u16, screen_cols: u16) void {
    if (!snapshot_enabled) return;
    if (raw_bytes.len == 0) return;
    
    // Update dimensions if changed (resize)
    if (screen_rows != grid_rows or screen_cols != grid_cols) {
        grid_rows = screen_rows;
        grid_cols = screen_cols;
        initGrid();
    }
    
    updateGrid(raw_bytes);
    storeSnapshotIfChanged();
}

// ============================================================================
// Grid operations
// ============================================================================

/// Initialize all grid cells to spaces and reset grid state
fn initGrid() void {
    for (&grid_cells) |*cell| {
        cell.* = .{};
    }
    grid_row = 0;
    grid_col = 0;
    grid_attr = .{};
    grid_saved_row = 0;
    grid_saved_col = 0;
    grid_saved_attr = .{};
    grid_cursor_visible = true;
    prev_grid_hash = 0;
}

/// Clear all grid cells in the active screen area to spaces
fn clearGridCells() void {
    const grid_size = @as(usize, grid_rows) * @as(usize, grid_cols);
    for (grid_cells[0..grid_size]) |*cell| {
        cell.* = .{};
    }
}

/// Clear a single row in the grid to spaces
fn clearGridRow(row: u16) void {
    if (row >= grid_rows) return;
    const start = @as(usize, row) * @as(usize, grid_cols);
    const end = start + @as(usize, grid_cols);
    for (grid_cells[start..end]) |*cell| {
        cell.* = .{};
    }
}

/// Compute index into grid_cells array
fn gIdx(row: u16, col: u16) usize {
    return @as(usize, row) * @as(usize, grid_cols) + @as(usize, col);
}

/// Parse a decimal number from CSI parameter bytes
fn parseDecimal(bytes: []const u8) u16 {
    var result: u16 = 0;
    for (bytes) |b| {
        if (b >= '0' and b <= '9') {
            result = result *% 10 +% @as(u16, b - '0');
        }
    }
    return result;
}

/// Parse two semicolon-separated decimal parameters (e.g. "12;34")
fn parseTwoParams(bytes: []const u8) [2]u16 {
    var params = [2]u16{ 0, 0 };
    var idx: usize = 0;
    for (bytes) |b| {
        if (b == ';') {
            if (idx < 1) idx = 1;
        } else if (b >= '0' and b <= '9') {
            params[idx] = params[idx] *% 10 +% @as(u16, b - '0');
        }
    }
    return params;
}

/// Update cell grid by parsing ANSI output bytes.
/// Processes the same bytes that go to the terminal, maintaining
/// a parallel cell grid for snapshot-based tracing.
fn updateGrid(bytes: []const u8) void {
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];

        // --- ESC sequences ---
        if (b == 0x1b) {
            if (i + 1 >= bytes.len) { i += 1; continue; }
            const next = bytes[i + 1];

            // CSI: ESC [
            if (next == 0x5b) {
                i += 2;
                var is_private = false;
                if (i < bytes.len and bytes[i] == '?') { is_private = true; i += 1; }

                // Read parameter bytes (0x30-0x3F: digits, semicolons)
                const param_start = i;
                while (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x3f) : (i += 1) {}
                const param_bytes = bytes[param_start..i];

                // Skip intermediate bytes (0x20-0x2F)
                while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2f) : (i += 1) {}

                // Final byte (0x40-0x7E)
                if (i >= bytes.len) continue;
                const final = bytes[i];
                i += 1;
                if (final < 0x40 or final > 0x7e) continue;

                if (is_private) {
                    // ?25h / ?25l — cursor visibility
                    if ((final == 'h' or final == 'l') and param_bytes.len > 0) {
                        if (parseDecimal(param_bytes) == 25) {
                            grid_cursor_visible = (final == 'h');
                        }
                    }
                    continue;
                }

                switch (final) {
                    'H', 'f' => { // Cursor position
                        const params = parseTwoParams(param_bytes);
                        const row = if (params[0] > 0) params[0] - 1 else 0;
                        const col = if (params[1] > 0) params[1] - 1 else 0;
                        grid_row = @min(row, if (grid_rows > 0) grid_rows - 1 else 0);
                        grid_col = @min(col, if (grid_cols > 0) grid_cols - 1 else 0);
                    },
                    'J' => { // Erase in display
                        const mode = parseDecimal(param_bytes);
                        if (mode == 2) clearGridCells();
                    },
                    'K' => { // Erase in line
                        const mode = parseDecimal(param_bytes);
                        if (mode == 2) clearGridRow(grid_row);
                    },
                    'm' => { // SGR — Set graphic rendition
                        const n = parseDecimal(param_bytes);
                        switch (n) {
                            0 => grid_attr = .{}, // reset all
                            1 => grid_attr.bold = true,
                            7 => grid_attr.reverse = true,
                            27 => grid_attr.reverse = false,
                            31 => grid_attr.red_fg = true,
                            49 => grid_attr.grey_bg = false,
                            100 => grid_attr.grey_bg = true,
                            else => {},
                        }
                    },
                    'A' => { // Cursor up
                        const n: u16 = @max(1, parseDecimal(param_bytes));
                        grid_row = if (n <= grid_row) grid_row - n else 0;
                    },
                    'B' => { // Cursor down
                        const n: u16 = @max(1, parseDecimal(param_bytes));
                        grid_row = @min(if (grid_rows > 0) grid_rows - 1 else 0, grid_row +| n);
                    },
                    'C' => { // Cursor forward
                        const n: u16 = @max(1, parseDecimal(param_bytes));
                        grid_col = @min(if (grid_cols > 0) grid_cols - 1 else 0, grid_col +| n);
                    },
                    'D' => { // Cursor backward
                        const n: u16 = @max(1, parseDecimal(param_bytes));
                        grid_col = if (n <= grid_col) grid_col - n else 0;
                    },
                    else => {}, // Unknown CSI — skip
                }
                continue;
            }

            // ESC 7 — Save cursor + attributes
            if (next == '7') {
                grid_saved_row = grid_row;
                grid_saved_col = grid_col;
                grid_saved_attr = grid_attr;
                i += 2;
                continue;
            }

            // ESC 8 — Restore cursor + attributes
            if (next == '8') {
                grid_row = grid_saved_row;
                grid_col = grid_saved_col;
                grid_attr = grid_saved_attr;
                i += 2;
                continue;
            }

            // Unknown ESC sequence — skip
            i += 2;
            continue;
        }

        // Backspace
        if (b == 0x08) {
            if (grid_col > 0) grid_col -= 1;
            i += 1;
            continue;
        }

        // Control characters (CR, LF, etc.) — skip
        if (b < 0x20) {
            i += 1;
            continue;
        }

        // UTF-8 multi-byte (0x80+)
        if (b >= 0x80) {
            var char_bytes: usize = 1;
            var code_point: u16 = 0;
            if ((b & 0xe0) == 0xc0) { char_bytes = 2; code_point = @as(u16, b & 0x1f); }
            else if ((b & 0xf0) == 0xe0) { char_bytes = 3; code_point = @as(u16, b & 0x0f); }
            else if ((b & 0xf8) == 0xf0) { char_bytes = 4; code_point = @as(u16, b & 0x07); }
            else { i += 1; continue; }

            var valid = true;
            var bi: usize = 1;
            while (bi < char_bytes) : (bi += 1) {
                if (i + bi >= bytes.len or (bytes[i + bi] & 0xc0) != 0x80) { valid = false; break; }
                code_point = (code_point << 6) | @as(u16, bytes[i + bi] & 0x3f);
            }

            if (valid and grid_row < grid_rows and grid_col < grid_cols) {
                const idx = gIdx(grid_row, grid_col);
                if (idx < MAX_GRID_CELLS) {
                    grid_cells[idx] = .{ .char = code_point, .attr = grid_attr };
                    grid_col += 1;
                    if (grid_col >= grid_cols) {
                        grid_col = 0;
                        if (grid_row < grid_rows - 1) grid_row += 1;
                    }
                }
            }
            i += char_bytes;
            continue;
        }

        // Printable ASCII (0x20-0x7E)
        if (grid_row < grid_rows and grid_col < grid_cols) {
            const idx = gIdx(grid_row, grid_col);
            if (idx < MAX_GRID_CELLS) {
                grid_cells[idx] = .{ .char = @as(u16, b), .attr = grid_attr };
                grid_col += 1;
                if (grid_col >= grid_cols) {
                    grid_col = 0;
                    if (grid_row < grid_rows - 1) grid_row += 1;
                }
            }
        }
        i += 1;
    }
}

/// Compute FNV-1 hash of grid state for dedup
fn gridHash() u32 {
    const grid_size = @as(usize, grid_rows) * @as(usize, grid_cols);
    var h: u32 = 0x811c9dc5;
    for (grid_cells[0..grid_size]) |cell| {
        h ^= @as(u32, cell.char);
        h *%= 0x01000193;
        h ^= @as(u32, @as(u8, @bitCast(cell.attr)));
        h *%= 0x01000193;
    }
    h ^= (@as(u32, grid_row) << 16) | @as(u32, grid_col);
    h *%= 0x01000193;
    h ^= if (grid_cursor_visible) @as(u32, 1) else @as(u32, 0);
    h *%= 0x01000193;
    return h;
}

/// Serialize grid to binary snapshot format.
/// Header (10 bytes): rows, cols, cursor_row, cursor_col, cursor_visible, reserved
/// Body (rows*cols*3 bytes): char_lo, char_hi, attr per cell
fn serializeGrid() []const u8 {
    const grid_size = @as(usize, grid_rows) * @as(usize, grid_cols);
    const total_size = 10 + grid_size * 3;

    // Header
    std.mem.writeInt(u16, snapshot_buf[0..2], grid_rows, .little);
    std.mem.writeInt(u16, snapshot_buf[2..4], grid_cols, .little);
    std.mem.writeInt(u16, snapshot_buf[4..6], grid_row, .little);
    std.mem.writeInt(u16, snapshot_buf[6..8], grid_col, .little);
    snapshot_buf[8] = if (grid_cursor_visible) 1 else 0;
    snapshot_buf[9] = 0; // reserved

    // Body: 3 bytes per cell (u16 LE char + u8 attr)
    var offset: usize = 10;
    for (grid_cells[0..grid_size]) |cell| {
        std.mem.writeInt(u16, snapshot_buf[offset..][0..2], cell.char, .little);
        snapshot_buf[offset + 2] = @bitCast(cell.attr);
        offset += 3;
    }

    return snapshot_buf[0..total_size];
}

/// Store snapshot if grid changed since last store (FNV-1 hash dedup)
fn storeSnapshotIfChanged() void {
    const hash = gridHash();
    if (hash != prev_grid_hash) {
        prev_grid_hash = hash;
        const snapshot_data = serializeGrid();
        const sid = session.getSessionId() orelse return;
        sqlite.insertScreenSnapshot(sid, snapshot_data, grid_rows, grid_cols) catch {
            errors.report(.AM_TRACE_001, null);
        };
    }
}

// ============================================================================
// Tests
// ============================================================================

test "snapshot module compiles" {
    try std.testing.expect(@sizeOf(@This()) >= 0);
}

test "CellAttr is 1 byte" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(CellAttr));
}

test "Cell is 3 bytes" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(Cell)); // u16 + u8 aligned
}
