const std = @import("std");
const engine_mod = @import("../prolog/engine.zig");
const PersistenceManager = @import("../persistence/manager.zig").PersistenceManager;

const is_test_root = @import("root") == @This();

pub const SnapshotTimestampPolicy = enum {
    embedded_then_mtime,
    mtime_only,
};

pub const TimestampFailurePolicy = enum {
    strict,
    null_on_error,
};

pub const SnapshotMetadataError = error{
    OutOfMemory,
    SnapshotEnumerationFailed,
    SnapshotInspectionFailed,
};

pub const KnowledgeStateError = engine_mod.EngineError || SnapshotMetadataError;

const AssumptionQueryDispatch = struct {
    context: *anyopaque,
    queryFn: *const fn (*anyopaque, []const u8) engine_mod.EngineError!engine_mod.QueryResult,
};

const SnapshotListDispatch = struct {
    context: *anyopaque,
    listFn: *const fn (*anyopaque, std.mem.Allocator, *PersistenceManager) anyerror![][]const u8,
};

const SnapshotInspectionDispatch = struct {
    context: *anyopaque,
    inspectFn: *const fn (
        *anyopaque,
        std.Io,
        std.mem.Allocator,
        *PersistenceManager,
        []const u8,
        SnapshotTimestampPolicy,
    ) anyerror!?[]u8,
};

const SnapshotMetadataDispatch = struct {
    list: SnapshotListDispatch,
    inspect: SnapshotInspectionDispatch,
};

const KnowledgeStateDispatch = struct {
    assumptions: AssumptionQueryDispatch,
    snapshots: SnapshotMetadataDispatch,
};

pub const AssumptionMetadata = struct {
    names: [][]u8,

    pub fn deinit(self: *AssumptionMetadata, allocator: std.mem.Allocator) void {
        for (self.names) |name| allocator.free(name);
        allocator.free(self.names);
    }
};

pub const SnapshotMetadata = struct {
    count: usize,
    latest: ?[]u8,
    latest_at: ?[]u8,

    pub fn deinit(self: *SnapshotMetadata, allocator: std.mem.Allocator) void {
        if (self.latest) |latest| allocator.free(latest);
        if (self.latest_at) |latest_at| allocator.free(latest_at);
    }
};

pub const KbState = struct {
    empty: bool,
    predicates_count: usize,
    facts_count: usize,
    assumptions_count: usize,
    last_snapshot: ?[]u8,
    last_snapshot_at: ?[]u8,

    pub fn deinit(self: *KbState, allocator: std.mem.Allocator) void {
        if (self.last_snapshot) |last_snapshot| allocator.free(last_snapshot);
        if (self.last_snapshot_at) |last_snapshot_at| allocator.free(last_snapshot_at);
    }
};

pub fn collectAssumptions(
    engine: *engine_mod.Engine,
    allocator: std.mem.Allocator,
) engine_mod.EngineError!AssumptionMetadata {
    return collectAssumptionsWithDispatch(allocator, .{
        .context = engine,
        .queryFn = queryEngine,
    });
}

