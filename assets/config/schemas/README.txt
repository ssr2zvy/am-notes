The schema of am.json / am.default.json is the Zig code under src/config/:
types.zig (the settings) and parse.zig (what a file may contain), schema_version=1.

Unknown fields are rejected. policy.flow_enabled and policy.model_enabled are
the only global switches.

Keys of removed features (paths.workflows_dir, paths.tools_file,
paths.default_model_id, policy.hooks_enabled, policy.effects_enabled,
model.package_id) are still accepted and ignored, so older am.json files load.
