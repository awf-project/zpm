const std = @import("std");
const mcp = @import("mcp");
const kb_state = @import("kb_state.zig");
const KbState = kb_state.KbState;
const context = @import("context.zig");
const engine_mod = @import("../prolog/engine.zig");
const PersistenceManager = @import("../persistence/manager.zig").PersistenceManager;

pub const DetectedArtifacts = struct {
    adrs: [][]u8,
    agent_instructions: [][]u8,
    readme: [][]u8,
    manifests: [][]u8,
    ci: [][]u8,

    pub fn deinit(self: *DetectedArtifacts, allocator: std.mem.Allocator) void {
        freePaths(self.adrs, allocator);
        freePaths(self.agent_instructions, allocator);
        freePaths(self.readme, allocator);
        freePaths(self.manifests, allocator);
        freePaths(self.ci, allocator);
    }
};

pub const Recommendation = enum {
    kb_populated_no_action,
    brownfield_init_recommended,
    greenfield_ready,
};

pub fn tool(allocator: std.mem.Allocator) !mcp.tools.Tool {
    // The builder currently does not recursively release partially built JSON
    // values on allocation failure. Build in an arena, then transfer only the
    // returned property schema to caller-owned storage.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var schema = mcp.schema.InputSchemaBuilder.init(arena_allocator);
    defer schema.deinit(arena_allocator);
    _ = try schema.addString(arena_allocator, "project_root", "Optional project root to inspect", false);
    const built = try schema.build(arena_allocator);
    const built_properties = built.object.get("properties") orelse return error.OutOfMemory;
    const built_property_map = switch (built_properties) {
        .object => |object| object,
        else => return error.OutOfMemory,
    };
    const built_project_root = switch (built_property_map.get("project_root") orelse return error.OutOfMemory) {
        .object => |object| object,
        else => return error.OutOfMemory,
    };

    var project_root_schema: std.json.ObjectMap = .empty;
    errdefer project_root_schema.deinit(allocator);
    try project_root_schema.put(allocator, "type", built_project_root.get("type").?);
    try project_root_schema.put(allocator, "description", built_project_root.get("description").?);

    var properties: std.json.ObjectMap = .empty;
    errdefer properties.deinit(allocator);
    try properties.put(allocator, "project_root", .{ .object = project_root_schema });

    return .{
        .name = "check_kb_initialized",
        .description = "Diagnose knowledge-base initialization for a project",
        .inputSchema = .{
            .properties = .{ .object = properties },
            .required = null,
        },
        .annotations = .{
            .readOnlyHint = true,
            .destructiveHint = false,
            .idempotentHint = true,
        },
        .handler = handler,
    };
}

pub fn handler(_: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return handlerWithDependencies(io, allocator, args, .{});
}

fn freePaths(paths: [][]u8, allocator: std.mem.Allocator) void {
    for (paths) |path| allocator.free(path);
    allocator.free(paths);
}

const ArtifactScanError = error{
    OutOfMemory,
    ScanFailed,
};

const ScanFault = enum {
    none,
    root_access,
    child_open,
    iteration,
    metadata,
    vanished_child,
};

const ScanControl = struct {
    fault: ScanFault = .none,
    triggered: bool = false,

    fn take(self: *ScanControl, point: ScanFault) bool {
        if (self.triggered or self.fault != point) return false;
        self.triggered = true;
        return true;
    }
};

const CollectStateFn = *const fn (
    ?*anyopaque,
    std.Io,
    std.mem.Allocator,
    *engine_mod.Engine,
    *PersistenceManager,
) kb_state.KnowledgeStateError!KbState;

const DiagnosticDependencies = struct {
    collector_context: ?*anyopaque = null,
    collect_state: CollectStateFn = collectProductionState,
    scan_control: ?*ScanControl = null,
};

const ArtifactBuilder = struct {
    adrs: std.ArrayList([]u8) = .empty,
    agent_instructions: std.ArrayList([]u8) = .empty,
    readme: std.ArrayList([]u8) = .empty,
    manifests: std.ArrayList([]u8) = .empty,
    ci: std.ArrayList([]u8) = .empty,

    fn deinit(self: *ArtifactBuilder, allocator: std.mem.Allocator) void {
        freePathList(&self.adrs, allocator);
        freePathList(&self.agent_instructions, allocator);
        freePathList(&self.readme, allocator);
        freePathList(&self.manifests, allocator);
        freePathList(&self.ci, allocator);
    }

    fn finish(self: *ArtifactBuilder, allocator: std.mem.Allocator) ArtifactScanError!DetectedArtifacts {
        sortPaths(self.adrs.items);
        sortPaths(self.agent_instructions.items);
        sortPaths(self.readme.items);
        sortPaths(self.manifests.items);
        sortPaths(self.ci.items);

        const adrs = self.adrs.toOwnedSlice(allocator) catch return error.OutOfMemory;
        errdefer freePaths(adrs, allocator);
        const agent_instructions = self.agent_instructions.toOwnedSlice(allocator) catch return error.OutOfMemory;
        errdefer freePaths(agent_instructions, allocator);
        const readme = self.readme.toOwnedSlice(allocator) catch return error.OutOfMemory;
        errdefer freePaths(readme, allocator);
        const manifests = self.manifests.toOwnedSlice(allocator) catch return error.OutOfMemory;
        errdefer freePaths(manifests, allocator);
        const ci = self.ci.toOwnedSlice(allocator) catch return error.OutOfMemory;

        return .{
            .adrs = adrs,
            .agent_instructions = agent_instructions,
            .readme = readme,
            .manifests = manifests,
            .ci = ci,
        };
    }
};

