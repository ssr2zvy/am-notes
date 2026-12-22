const gterminal = @import("gterminal");
const Key = gterminal.Key;

/// Shared formatter for keys_typed used in event logs across stages
pub fn describe(key: u8) []const u8 {
    return switch (key) {
        '\r', '\n' => "enter",
        0x07 => "ctrl+g",
        Key.UP => "up_arrow",
        Key.DOWN => "down_arrow",
        Key.RIGHT => "right_arrow",
        Key.LEFT => "left_arrow",
        Key.SHIFT_RIGHT => "shift_right",
        Key.SHIFT_LEFT => "shift_left",
        Key.CLEAR_ENTRY => "alt+g",
        Key.SELECT_MARK => "alt+k",
        Key.COPY => "ctrl+c",
        Key.PASTE => "ctrl+v",
        Key.CUT => "ctrl+x",
        Key.UNDO => "ctrl+z",
        Key.REDO => "ctrl+y",
        else => "key",
    };
}
