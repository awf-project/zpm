const std = @import("std");
const PersistenceManager = @import("../persistence/manager.zig").PersistenceManager;
const JournalEntry = @import("../persistence/wal.zig").JournalEntry;
const engine_mod = @import("../prolog/engine.zig");
const Engine = engine_mod.Engine;
const isValidAtomName = @import("../tools/validation.zig").isValidAtomName;

pub const MemoryScope = enum {
    project,
    global,
};

pub const MemoryMode = enum {
    rw,
    ro,
};

pub const MemoryError = error{
    NotFound,
    AlreadyMounted,
    AlreadyExists,
    ReadOnly,
    Ambiguous,
    InvalidName,
    NotMounted,
    DefaultProtected,
};

pub const MemoryRefreshError = error{
    OutOfMemory,
    ReconstructionFailed,
};

/// Local staging boundary for deterministic lifecycle tests. Production leaves
/// this null and stages with Engine.init/deinit; refresh must route both sides
/// of every temporary engine through a configured factory before it mutates a
/// live engine, so the test can prove rollback releases all temporary engines.
const StagedEngineFactory = struct {
    context: *anyopaque,
    create: *const fn (context: *anyopaque, config: engine_mod.EngineConfig, io: std.Io) engine_mod.EngineError!*Engine,
    destroy: *const fn (context: *anyopaque, engine: *Engine) void,
};

const RefreshParticipant = struct {
    name: []const u8,
    target: *Engine,
    manager: *PersistenceManager,
    base_dir: []const u8,
    is_default: bool,
};

const StagedParticipant = struct {
    target: *Engine,
    staged: *Engine,
    prepared: Engine.PreparedState,
};

pub const MemoryEntry = struct {
    name: []const u8,
    scope: MemoryScope,
    mode: MemoryMode,
    disk_path: []const u8,
    pm: PersistenceManager,
    /// Each named segment owns a dedicated Prolog engine. Facts are stored
    /// UNQUALIFIED in this engine (no `mod:` prefix), which is what makes
    /// `clear_context`/`retractAll` on a segment work — Trealla cannot retract
    /// module-qualified clauses (zpm #54 / B001), so isolation comes from
    /// separate engines, not separate modules in one shared engine. The
    /// `default` entry is the exception: it references the global engine and
    /// does NOT own it (`owns_engine = false`), so its lifetime stays with the
    /// bootstrap Context.
    engine: *Engine,
    owns_engine: bool,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *MemoryEntry) void {
        self.pm.deinit();
        if (self.owns_engine) self.engine.deinit();
        self.allocator.free(self.disk_path);
        // self.name is the same allocation as the HashMap key;
        // it is freed by MemoryRegistry.deinit via entry.key_ptr.*.
    }
};