fn handlerWithDependencies(
    io: std.Io,
    allocator: std.mem.Allocator,
    args: ?std.json.Value,
    dependencies: DiagnosticDependencies,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const project_root = parseProjectRoot(args) catch return mcp.tools.ToolError.InvalidArguments;

    if (dependencies.scan_control) |control| {
        if (control.take(.root_access)) return mcp.tools.ToolError.InvalidArguments;
    }

    var root_dir = std.Io.Dir.cwd().openDir(io, project_root, .{
        .iterate = true,
    }) catch return mcp.tools.ToolError.InvalidArguments;
    defer root_dir.close(io);

    const engine = context.getEngine() orelse return mcp.tools.ToolError.ExecutionFailed;
    const persistence = context.getPersistenceManagerAs(PersistenceManager) orelse
        return mcp.tools.ToolError.ExecutionFailed;

    var state = dependencies.collect_state(
        dependencies.collector_context,
        io,
        allocator,
        engine,
        persistence,
    ) catch |err| switch (err) {
        error.OutOfMemory => return mcp.tools.ToolError.OutOfMemory,
        else => return mcp.tools.ToolError.ExecutionFailed,
    };
    defer state.deinit(allocator);

    var artifacts = detectArtifacts(
        io,
        allocator,
        root_dir,
        dependencies.scan_control,
    ) catch |err| switch (err) {
        error.OutOfMemory => return mcp.tools.ToolError.OutOfMemory,
        error.ScanFailed => return mcp.tools.ToolError.ExecutionFailed,
    };
    defer artifacts.deinit(allocator);

    const recommendation: Recommendation = if (!state.empty)
        .kb_populated_no_action
    else if (hasArtifacts(artifacts))
        .brownfield_init_recommended
    else
        .greenfield_ready;

    const json = buildDiagnosticJson(allocator, state, artifacts, recommendation) catch
        return mcp.tools.ToolError.OutOfMemory;
    defer allocator.free(json);
    return buildTextResult(allocator, json) catch return mcp.tools.ToolError.OutOfMemory;
}

fn parseProjectRoot(args: ?std.json.Value) error{InvalidArguments}![]const u8 {
    const value = args orelse return ".";
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidArguments,
    };
    const root_value = object.get("project_root") orelse return ".";
    const root = switch (root_value) {
        .string => |string| string,
        else => return error.InvalidArguments,
    };
    if (root.len == 0) return error.InvalidArguments;
    return root;
}

fn collectProductionState(
    _: ?*anyopaque,
    io: std.Io,
    allocator: std.mem.Allocator,
    engine: *engine_mod.Engine,
    persistence: *PersistenceManager,
) kb_state.KnowledgeStateError!KbState {
    return kb_state.collectKnowledgeState(
        io,
        allocator,
        engine,
        persistence,
        .embedded_then_mtime,
        .strict,
    );
}

const InjectedStateFailure = enum {
    predicate_discovery,
    assumption_query,
    snapshot_enumeration,
    snapshot_inspection,
    engine_out_of_memory,
    snapshot_out_of_memory,
};

fn collectInjectedStateFailure(
    opaque_failure: ?*anyopaque,
    _: std.Io,
    _: std.mem.Allocator,
    _: *engine_mod.Engine,
    _: *PersistenceManager,
) kb_state.KnowledgeStateError!KbState {
    const failure: *const InjectedStateFailure = @ptrCast(@alignCast(opaque_failure orelse
        return engine_mod.EngineError.QueryFailed));
    return switch (failure.*) {
        .predicate_discovery, .assumption_query => engine_mod.EngineError.QueryFailed,
        .snapshot_enumeration => kb_state.SnapshotMetadataError.SnapshotEnumerationFailed,
        .snapshot_inspection => kb_state.SnapshotMetadataError.SnapshotInspectionFailed,
        .engine_out_of_memory => engine_mod.EngineError.OutOfMemory,
        .snapshot_out_of_memory => kb_state.SnapshotMetadataError.OutOfMemory,
    };
}

fn detectArtifacts(
    io: std.Io,
    allocator: std.mem.Allocator,
    root_dir: std.Io.Dir,
    scan_control: ?*ScanControl,
) ArtifactScanError!DetectedArtifacts {
    var builder: ArtifactBuilder = .{};
    defer builder.deinit(allocator);

    try scanDirectory(io, allocator, root_dir, "", 0, &builder, scan_control);
    return builder.finish(allocator);
}

fn scanDirectory(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    prefix: []const u8,
    depth: usize,
    builder: *ArtifactBuilder,
    scan_control: ?*ScanControl,
) ArtifactScanError!void {
    var iterator = dir.iterate();
    var entries_seen: usize = 0;

    while (true) {
        if (entries_seen > 0) {
            if (scan_control) |control| {
                if (control.take(.iteration)) return error.ScanFailed;
            }
        }

        const entry = (iterator.next(io) catch return error.ScanFailed) orelse break;
        entries_seen += 1;

        const relative_path = joinRelativePath(allocator, prefix, entry.name) catch
            return error.OutOfMemory;
        defer allocator.free(relative_path);

        const metadata = try resolveEntryMetadata(io, dir, entry.name, scan_control) orelse
            continue;

        switch (metadata.kind) {
            .file => try classifyFile(allocator, relative_path, entry.name, depth, builder),
            .directory => try scanChildDirectory(
                io,
                allocator,
                dir,
                entry.name,
                relative_path,
                depth,
                builder,
                scan_control,
            ),
            else => {},
        }
    }
}