fn collectAssumptionsWithDispatch(
    allocator: std.mem.Allocator,
    dispatch: AssumptionQueryDispatch,
) engine_mod.EngineError!AssumptionMetadata {
    var result = try dispatch.queryFn(
        dispatch.context,
        "findall(Name,(tms_justification(_,Name),atom(Name)),Names)",
    );
    defer result.deinit();

    if (result.solutions.len != 1) return engine_mod.EngineError.QueryFailed;
    const names_term = result.solutions[0].bindings.get("Names") orelse
        return engine_mod.EngineError.QueryFailed;
    const items = switch (names_term) {
        .list => |list| list,
        else => return engine_mod.EngineError.QueryFailed,
    };

    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }

    for (items) |item| {
        const atom = switch (item) {
            .atom => |value| value,
            else => return engine_mod.EngineError.QueryFailed,
        };

        var duplicate = false;
        for (names.items) |name| {
            if (std.mem.eql(u8, name, atom)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;

        const owned = allocator.dupe(u8, atom) catch
            return engine_mod.EngineError.OutOfMemory;
        errdefer allocator.free(owned);
        names.append(allocator, owned) catch
            return engine_mod.EngineError.OutOfMemory;
    }

    return .{
        .names = names.toOwnedSlice(allocator) catch
            return engine_mod.EngineError.OutOfMemory,
    };
}

pub fn collectSnapshotMetadata(
    io: std.Io,
    allocator: std.mem.Allocator,
    persistence: *PersistenceManager,
    timestamp_policy: SnapshotTimestampPolicy,
    failure_policy: TimestampFailurePolicy,
) SnapshotMetadataError!SnapshotMetadata {
    return collectSnapshotMetadataWithDispatch(
        io,
        allocator,
        persistence,
        timestamp_policy,
        failure_policy,
        .{
            .list = .{ .context = persistence, .listFn = listPersistenceSnapshots },
            .inspect = .{ .context = persistence, .inspectFn = inspectPersistenceSnapshot },
        },
    );
}

fn collectSnapshotMetadataWithDispatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    persistence: *PersistenceManager,
    timestamp_policy: SnapshotTimestampPolicy,
    failure_policy: TimestampFailurePolicy,
    dispatch: SnapshotMetadataDispatch,
) SnapshotMetadataError!SnapshotMetadata {
    const snapshots = dispatch.list.listFn(
        dispatch.list.context,
        allocator,
        persistence,
    ) catch |err| switch (err) {
        error.OutOfMemory => return SnapshotMetadataError.OutOfMemory,
        else => return SnapshotMetadataError.SnapshotEnumerationFailed,
    };
    defer {
        for (snapshots) |name| allocator.free(name);
        allocator.free(snapshots);
    }

    if (snapshots.len == 0) {
        return .{ .count = 0, .latest = null, .latest_at = null };
    }

    std.mem.sort([]const u8, snapshots, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    const latest_filename = snapshots[snapshots.len - 1];
    const normalized = if (std.mem.endsWith(u8, latest_filename, ".pl"))
        latest_filename[0 .. latest_filename.len - 3]
    else
        latest_filename;
    const latest = allocator.dupe(u8, normalized) catch
        return SnapshotMetadataError.OutOfMemory;
    errdefer allocator.free(latest);

    const latest_at = dispatch.inspect.inspectFn(
        dispatch.inspect.context,
        io,
        allocator,
        persistence,
        latest_filename,
        timestamp_policy,
    ) catch |err| switch (err) {
        error.OutOfMemory => return SnapshotMetadataError.OutOfMemory,
        else => switch (failure_policy) {
            .strict => return SnapshotMetadataError.SnapshotInspectionFailed,
            .null_on_error => null,
        },
    };
    errdefer if (latest_at) |timestamp| allocator.free(timestamp);

    return .{
        .count = snapshots.len,
        .latest = latest,
        .latest_at = latest_at,
    };
}

pub fn collectKnowledgeState(
    io: std.Io,
    allocator: std.mem.Allocator,
    engine: *engine_mod.Engine,
    persistence: *PersistenceManager,
    timestamp_policy: SnapshotTimestampPolicy,
    failure_policy: TimestampFailurePolicy,
) KnowledgeStateError!KbState {
    return collectKnowledgeStateWithDispatch(
        io,
        allocator,
        engine,
        persistence,
        timestamp_policy,
        failure_policy,
        .{
            .assumptions = .{ .context = engine, .queryFn = queryEngine },
            .snapshots = .{
                .list = .{ .context = persistence, .listFn = listPersistenceSnapshots },
                .inspect = .{ .context = persistence, .inspectFn = inspectPersistenceSnapshot },
            },
        },
    );
}

fn collectKnowledgeStateWithDispatch(
    io: std.Io,
    allocator: std.mem.Allocator,
    engine: *engine_mod.Engine,
    persistence: *PersistenceManager,
    timestamp_policy: SnapshotTimestampPolicy,
    failure_policy: TimestampFailurePolicy,
    dispatch: KnowledgeStateDispatch,
) KnowledgeStateError!KbState {
    // Keep the named predicate-discovery dependency local to this aggregate
    // collector. Consumers of the independent metadata collectors therefore do
    // not need to register it in their test root.
    var predicates = try @import("tool_clause_utils").discoverPredicates(engine, allocator);
    defer predicates.deinit(allocator);

    var facts_count: usize = 0;
    for (predicates.entries.items) |entry| {
        facts_count += entry.fact_count;
    }

    var assumptions = try collectAssumptionsWithDispatch(allocator, dispatch.assumptions);
    defer assumptions.deinit(allocator);

    var snapshots = try collectSnapshotMetadataWithDispatch(
        io,
        allocator,
        persistence,
        timestamp_policy,
        failure_policy,
        dispatch.snapshots,
    );
    defer snapshots.deinit(allocator);

    const last_snapshot = snapshots.latest;
    snapshots.latest = null;
    const last_snapshot_at = snapshots.latest_at;
    snapshots.latest_at = null;

    return .{
        .empty = facts_count == 0 and assumptions.names.len == 0,
        .predicates_count = predicates.entries.items.len,
        .facts_count = facts_count,
        .assumptions_count = assumptions.names.len,
        .last_snapshot = last_snapshot,
        .last_snapshot_at = last_snapshot_at,
    };
}

fn queryEngine(context: *anyopaque, goal: []const u8) engine_mod.EngineError!engine_mod.QueryResult {
    const engine: *engine_mod.Engine = @ptrCast(@alignCast(context));
    return engine.query(goal);
}

fn listPersistenceSnapshots(
    _: *anyopaque,
    allocator: std.mem.Allocator,
    persistence: *PersistenceManager,
) anyerror![][]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const listed = try persistence.listSnapshots(arena.allocator());
    var owned: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (owned.items) |name| allocator.free(name);
        owned.deinit(allocator);
    }

    for (listed) |name| {
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        try owned.append(allocator, copy);
    }
    return owned.toOwnedSlice(allocator);
}

