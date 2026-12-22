/// How a menu ends (for now: the caller may change the menu and run it again).
pub const Result = union(enum) {
    /// Enter on a line; 0 is the first line.
    chosen: usize,
    /// Enter in a text field. Borrowed from the menu; copy it before the
    /// menu changes or goes away.
    typed: Typed,
    /// Enter on a command typed after `/`, with the highlighted line.
    /// Borrowed like `typed`.
    command: Command,
    /// The answer to the question asked with `Menu.askConfirm`: `g` is
    /// true; `n` and Ctrl+G are false.
    answer: bool,
    /// Ctrl+G with nothing open.
    back,
};

pub const Typed = struct {
    /// The line the field replaced.
    line: usize,
    text: []const u8,
};

pub const Command = struct {
    /// The line highlighted when Enter was pressed.
    line: usize,
    /// What was typed, starting with `/`.
    text: []const u8,
};

/// A key, as far as a menu cares.
pub const Input = union(enum) {
    up,
    down,
    enter,
    /// Ctrl+G.
    back,
    backspace,
    /// A printable ASCII character.
    char: u8,
};