fn resolveEntryMetadata(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    scan_control: ?*ScanControl,
) ArtifactScanError!?std.Io.File.Stat {
    if (scan_control) |control| {
        if (control.take(.vanished_child)) return null;
        if (control.take(.metadata)) return error.ScanFailed;
    }

    return dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => error.ScanFailed,
    };
}

fn scanChildDirectory(
    io: std.Io,
    allocator: std.mem.Allocator,
    parent: std.Io.Dir,
    name: []const u8,
    relative_path: []const u8,
    depth: usize,
    builder: *ArtifactBuilder,
    scan_control: ?*ScanControl,
) ArtifactScanError!void {
    if (depth >= 3) return;
    if (scan_control) |control| {
        if (control.take(.child_open)) return error.ScanFailed;
    }

    var child = parent.openDir(io, name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return error.ScanFailed,
    };
    defer child.close(io);

    try scanDirectory(
        io,
        allocator,
        child,
        relative_path,
        depth + 1,
        builder,
        scan_control,
    );
}

fn classifyFile(
    allocator: std.mem.Allocator,
    relative_path: []const u8,
    name: []const u8,
    depth: usize,
    builder: *ArtifactBuilder,
) ArtifactScanError!void {
    if (isAgentInstruction(name)) {
        try appendPath(&builder.agent_instructions, allocator, relative_path);
    }

    if (depth == 0) {
        if (std.mem.startsWith(u8, name, "README")) {
            try appendPath(&builder.readme, allocator, relative_path);
        }
        if (isRootManifest(name)) {
            try appendPath(&builder.manifests, allocator, relative_path);
        }
        if (std.mem.eql(u8, name, ".gitlab-ci.yml")) {
            try appendPath(&builder.ci, allocator, relative_path);
        }
    }

    const parent = std.fs.path.dirname(relative_path) orelse "";
    if (std.mem.eql(u8, parent, "docs/ADR") and std.mem.endsWith(u8, name, ".md")) {
        try appendPath(&builder.adrs, allocator, relative_path);
    }
    if (std.mem.eql(u8, parent, ".github/workflows") and
        (std.mem.endsWith(u8, name, ".yaml") or std.mem.endsWith(u8, name, ".yml")))
    {
        try appendPath(&builder.ci, allocator, relative_path);
    }
}

fn isAgentInstruction(name: []const u8) bool {
    return std.mem.eql(u8, name, "CLAUDE.md") or
        std.mem.eql(u8, name, "AGENTS.md") or
        std.mem.eql(u8, name, "GEMINI.md");
}

fn isRootManifest(name: []const u8) bool {
    inline for (.{
        "build.zig",
        "build.zig.zon",
        "package.json",
        "Cargo.toml",
        "composer.json",
        "go.mod",
        "pyproject.toml",
    }) |manifest| {
        if (std.mem.eql(u8, name, manifest)) return true;
    }
    return false;
}

fn joinRelativePath(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    name: []const u8,
) error{OutOfMemory}![]u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

fn appendPath(
    list: *std.ArrayList([]u8),
    allocator: std.mem.Allocator,
    path: []const u8,
) ArtifactScanError!void {
    const owned = allocator.dupe(u8, path) catch return error.OutOfMemory;
    errdefer allocator.free(owned);
    list.append(allocator, owned) catch return error.OutOfMemory;
}

fn freePathList(list: *std.ArrayList([]u8), allocator: std.mem.Allocator) void {
    for (list.items) |path| allocator.free(path);
    list.deinit(allocator);
}

fn sortPaths(paths: [][]u8) void {
    std.mem.sort([]u8, paths, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
}

fn hasArtifacts(artifacts: DetectedArtifacts) bool {
    return artifacts.adrs.len > 0 or
        artifacts.agent_instructions.len > 0 or
        artifacts.readme.len > 0 or
        artifacts.manifests.len > 0 or
        artifacts.ci.len > 0;
}

fn buildDiagnosticJson(
    allocator: std.mem.Allocator,
    state: KbState,
    artifacts: DetectedArtifacts,
    recommendation: Recommendation,
) error{OutOfMemory}![]u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();

    const response = .{
        .kb_state = .{
            .empty = state.empty,
            .predicates_count = state.predicates_count,
            .facts_count = state.facts_count,
            .assumptions_count = state.assumptions_count,
            .last_snapshot = state.last_snapshot,
            .last_snapshot_at = state.last_snapshot_at,
        },
        .detected_artifacts = .{
            .adrs = artifacts.adrs,
            .agent_instructions = artifacts.agent_instructions,
            .readme = artifacts.readme,
            .manifests = artifacts.manifests,
            .ci = artifacts.ci,
        },
        .recommendation = @tagName(recommendation),
    };
    std.json.Stringify.value(response, .{}, &writer.writer) catch
        return error.OutOfMemory;

    return writer.toOwnedSlice() catch return error.OutOfMemory;
}

fn buildTextResult(
    allocator: std.mem.Allocator,
    text: []const u8,
) error{OutOfMemory}!mcp.tools.ToolResult {
    const content = allocator.alloc(mcp.types.ContentBlock, 1) catch
        return error.OutOfMemory;
    errdefer allocator.free(content);
    const owned_text = allocator.dupe(u8, text) catch return error.OutOfMemory;
    content[0] = .{ .text = .{ .text = owned_text } };
    return .{ .content = content };
}

