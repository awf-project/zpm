const std = @import("std");
const mcp = @import("mcp");
const project = @import("../project.zig");
const registry = @import("registry.zig");

const PreparedInstructionUpdate = struct {
    path: []u8,
    content: []u8,
    changed: bool,

    fn deinit(self: *PreparedInstructionUpdate, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.content);
    }
};

const PreparationOps = struct {
    exists: *const fn (std.Io, []const u8) anyerror!bool,
    read: *const fn (std.mem.Allocator, std.Io, []const u8) anyerror![]u8,
};

const CommitOps = struct {
    lookup_permissions: *const fn (std.Io, []const u8) anyerror!?std.Io.File.Permissions,
    create: *const fn (std.Io, []const u8) anyerror!std.Io.File,
    set_permissions: *const fn (std.Io.File, std.Io, std.Io.File.Permissions) anyerror!void,
    write: *const fn (std.Io.File, std.Io, []const u8) anyerror!void,
    close: *const fn (std.Io.File, std.Io) void,
    rename: *const fn (std.Io, []const u8, []const u8) anyerror!void,
    delete: *const fn (std.Io, []const u8) anyerror!void,
};

var instruction_temp_sequence = std.atomic.Value(u64).init(0);

const instruction_start_marker = "<!-- zpm:mcp:start -->";
const instruction_end_marker = "<!-- zpm:mcp:end -->";

const instruction_header = instruction_start_marker ++ "\n" ++
    "## ZPM MCP Usage\n\n" ++
    "Use ZPM's Prolog-backed memory to retain project knowledge, query relationships, and reason about dependencies.\n\n" ++
    "| Intent | ZPM MCP |\n" ++
    "| --- | --- |\n";

const SelectedInstructionPath = struct {
    path: []u8,
    exists: bool,
};

const InstructionMarkerRange = struct {
    start: usize,
    end: usize,
};

const InstructionMarker = struct {
    kind: enum { start, end },
    offset: usize,
};

fn instructionFileExists(io: std.Io, path: []const u8) anyerror!bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn readInstructionFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) anyerror![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
}

fn lookupInstructionPermissions(
    io: std.Io,
    path: []const u8,
) anyerror!?std.Io.File.Permissions {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    return (try file.stat(io)).permissions;
}

fn createInstructionSibling(io: std.Io, path: []const u8) anyerror!std.Io.File {
    return std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
}

fn setInstructionPermissions(
    file: std.Io.File,
    io: std.Io,
    permissions: std.Io.File.Permissions,
) anyerror!void {
    return file.setPermissions(io, permissions);
}

fn writeInstructionSibling(file: std.Io.File, io: std.Io, content: []const u8) anyerror!void {
    return file.writeStreamingAll(io, content);
}

fn closeInstructionSibling(file: std.Io.File, io: std.Io) void {
    file.close(io);
}

fn renameInstructionSibling(io: std.Io, old_path: []const u8, new_path: []const u8) anyerror!void {
    return std.Io.Dir.renameAbsolute(old_path, new_path, io);
}

fn deleteInstructionSibling(io: std.Io, path: []const u8) anyerror!void {
    return std.Io.Dir.cwd().deleteFile(io, path);
}

fn prepareInstructionUpdate(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    generated_block: []const u8,
    diagnostics: *std.Io.Writer,
) !PreparedInstructionUpdate {
    return prepareInstructionUpdateWithOps(allocator, io, cwd, generated_block, diagnostics, .{
        .exists = instructionFileExists,
        .read = readInstructionFile,
    });
}

fn prepareInstructionUpdateWithOps(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    generated_block: []const u8,
    diagnostics: *std.Io.Writer,
    ops: PreparationOps,
) !PreparedInstructionUpdate {
    const selected = try selectInstructionPath(allocator, io, cwd, ops.exists);
    errdefer allocator.free(selected.path);

    const original = if (selected.exists)
        try ops.read(allocator, io, selected.path)
    else
        try allocator.alloc(u8, 0);
    defer allocator.free(original);

    const marker_range = analyzeInstructionMarkers(allocator, original) catch |err| {
        if (err == error.AmbiguousInstructionMarkers) {
            writeInstructionSyncDiagnostic(
                diagnostics,
                selected.path,
                "marker validation",
                err,
            ) catch {};
        }
        return err;
    };
    const content = try assembleInstructionContent(
        allocator,
        original,
        generated_block,
        marker_range,
    );

    return .{
        .path = selected.path,
        .content = content,
        .changed = !std.mem.eql(u8, original, content),
    };
}

fn commitInstructionUpdate(
    io: std.Io,
    update: *const PreparedInstructionUpdate,
    diagnostics: *std.Io.Writer,
) !void {
    return commitInstructionUpdateWithOps(io, update, diagnostics, .{
        .lookup_permissions = lookupInstructionPermissions,
        .create = createInstructionSibling,
        .set_permissions = setInstructionPermissions,
        .write = writeInstructionSibling,
        .close = closeInstructionSibling,
        .rename = renameInstructionSibling,
        .delete = deleteInstructionSibling,
    });
}

fn commitInstructionUpdateWithOps(
    io: std.Io,
    update: *const PreparedInstructionUpdate,
    diagnostics: *std.Io.Writer,
    ops: CommitOps,
) !void {
    if (!update.changed) return;

    const permissions = ops.lookup_permissions(io, update.path) catch |err| {
        writeInstructionSyncDiagnostic(diagnostics, update.path, "destination lookup", err) catch {};
        return err;
    };
    const sequence = instruction_temp_sequence.fetchAdd(1, .monotonic);
    var sibling_buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
    const sibling_path = std.fmt.bufPrint(
        &sibling_buffer,
        "{s}.zpm-tmp-{d}",
        .{ update.path, sequence },
    ) catch return error.NameTooLong;

    const sibling = ops.create(io, sibling_path) catch |err| {
        writeInstructionSyncDiagnostic(diagnostics, update.path, "temporary-file creation", err) catch {};
        return err;
    };
    var sibling_open = true;
    var sibling_exists = true;
    errdefer {
        if (sibling_open) ops.close(sibling, io);
        if (sibling_exists) ops.delete(io, sibling_path) catch {};
    }

    if (permissions) |value| {
        ops.set_permissions(sibling, io, value) catch |err| {
            writeInstructionSyncDiagnostic(diagnostics, update.path, "permission application", err) catch {};
            return err;
        };
    }
    ops.write(sibling, io, update.content) catch |err| {
        writeInstructionSyncDiagnostic(diagnostics, update.path, "write", err) catch {};
        return err;
    };
    ops.close(sibling, io);
    sibling_open = false;
    ops.rename(io, sibling_path, update.path) catch |err| {
        writeInstructionSyncDiagnostic(diagnostics, update.path, "rename", err) catch {};
        return err;
    };
    sibling_exists = false;
}

