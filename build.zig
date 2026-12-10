const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Single source of truth for the version: build.zig.zon. `src/version.zig`
    // re-exports `build_options.version`, so every consumer sees the ZON value.
    const zon = @import("build.zig.zon");
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", zon.version);
    const build_options_module = build_options.createModule();

    const mcp_dep = b.dependency("mcp", .{});
    const cli_dep = b.dependency("cli", .{});

    // mounts, and cli modules. Declared as a named module so test modules can
    // forbidden when the file is outside the test module's root directory).

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_module.addImport("mcp", mcp_dep.module("mcp"));
    exe_module.addImport("cli", cli_dep.module("cli"));
    exe_module.addImport("build_options", build_options_module);

    const trealla = buildTrealla(b, target, optimize);

    const exe = b.addExecutable(.{
        .name = "zpm",
        .root_module = exe_module,
    });
    linkFfi(exe, trealla);
    b.installArtifact(exe);

    const run_exe = b.addRunArtifact(exe);
    const run_step = b.step("run", "Run the MCP server");
    run_step.dependOn(&run_exe.step);

    const test_step = b.step("test", "Run unit tests");

    // Executable tests (reuses exe_module)
    const exe_unit_tests = b.addTest(.{
        .root_module = exe_module,
    });
    linkFfi(exe_unit_tests, trealla);
    // Trealla FFI writes to stdout on init, corrupting the zig_test
    // IPC protocol (--listen=-). Create Run step manually to skip IPC.
    const run_exe_unit_tests = std.Build.Step.Run.create(b, "run main tests");
    run_exe_unit_tests.addArtifactArg(exe_unit_tests);
    run_exe_unit_tests.stdio = .inherit;
    test_step.dependOn(&run_exe_unit_tests.step);

    // Engine tests
    const engine_test_module = b.createModule(.{
        .root_source_file = b.path("src/prolog/engine.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_module.addImport("prolog/engine.zig", engine_test_module);
    exe_module.addImport("../prolog/engine.zig", engine_test_module);
    const engine_unit_tests = b.addTest(.{
        .root_module = engine_test_module,
    });
    linkFfi(engine_unit_tests, trealla);
    const run_engine_unit_tests = b.addRunArtifact(engine_unit_tests);
    test_step.dependOn(&run_engine_unit_tests.step);

    // Capture tests (port of ffi/trealla-wrapper.c stdout redirection logic).
    const capture_test_module = b.createModule(.{
        .root_source_file = b.path("src/prolog/capture.zig"),
        .target = target,
        .optimize = optimize,
    });
    const capture_unit_tests = b.addTest(.{
        .root_module = capture_test_module,
    });
    // capture.zig does not need the Trealla static lib but keeping linkFfi is
    // harmless and avoids a separate link config.
    linkFfi(capture_unit_tests, trealla);
    // Capture tests temporarily redirect stdout, which would clobber the zig
    // test IPC channel. Run them inheriting stdio like the exe tests do.
    const run_capture_unit_tests = std.Build.Step.Run.create(b, "run capture tests");
    run_capture_unit_tests.addArtifactArg(capture_unit_tests);
    run_capture_unit_tests.stdio = .inherit;
    test_step.dependOn(&run_capture_unit_tests.step);

    // wal persistence module (F010) — declared early for tool test dependencies
    const wal_test_module = b.createModule(.{
        .root_source_file = b.path("src/persistence/wal.zig"),
        .target = target,
        .optimize = optimize,
    });
    wal_test_module.addImport("../prolog/engine.zig", engine_test_module);
    const wal_unit_tests = b.addTest(.{
        .root_module = wal_test_module,
    });
    linkFfi(wal_unit_tests, trealla);
    const run_wal_unit_tests = b.addRunArtifact(wal_unit_tests);
    test_step.dependOn(&run_wal_unit_tests.step);

    // term_utils shared module (used by tools and persistence)
    const term_utils_module = b.createModule(.{
        .root_source_file = b.path("src/tools/term_utils.zig"),
        .target = target,
        .optimize = optimize,
    });
    term_utils_module.addImport("../prolog/engine.zig", engine_test_module);
    const term_utils_exe_module = b.createModule(.{
        .root_source_file = b.path("src/tools/term_utils.zig"),
        .target = target,
        .optimize = optimize,
    });
    term_utils_exe_module.addImport("../prolog/engine.zig", engine_test_module);
    exe_module.addImport("term_utils", term_utils_exe_module);

    // tool_validation shared module: rejects Prolog-injection payloads in
    // atom-name / glob-pattern MCP arguments before they're interpolated
    // into goal strings.
    const validation_module = b.createModule(.{
        .root_source_file = b.path("src/tools/validation.zig"),
        .target = target,
        .optimize = optimize,
    });
    const validation_exe_module = b.createModule(.{
        .root_source_file = b.path("src/tools/validation.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_module.addImport("tool_validation", validation_exe_module);
    exe_module.addImport("../tools/validation.zig", validation_exe_module);
    const validation_unit_tests = b.addTest(.{
        .root_module = validation_module,
    });
    const run_validation_unit_tests = b.addRunArtifact(validation_unit_tests);
    test_step.dependOn(&run_validation_unit_tests.step);

    // tool_clause_utils shared module: isBuiltin filter + buildClauseQuery
    // helper shared by get_knowledge_schema, get_kb_overview, and F024.
    const clause_utils_module = b.createModule(.{
        .root_source_file = b.path("src/tools/clause_utils.zig"),
        .target = target,
        .optimize = optimize,
    });
    clause_utils_module.addImport("../prolog/engine.zig", engine_test_module);
    const clause_utils_exe_module = b.createModule(.{
        .root_source_file = b.path("src/tools/clause_utils.zig"),
        .target = target,
        .optimize = optimize,
    });
    clause_utils_exe_module.addImport("../prolog/engine.zig", engine_test_module);
    exe_module.addImport("tool_clause_utils", clause_utils_exe_module);
    const clause_utils_unit_tests = b.addTest(.{
        .root_module = clause_utils_module,
    });
    // clause_utils imports engine.zig (which uses Trealla FFI); without
    // linkFfi the linker tries the system default path and fails on
    // crt1.o:.sframe on toolchains with incomplete SFRAME relocation support.
    linkFfi(clause_utils_unit_tests, trealla);
    const run_clause_utils_unit_tests = b.addRunArtifact(clause_utils_unit_tests);
    test_step.dependOn(&run_clause_utils_unit_tests.step);

    // predicate_types shared module (F025) — RuleRef/AssumptionRef/CrossMemoryRef types
    // and bodyContainsTarget/detectCrossMemoryRefs walkers shared by F024 and F025.
    const predicate_types_module = b.createModule(.{
        .root_source_file = b.path("src/tools/predicate_types.zig"),
        .target = target,
        .optimize = optimize,
    });
    predicate_types_module.addImport("../prolog/engine.zig", engine_test_module);
    const predicate_types_exe_module = b.createModule(.{
        .root_source_file = b.path("src/tools/predicate_types.zig"),
        .target = target,
        .optimize = optimize,
    });
    predicate_types_exe_module.addImport("../prolog/engine.zig", engine_test_module);
    exe_module.addImport("tool_predicate_types", predicate_types_exe_module);
    const predicate_types_unit_tests = b.addTest(.{
        .root_module = predicate_types_module,
    });
    linkFfi(predicate_types_unit_tests, trealla);
    const run_predicate_types_unit_tests = b.addRunArtifact(predicate_types_unit_tests);
    test_step.dependOn(&run_predicate_types_unit_tests.step);

    // snapshot persistence module (F010) — declared early for tool test dependencies
    const snapshot_test_module = b.createModule(.{
        .root_source_file = b.path("src/persistence/snapshot.zig"),
        .target = target,
        .optimize = optimize,
    });
    snapshot_test_module.addImport("../prolog/engine.zig", engine_test_module);
    snapshot_test_module.addImport("term_utils", term_utils_module);
    const snapshot_unit_tests = b.addTest(.{
        .root_module = snapshot_test_module,
    });
    linkFfi(snapshot_unit_tests, trealla);
    const run_snapshot_unit_tests = b.addRunArtifact(snapshot_unit_tests);
    test_step.dependOn(&run_snapshot_unit_tests.step);

    // manager persistence module (F010) — declared early for tool test dependencies
    const manager_test_module = b.createModule(.{
        .root_source_file = b.path("src/persistence/manager.zig"),
        .target = target,
        .optimize = optimize,
    });
    manager_test_module.addImport("../prolog/engine.zig", engine_test_module);
    manager_test_module.addImport("term_utils", term_utils_module);
    manager_test_module.addImport("snapshot.zig", snapshot_test_module);
    manager_test_module.addImport("wal.zig", wal_test_module);
    const manager_unit_tests = b.addTest(.{
        .root_module = manager_test_module,
    });
    linkFfi(manager_unit_tests, trealla);
    const run_manager_unit_tests = b.addRunArtifact(manager_unit_tests);
    test_step.dependOn(&run_manager_unit_tests.step);

    // registry module tests (F021) — early for tool dependencies
    const registry_test_module = b.createModule(.{
        .root_source_file = b.path("src/memory/registry.zig"),
        .target = target,
        .optimize = optimize,
    });
    registry_test_module.addImport("../prolog/engine.zig", engine_test_module);
    registry_test_module.addImport("../persistence/manager.zig", manager_test_module);
    registry_test_module.addImport("../persistence/wal.zig", wal_test_module);
    registry_test_module.addImport("../tools/validation.zig", validation_module);
    const registry_unit_tests = b.addTest(.{
        .root_module = registry_test_module,
    });
    linkFfi(registry_unit_tests, trealla);
    const run_registry_unit_tests = b.addRunArtifact(registry_unit_tests);
    test_step.dependOn(&run_registry_unit_tests.step);

    const predicate_inventory_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/predicate_inventory.zig"),
        .target = target,
        .optimize = optimize,
    });
    predicate_inventory_test_module.addImport("mcp", mcp_dep.module("mcp"));
    predicate_inventory_test_module.addImport("../prolog/engine.zig", engine_test_module);
    predicate_inventory_test_module.addImport("../persistence/manager.zig", manager_test_module);
    predicate_inventory_test_module.addImport("../persistence/wal.zig", wal_test_module);
    predicate_inventory_test_module.addImport("../memory/registry.zig", registry_test_module);
    predicate_inventory_test_module.addImport("term_utils", term_utils_module);
    const predicate_inventory_unit_tests = b.addTest(.{
        .root_module = predicate_inventory_test_module,
    });
    linkFfi(predicate_inventory_unit_tests, trealla);
    const run_predicate_inventory_unit_tests = b.addRunArtifact(predicate_inventory_unit_tests);
    test_step.dependOn(&run_predicate_inventory_unit_tests.step);

    // manifest module tests (F022) — early for tool dependencies
    const manifest_test_module = b.createModule(.{
        .root_source_file = b.path("src/mounts/manifest.zig"),
        .target = target,
        .optimize = optimize,
    });
    manifest_test_module.addImport("../memory/registry.zig", registry_test_module);
    manifest_test_module.addImport("../tools/validation.zig", validation_module);
    const manifest_unit_tests = b.addTest(.{
        .root_module = manifest_test_module,
    });
    linkFfi(manifest_unit_tests, trealla);
    const run_manifest_unit_tests = b.addRunArtifact(manifest_unit_tests);
    test_step.dependOn(&run_manifest_unit_tests.step);

    // forget_fact tool tests (pre-registration, F007)
    const forget_fact_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/forget_fact.zig"),
        .target = target,
        .optimize = optimize,
    });
    forget_fact_test_module.addImport("mcp", mcp_dep.module("mcp"));
    forget_fact_test_module.addImport("../prolog/engine.zig", engine_test_module);
    forget_fact_test_module.addImport("../persistence/manager.zig", manager_test_module);
    forget_fact_test_module.addImport("../persistence/wal.zig", wal_test_module);
    forget_fact_test_module.addImport("../memory/registry.zig", registry_test_module);
    const forget_fact_unit_tests = b.addTest(.{
        .root_module = forget_fact_test_module,
    });
    linkFfi(forget_fact_unit_tests, trealla);
    const run_forget_fact_unit_tests = b.addRunArtifact(forget_fact_unit_tests);
    test_step.dependOn(&run_forget_fact_unit_tests.step);

    // clear_context tool tests (pre-registration, F007)
    const clear_context_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/clear_context.zig"),
        .target = target,
        .optimize = optimize,
    });
    clear_context_test_module.addImport("mcp", mcp_dep.module("mcp"));
    clear_context_test_module.addImport("../prolog/engine.zig", engine_test_module);
    clear_context_test_module.addImport("../persistence/manager.zig", manager_test_module);
    clear_context_test_module.addImport("../persistence/wal.zig", wal_test_module);
    clear_context_test_module.addImport("../memory/registry.zig", registry_test_module);
    const clear_context_unit_tests = b.addTest(.{
        .root_module = clear_context_test_module,
    });
    linkFfi(clear_context_unit_tests, trealla);
    const run_clear_context_unit_tests = b.addRunArtifact(clear_context_unit_tests);
    test_step.dependOn(&run_clear_context_unit_tests.step);

    // update_fact tool tests (pre-registration, F008)
    const update_fact_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/update_fact.zig"),
        .target = target,
        .optimize = optimize,
    });
    update_fact_test_module.addImport("mcp", mcp_dep.module("mcp"));
    update_fact_test_module.addImport("../prolog/engine.zig", engine_test_module);
    update_fact_test_module.addImport("../persistence/manager.zig", manager_test_module);
    update_fact_test_module.addImport("../persistence/wal.zig", wal_test_module);
    update_fact_test_module.addImport("../memory/registry.zig", registry_test_module);
    const update_fact_unit_tests = b.addTest(.{
        .root_module = update_fact_test_module,
    });
    linkFfi(update_fact_unit_tests, trealla);
    const run_update_fact_unit_tests = b.addRunArtifact(update_fact_unit_tests);
    test_step.dependOn(&run_update_fact_unit_tests.step);

    // upsert_fact tool tests (pre-registration, F008)
    const upsert_fact_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/upsert_fact.zig"),
        .target = target,
        .optimize = optimize,
    });
    upsert_fact_test_module.addImport("mcp", mcp_dep.module("mcp"));
    upsert_fact_test_module.addImport("../prolog/engine.zig", engine_test_module);
    upsert_fact_test_module.addImport("../persistence/manager.zig", manager_test_module);
    upsert_fact_test_module.addImport("../persistence/wal.zig", wal_test_module);
    upsert_fact_test_module.addImport("../memory/registry.zig", registry_test_module);
    const upsert_fact_unit_tests = b.addTest(.{
        .root_module = upsert_fact_test_module,
    });
    linkFfi(upsert_fact_unit_tests, trealla);
    const run_upsert_fact_unit_tests = b.addRunArtifact(upsert_fact_unit_tests);
    test_step.dependOn(&run_upsert_fact_unit_tests.step);

    // assume_fact tool tests (F009)
    const assume_fact_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/assume_fact.zig"),
        .target = target,
        .optimize = optimize,
    });
    assume_fact_test_module.addImport("mcp", mcp_dep.module("mcp"));
    assume_fact_test_module.addImport("../prolog/engine.zig", engine_test_module);
    assume_fact_test_module.addImport("../persistence/manager.zig", manager_test_module);
    assume_fact_test_module.addImport("../persistence/wal.zig", wal_test_module);
    assume_fact_test_module.addImport("../memory/registry.zig", registry_test_module);
    const assume_fact_unit_tests = b.addTest(.{
        .root_module = assume_fact_test_module,
    });
    linkFfi(assume_fact_unit_tests, trealla);
    const run_assume_fact_unit_tests = b.addRunArtifact(assume_fact_unit_tests);
    test_step.dependOn(&run_assume_fact_unit_tests.step);

    // retract_assumption tool tests (F009)
    const retract_assumption_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/retract_assumption.zig"),
        .target = target,
        .optimize = optimize,
    });
    retract_assumption_test_module.addImport("mcp", mcp_dep.module("mcp"));
    retract_assumption_test_module.addImport("../prolog/engine.zig", engine_test_module);
    retract_assumption_test_module.addImport("../persistence/manager.zig", manager_test_module);
    retract_assumption_test_module.addImport("../persistence/wal.zig", wal_test_module);
    retract_assumption_test_module.addImport("../memory/registry.zig", registry_test_module);
    const retract_assumption_unit_tests = b.addTest(.{
        .root_module = retract_assumption_test_module,
    });
    linkFfi(retract_assumption_unit_tests, trealla);
    const run_retract_assumption_unit_tests = b.addRunArtifact(retract_assumption_unit_tests);
    test_step.dependOn(&run_retract_assumption_unit_tests.step);

    // get_belief_status tool tests (F009)
    const get_belief_status_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/get_belief_status.zig"),
        .target = target,
        .optimize = optimize,
    });
    get_belief_status_test_module.addImport("mcp", mcp_dep.module("mcp"));
    get_belief_status_test_module.addImport("../prolog/engine.zig", engine_test_module);
    get_belief_status_test_module.addImport("../persistence/manager.zig", manager_test_module);
    get_belief_status_test_module.addImport("../persistence/wal.zig", wal_test_module);
    get_belief_status_test_module.addImport("../memory/registry.zig", registry_test_module);
    const get_belief_status_unit_tests = b.addTest(.{
        .root_module = get_belief_status_test_module,
    });
    linkFfi(get_belief_status_unit_tests, trealla);
    const run_get_belief_status_unit_tests = b.addRunArtifact(get_belief_status_unit_tests);
    test_step.dependOn(&run_get_belief_status_unit_tests.step);

    // get_justification tool tests (F009)
    const get_justification_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/get_justification.zig"),
        .target = target,
        .optimize = optimize,
    });
    get_justification_test_module.addImport("mcp", mcp_dep.module("mcp"));
    get_justification_test_module.addImport("../prolog/engine.zig", engine_test_module);
    get_justification_test_module.addImport("../persistence/manager.zig", manager_test_module);
    get_justification_test_module.addImport("../persistence/wal.zig", wal_test_module);
    get_justification_test_module.addImport("../memory/registry.zig", registry_test_module);
    const get_justification_unit_tests = b.addTest(.{
        .root_module = get_justification_test_module,
    });
    linkFfi(get_justification_unit_tests, trealla);
    const run_get_justification_unit_tests = b.addRunArtifact(get_justification_unit_tests);
    test_step.dependOn(&run_get_justification_unit_tests.step);

    // list_assumptions tool tests (F009)
    const list_assumptions_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/list_assumptions.zig"),
        .target = target,
        .optimize = optimize,
    });
    list_assumptions_test_module.addImport("mcp", mcp_dep.module("mcp"));
    list_assumptions_test_module.addImport("../prolog/engine.zig", engine_test_module);
    list_assumptions_test_module.addImport("../persistence/manager.zig", manager_test_module);
    list_assumptions_test_module.addImport("../persistence/wal.zig", wal_test_module);
    list_assumptions_test_module.addImport("../memory/registry.zig", registry_test_module);
    const list_assumptions_unit_tests = b.addTest(.{
        .root_module = list_assumptions_test_module,
    });
    linkFfi(list_assumptions_unit_tests, trealla);
    const run_list_assumptions_unit_tests = b.addRunArtifact(list_assumptions_unit_tests);
    test_step.dependOn(&run_list_assumptions_unit_tests.step);

    // retract_assumptions tool tests (F009)
    const retract_assumptions_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/retract_assumptions.zig"),
        .target = target,
        .optimize = optimize,
    });
    retract_assumptions_test_module.addImport("mcp", mcp_dep.module("mcp"));
    retract_assumptions_test_module.addImport("../prolog/engine.zig", engine_test_module);
    retract_assumptions_test_module.addImport("../persistence/manager.zig", manager_test_module);
    retract_assumptions_test_module.addImport("../persistence/wal.zig", wal_test_module);
    retract_assumptions_test_module.addImport("../memory/registry.zig", registry_test_module);
    const retract_assumptions_unit_tests = b.addTest(.{
        .root_module = retract_assumptions_test_module,
    });
    linkFfi(retract_assumptions_unit_tests, trealla);
    const run_retract_assumptions_unit_tests = b.addRunArtifact(retract_assumptions_unit_tests);
    test_step.dependOn(&run_retract_assumptions_unit_tests.step);

    retract_assumption_test_module.addImport("term_utils", term_utils_module);
    get_justification_test_module.addImport("term_utils", term_utils_module);
    retract_assumptions_test_module.addImport("term_utils", term_utils_module);

    retract_assumption_test_module.addImport("tool_validation", validation_module);
    retract_assumptions_test_module.addImport("tool_validation", validation_module);
    assume_fact_test_module.addImport("tool_validation", validation_module);
    get_justification_test_module.addImport("tool_validation", validation_module);

    // restore_snapshot tool tests (F010)
    const restore_snapshot_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/restore_snapshot.zig"),
        .target = target,
        .optimize = optimize,
    });
    restore_snapshot_test_module.addImport("mcp", mcp_dep.module("mcp"));
    restore_snapshot_test_module.addImport("../prolog/engine.zig", engine_test_module);
    restore_snapshot_test_module.addImport("../persistence/manager.zig", manager_test_module);
    restore_snapshot_test_module.addImport("../persistence/wal.zig", wal_test_module);
    restore_snapshot_test_module.addImport("../memory/registry.zig", registry_test_module);
    const restore_snapshot_unit_tests = b.addTest(.{
        .root_module = restore_snapshot_test_module,
    });
    linkFfi(restore_snapshot_unit_tests, trealla);
    const run_restore_snapshot_unit_tests = b.addRunArtifact(restore_snapshot_unit_tests);
    test_step.dependOn(&run_restore_snapshot_unit_tests.step);

    // save_snapshot tool tests (F010)
    const save_snapshot_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/save_snapshot.zig"),
        .target = target,
        .optimize = optimize,
    });
    save_snapshot_test_module.addImport("mcp", mcp_dep.module("mcp"));
    save_snapshot_test_module.addImport("../prolog/engine.zig", engine_test_module);
    save_snapshot_test_module.addImport("../persistence/manager.zig", manager_test_module);
    save_snapshot_test_module.addImport("../persistence/wal.zig", wal_test_module);
    save_snapshot_test_module.addImport("../memory/registry.zig", registry_test_module);
    const save_snapshot_unit_tests = b.addTest(.{
        .root_module = save_snapshot_test_module,
    });
    linkFfi(save_snapshot_unit_tests, trealla);
    const run_save_snapshot_unit_tests = b.addRunArtifact(save_snapshot_unit_tests);
    test_step.dependOn(&run_save_snapshot_unit_tests.step);

    // list_snapshots tool tests (F010)
    const list_snapshots_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/list_snapshots.zig"),
        .target = target,
        .optimize = optimize,
    });
    list_snapshots_test_module.addImport("mcp", mcp_dep.module("mcp"));
    list_snapshots_test_module.addImport("../prolog/engine.zig", engine_test_module);
    list_snapshots_test_module.addImport("../persistence/manager.zig", manager_test_module);
    list_snapshots_test_module.addImport("../persistence/wal.zig", wal_test_module);
    list_snapshots_test_module.addImport("../memory/registry.zig", registry_test_module);
    const list_snapshots_unit_tests = b.addTest(.{
        .root_module = list_snapshots_test_module,
    });
    linkFfi(list_snapshots_unit_tests, trealla);
    const run_list_snapshots_unit_tests = b.addRunArtifact(list_snapshots_unit_tests);
    test_step.dependOn(&run_list_snapshots_unit_tests.step);

    // get_persistence_status tool tests (F010)
    const get_persistence_status_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/get_persistence_status.zig"),
        .target = target,
        .optimize = optimize,
    });
    get_persistence_status_test_module.addImport("mcp", mcp_dep.module("mcp"));
    get_persistence_status_test_module.addImport("../prolog/engine.zig", engine_test_module);
    get_persistence_status_test_module.addImport("../persistence/manager.zig", manager_test_module);
    get_persistence_status_test_module.addImport("../persistence/wal.zig", wal_test_module);
    get_persistence_status_test_module.addImport("../memory/registry.zig", registry_test_module);
    const get_persistence_status_unit_tests = b.addTest(.{
        .root_module = get_persistence_status_test_module,
    });
    linkFfi(get_persistence_status_unit_tests, trealla);
    const run_get_persistence_status_unit_tests = b.addRunArtifact(get_persistence_status_unit_tests);
    test_step.dependOn(&run_get_persistence_status_unit_tests.step);

    // project module tests (F012)
    const project_test_module = b.createModule(.{
        .root_source_file = b.path("src/project.zig"),
        .target = target,
        .optimize = optimize,
    });
    project_test_module.addImport("prolog/engine.zig", engine_test_module);
    const project_unit_tests = b.addTest(.{
        .root_module = project_test_module,
    });
    linkFfi(project_unit_tests, trealla);
    const run_project_unit_tests = b.addRunArtifact(project_unit_tests);
    test_step.dependOn(&run_project_unit_tests.step);

    // cli module tests (F017) — registry tests run via exe_unit_tests (main.zig imports registry.zig)

    const output_test_module = b.createModule(.{
        .root_source_file = b.path("src/cli/output.zig"),
        .target = target,
        .optimize = optimize,
    });
    output_test_module.addImport("mcp", mcp_dep.module("mcp"));
    const output_unit_tests = b.addTest(.{ .root_module = output_test_module });
    const run_output_unit_tests = b.addRunArtifact(output_unit_tests);
    test_step.dependOn(&run_output_unit_tests.step);

    // upgrade module tests (F018)
    const version_module = b.createModule(.{
        .root_source_file = b.path("src/version.zig"),
        .target = target,
        .optimize = optimize,
    });
    version_module.addImport("build_options", build_options_module);
    const upgrade_test_module = b.createModule(.{
        .root_source_file = b.path("src/cli/upgrade.zig"),
        .target = target,
        .optimize = optimize,
    });
    upgrade_test_module.addImport("output.zig", output_test_module);
    upgrade_test_module.addImport("../version.zig", version_module);
    upgrade_test_module.addImport("cli", cli_dep.module("cli"));
    upgrade_test_module.link_libc = true;
    const upgrade_unit_tests = b.addTest(.{ .root_module = upgrade_test_module });
    const run_upgrade_unit_tests = b.addRunArtifact(upgrade_unit_tests);
    test_step.dependOn(&run_upgrade_unit_tests.step);

    // create_memory tool tests (F021)
    const create_memory_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/create_memory.zig"),
        .target = target,
        .optimize = optimize,
    });
    create_memory_test_module.addImport("mcp", mcp_dep.module("mcp"));
    create_memory_test_module.addImport("../prolog/engine.zig", engine_test_module);
    create_memory_test_module.addImport("../persistence/manager.zig", manager_test_module);
    create_memory_test_module.addImport("../persistence/wal.zig", wal_test_module);
    create_memory_test_module.addImport("../memory/registry.zig", registry_test_module);
    create_memory_test_module.addImport("tool_validation", validation_module);
    create_memory_test_module.addImport("../mounts/manifest.zig", manifest_test_module);
    const create_memory_unit_tests = b.addTest(.{
        .root_module = create_memory_test_module,
    });
    linkFfi(create_memory_unit_tests, trealla);
    const run_create_memory_unit_tests = b.addRunArtifact(create_memory_unit_tests);
    test_step.dependOn(&run_create_memory_unit_tests.step);

    // mount_memory tool tests (F021)
    const mount_memory_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/mount_memory.zig"),
        .target = target,
        .optimize = optimize,
    });
    mount_memory_test_module.addImport("mcp", mcp_dep.module("mcp"));
    mount_memory_test_module.addImport("../prolog/engine.zig", engine_test_module);
    mount_memory_test_module.addImport("../persistence/manager.zig", manager_test_module);
    mount_memory_test_module.addImport("../persistence/wal.zig", wal_test_module);
    mount_memory_test_module.addImport("../memory/registry.zig", registry_test_module);
    mount_memory_test_module.addImport("../mounts/manifest.zig", manifest_test_module);
    const mount_memory_unit_tests = b.addTest(.{
        .root_module = mount_memory_test_module,
    });
    linkFfi(mount_memory_unit_tests, trealla);
    const run_mount_memory_unit_tests = b.addRunArtifact(mount_memory_unit_tests);
    test_step.dependOn(&run_mount_memory_unit_tests.step);

    // unmount_memory tool tests (F021)
    const unmount_memory_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/unmount_memory.zig"),
        .target = target,
        .optimize = optimize,
    });
    unmount_memory_test_module.addImport("mcp", mcp_dep.module("mcp"));
    unmount_memory_test_module.addImport("../prolog/engine.zig", engine_test_module);
    unmount_memory_test_module.addImport("../persistence/manager.zig", manager_test_module);
    unmount_memory_test_module.addImport("../persistence/wal.zig", wal_test_module);
    unmount_memory_test_module.addImport("../memory/registry.zig", registry_test_module);
    unmount_memory_test_module.addImport("../mounts/manifest.zig", manifest_test_module);
    const unmount_memory_unit_tests = b.addTest(.{
        .root_module = unmount_memory_test_module,
    });
    linkFfi(unmount_memory_unit_tests, trealla);
    const run_unmount_memory_unit_tests = b.addRunArtifact(unmount_memory_unit_tests);
    test_step.dependOn(&run_unmount_memory_unit_tests.step);

    // list_memories tool tests (F021)
    const list_memories_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/list_memories.zig"),
        .target = target,
        .optimize = optimize,
    });
    list_memories_test_module.addImport("mcp", mcp_dep.module("mcp"));
    list_memories_test_module.addImport("../prolog/engine.zig", engine_test_module);
    list_memories_test_module.addImport("../persistence/manager.zig", manager_test_module);
    list_memories_test_module.addImport("../persistence/wal.zig", wal_test_module);
    list_memories_test_module.addImport("../memory/registry.zig", registry_test_module);
    const list_memories_unit_tests = b.addTest(.{
        .root_module = list_memories_test_module,
    });
    linkFfi(list_memories_unit_tests, trealla);
    const run_list_memories_unit_tests = b.addRunArtifact(list_memories_unit_tests);
    test_step.dependOn(&run_list_memories_unit_tests.step);

    // memory CLI subcommand group tests (F021)
    // Tests run via exe_unit_tests: main.zig → app.zig → memory.zig

    // get_kb_overview tool tests (F022)
    const get_kb_overview_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/get_kb_overview.zig"),
        .target = target,
        .optimize = optimize,
    });
    get_kb_overview_test_module.addImport("mcp", mcp_dep.module("mcp"));
    get_kb_overview_test_module.addImport("../prolog/engine.zig", engine_test_module);
    get_kb_overview_test_module.addImport("../persistence/manager.zig", manager_test_module);
    get_kb_overview_test_module.addImport("../persistence/wal.zig", wal_test_module);
    get_kb_overview_test_module.addImport("../memory/registry.zig", registry_test_module);
    // term_utils is not imported by get_kb_overview.zig — omitted intentionally.
    get_kb_overview_test_module.addImport("tool_validation", validation_module);
    get_kb_overview_test_module.addImport("tool_clause_utils", clause_utils_module);
    const get_kb_overview_unit_tests = b.addTest(.{
        .root_module = get_kb_overview_test_module,
    });
    linkFfi(get_kb_overview_unit_tests, trealla);
    const run_get_kb_overview_unit_tests = b.addRunArtifact(get_kb_overview_unit_tests);
    test_step.dependOn(&run_get_kb_overview_unit_tests.step);

    const kb_state_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/kb_state.zig"),
        .target = target,
        .optimize = optimize,
    });
    kb_state_test_module.addImport("../prolog/engine.zig", engine_test_module);
    kb_state_test_module.addImport("../persistence/manager.zig", manager_test_module);
    kb_state_test_module.addImport("tool_clause_utils", clause_utils_module);
    const kb_state_unit_tests = b.addTest(.{
        .root_module = kb_state_test_module,
    });
    linkFfi(kb_state_unit_tests, trealla);
    const run_kb_state_unit_tests = b.addRunArtifact(kb_state_unit_tests);
    test_step.dependOn(&run_kb_state_unit_tests.step);

    const check_kb_initialized_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/check_kb_initialized.zig"),
        .target = target,
        .optimize = optimize,
    });
    check_kb_initialized_test_module.addImport("mcp", mcp_dep.module("mcp"));
    check_kb_initialized_test_module.addImport("../prolog/engine.zig", engine_test_module);
    check_kb_initialized_test_module.addImport("../persistence/manager.zig", manager_test_module);
    check_kb_initialized_test_module.addImport("../memory/registry.zig", registry_test_module);
    check_kb_initialized_test_module.addImport("tool_clause_utils", clause_utils_module);
    const check_kb_initialized_unit_tests = b.addTest(.{
        .root_module = check_kb_initialized_test_module,
    });
    linkFfi(check_kb_initialized_unit_tests, trealla);
    const run_check_kb_initialized_unit_tests = b.addRunArtifact(check_kb_initialized_unit_tests);
    test_step.dependOn(&run_check_kb_initialized_unit_tests.step);

    // find_predicate_references tool tests (F024)
    const find_predicate_references_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/find_predicate_references.zig"),
        .target = target,
        .optimize = optimize,
    });
    find_predicate_references_test_module.addImport("mcp", mcp_dep.module("mcp"));
    find_predicate_references_test_module.addImport("../prolog/engine.zig", engine_test_module);
    find_predicate_references_test_module.addImport("../persistence/manager.zig", manager_test_module);
    find_predicate_references_test_module.addImport("../persistence/wal.zig", wal_test_module);
    find_predicate_references_test_module.addImport("../memory/registry.zig", registry_test_module);
    find_predicate_references_test_module.addImport("tool_validation", validation_module);
    find_predicate_references_test_module.addImport("tool_clause_utils", clause_utils_module);
    find_predicate_references_test_module.addImport("term_utils", term_utils_module);
    find_predicate_references_test_module.addImport("tool_predicate_types", predicate_types_module);
    const find_predicate_references_unit_tests = b.addTest(.{
        .root_module = find_predicate_references_test_module,
    });
    linkFfi(find_predicate_references_unit_tests, trealla);
    const run_find_predicate_references_unit_tests = b.addRunArtifact(find_predicate_references_unit_tests);
    test_step.dependOn(&run_find_predicate_references_unit_tests.step);

    // rename_predicate tool tests (F025)
    const rename_predicate_test_module = b.createModule(.{
        .root_source_file = b.path("src/tools/rename_predicate.zig"),
        .target = target,
        .optimize = optimize,
    });
    rename_predicate_test_module.addImport("mcp", mcp_dep.module("mcp"));
    rename_predicate_test_module.addImport("../prolog/engine.zig", engine_test_module);
    rename_predicate_test_module.addImport("../persistence/manager.zig", manager_test_module);
    rename_predicate_test_module.addImport("../persistence/wal.zig", wal_test_module);
    rename_predicate_test_module.addImport("../memory/registry.zig", registry_test_module);
    rename_predicate_test_module.addImport("tool_validation", validation_module);
    rename_predicate_test_module.addImport("tool_clause_utils", clause_utils_module);
    rename_predicate_test_module.addImport("term_utils", term_utils_module);
    rename_predicate_test_module.addImport("tool_predicate_types", predicate_types_module);
    const rename_predicate_unit_tests = b.addTest(.{
        .root_module = rename_predicate_test_module,
    });
    linkFfi(rename_predicate_unit_tests, trealla);
    const run_rename_predicate_unit_tests = b.addRunArtifact(rename_predicate_unit_tests);
    test_step.dependOn(&run_rename_predicate_unit_tests.step);

    const transaction_test_module = b.createModule(.{
        .root_source_file = b.path("src/persistence/transaction.zig"),
        .target = target,
        .optimize = optimize,
    });
    transaction_test_module.addImport("../prolog/engine.zig", engine_test_module);
    transaction_test_module.addImport("manager.zig", manager_test_module);
    transaction_test_module.addImport("wal.zig", wal_test_module);
    const transaction_unit_tests = b.addTest(.{
        .root_module = transaction_test_module,
    });
    linkFfi(transaction_unit_tests, trealla);
    const run_transaction_unit_tests = b.addRunArtifact(transaction_unit_tests);
    test_step.dependOn(&run_transaction_unit_tests.step);

    rename_predicate_test_module.addImport("../persistence/transaction.zig", transaction_test_module);
}