const DiagnosticTestEnvironment = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    engine: *engine_mod.Engine,
    persistence: PersistenceManager,

    fn init(populated: bool) !DiagnosticTestEnvironment {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        errdefer std.testing.allocator.free(root);
        const engine = try engine_mod.Engine.init(.{}, std.testing.io);
        errdefer engine.deinit();
        if (populated) try engine.assertFact("project_ready(alpha)");
        const persistence = try PersistenceManager.init(
            std.testing.allocator,
            root,
            root,
            std.testing.io,
        );
        return .{
            .tmp = tmp,
            .root = root,
            .engine = engine,
            .persistence = persistence,
        };
    }

    fn activate(self: *DiagnosticTestEnvironment) void {
        context.setEngine(self.engine);
        context.setPersistenceManager(&self.persistence);
    }

    fn deinit(self: *DiagnosticTestEnvironment) void {
        context.clearPersistenceManager();
        context.clearEngine();
        self.persistence.deinit();
        self.engine.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn testRootArgs(allocator: std.mem.Allocator, root: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "project_root", .{ .string = root });
    return .{ .object = object };
}

fn testDiagnosticAtRoot(
    allocator: std.mem.Allocator,
    root: []const u8,
) !mcp.tools.ToolResult {
    var args = try testRootArgs(allocator, root);
    defer args.object.deinit(allocator);
    return handler(null, std.testing.io, allocator, args);
}

fn testDiagnosticAtRootWithDependencies(
    allocator: std.mem.Allocator,
    root: []const u8,
    dependencies: DiagnosticDependencies,
) !mcp.tools.ToolResult {
    var args = try testRootArgs(allocator, root);
    defer args.object.deinit(allocator);
    return handlerWithDependencies(std.testing.io, allocator, args, dependencies);
}

fn testParseDiagnostic(
    allocator: std.mem.Allocator,
    result: mcp.tools.ToolResult,
) !std.json.Parsed(std.json.Value) {
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqual(@as(usize, 1), result.content.len);
    return std.json.parseFromSlice(
        std.json.Value,
        allocator,
        result.content[0].text.text,
        .{},
    );
}

fn testRecommendation(
    allocator: std.mem.Allocator,
    result: mcp.tools.ToolResult,
) ![]const u8 {
    var parsed = try testParseDiagnostic(allocator, result);
    defer parsed.deinit();
    return allocator.dupe(u8, parsed.value.object.get("recommendation").?.string);
}

fn testArtifacts(value: std.json.Value) !std.json.ObjectMap {
    const object = switch (value) {
        .object => |object| object,
        else => return error.UnexpectedDiagnosticType,
    };
    return switch (object.get("detected_artifacts") orelse return error.MissingArtifacts) {
        .object => |artifacts| artifacts,
        else => error.UnexpectedArtifactsType,
    };
}

fn testArrayContains(array: std.json.Array, expected: []const u8) bool {
    for (array.items) |item| {
        if (item == .string and std.mem.eql(u8, item.string, expected)) return true;
    }
    return false;
}

fn testWriteFile(
    env: *DiagnosticTestEnvironment,
    path: []const u8,
    data: []const u8,
) !void {
    try env.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn testExpectRootError(root: []const u8, expected: mcp.tools.ToolError) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(
        expected,
        handler(null, std.testing.io, arena.allocator(), try testRootArgs(arena.allocator(), root)),
    );
}

fn testFreeTextResult(allocator: std.mem.Allocator, result: mcp.tools.ToolResult) !void {
    for (result.content) |content| switch (content) {
        .text => |text| allocator.free(text.text),
        else => return error.UnexpectedToolResultContent,
    };
    allocator.free(result.content);
}

fn testFreeToolSchema(allocator: std.mem.Allocator, built_tool: mcp.tools.Tool) !void {
    const schema = built_tool.inputSchema orelse return error.MissingSchema;
    var properties = switch (schema.properties orelse return error.MissingProperties) {
        .object => |object| object,
        else => return error.UnexpectedPropertiesType,
    };
    var iterator = properties.iterator();
    while (iterator.next()) |entry| switch (entry.value_ptr.*) {
        .object => |*object| object.deinit(allocator),
        else => return error.UnexpectedProjectRootSchema,
    };
    properties.deinit(allocator);
}

fn testExpectStateFailure(
    root: []const u8,
    injected_failure: InjectedStateFailure,
    expected: mcp.tools.ToolError,
) !void {
    var failure = injected_failure;
    try std.testing.expectError(
        expected,
        testDiagnosticAtRootWithDependencies(std.testing.allocator, root, .{
            .collector_context = &failure,
            .collect_state = collectInjectedStateFailure,
        }),
    );
}

fn testRunScannerAllocationSweep(root: []const u8) !void {
    var root_dir = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{ .iterate = true });
    defer root_dir.close(std.testing.io);

    var saw_out_of_memory = false;
    var saw_partial_collection_failure = false;
    for (0..512) |failure_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = failure_index },
        );
        const outcome = detectArtifacts(
            std.testing.io,
            failing.allocator(),
            root_dir,
            null,
        );
        if (outcome) |artifacts_value| {
            var artifacts = artifacts_value;
            artifacts.deinit(failing.allocator());
            try std.testing.expect(saw_out_of_memory);
            try std.testing.expect(saw_partial_collection_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            return;
        } else |err| {
            try std.testing.expectEqual(ArtifactScanError.OutOfMemory, err);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            saw_out_of_memory = true;
            if (failure_index >= 3) saw_partial_collection_failure = true;
        }
    }
    return error.ScannerAllocationSweepDidNotReachSuccess;
}

