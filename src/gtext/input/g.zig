const handler = @import("handler.zig");
const command_input = @import("command_input.zig");
const detect = @import("detect.zig");

pub const InputResult = handler.InputResult;
pub const CommandInputResult = command_input.CommandInputResult;

pub const handleEditingKey = handler.handleEditingKey;
pub const handleCommandKey = command_input.handleCommandKey;

pub const detectDoubleColon = detect.detectDoubleColon;
pub const removeDoubleColon = detect.removeDoubleColon;