fn selectInstructionPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    exists: *const fn (std.Io, []const u8) anyerror!bool,
) !SelectedInstructionPath {
    const agents_path = try std.fs.path.join(allocator, &.{ cwd, "AGENTS.md" });
    defer allocator.free(agents_path);
    if (try exists(io, agents_path)) {
        return .{
            .path = try allocator.dupe(u8, agents_path),
            .exists = true,
        };
    }

    const claude_path = try std.fs.path.join(allocator, &.{ cwd, "CLAUDE.md" });
    defer allocator.free(claude_path);
    if (try exists(io, claude_path)) {
        return .{
            .path = try allocator.dupe(u8, claude_path),
            .exists = true,
        };
    }

    return .{
        .path = try allocator.dupe(u8, agents_path),
        .exists = false,
    };
}

fn analyzeInstructionMarkers(
    allocator: std.mem.Allocator,
    content: []const u8,
) !?InstructionMarkerRange {
    var markers: std.ArrayList(InstructionMarker) = .empty;
    defer markers.deinit(allocator);

    var offset: usize = 0;
    while (offset < content.len) {
        const next_start = std.mem.indexOfPos(u8, content, offset, instruction_start_marker);
        const next_end = std.mem.indexOfPos(u8, content, offset, instruction_end_marker);
        if (next_start == null and next_end == null) break;

        if (next_start != null and (next_end == null or next_start.? < next_end.?)) {
            try markers.append(allocator, .{ .kind = .start, .offset = next_start.? });
            offset = next_start.? + instruction_start_marker.len;
        } else {
            try markers.append(allocator, .{ .kind = .end, .offset = next_end.? });
            offset = next_end.? + instruction_end_marker.len;
        }
    }

    if (markers.items.len == 0) return null;
    if (markers.items.len != 2 or
        markers.items[0].kind != .start or
        markers.items[1].kind != .end)
    {
        return error.AmbiguousInstructionMarkers;
    }

    return .{
        .start = markers.items[0].offset,
        .end = markers.items[1].offset + instruction_end_marker.len,
    };
}

fn assembleInstructionContent(
    allocator: std.mem.Allocator,
    original: []const u8,
    generated_block: []const u8,
    marker_range: ?InstructionMarkerRange,
) ![]u8 {
    const prefix_len = if (marker_range) |range| range.start else original.len;
    const suffix_start = if (marker_range) |range| range.end else original.len;
    const separator_len: usize = if (marker_range == null and
        original.len > 0 and
        original[original.len - 1] != '\n') 1 else 0;
    const prefix_and_separator = std.math.add(usize, prefix_len, separator_len) catch
        return error.OutOfMemory;
    const through_block = std.math.add(usize, prefix_and_separator, generated_block.len) catch
        return error.OutOfMemory;
    const content_len = std.math.add(usize, through_block, original.len - suffix_start) catch
        return error.OutOfMemory;
    const content = try allocator.alloc(u8, content_len);
    errdefer allocator.free(content);

    var destination: usize = 0;
    @memcpy(content[destination..][0..prefix_len], original[0..prefix_len]);
    destination += prefix_len;
    if (separator_len == 1) {
        content[destination] = '\n';
        destination += 1;
    }
    @memcpy(content[destination..][0..generated_block.len], generated_block);
    destination += generated_block.len;
    @memcpy(content[destination..], original[suffix_start..]);
    return content;
}

fn writeInstructionSyncDiagnostic(
    writer: *std.Io.Writer,
    path: []const u8,
    stage: []const u8,
    err: anyerror,
) std.Io.Writer.Error!void {
    try writer.print(
        "instruction synchronization failed for {s} during {s}: {s}\n",
        .{ path, stage, @errorName(err) },
    );
}

fn generateMcpGuidance(allocator: std.mem.Allocator, defs: []const registry.ToolDef) ![]u8 {
    var names = std.StringHashMap(void).init(allocator);
    defer deinitOwnedSet(allocator, &names);

    var intents = std.StringHashMap(void).init(allocator);
    defer deinitOwnedSet(allocator, &intents);

    for (defs) |def| {
        if (!try insertOwnedKey(allocator, &names, def.mcp_name)) {
            return error.DuplicateToolName;
        }
        if (!try insertOwnedKey(allocator, &intents, def.description)) {
            return error.DuplicateToolIntent;
        }

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const built = try def.build(arena.allocator());
        if (!std.mem.eql(u8, def.mcp_name, built.name)) {
            return error.ToolNameMismatch;
        }
    }

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    try output.appendSlice(allocator, instruction_header);
    for (defs) |def| {
        try output.appendSlice(allocator, "| ");
        try appendEscapedIntent(&output, allocator, def.description);
        try output.appendSlice(allocator, " | ");
        try output.appendSlice(allocator, def.mcp_name);
        try output.appendSlice(allocator, " |\n");
    }
    try output.appendSlice(allocator, instruction_end_marker);
    return output.toOwnedSlice(allocator);
}

fn insertOwnedKey(
    allocator: std.mem.Allocator,
    set: *std.StringHashMap(void),
    key: []const u8,
) !bool {
    if (set.contains(key)) return false;

    const owned_key = try allocator.dupe(u8, key);
    errdefer allocator.free(owned_key);
    try set.putNoClobber(owned_key, {});
    return true;
}

fn deinitOwnedSet(allocator: std.mem.Allocator, set: *std.StringHashMap(void)) void {
    var keys = set.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    set.deinit();
}

fn appendEscapedIntent(
    output: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    intent: []const u8,
) !void {
    var index: usize = 0;
    while (index < intent.len) : (index += 1) {
        switch (intent[index]) {
            '|' => try output.appendSlice(allocator, "\\|"),
            '\n' => try output.appendSlice(allocator, "<br>"),
            '\r' => {
                if (index + 1 < intent.len and intent[index + 1] == '\n') index += 1;
                try output.appendSlice(allocator, "<br>");
            },
            else => try output.append(allocator, intent[index]),
        }
    }
}

fn fixtureHandler(
    _: ?*anyopaque,
    _: std.Io,
    allocator: std.mem.Allocator,
    _: ?std.json.Value,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    return mcp.tools.textResult(allocator, "fixture");
}

fn buildFixtureTool(allocator: std.mem.Allocator) anyerror!mcp.tools.Tool {
    return .{
        .name = try allocator.dupe(u8, "fixture"),
        .description = "Fixture tool",
        .inputSchema = .{},
        .handler = fixtureHandler,
    };
}

fn buildOtherFixtureTool(allocator: std.mem.Allocator) anyerror!mcp.tools.Tool {
    return .{
        .name = try allocator.dupe(u8, "other"),
        .description = "Other fixture tool",
        .inputSchema = .{},
        .handler = fixtureHandler,
    };
}

fn buildInjectedFailure(allocator: std.mem.Allocator) anyerror!mcp.tools.Tool {
    const partial_name = try allocator.dupe(u8, "fixture");
    std.mem.doNotOptimizeAway(partial_name);
    return error.InjectedBuildFailure;
}

fn buildOutOfMemory(allocator: std.mem.Allocator) anyerror!mcp.tools.Tool {
    const partial_name = try allocator.dupe(u8, "fixture");
    std.mem.doNotOptimizeAway(partial_name);
    return error.OutOfMemory;
}