fn buildTrealla(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Step.Compile {
    // Trealla's C code has undefined-behavior patterns that trigger Zig
    // UBSan-on-Debug aborts when fed malformed Prolog (e.g. ")(invalid").
    // Real MCP clients can send arbitrary strings, so aborting the process
    // is worse than the original bug — we disable sanitize-c for Trealla so
    // bad input produces a recoverable error instead of a SIGABRT.
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .sanitize_c = .off,
    });
    const lib = b.addLibrary(.{
        .name = "trealla",
        .root_module = mod,
        .linkage = .static,
    });

    mod.addIncludePath(b.path("ffi/trealla/src"));
    mod.addIncludePath(b.path("ffi"));

    const library_dir = b.root.joinString(b.allocator, "ffi/trealla/library") catch |err| {
        std.debug.print("failed to resolve Trealla library path: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    const lib_path = b.fmt("-DDEFAULT_LIBRARY_PATH=\"{s}\"", .{library_dir});
    const flags: []const []const u8 = &.{
        "-DUSE_OPENSSL=0",
        "-DUSE_FFI=0",
        "-DUSE_ISOCLINE",
        "-DEMBED=1",
        "-D_GNU_SOURCE",
        lib_path,
    };

    // Build bin2c as a native build tool to embed .pl libraries as C arrays
    const bin2c_mod = b.createModule(.{
        .target = b.graph.host,
        .optimize = .fast,
    });
    const bin2c = b.addExecutable(.{
        .name = "bin2c",
        .root_module = bin2c_mod,
    });
    bin2c_mod.addCSourceFile(.{
        .file = b.path("ffi/trealla/util/bin2c.c"),
        .flags = &.{},
    });
    bin2c_mod.link_libc = true;

    // Match the embedded registry in Trealla's src/library.c. Janus and
    // the standalone main module are opt-in upstream and disabled here.
    const pl_libs = [_][]const u8{
        "abnf",
        "actors/tasks",
        "actors/threads",
        "aggregate",
        "arithmetic",
        "assoc",
        "atts",
        "builtins",
        "cairo",
        "charsio",
        "clpb",
        "clpz",
        "concurrent",
        "curl",
        "debug",
        "dif",
        "duckdb",
        "error",
        "filesex",
        "format",
        "freeze",
        "gensym",
        "glpk",
        "graphviz",
        "gsl",
        "http",
        "http/http_client",
        "http/http_dispatch",
        "http/http_open",
        "http/http_server",
        "http/thread_httpd",
        "igraph",
        "iso_ext",
        "json",
        "lambda",
        "lists",
        "llm",
        "nlopt",
        "ordsets",
        "pairs",
        "pcre",
        "pio",
        "plplot",
        "postgres",
        "prolog_format",
        "quads",
        "random",
        "raylib",
        "rbtrees",
        "reif",
        "sandbox",
        "sgml",
        "si",
        "socket",
        "sockets",
        "sqlite3",
        "syslog",
        "tables",
        "tabling",
        "tftp",
        "time",
        "tty",
        "ugraphs",
        "unicode",
        "uri",
        "url",
        "uuid",
        "when",
        "yall",
        "zmq",
    };

    const wf = b.addWriteFiles();
    for (pl_libs) |name| {
        const library_file = b.fmt("library/{s}.pl", .{name});
        const gen = b.addRunArtifact(bin2c);
        gen.addFileArg(b.path(b.fmt("ffi/trealla/{s}", .{library_file})));
        // bin2c sanitizes the relative name to match the registry's symbols.
        gen.addArg(library_file);
        const generated_c = wf.addCopyFile(gen.captureStdOut(.{}), b.fmt("{s}.c", .{library_file}));
        mod.addCSourceFile(.{
            .file = generated_c,
            .flags = &.{},
        });
    }

    mod.addCSourceFiles(.{
        .root = b.path("ffi/trealla/src"),
        .files = &.{
            "imath/imath.c",
            "imath/imrat.c",
            "isocline/src/isocline.c",
            "sre/re.c",
            "allocator.c",
            "base64.c",
            "bif_atts.c",
            "bif_bboard.c",
            "bif_control.c",
            "bif_csv.c",
            "bif_database.c",
            "bif_dcgs.c",
            "bif_ffi_none.c",
            "bif_format.c",
            "bif_functions.c",
            "bif_misc.c",
            "bif_net.c",
            "bif_os.c",
            "bif_posix.c",
            "bif_predicates.c",
            "bif_sort.c",
            "bif_sregex.c",
            "bif_streams.c",
            "bif_tabling.c",
            "bif_tasks.c",
            "bif_threads.c",
            "bif_uri.c",
            "compile.c",
            "files.c",
            "heap.c",
            "history.c",
            "library.c",
            "list.c",
            "module.c",
            "network.c",
            "parser.c",
            "port_bifs_none.c",
            "print.c",
            "prolog.c",
            "query.c",
            "skiplist.c",
            "terms.c",
            "toplevel.c",
            "unify.c",
            "utf8.c",
        },
        .flags = flags,
    });
    // Trealla's compiled_at flag uses the C compiler's build timestamp.
    mod.addCSourceFile(.{
        .file = b.path("ffi/trealla/src/version.c"),
        .flags = &.{"-Wno-date-time"},
    });

    mod.linkSystemLibrary("m", .{});
    mod.link_libc = true;

    return lib;
}

fn linkFfi(compile: *std.Build.Step.Compile, trealla: *std.Build.Step.Compile) void {
    compile.root_module.linkLibrary(trealla);
    compile.root_module.linkSystemLibrary("m", .{});
    compile.root_module.link_libc = true;
}
