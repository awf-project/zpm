const std = @import("std");
const posix = std.posix;
const c = std.c;
const Engine = @import("../prolog/engine.zig").Engine;
const PersistenceManager = @import("../persistence/manager.zig").PersistenceManager;
const MemoryRegistry = @import("../memory/registry.zig").MemoryRegistry;
const project = @import("../project.zig");
const context = @import("../tools/context.zig");
const manifest_mod = @import("../mounts/manifest.zig");
const MountManifest = manifest_mod.MountManifest;
const ManifestEntry = manifest_mod.ManifestEntry;
const transaction = @import("../persistence/transaction.zig");
const TransactionCoordinator = transaction.TransactionCoordinator;
const RecoveryResult = transaction.RecoveryResult;
const CoordinatorGeneration = transaction.CoordinatorGeneration;
const JournalEntry = @import("../persistence/wal.zig").JournalEntry;

/// Silence libc stdout for the duration of a call. Trealla's pl_create()
/// writes a banner directly via libc, so we dup2 /dev/null over fd 1 around
/// it. Two syscalls (open + dup) beats a tmpfile round-trip.
fn silenceStdout() !c_int {
    const saved = std.c.dup(posix.STDOUT_FILENO);
    if (saved == -1) return error.Unexpected;
    errdefer _ = std.c.close(saved);
    const null_fd_r = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(c_uint, 0));
    if (null_fd_r == -1) return error.Unexpected;
    const null_fd = @as(posix.fd_t, @intCast(null_fd_r));
    defer _ = std.c.close(null_fd);
    if (std.c.dup2(null_fd, posix.STDOUT_FILENO) == -1) return error.Unexpected;
    return saved;
}

fn restoreSilencedStdout(saved: c_int) !void {
    const restored = std.c.dup2(saved, posix.STDOUT_FILENO);
    const closed = std.c.close(saved);
    if (restored == -1 or closed == -1) return error.Unexpected;
}

/// Aggregate of long-lived resources returned by `initBootstrap`.
///
/// **Caller contract** — `initBootstrap` returns `Context` BY VALUE so only the
/// caller holds a stable address for these fields. Each MCP/CLI entry point
/// MUST wire the live pointers into the global tool-context slots before
/// invoking any tool handler:
///
///   context.setEngine(ctx.engine);
///   context.setPersistenceManager(@ptrCast(&ctx.pm));
///   context.setMemoryRegistry(@ptrCast(&ctx.registry));
///   context.setMountManifest(@ptrCast(&ctx.manifest));
///   context.setKbDir(ctx.paths.kb_dir);
///
/// Forgetting any of these — and `setMountManifest` in particular — does NOT
/// fail loudly: the affected handlers silently fall back to degraded mode
/// (`reg.create`/`mount`/`unmount` succeed in-memory but the manifest is never
/// written). See `wireContext` in `src/cli/memory.zig:35` and the equivalent
/// blocks in `src/cli/serve.zig` and `src/cli/tool_command.zig` for canonical
/// wiring; new entry points must follow the same pattern.
pub const Context = struct {
    engine: *Engine,
    pm: PersistenceManager,
    registry: MemoryRegistry,
    manifest: MountManifest,
    paths: project.ProjectPaths,
    allocator: std.mem.Allocator,
    coordinator: *TransactionCoordinator,
    recovery: RecoveryResult,
    observed_generation: *CoordinatorGeneration,

    pub fn deinit(self: *Context) void {
        context.clearObservedCoordinatorGeneration();
        context.clearTransactionCoordinator();
        self.recovery.deinit(self.allocator);
        self.allocator.destroy(self.observed_generation);
        self.coordinator.deinit();
        self.registry.deinit();
        self.pm.deinit();
        self.engine.deinit();
        self.manifest.deinit();
        self.paths.deinit();
    }
};

const BootstrapRecoveryResolver = struct {
    default_engine: *Engine,
    default_manager: *PersistenceManager,
    registry: *MemoryRegistry,

    fn fromContext(raw: *anyopaque) *BootstrapRecoveryResolver {
        return @ptrCast(@alignCast(raw));
    }

    fn resolve(raw: *anyopaque, memory: []const u8) ?transaction.TransactionRuntime {
        const self = fromContext(raw);
        if (context.isDefaultMemory(memory)) {
            if (self.default_manager.status != .active or self.default_manager.wal == null) return null;
            return .{
                .memory = context.default_memory_name,
                .engine = self.default_engine,
                .manager = self.default_manager,
            };
        }

        const entry = self.registry.getMounted(memory) orelse return null;
        if (entry.mode != .rw or entry.pm.status != .active or entry.pm.wal == null) return null;
        return .{
            .memory = entry.name,
            .engine = entry.engine,
            .manager = &entry.pm,
        };
    }

    fn callbacks(self: *BootstrapRecoveryResolver) transaction.RecoveryCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
        };
    }
};