pub const MemoryRegistry = struct {
    allocator: std.mem.Allocator,
    mounted: std.StringHashMap(MemoryEntry),
    staged_engine_factory: ?StagedEngineFactory = null,

    pub fn init(allocator: std.mem.Allocator) MemoryRegistry {
        return .{
            .allocator = allocator,
            .mounted = std.StringHashMap(MemoryEntry).init(allocator),
        };
    }

    pub fn deinit(self: *MemoryRegistry) void {
        var it = self.mounted.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
        }
        self.mounted.deinit();
    }

    pub fn create(_: *MemoryRegistry, io: std.Io, name: []const u8, disk_path: []const u8) !void {
        if (!isValidAtomName(name)) return MemoryError.InvalidName;

        std.Io.Dir.cwd().createDir(io, disk_path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => return MemoryError.AlreadyExists,
            else => return err,
        };

        var dir = try std.Io.Dir.openDirAbsolute(io, disk_path, .{});
        defer dir.close(io);

        // Per-segment engines store clauses UNQUALIFIED (B001 / zpm #54).
        // No module/1 directive: each segment owns a dedicated engine,
        // so module isolation is engine-level, not Prolog-module-level.
        // A module directive would cause Trealla to module-qualify facts
        // loaded from the file, making retractAll on unqualified patterns miss them.
        const file = try dir.createFile(io, "knowledge.pl", .{});
        file.close(io);
    }

    /// Mount a named segment. The registry creates a dedicated engine for the
    /// segment and loads its knowledge.pl + journal into it. The caller no
    /// longer supplies a shared engine — see MemoryEntry.engine.
    pub fn mount(
        self: *MemoryRegistry,
        name: []const u8,
        disk_path: []const u8,
        scope: MemoryScope,
        mode: MemoryMode,
        io: std.Io,
    ) !void {
        if (self.mounted.contains(name)) return MemoryError.AlreadyMounted;
        if (!isValidAtomName(name)) return MemoryError.InvalidName;

        const owned_key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_key);

        const owned_path = try self.allocator.dupe(u8, disk_path);
        errdefer self.allocator.free(owned_path);

        const engine = try Engine.init(.{}, io);
        errdefer engine.deinit();

        // Segments co-locate WAL and snapshots in their own directory, so
        // data_dir and snapshot_dir are both disk_path. The default memory
        // splits them (see context.default_memory_name) for bootstrap parity.
        var pm = try PersistenceManager.init(self.allocator, disk_path, disk_path, io);
        errdefer pm.deinit();

        {
            const kp = try self.allocator.print("{s}/knowledge.pl", .{disk_path});
            defer self.allocator.free(kp);
            engine.loadFile(kp) catch |err| switch (err) {
                error.LoadFailed => {}, // OK: knowledge.pl is optional when mounting a pre-existing dir
                else => return err,
            };
        }

        try pm.restore(engine);

        try self.mounted.put(owned_key, .{
            .name = owned_key,
            .scope = scope,
            .mode = mode,
            .disk_path = owned_path,
            .pm = pm,
            .engine = engine,
            .owns_engine = true,
            .allocator = self.allocator,
        });
    }

    /// Mount the `default` memory against the already-initialized global engine.
    /// The default entry references that engine WITHOUT owning it (bootstrap has
    /// already loaded the KB and restored the WAL into it), so `deinit` must not
    /// destroy it. Used only by bootstrap for the `default` entry.
    ///
    /// INVARIANT: `name` must be `"default"`. Calling this for any other segment
    /// would silently mount it with an empty KB (no `loadFile`/`pm.restore`) and
    /// a non-owned foreign engine — both incorrect. Use `mount()` for named
    /// segments. The assert below enforces this at debug time; callers that need
    /// to be extended to support other names must convert to `mount()` instead.
    pub fn mountShared(
        self: *MemoryRegistry,
        name: []const u8,
        disk_path: []const u8,
        scope: MemoryScope,
        mode: MemoryMode,
        engine: *Engine,
        io: std.Io,
    ) !void {
        // context.default_memory_name == "default"; we avoid importing context
        // here (lower-level module) and use the literal directly.
        std.debug.assert(std.mem.eql(u8, name, "default"));
        if (self.mounted.contains(name)) return MemoryError.AlreadyMounted;
        if (!isValidAtomName(name)) return MemoryError.InvalidName;

        const owned_key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_key);

        const owned_path = try self.allocator.dupe(u8, disk_path);
        errdefer self.allocator.free(owned_path);

        var pm = try PersistenceManager.init(self.allocator, disk_path, disk_path, io);
        errdefer pm.deinit();

        try self.mounted.put(owned_key, .{
            .name = owned_key,
            .scope = scope,
            .mode = mode,
            .disk_path = owned_path,
            .pm = pm,
            .engine = engine,
            .owns_engine = false,
            .allocator = self.allocator,
        });
    }

    pub fn unmount(self: *MemoryRegistry, name: []const u8) MemoryError!void {
        if (std.mem.eql(u8, name, "default")) return MemoryError.DefaultProtected;
        const kv = self.mounted.fetchRemove(name) orelse return MemoryError.NotMounted;
        self.allocator.free(kv.key);
        var entry = kv.value;
        entry.deinit();
    }

    pub fn refreshFromDurableState(
        self: *MemoryRegistry,
        default_engine: *Engine,
        default_manager: *PersistenceManager,
        default_kb_dir: []const u8,
        io: std.Io,
    ) MemoryRefreshError!void {
        _ = io;
        const default_entry = self.mounted.getPtr("default") orelse
            return MemoryRefreshError.ReconstructionFailed;
        if (default_entry.engine != default_engine) {
            return MemoryRefreshError.ReconstructionFailed;
        }

        var participant_count: usize = 1;
        var count_it = self.mounted.iterator();
        while (count_it.next()) |entry| {
            if (!std.mem.eql(u8, entry.key_ptr.*, "default")) participant_count += 1;
        }

        const participants = self.allocator.alloc(RefreshParticipant, participant_count) catch
            return MemoryRefreshError.OutOfMemory;
        defer self.allocator.free(participants);

        participants[0] = .{
            .name = "default",
            .target = default_engine,
            .manager = default_manager,
            .base_dir = default_kb_dir,
            .is_default = true,
        };
        var participant_index: usize = 1;
        var participant_it = self.mounted.iterator();
        while (participant_it.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, "default")) continue;
            participants[participant_index] = .{
                .name = entry.key_ptr.*,
                .target = entry.value_ptr.engine,
                .manager = &entry.value_ptr.pm,
                .base_dir = entry.value_ptr.disk_path,
                .is_default = false,
            };
            participant_index += 1;
        }
        std.debug.assert(participant_index == participants.len);
        std.mem.sort(RefreshParticipant, participants, {}, struct {
            fn lessThan(_: void, a: RefreshParticipant, b: RefreshParticipant) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);

        for (participants) |participant| {
            if (participant.manager.status != .active or participant.manager.wal == null) {
                return MemoryRefreshError.ReconstructionFailed;
            }
        }

        const staged = self.allocator.alloc(StagedParticipant, participants.len) catch
            return MemoryRefreshError.OutOfMemory;
        defer self.allocator.free(staged);
        var staged_count: usize = 0;
        defer {
            for (staged[0..staged_count]) |*item| {
                item.prepared.deinit();
                self.destroyStagedEngine(item.staged);
            }
        }

        for (participants) |participant| {
            const participant_io = participant.target.io;
            const replacement = self.createStagedEngine(participant.target.config, participant_io) catch |err|
                return normalizeEngineCreationError(err);
            var keep_replacement = false;
            defer if (!keep_replacement) self.destroyStagedEngine(replacement);

            if (participant.is_default) {
                self.loadDefaultCanonicalBase(replacement, participant.base_dir, participant_io) catch |err|
                    return normalizeReconstructionError(err);
            } else {
                const base_path = std.fs.path.join(
                    self.allocator,
                    &.{ participant.base_dir, "knowledge.pl" },
                ) catch return MemoryRefreshError.OutOfMemory;
                defer self.allocator.free(base_path);
                replacement.loadFile(base_path) catch |err|
                    return normalizeReconstructionError(err);
            }

            participant.manager.restore(replacement) catch |err|
                return normalizeReconstructionError(err);
            var prepared = participant.target.prepareStagedState(replacement) catch |err|
                return normalizeReconstructionError(err);
            errdefer prepared.deinit();

            staged[staged_count] = .{
                .target = participant.target,
                .staged = replacement,
                .prepared = prepared,
            };
            staged_count += 1;
            keep_replacement = true;
        }

        for (staged[0..staged_count]) |*item| {
            item.target.installStagedState(item.staged, &item.prepared);
        }
    }

    fn createStagedEngine(
        self: *MemoryRegistry,
        config: engine_mod.EngineConfig,
        io: std.Io,
    ) engine_mod.EngineError!*Engine {
        if (self.staged_engine_factory) |factory| {
            return factory.create(factory.context, config, io);
        }
        return Engine.init(config, io);
    }

    fn destroyStagedEngine(self: *MemoryRegistry, engine: *Engine) void {
        if (self.staged_engine_factory) |factory| {
            factory.destroy(factory.context, engine);
        } else {
            engine.deinit();
        }
    }

    fn loadDefaultCanonicalBase(
        self: *MemoryRegistry,
        engine: *Engine,
        base_dir: []const u8,
        io: std.Io,
    ) !void {
        var dir = try std.Io.Dir.openDirAbsolute(io, base_dir, .{ .iterate = true });
        defer dir.close(io);

        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |name| self.allocator.free(name);
            names.deinit(self.allocator);
        }

        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".pl")) continue;
            const name = try self.allocator.dupe(u8, entry.name);
            errdefer self.allocator.free(name);
            try names.append(self.allocator, name);
        }

        // As at bootstrap, a default KB may consist entirely of its WAL.
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
        for (names.items) |name| {
            const path = try std.fs.path.join(self.allocator, &.{ base_dir, name });
            defer self.allocator.free(path);
            try engine.loadFile(path);
        }
    }

    /// Return a pointer to the named entry, or null if not mounted.
    ///
    /// STABILITY: the returned `*MemoryEntry` is a direct pointer into the
    /// StringHashMap backing array. It remains valid only until the next
    /// structural mutation of `self.mounted` (i.e. `mount`, `mountShared`, or
    /// `unmount`). Callers must not hold this pointer across any call that
    /// could trigger a rehash. This is safe in the current MCP server because
    /// all requests are processed sequentially on a single STDIO goroutine —
    /// no concurrent mounts can occur between a `getMounted` call and the
    /// use of its result within the same handler invocation.
    pub fn getMounted(self: *MemoryRegistry, name: []const u8) ?*MemoryEntry {
        return self.mounted.getPtr(name);
    }

    pub fn listMounted(self: *MemoryRegistry, allocator: std.mem.Allocator) ![][]const u8 {
        const count = self.mounted.count();
        const names = try allocator.alloc([]const u8, count);
        var built: usize = 0;
        errdefer {
            for (names[0..built]) |n| allocator.free(n);
            allocator.free(names);
        }
        var it = self.mounted.iterator();
        while (it.next()) |entry| {
            names[built] = try allocator.dupe(u8, entry.key_ptr.*);
            built += 1;
        }
        return names;
    }
};