fn generateFixtureWithAllocationFailures(allocator: std.mem.Allocator) anyerror!void {
    const defs = [_]registry.ToolDef{.{
        .cli_name = "fixture",
        .mcp_name = "fixture",
        .description = "Fixture intent",
        .build = buildFixtureTool,
    }};
    const generated = try generateMcpGuidance(allocator, &defs);
    defer allocator.free(generated);
    try std.testing.expectEqualStrings(instruction_test_block, generated);
}

pub fn initAction() anyerror!void {
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();

    const stderr = std.Io.File.stderr();
    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = stderr.writer(threaded.io(), &stderr_buffer);
    try initActionWithWriter(threaded.io(), &stderr_writer.interface);
}

const InitActionOps = struct {
    init_project: *const fn (std.Io, []const u8) anyerror!void = project.initProject,
    commit_instruction_update: *const fn (std.Io, *const PreparedInstructionUpdate, *std.Io.Writer) anyerror!void = commitInstructionUpdate,
    on_synchronize: ?*const fn () void = null,
};

fn initActionWithWriter(io: std.Io, writer: *std.Io.Writer) anyerror!void {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NameTooLong;
    const cwd = std.mem.sliceTo(&cwd_buf, 0);
    try initActionWithOpsAndFlush(std.heap.page_allocator, io, cwd, writer, .{});
}

fn initActionWithOpsAndFlush(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    writer: *std.Io.Writer,
    ops: InitActionOps,
) anyerror!void {
    initActionWithOps(allocator, io, cwd, writer, ops) catch |err| {
        writer.flush() catch {};
        return err;
    };
    try writer.flush();
}

fn initActionWithOps(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    writer: *std.Io.Writer,
    ops: InitActionOps,
) anyerror!void {
    const created = if (ops.init_project(io, cwd))
        true
    else |err| switch (err) {
        error.AlreadyInitialized => false,
        else => return err,
    };

    if (ops.on_synchronize) |observe| observe();
    try synchronizeInstructionsWithCommit(allocator, io, cwd, writer, ops.commit_instruction_update);

    try writer.writeAll(if (created)
        "Initialized .zpm/ project directory\n"
    else
        ".zpm/ project directory already initialized\n");
}

fn synchronizeInstructionsWithCommit(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    writer: *std.Io.Writer,
    commit: *const fn (std.Io, *const PreparedInstructionUpdate, *std.Io.Writer) anyerror!void,
) anyerror!void {
    const guidance = try generateMcpGuidance(allocator, registry.all());
    defer allocator.free(guidance);
    var update = try prepareInstructionUpdate(
        allocator,
        io,
        cwd,
        guidance,
        writer,
    );
    defer update.deinit(allocator);
    try commit(io, &update, writer);
}

const InitActionProbe = struct {
    var synchronization_calls: usize = 0;

    fn reset() void {
        synchronization_calls = 0;
    }

    fn failNotWritable(_: std.Io, _: []const u8) anyerror!void {
        return project.ProjectError.NotWritable;
    }

    fn recordSynchronization() void {
        synchronization_calls += 1;
    }

    fn commitWithInjectedWriteFailure(
        io: std.Io,
        update: *const PreparedInstructionUpdate,
        diagnostics: *std.Io.Writer,
    ) anyerror!void {
        return commitInstructionUpdateWithOps(io, update, diagnostics, RecordingCommitOps.ops());
    }
};

const InitActionFlushProbe = struct {
    var flush_calls: usize = 0;

    fn reset() void {
        flush_calls = 0;
    }

    fn flush(_: *std.Io.Writer) std.Io.Writer.Error!void {
        flush_calls += 1;
        return error.WriteFailed;
    }
};

test "failed initialization leaves instruction files untouched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "private instructions must remain unchanged";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "CLAUDE.md", .data = original });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    InitActionProbe.reset();

    try std.testing.expectError(
        error.NotWritable,
        initActionWithOps(
            std.testing.allocator,
            std.testing.io,
            cwd,
            &output.writer,
            .{
                .init_project = InitActionProbe.failNotWritable,
                .on_synchronize = InitActionProbe.recordSynchronization,
            },
        ),
    );

    try std.testing.expectEqual(@as(usize, 0), InitActionProbe.synchronization_calls);
    try std.testing.expectEqualStrings("", output.written());
    try expectInstructionFile(&tmp, "CLAUDE.md", original);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(std.testing.io, "AGENTS.md", .{}),
    );
}

test "fresh initialization synchronizes selected instructions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agents_original = "private agents instructions";
    const claude_original = "private claude instructions";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = agents_original });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "CLAUDE.md", .data = claude_original });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);

    const guidance = try generateMcpGuidance(std.testing.allocator, registry.all());
    defer std.testing.allocator.free(guidance);
    const expected_agents = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}\n{s}",
        .{ agents_original, guidance },
    );
    defer std.testing.allocator.free(expected_agents);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    InitActionProbe.reset();
    try initActionWithOps(
        std.testing.allocator,
        std.testing.io,
        cwd,
        &output.writer,
        .{ .on_synchronize = InitActionProbe.recordSynchronization },
    );

    try std.testing.expectEqual(@as(usize, 1), InitActionProbe.synchronization_calls);
    var zpm_dir = try tmp.dir.openDir(std.testing.io, ".zpm", .{});
    zpm_dir.close(std.testing.io);
    try expectInstructionFile(&tmp, "AGENTS.md", expected_agents);
    try expectInstructionFile(&tmp, "CLAUDE.md", claude_original);
    try std.testing.expectEqualStrings("Initialized .zpm/ project directory\n", output.written());
}

test "already initialized project synchronizes selected instructions without changing knowledge" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/data", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".zpm/kb/private.pl", .data = "secret_fact(alpha)." });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".zpm/data/private.bin", .data = "private-data-bytes" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".zpm/mounts.json", .data = "{\"mounts\":[\"private\"]}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".zpm/extra", .data = "other-project-bytes" });
    const original_instructions = "existing instructions";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = original_instructions });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
    const guidance = try generateMcpGuidance(std.testing.allocator, registry.all());
    defer std.testing.allocator.free(guidance);
    const expected_instructions = try std.fmt.allocPrint(
        std.testing.allocator,
        "{s}\n{s}",
        .{ original_instructions, guidance },
    );
    defer std.testing.allocator.free(expected_instructions);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    InitActionProbe.reset();
    try initActionWithOps(
        std.testing.allocator,
        std.testing.io,
        cwd,
        &output.writer,
        .{ .on_synchronize = InitActionProbe.recordSynchronization },
    );

    try std.testing.expectEqual(@as(usize, 1), InitActionProbe.synchronization_calls);
    try expectInstructionFile(&tmp, "AGENTS.md", expected_instructions);
    try expectInstructionFile(&tmp, ".zpm/kb/private.pl", "secret_fact(alpha).");
    try expectInstructionFile(&tmp, ".zpm/data/private.bin", "private-data-bytes");
    try expectInstructionFile(&tmp, ".zpm/mounts.json", "{\"mounts\":[\"private\"]}");
    try expectInstructionFile(&tmp, ".zpm/extra", "other-project-bytes");
    try std.testing.expectEqualStrings(
        ".zpm/ project directory already initialized\n",
        output.written(),
    );
}