fn testRunKnowledgeStateAllocationSweep(env: *DiagnosticTestEnvironment) !void {
    var saw_out_of_memory = false;
    for (0..512) |failure_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = failure_index },
        );
        const outcome = collectProductionState(
            null,
            std.testing.io,
            failing.allocator(),
            env.engine,
            &env.persistence,
        );
        if (outcome) |state_value| {
            var state = state_value;
            state.deinit(failing.allocator());
            try std.testing.expect(saw_out_of_memory);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            return;
        } else |err| {
            try std.testing.expectEqual(kb_state.KnowledgeStateError.OutOfMemory, err);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            saw_out_of_memory = true;
        }
    }
    return error.KnowledgeStateAllocationSweepDidNotReachSuccess;
}

fn testRunSerializationAllocationSweep() !void {
    const state: KbState = .{
        .empty = true,
        .predicates_count = 0,
        .facts_count = 0,
        .assumptions_count = 0,
        .last_snapshot = null,
        .last_snapshot_at = null,
    };
    var no_paths = [_][]u8{};
    const artifacts: DetectedArtifacts = .{
        .adrs = no_paths[0..],
        .agent_instructions = no_paths[0..],
        .readme = no_paths[0..],
        .manifests = no_paths[0..],
        .ci = no_paths[0..],
    };

    var saw_out_of_memory = false;
    for (0..128) |failure_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = failure_index },
        );
        const allocation = failing.allocator();
        const json = buildDiagnosticJson(
            allocation,
            state,
            artifacts,
            .greenfield_ready,
        ) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            saw_out_of_memory = true;
            continue;
        };

        const outcome = buildTextResult(allocation, json);
        allocation.free(json);
        if (outcome) |result| {
            try testFreeTextResult(allocation, result);
            try std.testing.expect(saw_out_of_memory);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            return;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            saw_out_of_memory = true;
        }
    }
    return error.SerializationAllocationSweepDidNotReachSuccess;
}

test "check_kb_initialized schema exposes optional project_root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const built_tool = try tool(arena.allocator());
    try std.testing.expectEqualStrings("check_kb_initialized", built_tool.name);
    const schema = built_tool.inputSchema orelse return error.MissingSchema;
    const properties_value = schema.properties orelse return error.MissingProperties;
    const properties = switch (properties_value) {
        .object => |object| object,
        else => return error.UnexpectedPropertiesType,
    };
    try std.testing.expectEqual(@as(usize, 1), properties.count());
    const project_root = switch (properties.get("project_root") orelse return error.MissingProjectRoot) {
        .object => |object| object,
        else => return error.UnexpectedProjectRootSchema,
    };
    try std.testing.expectEqualStrings("string", project_root.get("type").?.string);
    try std.testing.expect(schema.required == null);
    try std.testing.expect(built_tool.annotations.?.readOnlyHint);
    try std.testing.expect(!built_tool.annotations.?.destructiveHint);
    try std.testing.expect(built_tool.annotations.?.idempotentHint);
}

test "initialization diagnostic recommends brownfield initialization for empty knowledge with artifacts" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testWriteFile(&env, "build.zig", "");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const recommendation = try testRecommendation(
        arena.allocator(),
        try testDiagnosticAtRoot(arena.allocator(), env.root),
    );
    try std.testing.expectEqualStrings("brownfield_init_recommended", recommendation);
}

test "initialization diagnostic recommends no action for populated knowledge" {
    var env = try DiagnosticTestEnvironment.init(true);
    defer env.deinit();
    env.activate();
    try testWriteFile(&env, "build.zig", "");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const recommendation = try testRecommendation(
        arena.allocator(),
        try testDiagnosticAtRoot(arena.allocator(), env.root),
    );
    try std.testing.expectEqualStrings("kb_populated_no_action", recommendation);
}

test "initialization diagnostic recommends greenfield readiness for empty knowledge without artifacts" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const recommendation = try testRecommendation(
        arena.allocator(),
        try testDiagnosticAtRoot(arena.allocator(), env.root),
    );
    try std.testing.expectEqualStrings("greenfield_ready", recommendation);
}

test "initialization diagnostic defaults to the current directory without arguments" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try testParseDiagnostic(
        arena.allocator(),
        try handler(null, std.testing.io, arena.allocator(), null),
    );
    defer parsed.deinit();
    const artifacts = try testArtifacts(parsed.value);
    try std.testing.expect(testArrayContains(artifacts.get("manifests").?.array, "build.zig"));
}

test "initialization diagnostic defaults to the current directory when project_root is absent" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const args = std.json.Value{ .object = .{} };
    var parsed = try testParseDiagnostic(
        arena.allocator(),
        try handler(null, std.testing.io, arena.allocator(), args),
    );
    defer parsed.deinit();
    const artifacts = try testArtifacts(parsed.value);
    try std.testing.expect(testArrayContains(artifacts.get("manifests").?.array, "build.zig"));
}

test "initialization diagnostic rejects malformed non-object arguments" {
    try std.testing.expectError(
        mcp.tools.ToolError.InvalidArguments,
        handler(null, std.testing.io, std.testing.allocator, .{ .integer = 47 }),
    );
}