fn normalizeEngineCreationError(err: engine_mod.EngineError) MemoryRefreshError {
    return switch (err) {
        error.OutOfMemory => MemoryRefreshError.OutOfMemory,
        else => MemoryRefreshError.ReconstructionFailed,
    };
}

fn normalizeReconstructionError(err: anyerror) MemoryRefreshError {
    return switch (err) {
        error.OutOfMemory => MemoryRefreshError.OutOfMemory,
        else => MemoryRefreshError.ReconstructionFailed,
    };
}

test "MemoryRegistry.init and deinit without leaks" {
    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
}

test "MemoryRegistry.getMounted returns null for unknown" {
    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try std.testing.expect(reg.getMounted("unknown") == null);
}

test "MemoryRegistry.create rejects invalid names" {
    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try std.testing.expectError(MemoryError.InvalidName, reg.create(std.testing.io, "my-memory", "/tmp/x"));
    try std.testing.expectError(MemoryError.InvalidName, reg.create(std.testing.io, "123abc", "/tmp/x"));
    try std.testing.expectError(MemoryError.InvalidName, reg.create(std.testing.io, "", "/tmp/x"));
}

test "MemoryRegistry.create with valid name creates directory and knowledge.pl" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];
    const mem_path = try std.testing.allocator.print("{s}/mymem", .{base});
    defer std.testing.allocator.free(mem_path);

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.create(std.testing.io, "mymem", mem_path);
    var mem_dir = try tmp.dir.openDir(std.testing.io, "mymem", .{});
    defer mem_dir.close(std.testing.io);
    const content = try mem_dir.readFileAlloc(std.testing.io, "knowledge.pl", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(content);
    // Per-segment engines are UNQUALIFIED — no module/1 directive (B001 / zpm #54).
    try std.testing.expect(std.mem.indexOf(u8, content, ":- module(") == null);
}

test "MemoryRegistry.create rejects duplicate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];
    const mem_path = try std.testing.allocator.print("{s}/dup", .{base});
    defer std.testing.allocator.free(mem_path);

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.create(std.testing.io, "dup", mem_path);
    try std.testing.expectError(MemoryError.AlreadyExists, reg.create(std.testing.io, "dup", mem_path));
}