test "instruction synchronization failure reports selected path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original = "private instructions\n<!-- zpm:mcp:start -->\nbroken";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = original });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
    const selected_path = try std.fs.path.join(std.testing.allocator, &.{ cwd, "AGENTS.md" });
    defer std.testing.allocator.free(selected_path);
    const expected_diagnostic = try std.fmt.allocPrint(
        std.testing.allocator,
        "instruction synchronization failed for {s} during marker validation: AmbiguousInstructionMarkers\n",
        .{selected_path},
    );
    defer std.testing.allocator.free(expected_diagnostic);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    InitActionProbe.reset();
    try std.testing.expectError(
        error.AmbiguousInstructionMarkers,
        initActionWithOps(
            std.testing.allocator,
            std.testing.io,
            cwd,
            &output.writer,
            .{ .on_synchronize = InitActionProbe.recordSynchronization },
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), InitActionProbe.synchronization_calls);
    try std.testing.expectEqualStrings(expected_diagnostic, output.written());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.written(), "instruction synchronization failed for "));
    try std.testing.expect(std.mem.indexOf(u8, output.written(), original) == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Initialized .zpm/") == null);
    try expectInstructionFile(&tmp, "AGENTS.md", original);
    var zpm_dir = try tmp.dir.openDir(std.testing.io, ".zpm", .{});
    zpm_dir.close(std.testing.io);

    const commit_original = "private instructions";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = commit_original });
    const expected_commit_diagnostic = try std.fmt.allocPrint(
        std.testing.allocator,
        "instruction synchronization failed for {s} during write: InjectedCommitFailure\n",
        .{selected_path},
    );
    defer std.testing.allocator.free(expected_commit_diagnostic);
    var diagnostic_buffer: [std.fs.max_path_bytes + 128]u8 = undefined;
    var commit_output: std.Io.Writer = .{
        .buffer = &diagnostic_buffer,
        .vtable = &.{ .drain = std.Io.Writer.unreachableDrain, .flush = InitActionFlushProbe.flush },
    };

    InitActionProbe.reset();
    InitActionFlushProbe.reset();
    RecordingCommitOps.resetWithError(.write, error.InjectedCommitFailure);
    try std.testing.expectError(
        error.InjectedCommitFailure,
        initActionWithOpsAndFlush(
            std.testing.allocator,
            std.testing.io,
            cwd,
            &commit_output,
            .{
                .commit_instruction_update = InitActionProbe.commitWithInjectedWriteFailure,
                .on_synchronize = InitActionProbe.recordSynchronization,
            },
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), InitActionProbe.synchronization_calls);
    try std.testing.expectEqualStrings(expected_commit_diagnostic, commit_output.buffered());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, commit_output.buffered(), "instruction synchronization failed for "));
    try std.testing.expect(std.mem.indexOf(u8, commit_output.buffered(), "Initialized .zpm/") == null);
    try std.testing.expectEqual(@as(usize, 1), InitActionFlushProbe.flush_calls);
    try expectInstructionFile(&tmp, "AGENTS.md", commit_original);
}

test "instruction table matches advertised tool registry" {
    const defs = registry.all();
    const generated = try generateMcpGuidance(std.testing.allocator, defs);
    defer std.testing.allocator.free(generated);

    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, generated, "<!-- zpm:mcp:start -->"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, generated, "<!-- zpm:mcp:end -->"));

    var lines = std.mem.splitScalar(u8, generated, '\n');
    try std.testing.expectEqualStrings("<!-- zpm:mcp:start -->", lines.next().?);
    try std.testing.expectEqualStrings("## ZPM MCP Usage", lines.next().?);
    try std.testing.expectEqualStrings("", lines.next().?);
    try std.testing.expectEqualStrings("Use ZPM's Prolog-backed memory to retain project knowledge, query relationships, and reason about dependencies.", lines.next().?);
    try std.testing.expectEqualStrings("", lines.next().?);
    try std.testing.expectEqualStrings("| Intent | ZPM MCP |", lines.next().?);
    try std.testing.expectEqualStrings("| --- | --- |", lines.next().?);
    for (defs) |def| {
        const expected = try std.fmt.allocPrint(
            std.testing.allocator,
            "| {s} | {s} |",
            .{ def.description, def.mcp_name },
        );
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, lines.next().?);

        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const built = try def.build(arena.allocator());
        try std.testing.expectEqualStrings(def.mcp_name, built.name);
    }
    try std.testing.expectEqualStrings("<!-- zpm:mcp:end -->", lines.next().?);
    try std.testing.expect(lines.next() == null);

    for ([_][]const u8{ "mcp__", "Call example", "inputSchema", "Use routinely" }) |extra| {
        try std.testing.expect(std.mem.indexOf(u8, generated, extra) == null);
    }
}

test "built tool name mismatch is rejected" {
    const defs = [_]registry.ToolDef{.{
        .cli_name = "fixture",
        .mcp_name = "advertised",
        .description = "Fixture intent",
        .build = buildFixtureTool,
    }};

    try std.testing.expectError(
        error.ToolNameMismatch,
        generateMcpGuidance(std.testing.allocator, &defs),
    );
}

test "duplicate tool names are rejected" {
    const defs = [_]registry.ToolDef{
        .{
            .cli_name = "fixture-one",
            .mcp_name = "fixture",
            .description = "First intent",
            .build = buildFixtureTool,
        },
        .{
            .cli_name = "fixture-two",
            .mcp_name = "fixture",
            .description = "Second intent",
            .build = buildFixtureTool,
        },
    };

    try std.testing.expectError(
        error.DuplicateToolName,
        generateMcpGuidance(std.testing.allocator, &defs),
    );
}

test "duplicate tool intents are rejected" {
    const defs = [_]registry.ToolDef{
        .{
            .cli_name = "fixture",
            .mcp_name = "fixture",
            .description = "Repeated intent",
            .build = buildFixtureTool,
        },
        .{
            .cli_name = "other",
            .mcp_name = "other",
            .description = "Repeated intent",
            .build = buildOtherFixtureTool,
        },
    };

    try std.testing.expectError(
        error.DuplicateToolIntent,
        generateMcpGuidance(std.testing.allocator, &defs),
    );
}

test "tool builder errors propagate unchanged" {
    const defs = [_]registry.ToolDef{.{
        .cli_name = "fixture",
        .mcp_name = "fixture",
        .description = "Fixture intent",
        .build = buildInjectedFailure,
    }};

    try std.testing.expectError(
        error.InjectedBuildFailure,
        generateMcpGuidance(std.testing.allocator, &defs),
    );
}

test "instruction guidance generation propagates allocation failures" {
    const defs = [_]registry.ToolDef{.{
        .cli_name = "fixture",
        .mcp_name = "fixture",
        .description = "Fixture intent",
        .build = buildOutOfMemory,
    }};
    try std.testing.expectError(
        error.OutOfMemory,
        generateMcpGuidance(std.testing.allocator, &defs),
    );

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        generateFixtureWithAllocationFailures,
        .{},
    );
}