test "initialization diagnostic rejects a non-string project_root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var object: std.json.ObjectMap = .{};
    try object.put(arena.allocator(), "project_root", .{ .bool = true });
    try std.testing.expectError(
        mcp.tools.ToolError.InvalidArguments,
        handler(null, std.testing.io, arena.allocator(), .{ .object = object }),
    );
}

test "initialization diagnostic rejects an empty project_root" {
    try testExpectRootError("", mcp.tools.ToolError.InvalidArguments);
}

test "initialization diagnostic rejects nonexistent and non-directory supplied project roots" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testWriteFile(&env, "regular-file", "not a directory");
    var file_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file_len = try env.tmp.dir.realPathFile(std.testing.io, "regular-file", &file_path_buf);
    try testExpectRootError(file_path_buf[0..file_len], mcp.tools.ToolError.InvalidArguments);
    const missing = try std.fs.path.join(std.testing.allocator, &.{ env.root, "missing-root" });
    defer std.testing.allocator.free(missing);
    try testExpectRootError(missing, mcp.tools.ToolError.InvalidArguments);
}

test "artifact detection categorizes manifests ci documentation and agent instructions" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try env.tmp.dir.createDir(std.testing.io, "docs", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, "docs/ADR", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, ".github", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, ".github/workflows", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, "services", .default_dir);
    try testWriteFile(&env, "docs/ADR/0001-choice.md", "private content");
    try testWriteFile(&env, "README.dev", "private content");
    try testWriteFile(&env, "build.zig.zon", "private content");
    try testWriteFile(&env, ".github/workflows/ci.yaml", "private content");
    try testWriteFile(&env, "services/AGENTS.md", "private content");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try testParseDiagnostic(
        arena.allocator(),
        try testDiagnosticAtRoot(arena.allocator(), env.root),
    );
    defer parsed.deinit();
    const artifacts = try testArtifacts(parsed.value);
    try std.testing.expect(testArrayContains(artifacts.get("adrs").?.array, "docs/ADR/0001-choice.md"));
    try std.testing.expect(testArrayContains(artifacts.get("readme").?.array, "README.dev"));
    try std.testing.expect(testArrayContains(artifacts.get("manifests").?.array, "build.zig.zon"));
    try std.testing.expect(testArrayContains(artifacts.get("ci").?.array, ".github/workflows/ci.yaml"));
    try std.testing.expect(testArrayContains(artifacts.get("agent_instructions").?.array, "services/AGENTS.md"));
}

test "artifact detection scans only the explicit project root" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try env.tmp.dir.createDir(std.testing.io, "selected", .default_dir);
    try testWriteFile(&env, "selected/Cargo.toml", "");
    try testWriteFile(&env, "README.outside", "");
    var selected_buf: [std.fs.max_path_bytes]u8 = undefined;
    const selected_len = try env.tmp.dir.realPathFile(std.testing.io, "selected", &selected_buf);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try testParseDiagnostic(
        arena.allocator(),
        try testDiagnosticAtRoot(arena.allocator(), selected_buf[0..selected_len]),
    );
    defer parsed.deinit();
    const artifacts = try testArtifacts(parsed.value);
    try std.testing.expect(testArrayContains(artifacts.get("manifests").?.array, "Cargo.toml"));
    try std.testing.expect(!testArrayContains(artifacts.get("readme").?.array, "README.outside"));
}

test "artifact detection excludes agent instructions deeper than three levels" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try env.tmp.dir.createDir(std.testing.io, "one", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, "one/two", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, "one/two/three", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, "one/two/three/four", .default_dir);
    try testWriteFile(&env, "one/two/three/AGENTS.md", "");
    try testWriteFile(&env, "one/two/three/four/CLAUDE.md", "");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try testParseDiagnostic(arena.allocator(), try testDiagnosticAtRoot(arena.allocator(), env.root));
    defer parsed.deinit();
    const instructions = (try testArtifacts(parsed.value)).get("agent_instructions").?.array;
    try std.testing.expect(testArrayContains(instructions, "one/two/three/AGENTS.md"));
    try std.testing.expect(!testArrayContains(instructions, "one/two/three/four/CLAUDE.md"));
}

test "artifact detection does not follow directory symlinks" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try env.tmp.dir.createDir(std.testing.io, "target", .default_dir);
    try testWriteFile(&env, "target/AGENTS.md", "");
    try env.tmp.dir.symLink(std.testing.io, "target", "linked", .{ .is_directory = true });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try testParseDiagnostic(arena.allocator(), try testDiagnosticAtRoot(arena.allocator(), env.root));
    defer parsed.deinit();
    const instructions = (try testArtifacts(parsed.value)).get("agent_instructions").?.array;
    try std.testing.expect(testArrayContains(instructions, "target/AGENTS.md"));
    try std.testing.expect(!testArrayContains(instructions, "linked/AGENTS.md"));
}

test "artifact detection returns deterministic project-relative paths" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testWriteFile(&env, "pyproject.toml", "");
    try testWriteFile(&env, "Cargo.toml", "");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const first = try testDiagnosticAtRoot(arena.allocator(), env.root);
    const second = try testDiagnosticAtRoot(arena.allocator(), env.root);
    try std.testing.expectEqualStrings(first.content[0].text.text, second.content[0].text.text);
    var parsed = try testParseDiagnostic(arena.allocator(), first);
    defer parsed.deinit();
    const manifests = (try testArtifacts(parsed.value)).get("manifests").?.array.items;
    try std.testing.expectEqualStrings("Cargo.toml", manifests[0].string);
    try std.testing.expectEqualStrings("pyproject.toml", manifests[1].string);
    try std.testing.expect(std.mem.indexOf(u8, first.content[0].text.text, env.root) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, manifests[0].string, '\\') == null);
}