fn inspectPersistenceSnapshot(
    _: *anyopaque,
    io: std.Io,
    allocator: std.mem.Allocator,
    persistence: *PersistenceManager,
    filename: []const u8,
    timestamp_policy: SnapshotTimestampPolicy,
) anyerror!?[]u8 {
    const path = try std.fs.path.join(allocator, &.{ persistence.snapshot_dir_path, filename });
    defer allocator.free(path);

    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    if (timestamp_policy == .embedded_then_mtime) {
        var header_buf: [128]u8 = undefined;
        const bytes_read = try file.readPositional(io, &.{header_buf[0..]}, 0);
        const header = header_buf[0..bytes_read];
        const prefix = "%% zpm snapshot ";
        if (std.mem.startsWith(u8, header, prefix)) {
            const line_end = std.mem.indexOfScalar(u8, header, '\n') orelse header.len;
            const epoch_text = std.mem.trimEnd(u8, header[prefix.len..line_end], "\r");
            if (std.fmt.parseInt(i64, epoch_text, 10)) |epoch_seconds| {
                return try formatIso8601(
                    allocator,
                    @as(i128, epoch_seconds) * std.time.ns_per_s,
                );
            } else |_| {}
        }
    }

    const stat = try file.stat(io);
    return try formatIso8601(allocator, stat.mtime.nanoseconds);
}

const max_iso8601_epoch_seconds: i128 = 253_402_300_799;

fn formatIso8601(
    allocator: std.mem.Allocator,
    timestamp_ns: i128,
) error{ OutOfMemory, TimestampOutOfRange }![]u8 {
    const seconds_value = @divFloor(timestamp_ns, std.time.ns_per_s);
    if (seconds_value < 0 or seconds_value > max_iso8601_epoch_seconds) {
        return error.TimestampOutOfRange;
    }
    const seconds: u64 = @intCast(seconds_value);
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return allocator.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

fn initTestPersistence(tmp: *std.testing.TmpDir) !PersistenceManager {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const path = path_buf[0..path_len];
    return PersistenceManager.init(std.testing.allocator, path, path, std.testing.io);
}

fn writeTestSnapshot(
    tmp: *std.testing.TmpDir,
    name: []const u8,
    content: []const u8,
    mtime_seconds: i64,
) !void {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = content });
    try tmp.dir.setTimestamps(std.testing.io, name, .{
        .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds(
            @as(i96, mtime_seconds) * std.time.ns_per_s,
        ) },
    });
}

fn failAssumptionQuery(
    _: *anyopaque,
    _: []const u8,
) engine_mod.EngineError!engine_mod.QueryResult {
    return error.QueryFailed;
}

fn failSnapshotList(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: *PersistenceManager,
) anyerror![][]const u8 {
    return error.TestSnapshotListFailure;
}

fn failSnapshotInspection(
    _: *anyopaque,
    _: std.Io,
    _: std.mem.Allocator,
    _: *PersistenceManager,
    _: []const u8,
    _: SnapshotTimestampPolicy,
) anyerror!?[]u8 {
    return error.TestSnapshotInspectionFailure;
}

fn malformedAssumptionAggregate(
    _: *anyopaque,
    _: []const u8,
) engine_mod.EngineError!engine_mod.QueryResult {
    const solutions = std.testing.allocator.alloc(engine_mod.Solution, 1) catch
        return engine_mod.EngineError.OutOfMemory;
    solutions[0] = .{
        .bindings = std.StringHashMap(engine_mod.Term).init(std.testing.allocator),
        .allocator = std.testing.allocator,
    };
    return .{ .solutions = solutions, .allocator = std.testing.allocator };
}