/// Scan .zpm/kb/ for subdirectories and return a populated MountManifest.
/// Always includes "default" as entry #0. Does NOT call registry.mount.
fn migrateToManifest(allocator: std.mem.Allocator, paths: project.ProjectPaths, io: std.Io) !MountManifest {
    var manifest = try MountManifest.init(io, allocator, paths.manifest_path);
    errdefer manifest.deinit();

    try manifest.addEntry(.{
        .name = context.default_memory_name,
        .path = ".zpm/kb/default",
        .scope = .project,
        .mode = .rw,
    });

    var kb = std.Io.Dir.openDirAbsolute(io, paths.kb_dir, .{ .iterate = true }) catch return manifest;
    defer kb.close(io);
    var iter = kb.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (context.isDefaultMemory(entry.name)) continue;
        const rel_path = allocator.print(".zpm/kb/{s}", .{entry.name}) catch continue;
        defer allocator.free(rel_path);
        manifest.addEntry(.{
            .name = entry.name,
            .path = rel_path,
            .scope = .project,
            .mode = .rw,
        }) catch |err| switch (err) {
            error.InvalidName => continue,
            else => return err,
        };
    }

    return manifest;
}

/// Rename the existing manifest to mounts.json.corrupt-<unix_ts> for postmortem.
fn preserveCorrupt(paths: project.ProjectPaths, io: std.Io) !void {
    const ts = blk: {
        var _ts: std.posix.timespec = undefined;
        _ = std.c.clock_gettime(std.posix.CLOCK.REALTIME, &_ts);
        break :blk _ts.sec;
    };
    var corrupt_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const corrupt_path = try std.fmt.bufPrint(
        &corrupt_buf,
        "{s}.corrupt-{d}",
        .{ paths.manifest_path, ts },
    );
    try std.Io.Dir.renameAbsolute(paths.manifest_path, corrupt_path, io);
}