test "MemoryRegistry.mount and getMounted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.mount("myns", base, .project, .rw, std.testing.io);
    const entry = reg.getMounted("myns");
    try std.testing.expect(entry != null);
    try std.testing.expectEqualStrings("myns", entry.?.name);
    try std.testing.expectEqual(MemoryScope.project, entry.?.scope);
    try std.testing.expectEqual(MemoryMode.rw, entry.?.mode);
}

test "MemoryRegistry.mount rejects already-mounted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.mount("myns", base, .project, .rw, std.testing.io);
    try std.testing.expectError(MemoryError.AlreadyMounted, reg.mount("myns", base, .project, .rw, std.testing.io));
}

test "MemoryRegistry.unmount removes entry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.mount("myns", base, .project, .rw, std.testing.io);
    try reg.unmount("myns");
    try std.testing.expect(reg.getMounted("myns") == null);
}

test "MemoryRegistry.unmount rejects default" {
    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try std.testing.expectError(MemoryError.DefaultProtected, reg.unmount("default"));
}

test "MemoryRegistry.unmount rejects non-mounted" {
    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try std.testing.expectError(MemoryError.NotMounted, reg.unmount("nonexistent"));
}

test "MemoryRegistry.listMounted returns names of mounted memories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.mount("ns1", base, .project, .rw, std.testing.io);
    const names = try reg.listMounted(std.testing.allocator);
    defer {
        for (names) |n| std.testing.allocator.free(n);
        std.testing.allocator.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
}

test "MemoryRegistry.mount with global scope stores MemoryScope.global" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.mount("global_mem", base, .global, .rw, std.testing.io);
    const entry = reg.getMounted("global_mem");
    try std.testing.expect(entry != null);
    try std.testing.expectEqual(MemoryScope.global, entry.?.scope);
}

test "MemoryRegistry.mount rejects invalid names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try std.testing.expectError(MemoryError.InvalidName, reg.mount("my-invalid", base, .project, .rw, std.testing.io));
    try std.testing.expectError(MemoryError.InvalidName, reg.mount("123bad", base, .project, .rw, std.testing.io));
}

test "MemoryRegistry.mount with read-only mode stores MemoryMode.ro" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.mount("readonly_mem", base, .project, .ro, std.testing.io);
    const entry = reg.getMounted("readonly_mem");
    try std.testing.expect(entry != null);
    try std.testing.expectEqual(MemoryMode.ro, entry.?.mode);
}

// B001 / zpm #54: facts loaded from knowledge.pl and facts asserted via the API
// must live in the same namespace so that retractAll clears both.
// Regression guard: if create() emits a module directive, Trealla module-qualifies
// file-loaded facts and retractAll("foo(_)") silently misses them.
test "MemoryRegistry.create then mount: API-asserted and file-loaded facts are in same namespace" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const base = path_buf[0..base_len];
    const mem_path = try std.testing.allocator.print("{s}/nstest", .{base});
    defer std.testing.allocator.free(mem_path);

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();

    // create() writes an empty (no module directive) knowledge.pl
    try reg.create(std.testing.io, "nstest", mem_path);

    // Write a fact directly into knowledge.pl before mounting
    {
        var mem_dir = try std.Io.Dir.openDirAbsolute(std.testing.io, mem_path, .{});
        defer mem_dir.close(std.testing.io);
        const kf = try mem_dir.createFile(std.testing.io, "knowledge.pl", .{});
        defer kf.close(std.testing.io);
        try kf.writeStreamingAll(std.testing.io, ":- dynamic(color/1).\ncolor(red).\n");
    }

    // mount() loads knowledge.pl into the dedicated engine
    try reg.mount("nstest", mem_path, .project, .rw, std.testing.io);
    const seg = reg.getMounted("nstest").?;

    // Assert a second fact via the API (unqualified, same engine)
    try seg.engine.assertFact("color(blue).");

    // Both must be visible in a single query
    var qr_all = try seg.engine.query("color(X)");
    defer qr_all.deinit();
    try std.testing.expectEqual(@as(usize, 2), qr_all.solutions.len);

    // retractAll must clear BOTH (the file-loaded one and the API one)
    try seg.engine.retractAll("color(_)");
    var qr_after = try seg.engine.query("color(X)");
    defer qr_after.deinit();
    try std.testing.expectEqual(@as(usize, 0), qr_after.solutions.len);
}

fn expectRefreshQueryCount(engine: *Engine, goal: []const u8, expected: usize) !void {
    var result = try engine.query(goal);
    defer result.deinit();
    try std.testing.expectEqual(expected, result.solutions.len);
}

extern "c" fn fflush(stream: ?*anyopaque) c_int;

/// Test-only process-output capture. Refresh has no logger abstraction; this
/// observes the real stdout/stderr boundary without changing production code.
const RefreshOutput = struct {
    stdout: []u8,
    stderr: []u8,
};