test "knowledge state counts facts and distinct assumptions" {
    if (comptime !is_test_root) return;

    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();

    try engine.assertFact("inventory(alpha)");
    try engine.assertFact("inventory(alpha)");
    try engine.assert("inventory(X) :- source(X)");
    try engine.assertFact("source(alpha)");

    var name_buf: [64]u8 = undefined;
    var clause_buf: [160]u8 = undefined;
    for (0..101) |index| {
        const name = try std.fmt.bufPrint(&name_buf, "assumption_{d:0>3}", .{index});
        const clause = try std.fmt.bufPrint(
            &clause_buf,
            "tms_justification(inventory(alpha), {s})",
            .{name},
        );
        try engine.assertFact(clause);
    }
    try engine.assertFact("tms_justification(inventory(alpha), assumption_000)");

    var assumptions = try collectAssumptions(engine, std.testing.allocator);
    defer assumptions.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 101), assumptions.names.len);
    for (assumptions.names, 0..) |name, index| {
        const expected = try std.fmt.bufPrint(&name_buf, "assumption_{d:0>3}", .{index});
        if (!std.mem.eql(u8, expected, name)) return error.UnexpectedAssumptionOrder;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSnapshot(&tmp, "knowledge-state.pl", "%% zpm snapshot 1710000000\n", 1_700_000_000);
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var output_capture = engine_mod.Capture.init(std.testing.allocator);
    try output_capture.begin(true);
    errdefer output_capture.end();
    var state = try collectKnowledgeState(
        std.testing.io,
        std.testing.allocator,
        engine,
        &persistence,
        .embedded_then_mtime,
        .strict,
    );
    defer state.deinit(std.testing.allocator);
    const captured_stdout = try output_capture.readAndReset();
    defer std.testing.allocator.free(captured_stdout);
    const captured_stderr = try output_capture.readStderr();
    defer std.testing.allocator.free(captured_stderr);
    output_capture.end();

    try std.testing.expectEqualStrings("", captured_stdout);
    try std.testing.expectEqualStrings("", captured_stderr);

    try std.testing.expect(!state.empty);
    try std.testing.expectEqual(@as(usize, 2), state.predicates_count);
    try std.testing.expectEqual(@as(usize, 3), state.facts_count);
    try std.testing.expectEqual(@as(usize, 101), state.assumptions_count);
    try std.testing.expectEqualStrings("knowledge-state", state.last_snapshot orelse return error.MissingLastSnapshot);
    try std.testing.expectEqualStrings("2024-03-09T16:00:00Z", state.last_snapshot_at orelse return error.MissingLastSnapshotTimestamp);
}

test "knowledge state treats rule-only predicates as empty" {
    if (comptime !is_test_root) return;

    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assert("derived(X) :- source(X)");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var state = try collectKnowledgeState(
        std.testing.io,
        std.testing.allocator,
        engine,
        &persistence,
        .embedded_then_mtime,
        .strict,
    );
    defer state.deinit(std.testing.allocator);

    try std.testing.expect(state.empty);
    try std.testing.expectEqual(@as(usize, 1), state.predicates_count);
    try std.testing.expectEqual(@as(usize, 0), state.facts_count);
    try std.testing.expectEqual(@as(usize, 0), state.assumptions_count);
}

test "knowledge state propagates assumption query failure" {
    if (comptime !is_test_root) return;

    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("stable(alpha)");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    try std.testing.expectError(
        engine_mod.EngineError.QueryFailed,
        collectKnowledgeStateWithDispatch(
            std.testing.io,
            std.testing.allocator,
            engine,
            &persistence,
            .embedded_then_mtime,
            .strict,
            .{
                .assumptions = .{ .context = engine, .queryFn = failAssumptionQuery },
                .snapshots = .{
                    .list = .{ .context = &persistence, .listFn = listPersistenceSnapshots },
                    .inspect = .{ .context = &persistence, .inspectFn = inspectPersistenceSnapshot },
                },
            },
        ),
    );

    try std.testing.expectError(
        engine_mod.EngineError.QueryFailed,
        collectAssumptionsWithDispatch(std.testing.allocator, .{
            .context = engine,
            .queryFn = malformedAssumptionAggregate,
        }),
    );
}