test "instruction table escapes pipes and line breaks deterministically" {
    const defs = [_]registry.ToolDef{.{
        .cli_name = "fixture",
        .mcp_name = "fixture",
        .description = "A|B\r\nC\nD",
        .build = buildFixtureTool,
    }};
    const generated = try generateMcpGuidance(std.testing.allocator, &defs);
    defer std.testing.allocator.free(generated);

    try std.testing.expectEqualStrings(
        instruction_header ++
            "| A\\|B<br>C<br>D | fixture |\n" ++
            "<!-- zpm:mcp:end -->",
        generated,
    );
}

const instruction_test_block =
    instruction_header ++
    "| Fixture intent | fixture |\n" ++
    "<!-- zpm:mcp:end -->";

fn injectedSelectionFailure(io: std.Io, path: []const u8) anyerror!bool {
    std.mem.doNotOptimizeAway(io);
    std.mem.doNotOptimizeAway(path);
    return error.InjectedSelectionFailure;
}

fn unreachableInstructionRead(
    _: std.mem.Allocator,
    _: std.Io,
    _: []const u8,
) anyerror![]u8 {
    return error.UnexpectedRead;
}

fn injectedInstructionReadFailure(
    _: std.mem.Allocator,
    _: std.Io,
    _: []const u8,
) anyerror![]u8 {
    return error.InjectedReadFailure;
}

fn injectedInstructionReadOutOfMemory(
    _: std.mem.Allocator,
    _: std.Io,
    _: []const u8,
) anyerror![]u8 {
    return error.OutOfMemory;
}

fn instructionTmpPath(tmp: *std.testing.TmpDir, buffer: []u8) ![]const u8 {
    const len = try tmp.dir.realPathFile(std.testing.io, ".", buffer);
    return buffer[0..len];
}

fn expectInstructionFile(
    tmp: *std.testing.TmpDir,
    path: []const u8,
    expected: []const u8,
) !void {
    const actual = try tmp.dir.readFileAlloc(
        std.testing.io,
        path,
        std.testing.allocator,
        .unlimited,
    );
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

fn prepareInstructionFixtureWithAllocationFailures(
    allocator: std.mem.Allocator,
    cwd: []const u8,
) anyerror!void {
    var diagnostics: std.Io.Writer.Allocating = .init(allocator);
    defer diagnostics.deinit();

    var prepared = try prepareInstructionUpdateWithOps(
        allocator,
        std.testing.io,
        cwd,
        instruction_test_block,
        &diagnostics.writer,
        .{ .exists = instructionFileExists, .read = readInstructionFile },
    );
    defer prepared.deinit(allocator);

    try std.testing.expect(prepared.changed);
    try std.testing.expectEqualStrings("", diagnostics.written());
}

const NoopCommitProbe = struct {
    var counts: [7]usize = @splat(0);

    fn reset() void {
        counts = @splat(0);
    }

    fn lookup(_: std.Io, _: []const u8) anyerror!?std.Io.File.Permissions {
        counts[0] += 1;
        return error.UnexpectedCommitOperation;
    }

    fn create(_: std.Io, _: []const u8) anyerror!std.Io.File {
        counts[1] += 1;
        return error.UnexpectedCommitOperation;
    }

    fn setPermissions(_: std.Io.File, _: std.Io, _: std.Io.File.Permissions) anyerror!void {
        counts[2] += 1;
        return error.UnexpectedCommitOperation;
    }

    fn write(_: std.Io.File, _: std.Io, _: []const u8) anyerror!void {
        counts[3] += 1;
        return error.UnexpectedCommitOperation;
    }

    fn close(_: std.Io.File, _: std.Io) void {
        counts[4] += 1;
    }

    fn rename(_: std.Io, _: []const u8, _: []const u8) anyerror!void {
        counts[5] += 1;
        return error.UnexpectedCommitOperation;
    }

    fn delete(_: std.Io, _: []const u8) anyerror!void {
        counts[6] += 1;
        return error.UnexpectedCommitOperation;
    }

    fn ops() CommitOps {
        return .{
            .lookup_permissions = lookup,
            .create = create,
            .set_permissions = setPermissions,
            .write = write,
            .close = close,
            .rename = rename,
            .delete = delete,
        };
    }
};

const CommitOperation = enum {
    lookup,
    create,
    permission,
    write,
    close,
    rename,
    delete,
};

const RecordingCommitOps = struct {
    var mutex: std.Io.Mutex = .init;
    var operations: [32]CommitOperation = undefined;
    var operation_count: usize = 0;
    var created_paths: [2][std.fs.max_path_bytes + 64]u8 = undefined;
    var created_path_lengths: [2]usize = @splat(0);
    var created_path_count: usize = 0;
    var failure: ?CommitOperation = null;
    var failure_error: ?anyerror = null;
    var create_arrived: ?*std.Io.Semaphore = null;
    var create_release: ?*std.Io.Semaphore = null;

    fn reset(fail_at: ?CommitOperation) void {
        operation_count = 0;
        created_path_lengths = @splat(0);
        created_path_count = 0;
        failure = fail_at;
        failure_error = null;
        create_arrived = null;
        create_release = null;
    }

    fn resetWithError(fail_at: CommitOperation, err: anyerror) void {
        reset(fail_at);
        failure_error = err;
    }

    fn synchronizeCreates(arrived: *std.Io.Semaphore, release: *std.Io.Semaphore) void {
        create_arrived = arrived;
        create_release = release;
    }

    fn record(io: std.Io, operation: CommitOperation) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        operations[operation_count] = operation;
        operation_count += 1;
    }

    fn shouldFail(io: std.Io, operation: CommitOperation) bool {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        return failure == operation;
    }

    fn lookup(io: std.Io, path: []const u8) anyerror!?std.Io.File.Permissions {
        record(io, .lookup);
        if (shouldFail(io, .lookup)) return failure_error orelse error.InjectedLookupFailure;
        return lookupInstructionPermissions(io, path);
    }

    fn create(io: std.Io, path: []const u8) anyerror!std.Io.File {
        record(io, .create);
        if (shouldFail(io, .create)) return error.InjectedCreateFailure;

        mutex.lockUncancelable(io);
        const index = created_path_count;
        created_path_count += 1;
        created_path_lengths[index] = path.len;
        @memcpy(created_paths[index][0..path.len], path);
        const arrived = create_arrived;
        const release = create_release;
        mutex.unlock(io);

        if (arrived) |semaphore| semaphore.post(io);
        if (release) |semaphore| semaphore.waitUncancelable(io);
        return createInstructionSibling(io, path);
    }

    fn setPermissions(
        file: std.Io.File,
        io: std.Io,
        permissions: std.Io.File.Permissions,
    ) anyerror!void {
        record(io, .permission);
        if (shouldFail(io, .permission)) return error.InjectedPermissionFailure;
        return setInstructionPermissions(file, io, permissions);
    }

    fn write(file: std.Io.File, io: std.Io, content: []const u8) anyerror!void {
        record(io, .write);
        if (shouldFail(io, .write)) return failure_error orelse error.InjectedWriteFailure;
        return writeInstructionSibling(file, io, content);
    }

    fn close(file: std.Io.File, io: std.Io) void {
        record(io, .close);
        closeInstructionSibling(file, io);
    }

    fn rename(io: std.Io, old_path: []const u8, new_path: []const u8) anyerror!void {
        record(io, .rename);
        if (shouldFail(io, .rename)) return failure_error orelse error.InjectedRenameFailure;
        return renameInstructionSibling(io, old_path, new_path);
    }

    fn delete(io: std.Io, path: []const u8) anyerror!void {
        record(io, .delete);
        return deleteInstructionSibling(io, path);
    }

    fn ops() CommitOps {
        return .{
            .lookup_permissions = lookup,
            .create = create,
            .set_permissions = setPermissions,
            .write = write,
            .close = close,
            .rename = rename,
            .delete = delete,
        };
    }
};

