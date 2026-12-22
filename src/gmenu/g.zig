//! `gmenu`: a list to scroll through and choose from. Knows nothing about
//! what the lines are; callers (see `gselect`) fill the lines, act on the
//! result, and may open a text field on a line or ask a g/n question before
//! running the menu again.
//!
//! Keys: Up/Down move the highlight (the view scrolls as Neovim does), Enter
//! chooses, Ctrl+G goes back, `/` starts a command shown on the message line
//! (Enter hands it over, Backspace edits, Ctrl+G clears it). In a text field:
//! printable characters, Backspace, Enter hands the text over, Ctrl+G closes
//! the field. A question takes `g` (yes), `n` or Ctrl+G (no).

const root = @import("root");
const gterminal = @import("gterminal");
const am_errors = @import("errors");
const session = @import("session");
const types = @import("types.zig");
const state = @import("state.zig");
const render = @import("render.zig");

const Screen = gterminal.Screen;
const Terminal = gterminal.Terminal;
const Key = gterminal.Key;

pub const Result = types.Result;
pub const Menu = state.Menu;
pub const FIELD_MAX = state.FIELD_MAX;
pub const FIRST_LINE_FIELD_MAX = state.FIRST_LINE_FIELD_MAX;

/// Show `menu` and take keys until there is a result. The menu keeps its
/// state between calls, so a caller can refuse a typed text (set
/// `menu.notice`), open a field or ask a question, and call again. Leaves
/// the cursor shown.
pub fn run(menu: *Menu, screen: *Screen, term: *Terminal) !Result {
    var layout = render.Layout.of(screen);
    menu.keepVisible(layout.rows);
    try redraw(menu, screen, layout);

    while (true) {
        if (root.checkResizeRequested()) {
            screen.refreshSize();
            layout = render.Layout.of(screen);
            menu.keepVisible(layout.rows);
            try redraw(menu, screen, layout);
        }
        const key = (try term.readKeyEx()) orelse continue;
        // Proves this session is alive, as every other screen does per key.
        session.updateHeartbeat();
        const input = toInput(key) orelse continue;
        if (menu.handle(input, layout.rows)) |result| {
            try screen.cursorShow();
            try screen.flush();
            return result;
        }
        try redraw(menu, screen, layout);
    }
}

fn redraw(menu: *const Menu, screen: *Screen, layout: render.Layout) !void {
    // The command being typed, a question or a refusal goes first;
    // otherwise the general error, as on the title page.
    try render.draw(screen, menu, layout, menu.message() orelse am_errors.getMessage());
    try screen.flush();
}

fn toInput(key: u8) ?types.Input {
    return switch (key) {
        Key.UP => .up,
        Key.DOWN => .down,
        '\r', '\n' => .enter,
        0x07 => .back, // Ctrl+G
        127, 8 => .backspace,
        ' '...'~' => .{ .char = key },
        else => null,
    };
}