const RefreshOutputCapture = struct {
    allocator: std.mem.Allocator,
    stdout_path: [:0]u8,
    stderr_path: [:0]u8,
    saved_stdout: c_int,
    saved_stderr: c_int,
    stdout_fd: std.posix.fd_t,
    stderr_fd: std.posix.fd_t,
    ended: bool = false,

    fn begin(allocator: std.mem.Allocator, dir_path: []const u8) !RefreshOutputCapture {
        const stdout_path = try allocator.printSentinel("{s}/refresh.stdout", .{dir_path}, 0);
        errdefer allocator.free(stdout_path);
        const stderr_path = try allocator.printSentinel("{s}/refresh.stderr", .{dir_path}, 0);
        errdefer allocator.free(stderr_path);

        _ = fflush(null);
        const saved_stdout = std.c.dup(std.posix.STDOUT_FILENO);
        if (saved_stdout == -1) return error.Unexpected;
        errdefer _ = std.c.close(saved_stdout);
        const saved_stderr = std.c.dup(std.posix.STDERR_FILENO);
        if (saved_stderr == -1) return error.Unexpected;
        errdefer _ = std.c.close(saved_stderr);

        const stdout_raw = std.c.open(stdout_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
        if (stdout_raw == -1) return error.Unexpected;
        const stdout_fd: std.posix.fd_t = @intCast(stdout_raw);
        errdefer _ = std.c.close(stdout_fd);
        const stderr_raw = std.c.open(stderr_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
        if (stderr_raw == -1) return error.Unexpected;
        const stderr_fd: std.posix.fd_t = @intCast(stderr_raw);
        errdefer _ = std.c.close(stderr_fd);

        if (std.c.dup2(stdout_fd, std.posix.STDOUT_FILENO) == -1) return error.Unexpected;
        errdefer _ = std.c.dup2(saved_stdout, std.posix.STDOUT_FILENO);
        if (std.c.dup2(stderr_fd, std.posix.STDERR_FILENO) == -1) return error.Unexpected;
        errdefer _ = std.c.dup2(saved_stderr, std.posix.STDERR_FILENO);

        return .{
            .allocator = allocator,
            .stdout_path = stdout_path,
            .stderr_path = stderr_path,
            .saved_stdout = saved_stdout,
            .saved_stderr = saved_stderr,
            .stdout_fd = stdout_fd,
            .stderr_fd = stderr_fd,
        };
    }

    fn end(self: *RefreshOutputCapture) void {
        if (self.ended) return;
        self.ended = true;
        _ = fflush(null);
        _ = std.c.dup2(self.saved_stdout, std.posix.STDOUT_FILENO);
        _ = std.c.dup2(self.saved_stderr, std.posix.STDERR_FILENO);
        _ = std.c.close(self.saved_stdout);
        _ = std.c.close(self.saved_stderr);
        _ = std.c.close(self.stdout_fd);
        _ = std.c.close(self.stderr_fd);
    }

    fn read(self: *const RefreshOutputCapture, io: std.Io) !RefreshOutput {
        return .{
            .stdout = try std.Io.Dir.cwd().readFileAlloc(io, self.stdout_path, self.allocator, .limited(8192)),
            .stderr = try std.Io.Dir.cwd().readFileAlloc(io, self.stderr_path, self.allocator, .limited(8192)),
        };
    }

    fn deinit(self: *RefreshOutputCapture) void {
        _ = std.c.unlink(self.stdout_path.ptr);
        _ = std.c.unlink(self.stderr_path.ptr);
        self.allocator.free(self.stdout_path);
        self.allocator.free(self.stderr_path);
    }
};

fn expectSilentRefreshOutput(output: RefreshOutput) !void {
    try std.testing.expectEqual(@as(usize, 0), output.stdout.len);
    try std.testing.expectEqual(@as(usize, 0), output.stderr.len);
}

fn expectPermittedRefreshFailureOutput(
    output: []const u8,
    participant: []const u8,
    forbidden: []const []const u8,
) !void {
    // A failure log is optional. If emitted, it identifies only the participant
    // and the public refresh error family, never durable contents or locations.
    if (output.len == 0) return;
    try std.testing.expect(std.mem.indexOf(u8, output, participant) != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "MemoryRefreshError") != null);
    for (forbidden) |term| {
        try std.testing.expect(std.mem.indexOf(u8, output, term) == null);
    }
}

fn expectSafeRefreshFailureOutput(
    output: RefreshOutput,
    participant: []const u8,
    forbidden: []const []const u8,
) !void {
    try expectPermittedRefreshFailureOutput(output.stdout, participant, forbidden);
    try expectPermittedRefreshFailureOutput(output.stderr, participant, forbidden);
}

const RefreshFactoryState = struct {
    fail_attempt: ?usize = null,
    failure_error: engine_mod.EngineError = error.OutOfMemory,
    attempt_count: usize = 0,
    created_count: usize = 0,
    destroyed_count: usize = 0,
    failure_induced: bool = false,
    observed_io: [2]?std.Io = .{ null, null },
};

fn refreshFactoryCreate(
    context: *anyopaque,
    config: engine_mod.EngineConfig,
    io: std.Io,
) engine_mod.EngineError!*Engine {
    const state: *RefreshFactoryState = @ptrCast(@alignCast(context));
    const attempt = state.attempt_count;
    state.attempt_count += 1;
    if (attempt < state.observed_io.len) state.observed_io[attempt] = io;
    if (state.fail_attempt) |fail_attempt| {
        if (attempt == fail_attempt) {
            state.failure_induced = true;
            return state.failure_error;
        }
    }
    const engine = try Engine.init(config, io);
    state.created_count += 1;
    return engine;
}

fn refreshFactoryDestroy(context: *anyopaque, engine: *Engine) void {
    const state: *RefreshFactoryState = @ptrCast(@alignCast(context));
    state.destroyed_count += 1;
    engine.deinit();
}

fn refreshTestFactory(state: *RefreshFactoryState) StagedEngineFactory {
    return .{
        .context = state,
        .create = refreshFactoryCreate,
        .destroy = refreshFactoryDestroy,
    };
}

test "memory registry refreshes stale participants from durable state before planning" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(std.testing.io, "default_kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, "default_data", .default_dir);
    try tmp.dir.createDir(std.testing.io, "default_entry", .default_dir);
    try tmp.dir.createDir(std.testing.io, "named", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "default_kb/base.pl",
        .data = ":- dynamic(default_base/1).\ndefault_base(origin).\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "default_entry/knowledge.pl",
        .data = ":- dynamic(noncanonical_default/1).\nnoncanonical_default(ignored).\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "named/knowledge.pl",
        .data = ":- dynamic(named_base/1).\nnamed_base(origin).\n",
    });

    const default_kb_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "default_kb", std.testing.allocator);
    defer std.testing.allocator.free(default_kb_dir);
    const default_data_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "default_data", std.testing.allocator);
    defer std.testing.allocator.free(default_data_dir);
    const default_entry_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "default_entry", std.testing.allocator);
    defer std.testing.allocator.free(default_entry_dir);
    const named_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "named", std.testing.allocator);
    defer std.testing.allocator.free(named_dir);
    const default_base_path = try tmp.dir.realPathFileAlloc(std.testing.io, "default_kb/base.pl", std.testing.allocator);
    defer std.testing.allocator.free(default_base_path);

    const default_engine = try Engine.init(.{}, std.testing.io);
    defer default_engine.deinit();
    try default_engine.loadFile(default_base_path);

    var default_manager = try PersistenceManager.init(
        std.testing.allocator,
        default_data_dir,
        default_kb_dir,
        std.testing.io,
    );
    defer default_manager.deinit();
    try default_manager.restore(default_engine);

    var registry = MemoryRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.mountShared(
        "default",
        default_entry_dir,
        .project,
        .rw,
        default_engine,
        std.testing.io,
    );
    try registry.mount("named", named_dir, .project, .rw, std.testing.io);

    const default_entry = registry.getMounted("default").?;
    const named_entry = registry.getMounted("named").?;
    const default_pointer = @intFromPtr(default_engine);
    const named_pointer = @intFromPtr(named_entry.engine);

    try default_entry.pm.journalMutation(.{
        .timestamp = 1,
        .clause = "noncanonical_default(wal)",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "default_kb/refresh_snapshot.pl",
        .data = ":- dynamic(default_snapshot/1).\ndefault_snapshot(checkpoint).\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "named/refresh_snapshot.pl",
        .data = ":- dynamic(named_snapshot/1).\nnamed_snapshot(checkpoint).\n",
    });
    try default_manager.journalMutation(.{
        .timestamp = 2,
        .clause = "serial_default(predecessor)",
    });
    try named_entry.pm.journalMutation(.{
        .timestamp = 2,
        .clause = "serial_named(predecessor)",
    });

    try expectRefreshQueryCount(default_engine, "serial_default(predecessor)", 0);
    try expectRefreshQueryCount(named_entry.engine, "serial_named(predecessor)", 0);

    var first_output = try RefreshOutputCapture.begin(std.testing.allocator, default_kb_dir);
    defer first_output.deinit();
    defer first_output.end();
    const first_refresh: void = try registry.refreshFromDurableState(
        default_engine,
        &default_manager,
        default_kb_dir,
        std.testing.io,
    );
    _ = first_refresh;
    first_output.end();
    const first_output_data = try first_output.read(std.testing.io);
    defer std.testing.allocator.free(first_output_data.stdout);
    defer std.testing.allocator.free(first_output_data.stderr);
    try expectSilentRefreshOutput(first_output_data);

    try std.testing.expectEqual(default_pointer, @intFromPtr(default_engine));
    try std.testing.expectEqual(named_pointer, @intFromPtr(registry.getMounted("named").?.engine));
    try std.testing.expect(registry.getMounted("default").?.engine == default_engine);
    try expectRefreshQueryCount(default_engine, "default_base(origin)", 1);
    try expectRefreshQueryCount(default_engine, "default_snapshot(checkpoint)", 1);
    try expectRefreshQueryCount(default_engine, "serial_default(predecessor)", 1);
    try expectRefreshQueryCount(default_engine, "noncanonical_default(_)", 0);
    try expectRefreshQueryCount(named_entry.engine, "named_base(origin)", 1);
    try expectRefreshQueryCount(named_entry.engine, "named_snapshot(checkpoint)", 1);
    try expectRefreshQueryCount(named_entry.engine, "serial_named(predecessor)", 1);

    const default_advance = [_]JournalEntry{
        .{ .timestamp = 3, .op = .retractall, .clause = "serial_default(_)" },
        .{ .timestamp = 3, .clause = "serial_default(successor)" },
    };
    const named_advance = [_]JournalEntry{
        .{ .timestamp = 3, .op = .retractall, .clause = "serial_named(_)" },
        .{ .timestamp = 3, .clause = "serial_named(successor)" },
    };
    try default_manager.journalMutations(&default_advance);
    try named_entry.pm.journalMutations(&named_advance);

    var second_output = try RefreshOutputCapture.begin(std.testing.allocator, default_kb_dir);
    defer second_output.deinit();
    defer second_output.end();
    const second_refresh: void = try registry.refreshFromDurableState(
        default_engine,
        &default_manager,
        default_kb_dir,
        std.testing.io,
    );
    _ = second_refresh;
    second_output.end();
    const second_output_data = try second_output.read(std.testing.io);
    defer std.testing.allocator.free(second_output_data.stdout);
    defer std.testing.allocator.free(second_output_data.stderr);
    try expectSilentRefreshOutput(second_output_data);

    try std.testing.expectEqual(default_pointer, @intFromPtr(default_engine));
    try std.testing.expectEqual(named_pointer, @intFromPtr(registry.getMounted("named").?.engine));
    try expectRefreshQueryCount(default_engine, "serial_default(predecessor)", 0);
    try expectRefreshQueryCount(default_engine, "serial_default(successor)", 1);
    try expectRefreshQueryCount(named_entry.engine, "serial_named(predecessor)", 0);
    try expectRefreshQueryCount(named_entry.engine, "serial_named(successor)", 1);

    try default_engine.assertFact("post_refresh_default(ready)");
    try named_entry.engine.assertFact("post_refresh_named(ready)");
    try expectRefreshQueryCount(default_engine, "post_refresh_default(ready)", 1);
    try expectRefreshQueryCount(named_entry.engine, "post_refresh_named(ready)", 1);
}