fn expectCommitOperations(expected: []const CommitOperation) !void {
    try std.testing.expectEqualSlices(
        CommitOperation,
        expected,
        RecordingCommitOps.operations[0..RecordingCommitOps.operation_count],
    );
}

fn expectNoInstructionSibling(tmp: *std.testing.TmpDir) !void {
    var entries = tmp.dir.iterate();
    while (try entries.next(std.testing.io)) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.name, ".zpm-tmp-") == null);
    }
}

fn setInstructionTestPermissions(
    tmp: *std.testing.TmpDir,
    path: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    const file = try tmp.dir.openFile(std.testing.io, path, .{ .mode = .read_write });
    defer file.close(std.testing.io);
    try file.setPermissions(std.testing.io, permissions);
}

fn prepareChangedInstruction(
    tmp: *std.testing.TmpDir,
    diagnostics: *std.Io.Writer,
) !PreparedInstructionUpdate {
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(tmp, &cwd_buffer);
    return prepareInstructionUpdate(
        std.testing.allocator,
        std.testing.io,
        cwd,
        instruction_test_block,
        diagnostics,
    );
}

fn expectCommitFailureDiagnostic(
    diagnostics: []const u8,
    path: []const u8,
    stage: []const u8,
    error_name: []const u8,
) !void {
    const expected = try std.fmt.allocPrint(
        std.testing.allocator,
        "instruction synchronization failed for {s} during {s}: {s}\n",
        .{ path, stage, error_name },
    );
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, diagnostics);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics, "private instructions") == null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostics, "Fixture intent") == null);
}

const ConcurrentCommitRun = struct {
    update: *const PreparedInstructionUpdate,
    diagnostics: *std.Io.Writer,
    commit_error: ?anyerror = null,

    fn execute(self: *ConcurrentCommitRun) void {
        commitInstructionUpdateWithOps(
            std.testing.io,
            self.update,
            self.diagnostics,
            RecordingCommitOps.ops(),
        ) catch |err| {
            self.commit_error = err;
        };
    }
};

test "current instruction block is an idempotent no-op" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "AGENTS.md",
        .data = instruction_test_block,
    });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();

    var prepared = try prepareInstructionUpdate(
        std.testing.allocator,
        std.testing.io,
        cwd,
        instruction_test_block,
        &diagnostics.writer,
    );
    defer prepared.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(instruction_test_block, prepared.content);
    try std.testing.expect(!prepared.changed);
    const before = try tmp.dir.statFile(std.testing.io, "AGENTS.md", .{});

    NoopCommitProbe.reset();
    try commitInstructionUpdateWithOps(
        std.testing.io,
        &prepared,
        &diagnostics.writer,
        NoopCommitProbe.ops(),
    );

    try std.testing.expectEqual([_]usize{ 0, 0, 0, 0, 0, 0, 0 }, NoopCommitProbe.counts);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try expectInstructionFile(&tmp, "AGENTS.md", instruction_test_block);
    const after = try tmp.dir.statFile(std.testing.io, "AGENTS.md", .{});
    try std.testing.expectEqualDeep(before, after);
    try expectNoInstructionSibling(&tmp);
}

test "missing instruction file is created atomically" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var prepared = try prepareChangedInstruction(&tmp, &diagnostics.writer);
    defer prepared.deinit(std.testing.allocator);

    RecordingCommitOps.reset(null);
    try commitInstructionUpdateWithOps(
        std.testing.io,
        &prepared,
        &diagnostics.writer,
        RecordingCommitOps.ops(),
    );

    try expectCommitOperations(&.{ .lookup, .create, .write, .close, .rename });
    try std.testing.expectEqual(@as(usize, 1), RecordingCommitOps.created_path_count);
    try std.testing.expect(!std.mem.eql(
        u8,
        prepared.path,
        RecordingCommitOps.created_paths[0][0..RecordingCommitOps.created_path_lengths[0]],
    ));
    try expectInstructionFile(&tmp, "AGENTS.md", instruction_test_block);
    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(std.testing.io, "CLAUDE.md", .{}),
    );
    try std.testing.expectEqualStrings("", diagnostics.written());
    try expectNoInstructionSibling(&tmp);
}

test "instruction replacement preserves existing permissions" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "AGENTS.md",
        .data = "private instructions",
    });
    const expected_permissions = std.Io.File.Permissions.fromMode(0o640);
    try setInstructionTestPermissions(&tmp, "AGENTS.md", expected_permissions);
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var prepared = try prepareChangedInstruction(&tmp, &diagnostics.writer);
    defer prepared.deinit(std.testing.allocator);

    RecordingCommitOps.reset(null);
    try commitInstructionUpdateWithOps(
        std.testing.io,
        &prepared,
        &diagnostics.writer,
        RecordingCommitOps.ops(),
    );

    try expectCommitOperations(&.{ .lookup, .create, .permission, .write, .close, .rename });
    const stat = try tmp.dir.statFile(std.testing.io, "AGENTS.md", .{});
    try std.testing.expectEqual(
        expected_permissions.toMode() & 0o777,
        stat.permissions.toMode() & 0o777,
    );
    try expectInstructionFile(
        &tmp,
        "AGENTS.md",
        "private instructions\n" ++ instruction_test_block,
    );
    try expectNoInstructionSibling(&tmp);
}

test "instruction replacement closes the sibling before rename" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "AGENTS.md",
        .data = "private instructions",
    });
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var prepared = try prepareChangedInstruction(&tmp, &diagnostics.writer);
    defer prepared.deinit(std.testing.allocator);

    RecordingCommitOps.reset(null);
    try commitInstructionUpdateWithOps(
        std.testing.io,
        &prepared,
        &diagnostics.writer,
        RecordingCommitOps.ops(),
    );

    try expectCommitOperations(&.{ .lookup, .create, .permission, .write, .close, .rename });
    try expectNoInstructionSibling(&tmp);
}