/// Initialize the long-lived resources for a single zpm invocation.
///
/// Returns a `Context` by value; see `Context`'s doc for the **caller wiring
/// contract** (you MUST publish the manifest / registry / pm / kb_dir / engine
/// into the global tool-context slots before invoking any handler — bootstrap
/// cannot do it itself because only the caller holds the stable address).
pub fn initBootstrap(allocator: std.mem.Allocator, io: std.Io) anyerror!Context {
    context.clearObservedCoordinatorGeneration();
    context.clearTransactionCoordinator();
    errdefer context.clearTransactionCoordinator();
    errdefer context.clearObservedCoordinatorGeneration();

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.NameTooLong;
    const cwd = std.mem.sliceTo(&cwd_buf, 0);
    const paths = try project.discover(io, allocator, cwd);
    errdefer paths.deinit();

    std.Io.Dir.cwd().createDir(io, paths.data_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    std.Io.Dir.cwd().createDir(io, paths.kb_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const saved_stdout: ?c_int = silenceStdout() catch null;
    const engine = Engine.init(.{}, io) catch |err| {
        if (saved_stdout) |fd| try restoreSilencedStdout(fd);
        return err;
    };
    if (saved_stdout) |fd| try restoreSilencedStdout(fd);
    errdefer engine.deinit();
    // setEngine is wired here (not by the caller) because loadKnowledgeBase
    // runs immediately after and several internal helpers it calls resolve the
    // engine from context.getEngine(). All other globals — PM, registry,
    // manifest, kb_dir — are wired by the caller after initBootstrap returns,
    // because they live by value in Context and only the caller holds a stable
    // address for them. Engine is the exception: it is heap-allocated (*Engine),
    // so its address is stable even before the caller receives the Context.
    context.setEngine(engine);
    errdefer context.clearEngine();

    try project.loadKnowledgeBase(io, allocator, paths.kb_dir, engine);

    var pm = try PersistenceManager.init(allocator, paths.data_dir, paths.kb_dir, io);
    errdefer pm.deinit();
    const coordinator = try TransactionCoordinator.init(allocator, paths.data_dir, io);
    errdefer coordinator.deinit();
    // Restore must never brick the boot to "not initialized": degrade on error
    // (like the mounts.json handling below), keeping a usable engine. OOM stays fatal.
    pm.restore(engine) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => std.log.warn("persistence restore degraded: {}", .{err}),
    };

    const file_exists = blk: {
        const f = std.Io.Dir.openFileAbsolute(io, paths.manifest_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        f.close(io);
        break :blk true;
    };

    var did_migrate = false;
    var manifest: MountManifest = if (file_exists) blk: {
        break :blk MountManifest.read(io, allocator, paths.manifest_path) catch |err| switch (err) {
            error.ParseFailed, error.CorruptFile => inner: {
                preserveCorrupt(paths, io) catch |e| std.log.warn("failed to rename corrupt manifest: {}", .{e});
                did_migrate = true;
                break :inner try migrateToManifest(allocator, paths, io);
            },
            else => return err,
        };
    } else blk: {
        did_migrate = true;
        break :blk try migrateToManifest(allocator, paths, io);
    };
    errdefer manifest.deinit();

    if (did_migrate) {
        try manifest.write();
    }

    const zpm_dir = std.fs.path.dirname(paths.kb_dir) orelse return error.InvalidProjectPath;
    const project_root = std.fs.path.dirname(zpm_dir) orelse return error.InvalidProjectPath;

    var registry = MemoryRegistry.init(allocator);
    errdefer registry.deinit();

    for (manifest.entries.items) |entry| {
        const disk_path = switch (entry.scope) {
            .project => try std.fs.path.join(allocator, &.{ project_root, entry.path }),
            .global => try allocator.dupe(u8, entry.path),
        };
        defer allocator.free(disk_path);

        // Always create the default directory if absent.
        if (context.isDefaultMemory(entry.name)) {
            std.Io.Dir.cwd().createDir(io, disk_path, .default_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
        }

        // Skip entries whose path is not accessible (FR-009); keep entry in manifest.
        {
            var d = std.Io.Dir.openDirAbsolute(io, disk_path, .{}) catch {
                std.log.warn("skipping missing mount '{s}': path not accessible", .{entry.name});
                continue;
            };
            d.close(io);
        }

        // The default memory reuses the already-loaded global engine (unowned);
        // named segments get their own dedicated engine (see B001 / zpm #54).
        if (context.isDefaultMemory(entry.name)) {
            registry.mountShared(entry.name, disk_path, entry.scope, entry.mode, engine, io) catch |err| {
                std.log.warn("failed to mount '{s}': {}", .{ entry.name, err });
                continue;
            };
        } else {
            registry.mount(entry.name, disk_path, entry.scope, entry.mode, io) catch |err| {
                std.log.warn("failed to mount '{s}': {}", .{ entry.name, err });
                continue;
            };
        }
    }

    var recovery_resolver = BootstrapRecoveryResolver{
        .default_engine = engine,
        .default_manager = &pm,
        .registry = &registry,
    };
    var recovered_generation: CoordinatorGeneration = undefined;
    var recovery = try coordinator.recoverPendingAndObserve(
        &recovered_generation,
        recovery_resolver.callbacks(),
    );
    errdefer recovery.deinit(allocator);

    const observed_generation = try allocator.create(CoordinatorGeneration);
    errdefer allocator.destroy(observed_generation);
    observed_generation.* = recovered_generation;

    context.setTransactionCoordinator(coordinator);
    context.setObservedCoordinatorGeneration(observed_generation);

    return Context{
        .engine = engine,
        .pm = pm,
        .registry = registry,
        .manifest = manifest,
        .paths = paths,
        .allocator = allocator,
        .coordinator = coordinator,
        .recovery = recovery,
        .observed_generation = observed_generation,
    };
}

const BootstrapTransactionHarness = struct {
    runtimes: []const transaction.TransactionRuntime,
    transaction_id: []const u8 = "bootstrap-transaction",
    participants: []const transaction.TransactionParticipant = &.{},
    pending_calls: usize = 0,
    plan_calls: usize = 0,

    fn fromContext(raw: *anyopaque) *BootstrapTransactionHarness {
        return @ptrCast(@alignCast(raw));
    }

    fn resolve(raw: *anyopaque, memory: []const u8) ?transaction.TransactionRuntime {
        const self = fromContext(raw);
        for (self.runtimes) |runtime| {
            if (std.mem.eql(u8, runtime.memory, memory)) return runtime;
        }
        return null;
    }

    fn onPending(raw: *anyopaque, _: *const transaction.PendingRecovery) error{OutOfMemory}!void {
        fromContext(raw).pending_calls += 1;
    }

    fn refresh(_: *anyopaque) anyerror!void {}

    fn plan(raw: *anyopaque, allocator: std.mem.Allocator) anyerror!transaction.TransactionPlanResult {
        const self = fromContext(raw);
        self.plan_calls += 1;
        if (self.participants.len == 0) return .no_apply;
        return .{ .apply = try transaction.AtomicMemoryTransaction.init(
            allocator,
            self.transaction_id,
            self.participants,
        ) };
    }

    fn transactionCallbacks(self: *BootstrapTransactionHarness) transaction.TransactionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
            .on_pending = onPending,
            .refresh = refresh,
            .plan = plan,
        };
    }

    fn recoveryCallbacks(self: *BootstrapTransactionHarness) transaction.RecoveryCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolve,
        };
    }
};