test "artifact detection does not require artifact file read access" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testWriteFile(&env, "README.secret", "credential=must-not-be-read");
    var file = try env.tmp.dir.openFile(std.testing.io, "README.secret", .{});
    defer file.close(std.testing.io);
    try file.setPermissions(std.testing.io, std.Io.File.Permissions.fromMode(0));
    defer file.setPermissions(std.testing.io, .default_file) catch {};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try testDiagnosticAtRoot(arena.allocator(), env.root);
    var parsed = try testParseDiagnostic(arena.allocator(), result);
    defer parsed.deinit();
    const readmes = (try testArtifacts(parsed.value)).get("readme").?.array;
    try std.testing.expect(testArrayContains(readmes, "README.secret"));
    try std.testing.expect(std.mem.indexOf(u8, result.content[0].text.text, "credential") == null);
}

test "project root access errors map to invalid arguments" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    var control: ScanControl = .{ .fault = .root_access };
    try std.testing.expectError(
        mcp.tools.ToolError.InvalidArguments,
        testDiagnosticAtRootWithDependencies(std.testing.allocator, env.root, .{
            .scan_control = &control,
        }),
    );
    try std.testing.expect(control.triggered);
}

test "artifact detection distinguishes absent paths from nested scan failures" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try testDiagnosticAtRoot(arena.allocator(), env.root);
    try testWriteFile(&env, "README.partial", "unread");
    try env.tmp.dir.createDir(std.testing.io, "nested", .default_dir);

    var vanished: ScanControl = .{ .fault = .vanished_child };
    const vanished_result = try testDiagnosticAtRootWithDependencies(
        std.testing.allocator,
        env.root,
        .{ .scan_control = &vanished },
    );
    try testFreeTextResult(std.testing.allocator, vanished_result);
    try std.testing.expect(vanished.triggered);

    inline for (.{ ScanFault.child_open, ScanFault.iteration, ScanFault.metadata }) |fault| {
        var control: ScanControl = .{ .fault = fault };
        try std.testing.expectError(
            mcp.tools.ToolError.ExecutionFailed,
            testDiagnosticAtRootWithDependencies(std.testing.allocator, env.root, .{
                .scan_control = &control,
            }),
        );
        try std.testing.expect(control.triggered);
    }
}

test "initialization diagnostic fails when the engine is unavailable" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    context.setPersistenceManager(&env.persistence);
    try std.testing.expectError(
        mcp.tools.ToolError.ExecutionFailed,
        testDiagnosticAtRoot(std.testing.allocator, env.root),
    );
}

test "initialization diagnostic maps predicate discovery failure to execution failure" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testExpectStateFailure(
        env.root,
        .predicate_discovery,
        mcp.tools.ToolError.ExecutionFailed,
    );
}

test "initialization diagnostic maps assumption query failure to execution failure" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testExpectStateFailure(
        env.root,
        .assumption_query,
        mcp.tools.ToolError.ExecutionFailed,
    );
}

test "initialization diagnostic fails when persistence is unavailable" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    context.setEngine(env.engine);
    try std.testing.expectError(
        mcp.tools.ToolError.ExecutionFailed,
        testDiagnosticAtRoot(std.testing.allocator, env.root),
    );
}

test "initialization diagnostic maps snapshot enumeration failure to execution failure" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testExpectStateFailure(
        env.root,
        .snapshot_enumeration,
        mcp.tools.ToolError.ExecutionFailed,
    );
}

test "initialization diagnostic maps snapshot inspection failure to execution failure" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testExpectStateFailure(
        env.root,
        .snapshot_inspection,
        mcp.tools.ToolError.ExecutionFailed,
    );
}

test "initialization diagnostic maps out-of-range snapshot timestamp to execution failure" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testWriteFile(&env, "out-of-range.pl", "%% zpm snapshot 9223372036854775807\n");

    try std.testing.expectError(
        mcp.tools.ToolError.ExecutionFailed,
        testDiagnosticAtRoot(std.testing.allocator, env.root),
    );
}

test "initialization diagnostic leaves knowledge unchanged" {
    var env = try DiagnosticTestEnvironment.init(true);
    defer env.deinit();
    env.activate();
    try env.engine.assertFact("tms_justification(project_ready(alpha), baseline)");
    var before = try env.engine.query("findall(X,project_ready(X),Xs)");
    defer before.deinit();
    var assumptions_before = try env.engine.query("findall(N,tms_justification(_,N),Ns)");
    defer assumptions_before.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try testDiagnosticAtRoot(arena.allocator(), env.root);
    var after = try env.engine.query("findall(X,project_ready(X),Xs)");
    defer after.deinit();
    var assumptions_after = try env.engine.query("findall(N,tms_justification(_,N),Ns)");
    defer assumptions_after.deinit();
    try std.testing.expectEqual(before.solutions.len, after.solutions.len);
    try std.testing.expectEqual(assumptions_before.solutions.len, assumptions_after.solutions.len);
}