test "concurrent instruction replacements use unique temporary files" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "AGENTS.md",
        .data = "private instructions",
    });
    var preparation_diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer preparation_diagnostics.deinit();
    var prepared = try prepareChangedInstruction(&tmp, &preparation_diagnostics.writer);
    defer prepared.deinit(std.testing.allocator);
    var first_diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer first_diagnostics.deinit();
    var second_diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer second_diagnostics.deinit();
    var create_arrived: std.Io.Semaphore = .{};
    var create_release: std.Io.Semaphore = .{};

    RecordingCommitOps.reset(null);
    RecordingCommitOps.synchronizeCreates(&create_arrived, &create_release);
    var first_run = ConcurrentCommitRun{
        .update = &prepared,
        .diagnostics = &first_diagnostics.writer,
    };
    var second_run = ConcurrentCommitRun{
        .update = &prepared,
        .diagnostics = &second_diagnostics.writer,
    };
    var first_thread = try std.Thread.spawn(.{}, ConcurrentCommitRun.execute, .{&first_run});
    var second_thread = try std.Thread.spawn(.{}, ConcurrentCommitRun.execute, .{&second_run});
    var threads_joined = false;
    errdefer {
        if (!threads_joined) {
            create_release.post(std.testing.io);
            create_release.post(std.testing.io);
            first_thread.join();
            second_thread.join();
        }
    }
    create_arrived.waitUncancelable(std.testing.io);
    create_arrived.waitUncancelable(std.testing.io);
    create_release.post(std.testing.io);
    create_release.post(std.testing.io);
    first_thread.join();
    second_thread.join();
    threads_joined = true;

    try std.testing.expect(first_run.commit_error == null);
    try std.testing.expect(second_run.commit_error == null);
    try std.testing.expectEqual(@as(usize, 2), RecordingCommitOps.created_path_count);
    const first_path = RecordingCommitOps.created_paths[0][0..RecordingCommitOps.created_path_lengths[0]];
    const second_path = RecordingCommitOps.created_paths[1][0..RecordingCommitOps.created_path_lengths[1]];
    try std.testing.expect(!std.mem.eql(u8, first_path, second_path));
    try expectInstructionFile(
        &tmp,
        "AGENTS.md",
        "private instructions\n" ++ instruction_test_block,
    );
    try std.testing.expectEqualStrings("", first_diagnostics.written());
    try std.testing.expectEqualStrings("", second_diagnostics.written());
    try expectNoInstructionSibling(&tmp);
}

fn expectCommitFailure(
    operation: CommitOperation,
    expected_error: anyerror,
    stage: []const u8,
    operations: []const CommitOperation,
) !void {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "AGENTS.md",
        .data = "private instructions",
    });
    const expected_permissions = std.Io.File.Permissions.fromMode(0o640);
    try setInstructionTestPermissions(&tmp, "AGENTS.md", expected_permissions);
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var prepared = try prepareChangedInstruction(&tmp, &diagnostics.writer);
    defer prepared.deinit(std.testing.allocator);

    if (expected_error == error.InjectedSharedFailure) {
        RecordingCommitOps.resetWithError(operation, expected_error);
    } else {
        RecordingCommitOps.reset(operation);
    }
    try std.testing.expectError(
        expected_error,
        commitInstructionUpdateWithOps(
            std.testing.io,
            &prepared,
            &diagnostics.writer,
            RecordingCommitOps.ops(),
        ),
    );

    try expectCommitOperations(operations);
    try expectInstructionFile(&tmp, "AGENTS.md", "private instructions");
    const stat = try tmp.dir.statFile(std.testing.io, "AGENTS.md", .{});
    try std.testing.expectEqual(
        expected_permissions.toMode() & 0o777,
        stat.permissions.toMode() & 0o777,
    );
    try expectCommitFailureDiagnostic(
        diagnostics.written(),
        prepared.path,
        stage,
        @errorName(expected_error),
    );
    try expectNoInstructionSibling(&tmp);

    if (operation != .write or expected_error != error.InjectedWriteFailure) return;
    var failing_diagnostics: std.Io.Writer = .failing;
    RecordingCommitOps.reset(.write);
    try std.testing.expectError(
        error.InjectedWriteFailure,
        commitInstructionUpdateWithOps(
            std.testing.io,
            &prepared,
            &failing_diagnostics,
            RecordingCommitOps.ops(),
        ),
    );
    try expectCommitOperations(operations);
    try expectInstructionFile(&tmp, "AGENTS.md", "private instructions");
    try expectNoInstructionSibling(&tmp);
}

test "temporary file creation failure preserves instruction content and reports its path" {
    try expectCommitFailure(
        .create,
        error.InjectedCreateFailure,
        "temporary-file creation",
        &.{ .lookup, .create },
    );
}

test "instruction destination lookup failure preserves instruction content and reports its path" {
    try expectCommitFailure(
        .lookup,
        error.InjectedLookupFailure,
        "destination lookup",
        &.{.lookup},
    );
}

test "instruction permission failure preserves existing content and reports its path" {
    try expectCommitFailure(
        .permission,
        error.InjectedPermissionFailure,
        "permission application",
        &.{ .lookup, .create, .permission, .close, .delete },
    );
}

test "instruction write failure preserves instruction content and reports its path" {
    try expectCommitFailure(
        .write,
        error.InjectedWriteFailure,
        "write",
        &.{ .lookup, .create, .permission, .write, .close, .delete },
    );
}

test "instruction rename failure preserves instruction content and reports its path" {
    try expectCommitFailure(
        .rename,
        error.InjectedRenameFailure,
        "rename",
        &.{ .lookup, .create, .permission, .write, .close, .rename, .delete },
    );
}

test "failed instruction write preserves existing content and reports its path" {
    // The same underlying error must still identify the failing stage.
    try expectCommitFailure(
        .write,
        error.InjectedSharedFailure,
        "write",
        &.{ .lookup, .create, .permission, .write, .close, .delete },
    );
    try expectCommitFailure(
        .rename,
        error.InjectedSharedFailure,
        "rename",
        &.{ .lookup, .create, .permission, .write, .close, .rename, .delete },
    );
}

test "instruction file selection follows documented precedence" {
    const cases = [_]struct {
        agents: bool,
        claude: bool,
        selected: []const u8,
    }{
        .{ .agents = true, .claude = false, .selected = "AGENTS.md" },
        .{ .agents = true, .claude = true, .selected = "AGENTS.md" },
        .{ .agents = false, .claude = true, .selected = "CLAUDE.md" },
        .{ .agents = false, .claude = false, .selected = "AGENTS.md" },
    };

    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        if (case.agents) try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "AGENTS.md",
            .data = "agents instructions",
        });
        if (case.claude) try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "CLAUDE.md",
            .data = "claude instructions",
        });

        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
        const expected_path = try std.fs.path.join(
            std.testing.allocator,
            &.{ cwd, case.selected },
        );
        defer std.testing.allocator.free(expected_path);
        var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer diagnostics.deinit();

        var prepared = try prepareInstructionUpdateWithOps(
            std.testing.allocator,
            std.testing.io,
            cwd,
            instruction_test_block,
            &diagnostics.writer,
            .{ .exists = instructionFileExists, .read = readInstructionFile },
        );
        defer prepared.deinit(std.testing.allocator);

        try std.testing.expectEqualStrings(expected_path, prepared.path);
        try std.testing.expectEqualStrings("", diagnostics.written());
    }
}