test "knowledge state preserves predicate discovery failure" {
    if (comptime !is_test_root) return;

    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    const saved_handle = engine.handle;
    engine.handle = null;
    defer engine.handle = saved_handle;

    try std.testing.expectError(
        engine_mod.EngineError.QueryFailed,
        collectKnowledgeState(
            std.testing.io,
            std.testing.allocator,
            engine,
            &persistence,
            .embedded_then_mtime,
            .strict,
        ),
    );
}

test "knowledge state preserves snapshot enumeration failure" {
    if (comptime !is_test_root) return;

    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    try std.testing.expectError(
        SnapshotMetadataError.SnapshotEnumerationFailed,
        collectKnowledgeStateWithDispatch(
            std.testing.io,
            std.testing.allocator,
            engine,
            &persistence,
            .embedded_then_mtime,
            .strict,
            .{
                .assumptions = .{ .context = engine, .queryFn = queryEngine },
                .snapshots = .{
                    .list = .{ .context = &persistence, .listFn = failSnapshotList },
                    .inspect = .{ .context = &persistence, .inspectFn = inspectPersistenceSnapshot },
                },
            },
        ),
    );
}

test "knowledge state preserves snapshot inspection failure" {
    if (comptime !is_test_root) return;

    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSnapshot(&tmp, "selected.pl", "%% zpm snapshot 1710000000\n", 1_700_000_000);
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    try std.testing.expectError(
        SnapshotMetadataError.SnapshotInspectionFailed,
        collectKnowledgeStateWithDispatch(
            std.testing.io,
            std.testing.allocator,
            engine,
            &persistence,
            .embedded_then_mtime,
            .strict,
            .{
                .assumptions = .{ .context = engine, .queryFn = queryEngine },
                .snapshots = .{
                    .list = .{ .context = &persistence, .listFn = listPersistenceSnapshots },
                    .inspect = .{ .context = &persistence, .inspectFn = failSnapshotInspection },
                },
            },
        ),
    );
}

test "snapshot metadata selects the lexicographically latest snapshot and normalizes its name" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSnapshot(&tmp, "zeta.pl.pl", "%% zpm snapshot 1710000000\n", 1_700_000_000);
    try writeTestSnapshot(&tmp, "alpha.pl", "%% zpm snapshot 1700000000\n", 1_690_000_000);
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var metadata = try collectSnapshotMetadata(
        std.testing.io,
        std.testing.allocator,
        &persistence,
        .embedded_then_mtime,
        .strict,
    );
    defer metadata.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), metadata.count);
    const latest = metadata.latest orelse return error.MissingLatestSnapshot;
    if (!std.mem.eql(u8, "zeta.pl", latest)) return error.UnexpectedLatestSnapshot;
}

test "snapshot metadata prefers embedded creation time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSnapshot(&tmp, "embedded.pl", "%% zpm snapshot 1710000000\n", 1_700_000_000);
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var metadata = try collectSnapshotMetadata(
        std.testing.io,
        std.testing.allocator,
        &persistence,
        .embedded_then_mtime,
        .strict,
    );
    defer metadata.deinit(std.testing.allocator);

    const latest_at = metadata.latest_at orelse return error.MissingLatestSnapshotTimestamp;
    try std.testing.expectEqualStrings("2024-03-09T16:00:00Z", latest_at);

    var mtime_only_metadata = try collectSnapshotMetadata(
        std.testing.io,
        std.testing.allocator,
        &persistence,
        .mtime_only,
        .strict,
    );
    defer mtime_only_metadata.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "2023-11-14T22:13:20Z",
        mtime_only_metadata.latest_at orelse return error.MissingMtimeOnlyTimestamp,
    );
}

test "snapshot metadata falls back to file modification time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSnapshot(&tmp, "fallback.pl", "fallback(alpha).\n", 1_700_000_000);
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var metadata = try collectSnapshotMetadata(
        std.testing.io,
        std.testing.allocator,
        &persistence,
        .embedded_then_mtime,
        .strict,
    );
    defer metadata.deinit(std.testing.allocator);

    const latest_at = metadata.latest_at orelse return error.MissingLatestSnapshotTimestamp;
    try std.testing.expectEqualStrings("2023-11-14T22:13:20Z", latest_at);
}

test "snapshot metadata reports an absent snapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var metadata = try collectSnapshotMetadata(
        std.testing.io,
        std.testing.allocator,
        &persistence,
        .embedded_then_mtime,
        .strict,
    );
    defer metadata.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 0), metadata.count);
    try std.testing.expectEqual(@as(?[]u8, null), metadata.latest);
    try std.testing.expectEqual(@as(?[]u8, null), metadata.latest_at);
}