const BootstrapLogCapture = struct {
    saved_stderr: c_int,
    file: std.Io.File,
    active: bool = true,

    fn begin(dir: std.Io.Dir, name: []const u8) !BootstrapLogCapture {
        var file = try dir.createFile(std.testing.io, name, .{ .truncate = true });
        errdefer file.close(std.testing.io);
        const saved = std.c.dup(std.posix.STDERR_FILENO);
        if (saved == -1) return error.Unexpected;
        errdefer _ = std.c.close(saved);
        if (std.c.dup2(file.handle, std.posix.STDERR_FILENO) == -1) return error.Unexpected;
        return .{ .saved_stderr = saved, .file = file };
    }

    fn finish(self: *BootstrapLogCapture) !void {
        if (!self.active) return;
        if (std.c.dup2(self.saved_stderr, std.posix.STDERR_FILENO) == -1) return error.Unexpected;
        _ = std.c.close(self.saved_stderr);
        self.active = false;
    }

    fn deinit(self: *BootstrapLogCapture) void {
        if (self.active) {
            _ = std.c.dup2(self.saved_stderr, std.posix.STDERR_FILENO);
            _ = std.c.close(self.saved_stderr);
        }
        self.file.close(std.testing.io);
    }
};

fn initBootstrapTestEngine() !*Engine {
    const saved_stdout: ?c_int = silenceStdout() catch null;
    const engine = Engine.init(.{}, std.testing.io) catch |err| {
        if (saved_stdout) |fd| try restoreSilencedStdout(fd);
        return err;
    };
    if (saved_stdout) |fd| try restoreSilencedStdout(fd);
    return engine;
}

fn installBootstrapTestImage(
    engine: *Engine,
    manager: *PersistenceManager,
    entries: []const JournalEntry,
) !void {
    for (entries) |entry| switch (entry.op) {
        .assert => try engine.assertFact(entry.clause),
        .retract => try engine.retractFact(entry.clause),
        .retractall => try engine.retractAll(entry.clause),
    };
    try manager.journalMutations(entries);
}

fn expectBootstrapQuery(engine: *Engine, goal: []const u8) !void {
    var result = try engine.query(goal);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), result.solutions.len);
}

fn expectBootstrapLogsSafe(logs: []const u8, project_root: []const u8) !void {
    const prohibited = [_][]const u8{
        // Every generated recovery image in these fixtures is a rename_state/2
        // clause. Rejecting the shared functor proves startup logs do not expose
        // any before- or after-image payload, for either participant.
        "rename_state(",
        "credential",
        "journal.wal",
        "memory-transaction.json",
        "knowledge.pl",
        ".zpm/data",
        ".zpm/kb",
        project_root,
    };
    for (prohibited) |value| {
        try std.testing.expect(std.mem.indexOf(u8, logs, value) == null);
    }
}

test "initBootstrap returns Context with correct project paths" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    try std.testing.expect(std.mem.endsWith(u8, ctx.paths.data_dir, "/.zpm/data"));
    try std.testing.expect(std.mem.endsWith(u8, ctx.paths.kb_dir, "/.zpm/kb"));
}

test "initBootstrap sets engine in context globals (PM is set by caller)" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    try std.testing.expect(context.getEngine() != null);
    // PM is deliberately not set here: it lives by value in the returned
    // Context, so only the caller has its stable address.
    try std.testing.expect(context.getPersistenceManagerAs(PersistenceManager) == null);
}

var notfound_counter = std.atomic.Value(u32).init(0);

test "initBootstrap returns NotFound when no .zpm directory exists" {
    const allocator = std.testing.allocator;

    // /tmp path avoids walking up into the repo's own .zpm/; pid+counter
    // keeps it race-free across parallel runs.
    const pid = std.c.getpid();
    const counter = notfound_counter.fetchAdd(1, .monotonic);
    var path_buf: [256]u8 = undefined;
    const tmp_path = try std.mem.printSentinel(&path_buf, "/tmp/zpm-test-bootstrap-notfound-{d}-{d}", .{ pid, counter }, 0);
    try std.Io.Dir.cwd().createDir(std.testing.io, tmp_path, .default_dir);
    defer std.Io.Dir.deleteDirAbsolute(std.testing.io, tmp_path) catch {};

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    var stale_coordinator: u8 = 0;
    var stale_observed_generation: u8 = 0;
    context.setTransactionCoordinator(&stale_coordinator);
    context.setObservedCoordinatorGeneration(&stale_observed_generation);
    defer context.clearTransactionCoordinator();
    defer context.clearObservedCoordinatorGeneration();
    try std.testing.expect(context.getTransactionCoordinatorAs(u8).? == &stale_coordinator);
    try std.testing.expect(context.getObservedCoordinatorGenerationAs(u8).? == &stale_observed_generation);

    try std.testing.expectError(project.ProjectError.NotFound, initBootstrap(allocator, std.testing.io));
    try std.testing.expect(context.getTransactionCoordinatorAs(u8) == null);
    try std.testing.expect(context.getObservedCoordinatorGenerationAs(u8) == null);
}

test "initBootstrap creates .zpm/kb/default directory if missing" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    const default_dir = try allocator.print("{s}/default", .{ctx.paths.kb_dir});
    defer allocator.free(default_dir);
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, default_dir, .{});
    defer dir.close(std.testing.io);
}

