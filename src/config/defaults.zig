const std = @import("std");
const types = @import("types.zig");

/// Shipped default document. Also embedded so a relocated binary can explain
/// configuration problems even when assets were not staged beside the exe.
pub const EMBEDDED_AM_DEFAULT_JSON =
    \\{
    \\  "schema_version": 1,
    \\  "paths": {
    \\    "vin_dir": "vin",
    \\    "db_file": "vin/am.db",
    \\    "models_dir": "models",
    \\    "index_file": "vin/am.index.db",
    \\    "nodepad": ""
    \\  },
    \\  "logging": {
    \\    "log_event": true,
    \\    "log_trace": true,
    \\    "log_snapshot": false
    \\  },
    \\  "project": {
    \\    "default_name": "upa",
    \\    "default_prefixes": [
    \\      "explain",
    \\      "explaining",
    \\      "describe",
    \\      "describing",
    \\      "what is",
    \\      "how is",
    \\      "why is",
    \\      "how to",
    \\      "decision:",
    \\      "change:",
    \\      "fix:",
    \\      "investigate:"
    \\    ]
    \\  },
    \\  "tui": {
    \\    "show_hints": true,
    \\    "hint_text": "type /g + enter for help (works in gstage and gtext)",
    \\    "hint_idle_ms": 600000,
    \\    "hint_session_timeout_ms": 14000
    \\  },
    \\  "limits": {
    \\    "undo_depth": 100,
    \\    "gstage_buffer_bytes": 4096,
    \\    "gtext_content_bytes": 65536,
    \\    "undo_snapshot_bytes": 4096
    \\  },
    \\  "database": {
    \\    "busy_timeout_ms": 1000,
    \\    "durability": "normal"
    \\  },
    \\  "policy": {
    \\    "flow_enabled": true,
    \\    "model_enabled": true
    \\  },
    \\  "model": {
    \\    "required_for_entry": false,
    \\    "embedder_id": "embedder",
    \\    "reranker_id": "reranker",
    \\    "embed_threads": 1,
    \\    "find_threads": 2
    \\  }
    \\}
;

pub fn embeddedDefaultJson() []const u8 {
    return EMBEDDED_AM_DEFAULT_JSON;
}

pub fn baseEffective() types.EffectiveConfig {
    return .{
        .schema_version = types.SCHEMA_VERSION,
        .paths = .{},
        .logging = .{},
        .project = .{
            .default_name = "upa",
            .default_prefixes = types.EMBEDDED_DEFAULT_PREFIXES[0..],
        },
        .tui = .{},
        .limits = .{},
        .database = .{},
        .policy = .{},
        .model = .{},
    };
}
