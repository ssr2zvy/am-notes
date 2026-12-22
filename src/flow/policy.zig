//! The two global switches for flow, taken from configuration
//! (`policy.flow_enabled`, `policy.model_enabled`). No command-line option
//! can turn on what these turn off.

const std = @import("std");

pub const Policy = struct {
    /// Off: `am embed` and `am find` refuse to run.
    flow_enabled: bool = true,
    /// Off: no model package is loaded, so neither command can run.
    model_enabled: bool = true,
};

test "both switches are on by default" {
    const p = Policy{};
    try std.testing.expect(p.flow_enabled);
    try std.testing.expect(p.model_enabled);
}