test "initBootstrap initializes MemoryRegistry and mounts default memory" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    try std.testing.expect(ctx.registry.mounted.contains("default"));
}

test "bootstrap Context includes registry field with proper deinit cleanup" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    try std.testing.expect(@TypeOf(ctx.registry) == MemoryRegistry);
    ctx.deinit();
}

test "initBootstrap on first boot scans kb_dir and writes mounts.json containing every discovered memory" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb/feature_auth", .default_dir);
    {
        var sub = try tmp.dir.openDir(std.testing.io, ".zpm/kb/feature_auth", .{});
        defer sub.close(std.testing.io);
        var kf = try sub.createFile(std.testing.io, "knowledge.pl", .{});
        defer kf.close(std.testing.io);
        try kf.writeStreamingAll(std.testing.io, ":- module(feature_auth, []).\n");
    }

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    try std.testing.expect(ctx.registry.mounted.contains("default"));
    try std.testing.expect(ctx.registry.mounted.contains("feature_auth"));

    const manifest_file = try tmp.dir.readFileAlloc(std.testing.io, ".zpm/mounts.json", allocator, std.Io.Limit.limited(8192));
    defer allocator.free(manifest_file);
    try std.testing.expect(std.mem.containsAtLeast(u8, manifest_file, 1, "\"default\""));
    try std.testing.expect(std.mem.containsAtLeast(u8, manifest_file, 1, "\"feature_auth\""));
}

test "initBootstrap on second boot reads mounts.json and does NOT rescan kb_dir" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb/listed", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb/not_in_manifest", .default_dir);

    const manifest_json =
        \\{
        \\  "version": 1,
        \\  "mounts": [
        \\    {
        \\      "name": "default",
        \\      "path": ".zpm/kb/default",
        \\      "scope": "project",
        \\      "mode": "rw"
        \\    },
        \\    {
        \\      "name": "listed",
        \\      "path": ".zpm/kb/listed",
        \\      "scope": "project",
        \\      "mode": "rw"
        \\    }
        \\  ]
        \\}
    ;
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zpm/mounts.json",
        .data = manifest_json,
    });

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    try std.testing.expect(ctx.registry.mounted.contains("default"));
    try std.testing.expect(ctx.registry.mounted.contains("listed"));
    try std.testing.expect(!ctx.registry.mounted.contains("not_in_manifest"));
}

test "initBootstrap skips manifest entry pointing to deleted path without panic" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);

    const manifest_json =
        \\{
        \\  "version": 1,
        \\  "mounts": [
        \\    {
        \\      "name": "default",
        \\      "path": ".zpm/kb/default",
        \\      "scope": "project",
        \\      "mode": "rw"
        \\    },
        \\    {
        \\      "name": "ghost",
        \\      "path": ".zpm/kb/ghost",
        \\      "scope": "project",
        \\      "mode": "rw"
        \\    }
        \\  ]
        \\}
    ;
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zpm/mounts.json",
        .data = manifest_json,
    });

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    try std.testing.expect(ctx.registry.mounted.contains("default"));
    try std.testing.expect(!ctx.registry.mounted.contains("ghost"));
}

test "initBootstrap regenerates mounts.json from migration when existing file is corrupt and preserves the bad file as mounts.json.corrupt-*" {
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..tmp_path_len];

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb/feature_auth", .default_dir);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zpm/mounts.json",
        .data = "{not json",
    });

    var orig_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&orig_buf, orig_buf.len) orelse return error.NameTooLong;
    const orig = std.mem.sliceTo(&orig_buf, 0);
    defer std.Io.Threaded.chdir(orig) catch {};
    try std.Io.Threaded.chdir(tmp_path);

    context.clearEngine();
    context.clearPersistenceManager();
    defer context.clearEngine();
    defer context.clearPersistenceManager();

    var ctx = try initBootstrap(allocator, std.testing.io);
    defer ctx.deinit();

    const manifest_file = try tmp.dir.readFileAlloc(std.testing.io, ".zpm/mounts.json", allocator, std.Io.Limit.limited(8192));
    defer allocator.free(manifest_file);
    try std.testing.expect(std.mem.containsAtLeast(u8, manifest_file, 1, "\"default\""));

    var zpm_dir = try tmp.dir.openDir(std.testing.io, ".zpm", .{ .iterate = true });
    defer zpm_dir.close(std.testing.io);

    var iter = zpm_dir.iterate();
    var corrupt_count: usize = 0;
    while (try iter.next(std.testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "mounts.json.corrupt-")) {
            corrupt_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), corrupt_count);
}