test "artifact detection bounds traversal for five hundred entries" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    var name_buf: [64]u8 = undefined;
    for (0..500) |index| {
        const name = try std.fmt.bufPrint(&name_buf, "ignored-{d:0>3}.txt", .{index});
        try testWriteFile(&env, name, "ignored");
    }
    try testWriteFile(&env, "go.mod", "");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var parsed = try testParseDiagnostic(arena.allocator(), try testDiagnosticAtRoot(arena.allocator(), env.root));
    defer parsed.deinit();
    const manifests = (try testArtifacts(parsed.value)).get("manifests").?.array;
    try std.testing.expectEqual(@as(usize, 1), manifests.items.len);
    try std.testing.expectEqualStrings("go.mod", manifests.items[0].string);
}

test "schema allocation failure returns OutOfMemory" {
    var saw_out_of_memory = false;
    for (0..64) |failure_index| {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = failure_index },
        );
        if (tool(failing.allocator())) |built_tool| {
            try testFreeToolSchema(failing.allocator(), built_tool);
            try std.testing.expect(saw_out_of_memory);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            return;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            saw_out_of_memory = true;
        }
    }
    return error.SchemaAllocationSweepDidNotReachSuccess;
}

test "artifact scanner allocation failure returns OutOfMemory" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try testWriteFile(&env, "build.zig", "");
    try testWriteFile(&env, "README.md", "");
    try testRunScannerAllocationSweep(env.root);
}

test "knowledge state ownership allocation failure returns OutOfMemory" {
    var env = try DiagnosticTestEnvironment.init(true);
    defer env.deinit();
    env.activate();
    try env.engine.assertFact("tms_justification(project_ready(alpha), baseline)");
    try testWriteFile(&env, "owned-state.pl", "%% zpm snapshot 1710000000\n");
    try testRunKnowledgeStateAllocationSweep(&env);
    try testExpectStateFailure(
        env.root,
        .engine_out_of_memory,
        mcp.tools.ToolError.OutOfMemory,
    );
    try testExpectStateFailure(
        env.root,
        .snapshot_out_of_memory,
        mcp.tools.ToolError.OutOfMemory,
    );
}

test "diagnostic serialization allocation failure returns OutOfMemory" {
    try testRunSerializationAllocationSweep();
}

test "initialization diagnostic serializes the complete response including nullable snapshots" {
    var env = try DiagnosticTestEnvironment.init(false);
    defer env.deinit();
    env.activate();
    try env.tmp.dir.createDir(std.testing.io, "docs", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, "docs/ADR", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, ".github", .default_dir);
    try env.tmp.dir.createDir(std.testing.io, ".github/workflows", .default_dir);
    try testWriteFile(&env, "docs/ADR/0047-diagnostic.md", "secret clause");
    try testWriteFile(&env, "AGENTS.md", "secret instruction");
    try testWriteFile(&env, "README.md", "secret readme");
    try testWriteFile(&env, "build.zig", "secret manifest");
    try testWriteFile(&env, ".github/workflows/ci.yml", "secret workflow");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var output_capture = engine_mod.Capture.init(std.testing.allocator);
    try output_capture.begin(true);
    errdefer output_capture.end();
    const absent_result = try testDiagnosticAtRoot(arena.allocator(), env.root);
    const captured_stdout = try output_capture.readAndReset();
    defer std.testing.allocator.free(captured_stdout);
    const captured_stderr = try output_capture.readStderr();
    defer std.testing.allocator.free(captured_stderr);
    output_capture.end();
    try std.testing.expectEqualStrings("", captured_stdout);
    try std.testing.expectEqualStrings("", captured_stderr);

    var absent = try testParseDiagnostic(arena.allocator(), absent_result);
    defer absent.deinit();
    const root = absent.value.object;
    try std.testing.expectEqual(@as(usize, 3), root.count());
    const state = root.get("kb_state").?.object;
    try std.testing.expectEqual(@as(usize, 6), state.count());
    try std.testing.expect(state.get("empty").? == .bool);
    try std.testing.expect(state.get("predicates_count").? == .integer);
    try std.testing.expect(state.get("facts_count").? == .integer);
    try std.testing.expect(state.get("assumptions_count").? == .integer);
    try std.testing.expect(state.get("last_snapshot").? == .null);
    try std.testing.expect(state.get("last_snapshot_at").? == .null);
    const artifacts = try testArtifacts(absent.value);
    try std.testing.expectEqual(@as(usize, 5), artifacts.count());
    inline for (.{ "adrs", "agent_instructions", "readme", "manifests", "ci" }) |key| {
        try std.testing.expect(artifacts.get(key).? == .array);
        try std.testing.expectEqual(@as(usize, 1), artifacts.get(key).?.array.items.len);
    }
    try std.testing.expect(root.get("recommendation").? == .string);
    try std.testing.expect(std.mem.indexOf(u8, absent_result.content[0].text.text, env.root) == null);
    try std.testing.expect(std.mem.indexOf(u8, absent_result.content[0].text.text, "secret") == null);

    try testWriteFile(&env, "fixed-snapshot.pl", "%% zpm snapshot 1710000000\n");
    const present_result = try testDiagnosticAtRoot(arena.allocator(), env.root);
    var present = try testParseDiagnostic(arena.allocator(), present_result);
    defer present.deinit();
    const present_state = present.value.object.get("kb_state").?.object;
    try std.testing.expectEqualStrings("fixed-snapshot", present_state.get("last_snapshot").?.string);
    try std.testing.expectEqualStrings("2024-03-09T16:00:00Z", present_state.get("last_snapshot_at").?.string);
}