test "snapshot metadata propagates snapshot enumeration failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    try std.testing.expectError(
        SnapshotMetadataError.SnapshotEnumerationFailed,
        collectSnapshotMetadataWithDispatch(
            std.testing.io,
            std.testing.allocator,
            &persistence,
            .embedded_then_mtime,
            .strict,
            .{
                .list = .{ .context = &persistence, .listFn = failSnapshotList },
                .inspect = .{ .context = &persistence, .inspectFn = inspectPersistenceSnapshot },
            },
        ),
    );
}

test "snapshot metadata propagates snapshot inspection failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSnapshot(&tmp, "selected.pl", "%% zpm snapshot 1710000000\n", 1_700_000_000);
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var output_capture = engine_mod.Capture.init(std.testing.allocator);
    try output_capture.begin(true);
    errdefer output_capture.end();
    const inspection_result = collectSnapshotMetadataWithDispatch(
        std.testing.io,
        std.testing.allocator,
        &persistence,
        .embedded_then_mtime,
        .strict,
        .{
            .list = .{ .context = &persistence, .listFn = listPersistenceSnapshots },
            .inspect = .{ .context = &persistence, .inspectFn = failSnapshotInspection },
        },
    );
    const captured_stdout = try output_capture.readAndReset();
    defer std.testing.allocator.free(captured_stdout);
    const captured_stderr = try output_capture.readStderr();
    defer std.testing.allocator.free(captured_stderr);
    output_capture.end();

    try std.testing.expectError(SnapshotMetadataError.SnapshotInspectionFailed, inspection_result);
    try std.testing.expectEqualStrings("", captured_stdout);
    try std.testing.expectEqualStrings("", captured_stderr);

    var degraded_metadata = try collectSnapshotMetadataWithDispatch(
        std.testing.io,
        std.testing.allocator,
        &persistence,
        .embedded_then_mtime,
        .null_on_error,
        .{
            .list = .{ .context = &persistence, .listFn = listPersistenceSnapshots },
            .inspect = .{ .context = &persistence, .inspectFn = failSnapshotInspection },
        },
    );
    defer degraded_metadata.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), degraded_metadata.count);
    try std.testing.expectEqualStrings("selected", degraded_metadata.latest orelse return error.MissingLatestSnapshot);
    try std.testing.expectEqual(@as(?[]u8, null), degraded_metadata.latest_at);
}

test "assumption collection preserves out of memory after partial ownership" {
    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("tms_justification(stable(alpha), first_assumption)");
    try engine.assertFact("tms_justification(stable(beta), second_assumption)");

    var reached_success = false;
    var observed_partial_failure = false;
    for (0..128) |failure_point| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = failure_point,
        });
        const result = collectAssumptions(engine, failing.allocator());
        if (result) |metadata_value| {
            var metadata = metadata_value;
            metadata.deinit(failing.allocator());
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            reached_success = true;
            break;
        } else |actual| {
            try std.testing.expectEqual(engine_mod.EngineError.OutOfMemory, actual);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (failure_point >= 2 and failing.allocated_bytes > 0) observed_partial_failure = true;
        }
    }
    try std.testing.expect(reached_success);
    try std.testing.expect(observed_partial_failure);
}

test "snapshot metadata preserves out of memory after selecting latest" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestSnapshot(&tmp, "zeta.pl", "%% zpm snapshot 1710000000\n", 1_700_000_000);
    try writeTestSnapshot(&tmp, "alpha.pl", "%% zpm snapshot 1700000000\n", 1_690_000_000);
    var persistence = try initTestPersistence(&tmp);
    defer persistence.deinit();

    var reached_success = false;
    var observed_post_selection_failure = false;
    for (0..128) |failure_point| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = failure_point,
        });
        const result = collectSnapshotMetadata(
            std.testing.io,
            failing.allocator(),
            &persistence,
            .embedded_then_mtime,
            .strict,
        );
        if (result) |metadata_value| {
            var metadata = metadata_value;
            metadata.deinit(failing.allocator());
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            reached_success = true;
            break;
        } else |actual| {
            try std.testing.expectEqual(SnapshotMetadataError.OutOfMemory, actual);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            if (failure_point >= 4 and failing.allocated_bytes > 0) observed_post_selection_failure = true;
        }
    }
    try std.testing.expect(reached_success);
    try std.testing.expect(observed_post_selection_failure);
}