test "bootstrap recovers atomic rename transactions after mounting memories" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/data", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb/default", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb/archive", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zpm/kb/archive/knowledge.pl",
        .data = "",
    });
    const manifest_json =
        \\{
        \\  "version": 1,
        \\  "mounts": [
        \\    {"name":"default","path":".zpm/kb/default","scope":"project","mode":"rw"},
        \\    {"name":"archive","path":".zpm/kb/archive","scope":"project","mode":"rw"}
        \\  ]
        \\}
    ;
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zpm/mounts.json",
        .data = manifest_json,
    });

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPathFile(std.testing.io, ".", &root_buffer);
    const root = root_buffer[0..root_length];
    const data_dir = try std.fs.path.join(allocator, &.{ root, ".zpm/data" });
    defer allocator.free(data_dir);
    const kb_dir = try std.fs.path.join(allocator, &.{ root, ".zpm/kb" });
    defer allocator.free(kb_dir);
    const archive_dir = try std.fs.path.join(allocator, &.{ root, ".zpm/kb/archive" });
    defer allocator.free(archive_dir);

    const default_before = [_]JournalEntry{
        .{ .timestamp = 1, .op = .retractall, .clause = "rename_state(default,_)" },
        .{ .timestamp = 1, .op = .assert, .clause = "rename_state(default,before_image)" },
    };
    const default_after = [_]JournalEntry{
        .{ .timestamp = 2, .op = .retractall, .clause = "rename_state(default,_)" },
        .{ .timestamp = 2, .op = .assert, .clause = "rename_state(default,after_image)" },
    };
    const archive_before = [_]JournalEntry{
        .{ .timestamp = 1, .op = .retractall, .clause = "rename_state(archive,_)" },
        .{ .timestamp = 1, .op = .assert, .clause = "rename_state(archive,before_image)" },
    };
    const archive_after = [_]JournalEntry{
        .{ .timestamp = 2, .op = .retractall, .clause = "rename_state(archive,_)" },
        .{ .timestamp = 2, .op = .assert, .clause = "rename_state(archive,after_image)" },
    };
    const participants = [_]transaction.TransactionParticipant{
        .{ .memory = "default", .before_image = &default_before, .after_image = &default_after },
        .{ .memory = "archive", .before_image = &archive_before, .after_image = &archive_after },
    };

    {
        const default_engine = try initBootstrapTestEngine();
        defer default_engine.deinit();
        var default_manager = try PersistenceManager.init(allocator, data_dir, kb_dir, std.testing.io);
        defer default_manager.deinit();
        const archive_engine = try initBootstrapTestEngine();
        defer archive_engine.deinit();
        var archive_manager = try PersistenceManager.init(allocator, archive_dir, archive_dir, std.testing.io);
        defer archive_manager.deinit();

        try installBootstrapTestImage(default_engine, &default_manager, &default_before);
        try installBootstrapTestImage(archive_engine, &archive_manager, &archive_before);

        const coordinator = try TransactionCoordinator.init(allocator, data_dir, std.testing.io);
        defer coordinator.deinit();
        const runtimes = [_]transaction.TransactionRuntime{
            .{ .memory = "default", .engine = default_engine, .manager = &default_manager },
            .{ .memory = "archive", .engine = archive_engine, .manager = &archive_manager },
        };
        var harness = BootstrapTransactionHarness{
            .runtimes = &runtimes,
            .transaction_id = "bootstrap-complete",
            .participants = &participants,
        };
        var observed_generation: CoordinatorGeneration = 0;
        const run_result = try coordinator.run(&observed_generation, harness.transactionCallbacks());
        try std.testing.expect(run_result.applied);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 1), run_result.generation);
    }

    var original_buffer: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&original_buffer, original_buffer.len) orelse return error.NameTooLong;
    const original = std.mem.sliceTo(&original_buffer, 0);
    defer std.Io.Threaded.chdir(original) catch {};
    try std.Io.Threaded.chdir(root);

    context.clearEngine();
    context.clearPersistenceManager();
    context.clearTransactionCoordinator();
    context.clearObservedCoordinatorGeneration();
    defer context.clearEngine();
    defer context.clearPersistenceManager();
    defer context.clearTransactionCoordinator();
    defer context.clearObservedCoordinatorGeneration();

    var log_capture = try BootstrapLogCapture.begin(tmp.dir, "bootstrap.log");
    defer log_capture.deinit();
    var ctx = try initBootstrap(allocator, std.testing.io);
    var context_live = true;
    defer if (context_live) ctx.deinit();
    try log_capture.finish();

    switch (ctx.recovery) {
        .complete => |generation| try std.testing.expectEqual(@as(CoordinatorGeneration, 1), generation),
        .pending_unavailable => return error.TestUnexpectedRecoveryResult,
    }
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), ctx.observed_generation.*);

    const published_coordinator = context.getTransactionCoordinatorAs(TransactionCoordinator);
    const published_generation = context.getObservedCoordinatorGenerationAs(CoordinatorGeneration);
    try std.testing.expect(published_coordinator != null);
    try std.testing.expect(published_generation != null);
    try std.testing.expectEqual(ctx.coordinator, published_coordinator.?);
    try std.testing.expectEqual(ctx.observed_generation, published_generation.?);

    try expectBootstrapQuery(ctx.engine, "rename_state(default,after_image)");
    const archive = ctx.registry.getMounted("archive") orelse return error.TestExpectedMountedMemory;
    try expectBootstrapQuery(archive.engine, "rename_state(archive,after_image)");

    const record = try tmp.dir.readFileAlloc(
        std.testing.io,
        ".zpm/data/memory-transaction.json",
        allocator,
        .unlimited,
    );
    defer allocator.free(record);
    try std.testing.expect(std.mem.indexOf(u8, record, "\"state\":\"recovered\"") != null);

    const logs = try tmp.dir.readFileAlloc(std.testing.io, "bootstrap.log", allocator, .unlimited);
    defer allocator.free(logs);
    try expectBootstrapLogsSafe(logs, root);

    ctx.deinit();
    context_live = false;
    try std.testing.expectEqual(
        @as(?*TransactionCoordinator, null),
        context.getTransactionCoordinatorAs(TransactionCoordinator),
    );
    try std.testing.expectEqual(
        @as(?*CoordinatorGeneration, null),
        context.getObservedCoordinatorGenerationAs(CoordinatorGeneration),
    );
}

