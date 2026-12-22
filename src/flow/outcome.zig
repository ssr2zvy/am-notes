//! How a flow command ended, as the CLI dispatcher sees it.

/// Exit codes, as documented in `cli/help.zig`.
pub const ExitCode = struct {
    pub const ok: u8 = 0;
    pub const validation: u8 = 1;
    pub const not_found: u8 = 2;
    pub const data_error: u8 = 3;
    /// The model is switched off by policy, or its package cannot be used.
    pub const model_disabled: u8 = 4;
    /// Flow is switched off by policy.
    pub const policy_denied: u8 = 5;
    /// Stopped by a signal such as Ctrl+C; what was already saved is kept.
    pub const interrupted: u8 = 130;
};

pub const RunOutcome = union(enum) {
    handled,
    error_exit: u8,
};