test "memory registry preserves live engines when staged refresh fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var target_threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer target_threaded.deinit();
    const target_io = target_threaded.io();

    try tmp.dir.createDir(std.testing.io, "default_kb", .default_dir);
    try tmp.dir.createDir(std.testing.io, "default_data", .default_dir);
    try tmp.dir.createDir(std.testing.io, "default_entry", .default_dir);
    try tmp.dir.createDir(std.testing.io, "zeta", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "default_kb/base.pl",
        .data = ":- dynamic(default_base/1).\ndefault_base(stable).\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zeta/knowledge.pl",
        .data = ":- dynamic(named_base/1).\nnamed_base(stable).\n",
    });

    const default_kb_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "default_kb", std.testing.allocator);
    defer std.testing.allocator.free(default_kb_dir);
    const default_data_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "default_data", std.testing.allocator);
    defer std.testing.allocator.free(default_data_dir);
    const default_entry_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "default_entry", std.testing.allocator);
    defer std.testing.allocator.free(default_entry_dir);
    const named_dir = try tmp.dir.realPathFileAlloc(std.testing.io, "zeta", std.testing.allocator);
    defer std.testing.allocator.free(named_dir);
    const default_base_path = try tmp.dir.realPathFileAlloc(std.testing.io, "default_kb/base.pl", std.testing.allocator);
    defer std.testing.allocator.free(default_base_path);

    const default_engine = try Engine.init(.{}, target_io);
    defer default_engine.deinit();
    try default_engine.loadFile(default_base_path);
    try default_engine.assertFact("live_default(retained)");

    var default_manager = try PersistenceManager.init(
        std.testing.allocator,
        default_data_dir,
        default_kb_dir,
        target_io,
    );
    defer default_manager.deinit();

    var registry = MemoryRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.mountShared(
        "default",
        default_entry_dir,
        .project,
        .rw,
        default_engine,
        target_io,
    );
    try registry.mount("zeta", named_dir, .project, .rw, target_io);
    const named_entry = registry.getMounted("zeta").?;
    try named_entry.engine.assertFact("live_named(retained)");

    const default_pointer = @intFromPtr(default_engine);
    const named_pointer = @intFromPtr(named_entry.engine);
    const default_handle = default_engine.handle;
    const named_handle = named_entry.engine.handle;

    try default_manager.journalMutation(.{
        .timestamp = 1,
        .clause = "durable_default(replacement)",
    });
    try tmp.dir.deleteFile(std.testing.io, "zeta/knowledge.pl");

    var failure_output = try RefreshOutputCapture.begin(std.testing.allocator, default_kb_dir);
    defer failure_output.deinit();
    defer failure_output.end();
    try std.testing.expectError(
        MemoryRefreshError.ReconstructionFailed,
        registry.refreshFromDurableState(
            default_engine,
            &default_manager,
            default_kb_dir,
            std.testing.io,
        ),
    );
    const forbidden_failure_output = [_][]const u8{
        default_kb_dir,
        default_data_dir,
        default_entry_dir,
        named_dir,
        "default_base",
        "named_base",
        "durable_default",
        "live_default",
        "live_named",
        "knowledge.pl",
        "base.pl",
    };
    failure_output.end();
    const failure_output_data = try failure_output.read(std.testing.io);
    defer std.testing.allocator.free(failure_output_data.stdout);
    defer std.testing.allocator.free(failure_output_data.stderr);
    try expectSafeRefreshFailureOutput(failure_output_data, "zeta", &forbidden_failure_output);
    try std.testing.expectEqual(default_pointer, @intFromPtr(default_engine));
    try std.testing.expectEqual(named_pointer, @intFromPtr(registry.getMounted("zeta").?.engine));
    try std.testing.expectEqual(default_handle, default_engine.handle);
    try std.testing.expectEqual(named_handle, named_entry.engine.handle);
    try expectRefreshQueryCount(default_engine, "live_default(retained)", 1);
    try expectRefreshQueryCount(named_entry.engine, "live_named(retained)", 1);
    try expectRefreshQueryCount(default_engine, "durable_default(replacement)", 0);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "zeta/knowledge.pl",
        .data = ":- dynamic(named_base/1).\nnamed_base(stable).\n",
    });

    const default_handle_before_degraded = default_engine.handle;
    const named_handle_before_degraded = named_entry.engine.handle;
    named_entry.pm.status = .degraded;
    const degraded_refresh = registry.refreshFromDurableState(
        default_engine,
        &default_manager,
        default_kb_dir,
        std.testing.io,
    );
    named_entry.pm.status = .active;
    try std.testing.expectError(MemoryRefreshError.ReconstructionFailed, degraded_refresh);
    try std.testing.expectEqual(default_handle_before_degraded, default_engine.handle);
    try std.testing.expectEqual(named_handle_before_degraded, named_entry.engine.handle);
    try expectRefreshQueryCount(default_engine, "live_default(retained)", 1);
    try expectRefreshQueryCount(named_entry.engine, "live_named(retained)", 1);
    try expectRefreshQueryCount(default_engine, "durable_default(replacement)", 0);

    var factory_state = RefreshFactoryState{};
    registry.staged_engine_factory = refreshTestFactory(&factory_state);
    defer registry.staged_engine_factory = null;
    const counted_refresh: void = try registry.refreshFromDurableState(
        default_engine,
        &default_manager,
        default_kb_dir,
        std.testing.io,
    );
    _ = counted_refresh;
    try std.testing.expectEqual(@as(usize, 2), factory_state.attempt_count);
    try std.testing.expectEqual(@as(usize, 2), factory_state.created_count);
    try std.testing.expectEqual(factory_state.created_count, factory_state.destroyed_count);
    for (factory_state.observed_io) |observed| {
        try std.testing.expect(observed != null);
        try std.testing.expectEqual(target_io.userdata, observed.?.userdata);
        try std.testing.expectEqual(target_io.vtable, observed.?.vtable);
    }

    try default_engine.assertFact("oom_default(retained)");
    try named_entry.engine.assertFact("oom_named(retained)");
    try default_manager.journalMutation(.{
        .timestamp = 2,
        .clause = "durable_default(after_failure)",
    });
    try named_entry.pm.journalMutation(.{
        .timestamp = 2,
        .clause = "durable_named(after_failure)",
    });

    const default_handle_before_oom = default_engine.handle;
    const named_handle_before_oom = named_entry.engine.handle;
    factory_state = .{ .fail_attempt = 1, .failure_error = error.InitFailed };
    try std.testing.expectError(
        MemoryRefreshError.ReconstructionFailed,
        registry.refreshFromDurableState(
            default_engine,
            &default_manager,
            default_kb_dir,
            std.testing.io,
        ),
    );
    try std.testing.expect(factory_state.failure_induced);
    try std.testing.expectEqual(@as(usize, 2), factory_state.attempt_count);
    try std.testing.expectEqual(@as(usize, 1), factory_state.created_count);
    try std.testing.expectEqual(factory_state.created_count, factory_state.destroyed_count);
    try std.testing.expectEqual(default_handle_before_oom, default_engine.handle);
    try std.testing.expectEqual(named_handle_before_oom, named_entry.engine.handle);
    try expectRefreshQueryCount(default_engine, "oom_default(retained)", 1);
    try expectRefreshQueryCount(named_entry.engine, "oom_named(retained)", 1);
    try expectRefreshQueryCount(default_engine, "durable_default(after_failure)", 0);
    try expectRefreshQueryCount(named_entry.engine, "durable_named(after_failure)", 0);

    factory_state = .{ .fail_attempt = 1 };
    try std.testing.expectError(
        MemoryRefreshError.OutOfMemory,
        registry.refreshFromDurableState(
            default_engine,
            &default_manager,
            default_kb_dir,
            std.testing.io,
        ),
    );
    try std.testing.expect(factory_state.failure_induced);
    try std.testing.expectEqual(@as(usize, 2), factory_state.attempt_count);
    try std.testing.expectEqual(@as(usize, 1), factory_state.created_count);
    try std.testing.expectEqual(factory_state.created_count, factory_state.destroyed_count);
    try std.testing.expectEqual(default_pointer, @intFromPtr(default_engine));
    try std.testing.expectEqual(named_pointer, @intFromPtr(registry.getMounted("zeta").?.engine));
    try std.testing.expectEqual(default_handle_before_oom, default_engine.handle);
    try std.testing.expectEqual(named_handle_before_oom, named_entry.engine.handle);
    try expectRefreshQueryCount(default_engine, "oom_default(retained)", 1);
    try expectRefreshQueryCount(named_entry.engine, "oom_named(retained)", 1);
    try expectRefreshQueryCount(default_engine, "durable_default(after_failure)", 0);
    try expectRefreshQueryCount(named_entry.engine, "durable_named(after_failure)", 0);

    const recovered_refresh: void = try registry.refreshFromDurableState(
        default_engine,
        &default_manager,
        default_kb_dir,
        std.testing.io,
    );
    _ = recovered_refresh;
    try std.testing.expectEqual(default_pointer, @intFromPtr(default_engine));
    try std.testing.expectEqual(named_pointer, @intFromPtr(registry.getMounted("zeta").?.engine));
    try expectRefreshQueryCount(default_engine, "oom_default(retained)", 0);
    try expectRefreshQueryCount(named_entry.engine, "oom_named(retained)", 0);
    try expectRefreshQueryCount(default_engine, "durable_default(after_failure)", 1);
    try expectRefreshQueryCount(named_entry.engine, "durable_named(after_failure)", 1);
}