test "instruction synchronization preserves existing content" {
    const cases = [_]struct {
        original: []const u8,
        expected: []const u8,
    }{
        .{ .original = "", .expected = instruction_test_block },
        .{
            .original = "project instructions\n",
            .expected = "project instructions\n" ++ instruction_test_block,
        },
        .{
            .original = "project instructions",
            .expected = "project instructions\n" ++ instruction_test_block,
        },
        .{ .original = instruction_test_block, .expected = instruction_test_block },
    };

    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "AGENTS.md",
            .data = case.original,
        });
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
        var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer diagnostics.deinit();

        var prepared = try prepareInstructionUpdateWithOps(
            std.testing.allocator,
            std.testing.io,
            cwd,
            instruction_test_block,
            &diagnostics.writer,
            .{ .exists = instructionFileExists, .read = readInstructionFile },
        );
        defer prepared.deinit(std.testing.allocator);

        try std.testing.expectEqualStrings(case.expected, prepared.content);
        try std.testing.expectEqual(
            !std.mem.eql(u8, case.original, case.expected),
            prepared.changed,
        );
        try std.testing.expectEqual(
            @as(usize, 1),
            std.mem.count(u8, prepared.content, "<!-- zpm:mcp:start -->"),
        );
        try std.testing.expectEqual(
            @as(usize, 1),
            std.mem.count(u8, prepared.content, "<!-- zpm:mcp:end -->"),
        );
        try expectInstructionFile(&tmp, "AGENTS.md", case.original);
    }
}

test "instruction synchronization replaces one outdated block" {
    const original =
        "prefix\x00bytes\n" ++
        "<!-- zpm:mcp:start -->\nold table\n<!-- zpm:mcp:end -->" ++
        "\nsuffix\r\nbytes";
    const expected = "prefix\x00bytes\n" ++ instruction_test_block ++ "\nsuffix\r\nbytes";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = original });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();

    var prepared = try prepareInstructionUpdateWithOps(
        std.testing.allocator,
        std.testing.io,
        cwd,
        instruction_test_block,
        &diagnostics.writer,
        .{ .exists = instructionFileExists, .read = readInstructionFile },
    );
    defer prepared.deinit(std.testing.allocator);

    try std.testing.expect(prepared.changed);
    try std.testing.expectEqualStrings(expected, prepared.content);
    try expectInstructionFile(&tmp, "AGENTS.md", original);
}

test "ambiguous markers preserve instruction content" {
    const start = "<!-- zpm:mcp:start -->";
    const end = "<!-- zpm:mcp:end -->";
    const layouts = [_][]const u8{
        "private start only\n" ++ start,
        "private end only\n" ++ end,
        end ++ "\nprivate reversed\n" ++ start,
        start ++ "\n" ++ start ++ "\nnested\n" ++ end ++ "\n" ++ end,
        start ++ "\n" ++ start ++ "\nduplicate start\n" ++ end,
        start ++ "\nduplicate end\n" ++ end ++ "\n" ++ end,
        start ++ "\none\n" ++ end ++ "\nprivate\n" ++ start ++ "\ntwo\n" ++ end,
    };

    for (layouts, 0..) |original, index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const selected = if (index % 2 == 0) "AGENTS.md" else "CLAUDE.md";
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = selected, .data = original });
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
        const selected_path = try std.fs.path.join(
            std.testing.allocator,
            &.{ cwd, selected },
        );
        defer std.testing.allocator.free(selected_path);
        const expected_diagnostic = try std.fmt.allocPrint(
            std.testing.allocator,
            "instruction synchronization failed for {s} during marker validation: AmbiguousInstructionMarkers\n",
            .{selected_path},
        );
        defer std.testing.allocator.free(expected_diagnostic);
        var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer diagnostics.deinit();

        try std.testing.expectError(
            error.AmbiguousInstructionMarkers,
            prepareInstructionUpdateWithOps(
                std.testing.allocator,
                std.testing.io,
                cwd,
                instruction_test_block,
                &diagnostics.writer,
                .{ .exists = instructionFileExists, .read = readInstructionFile },
            ),
        );

        try std.testing.expectEqualStrings(expected_diagnostic, diagnostics.written());
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), original) == null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostics.written(), "Fixture intent") == null);
        try expectInstructionFile(&tmp, selected, original);

        // Reporting is best-effort: a diagnostic writer failure must not mask
        // the marker-validation error that callers use to preserve the file.
        if (index == 0) {
            var failing_diagnostics: std.Io.Writer = .failing;
            try std.testing.expectError(
                error.AmbiguousInstructionMarkers,
                prepareInstructionUpdateWithOps(
                    std.testing.allocator,
                    std.testing.io,
                    cwd,
                    instruction_test_block,
                    &failing_diagnostics,
                    .{ .exists = instructionFileExists, .read = readInstructionFile },
                ),
            );
        }
    }
}

test "instruction file selection errors propagate unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "AGENTS.md",
        .data = "unchanged agents",
    });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();

    try std.testing.expectError(
        error.InjectedSelectionFailure,
        prepareInstructionUpdateWithOps(
            std.testing.allocator,
            std.testing.io,
            cwd,
            instruction_test_block,
            &diagnostics.writer,
            .{ .exists = injectedSelectionFailure, .read = unreachableInstructionRead },
        ),
    );

    try std.testing.expectEqualStrings("", diagnostics.written());
    try expectInstructionFile(&tmp, "AGENTS.md", "unchanged agents");
}

test "instruction file read errors propagate unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "AGENTS.md",
        .data = "unchanged agents",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "CLAUDE.md",
        .data = "unchanged claude",
    });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();

    try std.testing.expectError(
        error.InjectedReadFailure,
        prepareInstructionUpdateWithOps(
            std.testing.allocator,
            std.testing.io,
            cwd,
            instruction_test_block,
            &diagnostics.writer,
            .{ .exists = instructionFileExists, .read = injectedInstructionReadFailure },
        ),
    );

    try std.testing.expectEqualStrings("", diagnostics.written());
    try expectInstructionFile(&tmp, "AGENTS.md", "unchanged agents");
    try expectInstructionFile(&tmp, "CLAUDE.md", "unchanged claude");
}

test "instruction update preparation propagates allocation failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const original =
        "private prefix\n" ++
        "<!-- zpm:mcp:start -->\noutdated\n<!-- zpm:mcp:end -->\n" ++
        "private suffix";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "AGENTS.md", .data = original });
    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = try instructionTmpPath(&tmp, &cwd_buffer);
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();

    try std.testing.expectError(
        error.OutOfMemory,
        prepareInstructionUpdateWithOps(
            std.testing.allocator,
            std.testing.io,
            cwd,
            instruction_test_block,
            &diagnostics.writer,
            .{ .exists = instructionFileExists, .read = injectedInstructionReadOutOfMemory },
        ),
    );
    try std.testing.expectEqualStrings("", diagnostics.written());
    try expectInstructionFile(&tmp, "AGENTS.md", original);

    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        prepareInstructionFixtureWithAllocationFailures,
        .{cwd},
    );
    try expectInstructionFile(&tmp, "AGENTS.md", original);
}