test "bootstrap leaves incomplete transaction pending when a participant is unavailable" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(std.testing.io, ".zpm", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/data", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".zpm/kb/default", .default_dir);
    const manifest_json =
        \\{
        \\  "version": 1,
        \\  "mounts": [
        \\    {"name":"default","path":".zpm/kb/default","scope":"project","mode":"rw"},
        \\    {"name":"offline","path":".zpm/kb/offline","scope":"project","mode":"rw"}
        \\  ]
        \\}
    ;
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zpm/mounts.json",
        .data = manifest_json,
    });

    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPathFile(std.testing.io, ".", &root_buffer);
    const root = root_buffer[0..root_length];
    const data_dir = try std.fs.path.join(allocator, &.{ root, ".zpm/data" });
    defer allocator.free(data_dir);
    const kb_dir = try std.fs.path.join(allocator, &.{ root, ".zpm/kb" });
    defer allocator.free(kb_dir);
    const offline_dir = try std.fs.path.join(allocator, &.{ root, ".zpm/kb/offline" });
    defer allocator.free(offline_dir);

    const default_before = [_]JournalEntry{
        .{ .timestamp = 1, .op = .retractall, .clause = "rename_state(default,_)" },
        .{ .timestamp = 1, .op = .assert, .clause = "rename_state(default,before_image)" },
    };
    const default_after = [_]JournalEntry{
        .{ .timestamp = 2, .op = .retractall, .clause = "rename_state(default,_)" },
        .{ .timestamp = 2, .op = .assert, .clause = "rename_state(default,confidential_after_image)" },
    };
    const offline_before = [_]JournalEntry{
        .{ .timestamp = 1, .op = .retractall, .clause = "rename_state(offline,_)" },
        .{ .timestamp = 1, .op = .assert, .clause = "rename_state(offline,before_image)" },
    };
    const offline_after = [_]JournalEntry{
        .{ .timestamp = 2, .op = .retractall, .clause = "rename_state(offline,_)" },
        .{ .timestamp = 2, .op = .assert, .clause = "rename_state(offline,confidential_after_image)" },
    };
    const participants = [_]transaction.TransactionParticipant{
        .{ .memory = "default", .before_image = &default_before, .after_image = &default_after },
        .{ .memory = "offline", .before_image = &offline_before, .after_image = &offline_after },
    };

    {
        const default_engine = try initBootstrapTestEngine();
        defer default_engine.deinit();
        var default_manager = try PersistenceManager.init(allocator, data_dir, kb_dir, std.testing.io);
        defer default_manager.deinit();
        try installBootstrapTestImage(default_engine, &default_manager, &default_before);

        const coordinator = try TransactionCoordinator.init(allocator, data_dir, std.testing.io);
        defer coordinator.deinit();
        const runtimes = [_]transaction.TransactionRuntime{
            .{ .memory = "default", .engine = default_engine, .manager = &default_manager },
        };
        const seed_participants = [_]transaction.TransactionParticipant{
            .{ .memory = "default", .before_image = &default_before, .after_image = &default_after },
        };
        var seed_harness = BootstrapTransactionHarness{
            .runtimes = &runtimes,
            .transaction_id = "bootstrap-pending-seed",
            .participants = &seed_participants,
        };
        var seed_generation: CoordinatorGeneration = 0;
        const seed_result = try coordinator.run(&seed_generation, seed_harness.transactionCallbacks());
        try std.testing.expect(seed_result.applied);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 1), seed_result.generation);

        var harness = BootstrapTransactionHarness{
            .runtimes = &runtimes,
            .transaction_id = "bootstrap-pending",
            .participants = &participants,
        };
        var observed_generation = seed_generation;
        try std.testing.expectError(
            error.RecoveryPending,
            coordinator.run(&observed_generation, harness.transactionCallbacks()),
        );
        try std.testing.expectEqual(@as(usize, 1), harness.pending_calls);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 1), try coordinator.currentGeneration());
    }

    var original_buffer: [std.fs.max_path_bytes]u8 = undefined;
    _ = std.c.getcwd(&original_buffer, original_buffer.len) orelse return error.NameTooLong;
    const original = std.mem.sliceTo(&original_buffer, 0);
    defer std.Io.Threaded.chdir(original) catch {};
    try std.Io.Threaded.chdir(root);

    context.clearEngine();
    context.clearPersistenceManager();
    context.clearTransactionCoordinator();
    context.clearObservedCoordinatorGeneration();
    defer context.clearEngine();
    defer context.clearPersistenceManager();
    defer context.clearTransactionCoordinator();
    defer context.clearObservedCoordinatorGeneration();

    var log_capture = try BootstrapLogCapture.begin(tmp.dir, "bootstrap.log");
    defer log_capture.deinit();
    var ctx = try initBootstrap(allocator, std.testing.io);
    var context_live = true;
    defer if (context_live) ctx.deinit();
    try log_capture.finish();

    switch (ctx.recovery) {
        .complete => return error.TestUnexpectedRecoveryResult,
        .pending_unavailable => |pending| {
            try std.testing.expectEqualStrings("offline", pending.memory);
            try std.testing.expectEqual(transaction.TransactionState.prepared, pending.state);
        },
    }
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), ctx.observed_generation.*);
    try std.testing.expectEqual(try ctx.coordinator.currentGeneration(), ctx.observed_generation.*);

    const published_coordinator = context.getTransactionCoordinatorAs(TransactionCoordinator);
    const published_generation = context.getObservedCoordinatorGenerationAs(CoordinatorGeneration);
    try std.testing.expect(published_coordinator != null);
    try std.testing.expect(published_generation != null);
    try std.testing.expectEqual(ctx.coordinator, published_coordinator.?);
    try std.testing.expectEqual(ctx.observed_generation, published_generation.?);
    try expectBootstrapQuery(ctx.engine, "rename_state(default,before_image)");

    const pending_record = try tmp.dir.readFileAlloc(
        std.testing.io,
        ".zpm/data/memory-transaction.json",
        allocator,
        .unlimited,
    );
    defer allocator.free(pending_record);
    try std.testing.expect(std.mem.indexOf(u8, pending_record, "\"state\":\"prepared\"") != null);

    const available_runtimes = [_]transaction.TransactionRuntime{
        .{ .memory = "default", .engine = ctx.engine, .manager = &ctx.pm },
    };
    var blocked = BootstrapTransactionHarness{ .runtimes = &available_runtimes };
    try std.testing.expectError(
        error.RecoveryPending,
        ctx.coordinator.run(ctx.observed_generation, blocked.transactionCallbacks()),
    );
    try std.testing.expectEqual(@as(usize, 0), blocked.plan_calls);

    try tmp.dir.createDir(std.testing.io, ".zpm/kb/offline", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".zpm/kb/offline/knowledge.pl",
        .data = "",
    });
    try ctx.registry.mount("offline", offline_dir, .project, .rw, std.testing.io);
    const offline = ctx.registry.getMounted("offline") orelse return error.TestExpectedMountedMemory;
    const restored_runtimes = [_]transaction.TransactionRuntime{
        .{ .memory = "default", .engine = ctx.engine, .manager = &ctx.pm },
        .{ .memory = "offline", .engine = offline.engine, .manager = &offline.pm },
    };
    var restored = BootstrapTransactionHarness{ .runtimes = &restored_runtimes };
    var recovered = try ctx.coordinator.recoverPending(restored.recoveryCallbacks());
    defer recovered.deinit(allocator);
    switch (recovered) {
        .complete => |generation| try std.testing.expectEqual(@as(CoordinatorGeneration, 1), generation),
        .pending_unavailable => return error.TestUnexpectedRecoveryResult,
    }
    try expectBootstrapQuery(offline.engine, "rename_state(offline,before_image)");

    const resumed = try ctx.coordinator.run(ctx.observed_generation, restored.transactionCallbacks());
    try std.testing.expect(!resumed.applied);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), resumed.generation);

    const logs = try tmp.dir.readFileAlloc(std.testing.io, "bootstrap.log", allocator, .unlimited);
    defer allocator.free(logs);
    try expectBootstrapLogsSafe(logs, root);

    ctx.deinit();
    context_live = false;
    try std.testing.expectEqual(
        @as(?*TransactionCoordinator, null),
        context.getTransactionCoordinatorAs(TransactionCoordinator),
    );
    try std.testing.expectEqual(
        @as(?*CoordinatorGeneration, null),
        context.getObservedCoordinatorGenerationAs(CoordinatorGeneration),
    );
}
