const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .cpu_arch = .x86_64,
            .os_tag = .linux,
            .abi = .musl,
        },
    });
    const optimize = b.standardOptimizeOption(.{});
    const config_mod = b.addModule("config", .{
        .root_source_file = b.path("src/config/g.zig"),
    });
    // `am flow embed` / `am flow find`. It runs the models through the
    // encoder module and reads entries through the gtext parser (both added
    // below), and knows nothing about configuration.
    const flow_mod = b.addModule("flow", .{
        .root_source_file = b.path("src/flow/g.zig"),
    });
    // The command line's g/n question (`am embed reset`, `am upaupa config`).
    const prompt_mod = b.addModule("prompt", .{
        .root_source_file = b.path("src/upa/prompt/g.zig"),
    });
    flow_mod.addImport("prompt", prompt_mod);
    // The one output format of every am and amconfig command.
    const report_mod = b.addModule("report", .{
        .root_source_file = b.path("src/upa/report/g.zig"),
    });
    flow_mod.addImport("report", report_mod);

    // Main executable
    const exe = b.addExecutable(.{
        .name = "am",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("config", config_mod);
    exe.root_module.addImport("flow", flow_mod);
    exe.root_module.addImport("report", report_mod);

    // External C/C++ build dependencies (not vendored in this source-only repo).
    // Supply paths to an SQLite 3 amalgamation folder (sqlite3.c / sqlite3.h)
    // and a GGML 0.28.0 CPU source tree via -Dsqlite-root and -Dggml-root.
    const sqlite_root = b.option([]const u8, "sqlite-root", "Path to SQLite 3 amalgamation source dir (sqlite3.c, sqlite3.h)") orelse
        "deps/sqlite";
    const upa_sqlite_dir: std.Build.LazyPath = .{ .cwd_relative = sqlite_root };
    const sqlite_c_file: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/sqlite3.c", .{sqlite_root}) };

    // Build sqlite3 as a static library from source
    const sqlite3_lib = b.addStaticLibrary(.{
        .name = "sqlite3",
        .target = target,
        .optimize = optimize,
    });
    sqlite3_lib.addCSourceFile(.{
        .file = sqlite_c_file,
        .flags = &.{
            "-DSQLITE_OMIT_LOAD_EXTENSION",
        },
    });
    sqlite3_lib.linkLibC();
    
    // Link the static sqlite3 library into am
    exe.linkLibrary(sqlite3_lib);
    exe.addIncludePath(upa_sqlite_dir);
    exe.linkLibC();

    // Standalone GGML CPU (ggml 0.28.0); no high-level generation runtime.
    // Only the files the encoder's forward pass needs are compiled: no GGUF parser (gguf.cpp), no
    // optimizer (ggml-opt.cpp), no dynamic backend loading (ggml-backend-reg/-dl.cpp), no repack /
    // llamafile / HBM extras. GGML_VERSION/GGML_COMMIT come from src/ggml-version.h.
    const ggml_root = b.option([]const u8, "ggml-root", "Path to GGML 0.28.0 CPU source tree") orelse
        "deps/ggml_cpu";
    const ggml_include_dir: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/include", .{ggml_root}) };
    const ggml_src_dir: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/src", .{ggml_root}) };
    const ggml_cpu_dir: std.Build.LazyPath = .{ .cwd_relative = b.fmt("{s}/src/ggml-cpu", .{ggml_root}) };

    const ggml_lib = b.addStaticLibrary(.{
        .name = "am_ggml_cpu",
        .target = target,
        .optimize = optimize,
    });
    const ggml_c_flags = &.{
        "-DGGML_USE_CPU",
        "-D_GNU_SOURCE",
        "-DNDEBUG",
        "-O3",
        "-pthread",
        "-fno-sanitize=undefined",
    };
    const ggml_cpp_flags = &.{
        "-DGGML_USE_CPU",
        "-D_GNU_SOURCE",
        "-DNDEBUG",
        "-O3",
        "-pthread",
        "-std=c++17",
        "-fno-sanitize=undefined",
    };

    // --- ggml core C sources (ggml/src/) ---
    ggml_lib.addCSourceFiles(.{
        .root = ggml_src_dir,
        .files = &.{
            "ggml.c",
            "ggml-alloc.c",
            "ggml-quants.c",
        },
        .flags = ggml_c_flags,
    });
    // --- ggml core C++ sources (ggml/src/) ---
    ggml_lib.addCSourceFiles(.{
        .root = ggml_src_dir,
        .files = &.{
            "ggml.cpp",
            "ggml-backend.cpp",
            "ggml-backend-meta.cpp",
            "ggml-threading.cpp",
        },
        .flags = ggml_cpp_flags,
    });
    // --- ggml CPU backend (ggml/src/ggml-cpu/) ---
    ggml_lib.addCSourceFiles(.{
        .root = ggml_cpu_dir,
        .files = &.{
            "ggml-cpu.c",
            "quants.c",
            "arch/x86/quants.c",
        },
        .flags = ggml_c_flags,
    });
    ggml_lib.addCSourceFiles(.{
        .root = ggml_cpu_dir,
        .files = &.{
            "ggml-cpu.cpp",
            "ops.cpp",
            "binary-ops.cpp",
            "unary-ops.cpp",
            "vec.cpp",
            "traits.cpp",
            "arch/x86/cpu-feats.cpp",
            "amx/amx.cpp",
            "amx/mmq.cpp",
            "tiled/tiled.cpp",
            "tiled/tiled-kernel.cpp",
        },
        .flags = ggml_cpp_flags,
    });

    ggml_lib.addIncludePath(ggml_include_dir);
    ggml_lib.addIncludePath(ggml_src_dir);
    ggml_lib.addIncludePath(ggml_cpu_dir);
    ggml_lib.linkLibC();
    ggml_lib.linkLibCpp();

    // Native encoder (ModernBERT embedder and reranker) on the same GGML CPU
    // library. Its tokenizer, Unicode handling and package reader are plain C
    // in src/upa/encoder/native; nothing else is linked.
    const encoder_include_dir = b.path("src/upa/encoder/native");
    const encoder_lib = b.addStaticLibrary(.{
        .name = "am_encoder",
        .target = target,
        .optimize = optimize,
    });
    encoder_lib.linkLibC();
    encoder_lib.linkLibrary(ggml_lib);
    encoder_lib.addIncludePath(encoder_include_dir);
    encoder_lib.addIncludePath(ggml_include_dir);
    encoder_lib.addCSourceFiles(.{
        .root = encoder_include_dir,
        .files = &.{
            "enc_package.c", "enc_convert.c", "enc_tokenizer.c",
            "enc_unicode.c", "json.c",        "safetensors.c",
        },
        .flags = &.{ "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-fno-sanitize=undefined" },
    });
    // The arithmetic and the hashing of weights run optimised in every build mode.
    encoder_lib.addCSourceFiles(.{
        .root = encoder_include_dir,
        .files = &.{ "enc_forward.c", "enc_util.c" },
        .flags = &.{ "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-fno-sanitize=undefined", "-O3", "-pthread" },
    });
    const encoder_mod = b.addModule("encoder", .{
        .root_source_file = b.path("src/upa/encoder/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    encoder_mod.addIncludePath(encoder_include_dir);
    encoder_mod.linkLibrary(encoder_lib);
    flow_mod.addImport("encoder", encoder_mod);

    // GGML is C++.
    exe.linkLibCpp();

    // Add gterminal module
    const gterminal_mod = b.addModule("gterminal", .{
        .root_source_file = b.path("src/gterminal/g.zig"),
    });
    exe.root_module.addImport("gterminal", gterminal_mod);

    // Add gid module (glog manager)
    const gid_mod = b.addModule("gid", .{
        .root_source_file = b.path("src/upa/gid/g.zig"),
    });
    exe.root_module.addImport("gid", gid_mod);

    // Add getLocation module (path helper)
    const getlocation_mod = b.addModule("getLocation", .{
        .root_source_file = b.path("src/upa/getLocation/g.zig"),
    });
    getlocation_mod.addImport("config", config_mod);
    exe.root_module.addImport("getLocation", getlocation_mod);

    // Add topRight module (needs gterminal)
    const topright_mod = b.addModule("topRight", .{
        .root_source_file = b.path("src/upa/topRight/g.zig"),
    });
    topright_mod.addImport("config", config_mod);
    topright_mod.addImport("gterminal", gterminal_mod);
    exe.root_module.addImport("topRight", topright_mod);

    // Add sqlite module (shared DB layer)
    const sqlite_mod = b.addModule("sqlite", .{
        .root_source_file = b.path("src/upa/sqlite/g.zig"),
    });
    sqlite_mod.addImport("config", config_mod);
    sqlite_mod.addIncludePath(upa_sqlite_dir);
    sqlite_mod.linkLibrary(sqlite3_lib);
    sqlite_mod.addImport("getLocation", getlocation_mod);
    exe.root_module.addImport("sqlite", sqlite_mod);

    // Stored embeddings for `am flow embed` / `am flow find`: a separate SQLite
    // file, so it shares the sqlite3 library but none of the entry-database code.
    const vectors_mod = b.addModule("vectors", .{
        .root_source_file = b.path("src/upa/vectors/g.zig"),
    });
    vectors_mod.addIncludePath(upa_sqlite_dir);
    vectors_mod.linkLibrary(sqlite3_lib);

    // Add handleEvent module (depends on sqlite)
    const handleevent_mod = b.addModule("handleEvent", .{
        .root_source_file = b.path("src/upa/handleEvent/g.zig"),
    });
    handleevent_mod.addImport("config", config_mod);
    handleevent_mod.addImport("sqlite", sqlite_mod);
    exe.root_module.addImport("handleEvent", handleevent_mod);

    // Wire handleEvent back into sqlite (circular dependency for types)
    sqlite_mod.addImport("handleEvent", handleevent_mod);

    // Add errors module (centralized error reporting, separate from sqlite)
    const errors_mod = b.addModule("errors", .{
        .root_source_file = b.path("src/upa/errors/g.zig"),
    });
    errors_mod.addImport("getLocation", getlocation_mod);
    exe.root_module.addImport("errors", errors_mod);

    // Add session module (session lifecycle, depends on sqlite, errors)
    const session_mod = b.addModule("session", .{
        .root_source_file = b.path("src/upa/session/g.zig"),
    });
    session_mod.addImport("sqlite", sqlite_mod);
    session_mod.addImport("errors", errors_mod);
    exe.root_module.addImport("session", session_mod);

    // Add trace module (raw ANSI/key logging, depends on sqlite, errors, session, gterminal)
    const trace_mod = b.addModule("trace", .{
        .root_source_file = b.path("src/upa/trace/g.zig"),
    });
    trace_mod.addImport("config", config_mod);
    trace_mod.addImport("sqlite", sqlite_mod);
    trace_mod.addImport("errors", errors_mod);
    trace_mod.addImport("session", session_mod);
    trace_mod.addImport("gterminal", gterminal_mod);
    exe.root_module.addImport("trace", trace_mod);

    // Add snapshot module (cell grid snapshots, depends on sqlite, errors, session)
    const snapshot_mod = b.addModule("snapshot", .{
        .root_source_file = b.path("src/upa/snapshot/g.zig"),
    });
    snapshot_mod.addImport("config", config_mod);
    snapshot_mod.addImport("sqlite", sqlite_mod);
    snapshot_mod.addImport("errors", errors_mod);
    snapshot_mod.addImport("session", session_mod);
    exe.root_module.addImport("snapshot", snapshot_mod);

    // Wire trace and snapshot into gterminal for direct calls
    gterminal_mod.addImport("trace", trace_mod);
    gterminal_mod.addImport("snapshot", snapshot_mod);

    // Add gstage module (needs gterminal, gid, topRight, handleEvent, errors, session)
    const gstage_mod = b.addModule("gstage", .{
        .root_source_file = b.path("src/gstage/g.zig"),
    });
    gstage_mod.addImport("config", config_mod);
    gstage_mod.addImport("gterminal", gterminal_mod);
    gstage_mod.addImport("gid", gid_mod);
    gstage_mod.addImport("topRight", topright_mod);
    gstage_mod.addImport("handleEvent", handleevent_mod);
    gstage_mod.addImport("errors", errors_mod);
    gstage_mod.addImport("session", session_mod);
    exe.root_module.addImport("gstage", gstage_mod);

    // Add gmenu module (the one list UI: scroll, choose, first-line text field)
    const gmenu_mod = b.addModule("gmenu", .{
        .root_source_file = b.path("src/gmenu/g.zig"),
    });
    gmenu_mod.addImport("gterminal", gterminal_mod);
    gmenu_mod.addImport("topRight", topright_mod);
    gmenu_mod.addImport("errors", errors_mod);
    gmenu_mod.addImport("session", session_mod);

    // Add gselect module (project menu and entry menu, both gmenu menus)
    const gselect_mod = b.addModule("gselect", .{
        .root_source_file = b.path("src/gselect/g.zig"),
    });
    gselect_mod.addImport("gterminal", gterminal_mod);
    gselect_mod.addImport("gmenu", gmenu_mod);
    gselect_mod.addImport("sqlite", sqlite_mod);
    gselect_mod.addImport("gid", gid_mod);
    exe.root_module.addImport("gselect", gselect_mod);

    // Standalone gtext parser module (no TUI/sqlite deps) — used by both
    // interactive gtext and CLI non-interactive validation.
    const gtext_parser_mod = b.addModule("gtext_parser", .{
        .root_source_file = b.path("src/gtext/parser/g.zig"),
    });
    // Flow hands each entry to the models as a Markdown outline of its gtext.
    flow_mod.addImport("gtext_parser", gtext_parser_mod);

    // Add gtext module (needs gterminal, topRight, sqlite, handleEvent, errors, session, gtext_parser)
    const gtext_mod = b.addModule("gtext", .{
        .root_source_file = b.path("src/gtext/g.zig"),
    });
    gtext_mod.addImport("config", config_mod);
    gtext_mod.addImport("gterminal", gterminal_mod);
    gtext_mod.addImport("topRight", topright_mod);
    gtext_mod.addImport("sqlite", sqlite_mod);
    gtext_mod.addImport("handleEvent", handleevent_mod);
    gtext_mod.addImport("errors", errors_mod);
    gtext_mod.addImport("session", session_mod);
    gtext_mod.addImport("gtext_parser", gtext_parser_mod);
    exe.root_module.addImport("gtext", gtext_mod);

    // Wire sqlite into gid module
    gid_mod.addImport("sqlite", sqlite_mod);

    // Add gnote module (open a note; the title page that creates an entry)
    const gnote_mod = b.addModule("gnote", .{
        .root_source_file = b.path("src/gnote/g.zig"),
    });
    gnote_mod.addImport("gterminal", gterminal_mod);
    gnote_mod.addImport("gstage", gstage_mod);
    gnote_mod.addImport("gtext", gtext_mod);
    gnote_mod.addImport("gid", gid_mod);
    gnote_mod.addImport("handleEvent", handleevent_mod);
    gnote_mod.addImport("session", session_mod);
    gnote_mod.addImport("topRight", topright_mod);
    gnote_mod.addImport("sqlite", sqlite_mod);
    exe.root_module.addImport("gnote", gnote_mod);

    // Add gfind module (/find: find|, results, read-only nodes, corrections)
    const gfind_mod = b.addModule("gfind", .{
        .root_source_file = b.path("src/gfind/g.zig"),
    });
    gfind_mod.addImport("config", config_mod);
    gfind_mod.addImport("gterminal", gterminal_mod);
    gfind_mod.addImport("topRight", topright_mod);
    gfind_mod.addImport("errors", errors_mod);
    gfind_mod.addImport("session", session_mod);
    gfind_mod.addImport("gmenu", gmenu_mod);
    gfind_mod.addImport("gselect", gselect_mod);
    gfind_mod.addImport("gnote", gnote_mod);
    gfind_mod.addImport("gtext", gtext_mod);
    gfind_mod.addImport("gtext_parser", gtext_parser_mod);
    gfind_mod.addImport("gid", gid_mod);
    gfind_mod.addImport("sqlite", sqlite_mod);
    gfind_mod.addImport("flow", flow_mod);
    exe.root_module.addImport("gfind", gfind_mod);

    // Add cli module (argv dispatcher, help text, version constant)
    const cli_mod = b.addModule("cli", .{
        .root_source_file = b.path("src/cli/dispatch.zig"),
    });
    cli_mod.addImport("config", config_mod);
    cli_mod.addImport("flow", flow_mod);
    cli_mod.addImport("sqlite", sqlite_mod);
    cli_mod.addImport("vectors", vectors_mod);
    cli_mod.addImport("gtext_parser", gtext_parser_mod);
    cli_mod.addImport("prompt", prompt_mod);
    cli_mod.addImport("report", report_mod);
    exe.root_module.addImport("cli", cli_mod);

    b.installArtifact(exe);

    // amconfig executable (installer)
    const amconfig_exe = b.addExecutable(.{
        .name = "amconfig",
        .root_source_file = b.path("src/amconfig_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    amconfig_exe.root_module.addImport("prompt", prompt_mod);
    amconfig_exe.root_module.addImport("report", report_mod);
    b.installArtifact(amconfig_exe);
    b.installFile("assets/config/am.default.json", "bin/am.default.json");

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the am application");
    run_step.dependOn(&run_cmd.step);

    // Tests for main
    const main_tests = b.addTest(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    main_tests.root_module.addImport("gterminal", gterminal_mod);
    main_tests.root_module.addImport("gid", gid_mod);
    main_tests.root_module.addImport("getLocation", getlocation_mod);
    main_tests.root_module.addImport("gstage", gstage_mod);
    main_tests.root_module.addImport("gselect", gselect_mod);
    main_tests.root_module.addImport("gnote", gnote_mod);
    main_tests.root_module.addImport("gfind", gfind_mod);
    main_tests.root_module.addImport("topRight", topright_mod);
    main_tests.root_module.addImport("gtext", gtext_mod);
    main_tests.root_module.addImport("sqlite", sqlite_mod);
    main_tests.root_module.addImport("handleEvent", handleevent_mod);
    main_tests.root_module.addImport("session", session_mod);
    main_tests.root_module.addImport("trace", trace_mod);
    main_tests.root_module.addImport("snapshot", snapshot_mod);
    main_tests.root_module.addImport("cli", cli_mod);
    main_tests.root_module.addImport("config", config_mod);
    main_tests.root_module.addImport("flow", flow_mod);
    main_tests.root_module.addImport("report", report_mod);
    main_tests.linkLibCpp();

    // Tests for cli/dispatch.zig
    const cli_tests = b.addTest(.{
        .root_source_file = b.path("src/cli/dispatch.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_tests.root_module.addImport("sqlite", sqlite_mod);
    cli_tests.root_module.addImport("vectors", vectors_mod);
    cli_tests.root_module.addImport("gtext_parser", gtext_parser_mod);
    cli_tests.root_module.addImport("config", config_mod);
    cli_tests.root_module.addImport("flow", flow_mod);
    cli_tests.root_module.addImport("prompt", prompt_mod);
    cli_tests.root_module.addImport("report", report_mod);
    cli_tests.linkLibCpp();

    // Tests for the vector store (in-memory SQLite; no files, config or models).
    const vectors_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/vectors/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    vectors_tests.root_module.addIncludePath(upa_sqlite_dir);
    vectors_tests.root_module.linkLibrary(sqlite3_lib);
    vectors_tests.linkLibC();
    const run_vectors_tests = b.addRunArtifact(vectors_tests);
    const vectors_test_step = b.step("test-vectors", "Run vector store tests (in-memory, no model weights)");
    vectors_test_step.dependOn(&run_vectors_tests.step);

    // Tests for the encoder's Unicode handling and tokenizer (no model weights).
    const encoder_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/encoder/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    encoder_tests.root_module.addIncludePath(encoder_include_dir);
    encoder_tests.root_module.linkLibrary(encoder_lib);
    encoder_tests.linkLibC();
    encoder_tests.linkLibCpp();
    const run_encoder_tests = b.addRunArtifact(encoder_tests);
    const encoder_test_step = b.step("test-encoder", "Run encoder tokenizer and Unicode tests (no model weights)");
    encoder_test_step.dependOn(&run_encoder_tests.step);

    // Tests that run the two real model packages; skipped without -Dmodels-dir.
    const models_dir = b.option(
        []const u8,
        "models-dir",
        "Folder holding the embedder/ and reranker/ packages, for test-encoder-models",
    ) orelse "";
    const encoder_test_options = b.addOptions();
    encoder_test_options.addOption([]const u8, "models_dir", models_dir);
    const encoder_model_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/encoder/model_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    encoder_model_tests.root_module.addImport("encoder", encoder_mod);
    encoder_model_tests.root_module.addOptions("encoder_test_options", encoder_test_options);
    encoder_model_tests.linkLibC();
    encoder_model_tests.linkLibCpp();
    const encoder_model_test_step = b.step("test-encoder-models", "Run the real embedder and reranker packages (needs -Dmodels-dir)");
    encoder_model_test_step.dependOn(&b.addRunArtifact(encoder_model_tests).step);

    // Converter: publisher files -> model package. Built and run on demand
    // (`zig build model-convert -- --kind ... --in ... --out ...`); not installed.
    const convert_exe = b.addExecutable(.{
        .name = "am-encoder-convert",
        .target = target,
        .optimize = optimize,
    });
    convert_exe.addCSourceFile(.{
        .file = b.path("model-dev/conversion/am_encoder_convert_main.c"),
        .flags = &.{"-std=c11"},
    });
    convert_exe.addIncludePath(encoder_include_dir);
    convert_exe.linkLibrary(encoder_lib);
    convert_exe.linkLibC();
    convert_exe.linkLibCpp();
    const run_convert = b.addRunArtifact(convert_exe);
    if (b.args) |args| run_convert.addArgs(args);
    const convert_step = b.step("model-convert", "Build a model package from a publisher's files");
    convert_step.dependOn(&run_convert.step);

    // Regenerates the tokenizer's Unicode tables from the Unicode data files
    // into zig-out/gen/; the result is copied by hand to src/upa/encoder/native.
    const unicode_gen = b.addExecutable(.{
        .name = "gen-unicode-tables",
        .root_source_file = b.path("model-dev/unicode/gen_unicode_tables.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    const run_unicode_gen = b.addRunArtifact(unicode_gen);
    run_unicode_gen.addFileArg(b.path("model-dev/unicode/ucd-16.0.0/UnicodeData.txt"));
    run_unicode_gen.addFileArg(b.path("model-dev/unicode/ucd-16.0.0/CompositionExclusions.txt"));
    const unicode_tables = run_unicode_gen.addOutputFileArg("enc_unicode_tables.h");
    const unicode_tables_step = b.step("unicode-tables", "Regenerate the encoder's Unicode tables into zig-out/gen");
    unicode_tables_step.dependOn(&b.addInstallFile(unicode_tables, "gen/enc_unicode_tables.h").step);

    // Tests for the projects-table migration and restore (in-memory SQLite).
    // A separate root because sqlite/g.zig sits in the sqlite <-> handleEvent
    // module cycle and cannot be a test root itself.
    const projects_schema_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/sqlite/projects_schema.zig"),
        .target = target,
        .optimize = optimize,
    });
    projects_schema_tests.root_module.addIncludePath(upa_sqlite_dir);
    projects_schema_tests.root_module.linkLibrary(sqlite3_lib);
    projects_schema_tests.root_module.addImport("config", config_mod);
    projects_schema_tests.linkLibC();
    const run_projects_schema_tests = b.addRunArtifact(projects_schema_tests);

    // Projects and entries most recently modified first (in-memory SQLite).
    const sqlite_recent_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/sqlite/recent.zig"),
        .target = target,
        .optimize = optimize,
    });
    sqlite_recent_tests.root_module.addIncludePath(upa_sqlite_dir);
    sqlite_recent_tests.root_module.linkLibrary(sqlite3_lib);
    sqlite_recent_tests.root_module.addImport("config", config_mod);
    sqlite_recent_tests.linkLibC();
    const run_sqlite_recent_tests = b.addRunArtifact(sqlite_recent_tests);

    // Renaming projects and entries, moving entries (in-memory SQLite).
    const sqlite_edit_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/sqlite/edit.zig"),
        .target = target,
        .optimize = optimize,
    });
    sqlite_edit_tests.root_module.addIncludePath(upa_sqlite_dir);
    sqlite_edit_tests.root_module.linkLibrary(sqlite3_lib);
    sqlite_edit_tests.root_module.addImport("config", config_mod);
    sqlite_edit_tests.linkLibC();
    const run_sqlite_edit_tests = b.addRunArtifact(sqlite_edit_tests);

    // The find log: finds, their results and node copies, corrections (in-memory SQLite).
    const sqlite_finds_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/sqlite/finds.zig"),
        .target = target,
        .optimize = optimize,
    });
    sqlite_finds_tests.root_module.addIncludePath(upa_sqlite_dir);
    sqlite_finds_tests.root_module.linkLibrary(sqlite3_lib);
    sqlite_finds_tests.root_module.addImport("config", config_mod);
    sqlite_finds_tests.linkLibC();
    const run_sqlite_finds_tests = b.addRunArtifact(sqlite_finds_tests);

    // The embed log: embed runs, their projects and topics (in-memory SQLite).
    const sqlite_embeds_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/sqlite/embeds.zig"),
        .target = target,
        .optimize = optimize,
    });
    sqlite_embeds_tests.root_module.addIncludePath(upa_sqlite_dir);
    sqlite_embeds_tests.root_module.linkLibrary(sqlite3_lib);
    sqlite_embeds_tests.root_module.addImport("config", config_mod);
    sqlite_embeds_tests.linkLibC();
    const run_sqlite_embeds_tests = b.addRunArtifact(sqlite_embeds_tests);

    // gmenu: highlight, scrolling and text field; fitting a line to the width.
    const gmenu_state_tests = b.addTest(.{
        .root_source_file = b.path("src/gmenu/state.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gmenu_state_tests = b.addRunArtifact(gmenu_state_tests);
    const gmenu_text_tests = b.addTest(.{
        .root_source_file = b.path("src/gmenu/text.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gmenu_text_tests = b.addRunArtifact(gmenu_text_tests);

    // gselect: the lines both menus show.
    const gselect_lines_tests = b.addTest(.{
        .root_source_file = b.path("src/gselect/lines.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gselect_lines_tests = b.addRunArtifact(gselect_lines_tests);
    const gselect_commands_tests = b.addTest(.{
        .root_source_file = b.path("src/gselect/commands.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gselect_commands_tests = b.addRunArtifact(gselect_commands_tests);

    // gfind: its lines, its commands, the correct list (pure), and the node
    // at the cursor (the texts and fingerprints `am flow find` uses).
    const gfind_lines_tests = b.addTest(.{
        .root_source_file = b.path("src/gfind/lines.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gfind_lines_tests = b.addRunArtifact(gfind_lines_tests);
    const gfind_commands_tests = b.addTest(.{
        .root_source_file = b.path("src/gfind/commands.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gfind_commands_tests = b.addRunArtifact(gfind_commands_tests);
    const gfind_corrections_tests = b.addTest(.{
        .root_source_file = b.path("src/gfind/corrections.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gfind_corrections_tests = b.addRunArtifact(gfind_corrections_tests);
    const gfind_capture_tests = b.addTest(.{
        .root_source_file = b.path("src/gfind/capture.zig"),
        .target = target,
        .optimize = optimize,
    });
    gfind_capture_tests.root_module.addImport("gtext_parser", gtext_parser_mod);
    gfind_capture_tests.root_module.addImport("flow", flow_mod);
    gfind_capture_tests.linkLibC();
    gfind_capture_tests.linkLibCpp();
    const run_gfind_capture_tests = b.addRunArtifact(gfind_capture_tests);

    // Tests for gid module
    const gid_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/gid/g.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Tests for gstage types (self-contained)
    // Note: gstage/g.zig is tested transitively through main.zig
    const gstage_types_tests = b.addTest(.{
        .root_source_file = b.path("src/gstage/types.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Tests for shared gterminal module
    const gterminal_keys_tests = b.addTest(.{
        .root_source_file = b.path("src/gterminal/keys.zig"),
        .target = target,
        .optimize = optimize,
    });

    const gterminal_screen_tests = b.addTest(.{
        .root_source_file = b.path("src/gterminal/screen.zig"),
        .target = target,
        .optimize = optimize,
    });

    const gterminal_rawmode_tests = b.addTest(.{
        .root_source_file = b.path("src/gterminal/raw_mode.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Tests for topRight module
    const topright_chars_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/topRight/utils/chars.zig"),
        .target = target,
        .optimize = optimize,
    });

    const topright_types_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/topRight/types.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Visual line layout (wrapping, cursor columns, indentation from the right
    // edge, folding) and the undo history.
    const topright_lines_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/topRight/layout_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    topright_lines_tests.root_module.addImport("config", config_mod);
    const run_topright_lines_tests = b.addRunArtifact(topright_lines_tests);

    // gtext parser + structure rules (standalone module, no TUI dependencies).
    const gtext_parser_tests = b.addTest(.{
        .root_source_file = b.path("src/gtext/parser/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_gtext_parser_tests = b.addRunArtifact(gtext_parser_tests);

    // gtext 5-minute auto-fix timers.
    const gtext_autofix_tests = b.addTest(.{
        .root_source_file = b.path("src/gtext/autofix.zig"),
        .target = target,
        .optimize = optimize,
    });
    gtext_autofix_tests.root_module.addImport("gtext_parser", gtext_parser_mod);
    const run_gtext_autofix_tests = b.addRunArtifact(gtext_autofix_tests);

    // gtext folding and scope (collapsed, truncated, scope root).
    const gtext_folds_tests = b.addTest(.{
        .root_source_file = b.path("src/gtext/folds.zig"),
        .target = target,
        .optimize = optimize,
    });
    gtext_folds_tests.root_module.addImport("gtext_parser", gtext_parser_mod);
    const run_gtext_folds_tests = b.addRunArtifact(gtext_folds_tests);

    // Tests for handleEvent are covered transitively through main_tests
    // (handleEvent/time/state.zig tests run when handleEvent module is used)

    const config_tests = b.addTest(.{
        .root_source_file = b.path("src/config/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_config_tests = b.addRunArtifact(config_tests);
    const config_test_step = b.step("test-config", "Run application configuration tests");
    config_test_step.dependOn(&run_config_tests.step);
    const flow_tests = b.addTest(.{
        .root_source_file = b.path("src/flow/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    flow_tests.root_module.addImport("encoder", encoder_mod);
    flow_tests.root_module.addImport("gtext_parser", gtext_parser_mod);
    flow_tests.root_module.addImport("prompt", prompt_mod);
    flow_tests.root_module.addImport("report", report_mod);
    flow_tests.linkLibC();
    flow_tests.linkLibCpp();
    const run_flow_tests = b.addRunArtifact(flow_tests);
    const flow_test_step = b.step("test-flow", "Run the embed and find tests (fixtures; no model weights)");
    flow_test_step.dependOn(&run_flow_tests.step);

    const prompt_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/prompt/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_prompt_tests = b.addRunArtifact(prompt_tests);
    const report_tests = b.addTest(.{
        .root_source_file = b.path("src/upa/report/g.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_report_tests = b.addRunArtifact(report_tests);

    // The encoder's JSON reader and SHA-256, checked from C (no model weights).
    const native_json_tests = b.addExecutable(.{
        .name = "am-encoder-json-test",
        .target = target,
        .optimize = optimize,
    });
    native_json_tests.addIncludePath(encoder_include_dir);
    native_json_tests.addCSourceFiles(.{
        .root = encoder_include_dir,
        .files = &.{ "json_test.c", "json.c", "enc_util.c" },
        .flags = &.{ "-std=c11", "-D_POSIX_C_SOURCE=200809L" },
    });
    native_json_tests.linkLibC();
    const run_native_json_tests = b.addRunArtifact(native_json_tests);
    const native_json_step = b.step("test-native-json", "Run the encoder's JSON reader and hash checks (no model weights)");
    native_json_step.dependOn(&run_native_json_tests.step);

    const run_main_tests = b.addRunArtifact(main_tests);
    const run_gid_tests = b.addRunArtifact(gid_tests);
    const run_gstage_types_tests = b.addRunArtifact(gstage_types_tests);
    const run_gterminal_keys_tests = b.addRunArtifact(gterminal_keys_tests);
    const run_gterminal_screen_tests = b.addRunArtifact(gterminal_screen_tests);
    const run_gterminal_rawmode_tests = b.addRunArtifact(gterminal_rawmode_tests);
    const run_topright_chars_tests = b.addRunArtifact(topright_chars_tests);
    const run_topright_types_tests = b.addRunArtifact(topright_types_tests);
    const run_cli_tests = b.addRunArtifact(cli_tests);

    // amconfig: pinned sql.js digest, viewer CSP/marker, and the page writer.
    const amconfig_tests = b.addTest(.{
        .root_source_file = b.path("src/amconfig_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    amconfig_tests.root_module.addImport("prompt", prompt_mod);
    amconfig_tests.root_module.addImport("report", report_mod);
    const run_amconfig_tests = b.addRunArtifact(amconfig_tests);
    const viewer_test_step = b.step("test-viewer", "Check the embedded viewer page and its pinned sql.js");
    viewer_test_step.dependOn(&run_amconfig_tests.step);
    
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_config_tests.step);
    test_step.dependOn(&run_flow_tests.step);
    test_step.dependOn(&run_prompt_tests.step);
    test_step.dependOn(&run_report_tests.step);
    test_step.dependOn(&run_main_tests.step);
    test_step.dependOn(&run_gid_tests.step);
    test_step.dependOn(&run_gstage_types_tests.step);
    test_step.dependOn(&run_gterminal_keys_tests.step);
    test_step.dependOn(&run_gterminal_screen_tests.step);
    test_step.dependOn(&run_gterminal_rawmode_tests.step);
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_projects_schema_tests.step);
    test_step.dependOn(&run_sqlite_recent_tests.step);
    test_step.dependOn(&run_sqlite_edit_tests.step);
    test_step.dependOn(&run_sqlite_finds_tests.step);
    test_step.dependOn(&run_sqlite_embeds_tests.step);
    test_step.dependOn(&run_gselect_commands_tests.step);
    test_step.dependOn(&run_gfind_lines_tests.step);
    test_step.dependOn(&run_gfind_commands_tests.step);
    test_step.dependOn(&run_gfind_corrections_tests.step);
    test_step.dependOn(&run_gfind_capture_tests.step);
    test_step.dependOn(&run_gmenu_state_tests.step);
    test_step.dependOn(&run_gmenu_text_tests.step);
    test_step.dependOn(&run_gselect_lines_tests.step);
    test_step.dependOn(&run_vectors_tests.step);
    test_step.dependOn(&run_encoder_tests.step);
    test_step.dependOn(&run_native_json_tests.step);
    test_step.dependOn(&run_topright_chars_tests.step);
    test_step.dependOn(&run_topright_types_tests.step);
    test_step.dependOn(&run_topright_lines_tests.step);
    test_step.dependOn(&run_gtext_parser_tests.step);
    test_step.dependOn(&run_gtext_autofix_tests.step);
    test_step.dependOn(&run_gtext_folds_tests.step);
    test_step.dependOn(&run_amconfig_tests.step);
}
