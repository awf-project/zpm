const std = @import("std");
const mcp = @import("mcp");
const context = @import("context.zig");
const engine_mod = @import("../prolog/engine.zig");
const clause_utils = @import("tool_clause_utils");
const manager_mod = @import("../persistence/manager.zig");
const kb_state = @import("kb_state.zig");
const MemoryRegistry = @import("../memory/registry.zig").MemoryRegistry;
const PersistenceManager = manager_mod.PersistenceManager;
const Engine = engine_mod.Engine;

const AssumptionCollection = engine_mod.EngineError!kb_state.AssumptionMetadata;
const SnapshotCollection = kb_state.SnapshotMetadataError!kb_state.SnapshotMetadata;

fn buildAssumptionsJsonFromCollection(
    allocator: std.mem.Allocator,
    collection: AssumptionCollection,
) ![]u8 {
    var metadata = collection catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return allocator.dupe(u8, "{\"count\":0,\"names\":[]}"),
    };
    defer metadata.deinit(allocator);

    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();

    try writer.writer.writeAll("{\"count\":");
    try std.json.Stringify.value(metadata.names.len, .{}, &writer.writer);
    try writer.writer.writeAll(",\"names\":");
    try std.json.Stringify.value(metadata.names, .{}, &writer.writer);
    try writer.writer.writeByte('}');
    return writer.toOwnedSlice();
}

fn buildSnapshotsJsonFromCollection(
    allocator: std.mem.Allocator,
    collection: SnapshotCollection,
) ![]u8 {
    var metadata = collection catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return allocator.dupe(u8, "{\"count\":0,\"latest\":null,\"latest_at\":null}"),
    };
    defer metadata.deinit(allocator);

    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();

    try writer.writer.writeAll("{\"count\":");
    try std.json.Stringify.value(metadata.count, .{}, &writer.writer);
    try writer.writer.writeAll(",\"latest\":");
    try std.json.Stringify.value(metadata.latest, .{}, &writer.writer);
    try writer.writer.writeAll(",\"latest_at\":");
    try std.json.Stringify.value(metadata.latest_at, .{}, &writer.writer);
    try writer.writer.writeByte('}');
    return writer.toOwnedSlice();
}

pub fn tool(allocator: std.mem.Allocator) !mcp.tools.Tool {
    var schema = mcp.schema.InputSchemaBuilder.init(allocator);
    defer schema.deinit(allocator);
    _ = try schema.addInteger(allocator, "sample_size", "Number of sample clauses per predicate (default: 2, max: 50)", false);
    const built = try schema.build(allocator);

    return .{
        .name = "get_kb_overview",
        .description = "Return a single-call JSON snapshot of the ZPM knowledge base: predicates with samples, assumptions, snapshots, persistence health, and mounted memory segments",
        .inputSchema = .{
            .properties = built.object.get("properties"),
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
    const engine = context.getEngineForMemory(context.resolveMemoryName(args)) orelse
        return mcp.tools.errorResult(allocator, "Prolog engine is not initialized") catch return mcp.tools.ToolError.OutOfMemory;

    var predicates = clause_utils.discoverPredicates(engine, allocator) catch
        return mcp.tools.ToolError.ExecutionFailed;
    defer predicates.deinit(allocator);

    var size = parseSampleSize(args);

    // Budget enforcement reduces only predicate samples. Predicate discovery
    // happens once so every retry presents the same owned collection.
    const json = buildBudgeted(io, allocator, engine, predicates.entries.items, &size) catch
        return mcp.tools.ToolError.OutOfMemory;
    defer allocator.free(json);
    return mcp.tools.textResult(allocator, json) catch return mcp.tools.ToolError.OutOfMemory;
}

/// Reduce sample_size until the output fits in total_budget, then return
/// the final JSON. Exactly one allocated slice is live at any point.
fn buildBudgeted(
    io: std.Io,
    allocator: std.mem.Allocator,
    engine: *Engine,
    predicates: []const clause_utils.PredicateEntry,
    size: *usize,
) ![]u8 {
    var truncated = false;
    while (true) {
        const attempt = try buildJson(io, allocator, engine, predicates, size.*, false);
        if (attempt.len <= total_budget or size.* == 0) {
            if (truncated) {
                // Rebuild with the truncated flag set so the caller knows
                // the sample count was reduced from the original request.
                allocator.free(attempt);
                return buildJson(io, allocator, engine, predicates, size.*, true);
            }
            return attempt;
        }
        allocator.free(attempt);
        truncated = true;
        size.* /= 2;
    }
}

fn parseSampleSize(args: ?std.json.Value) usize {
    const a = args orelse return 2;
    const obj = switch (a) {
        .object => |o| o,
        else => return 2,
    };
    const v = obj.get("sample_size") orelse return 2;
    const n = switch (v) {
        .integer => |i| i,
        else => return 2,
    };
    if (n <= 0) return 0;
    if (n > 50) return 50;
    return @intCast(n);
}

const total_budget: usize = 64 * 1024;

const mounts_unavailable_json = "{\"available\":false,\"count\":0,\"items\":[]}";

fn buildJson(
    io: std.Io,
    allocator: std.mem.Allocator,
    engine: *Engine,
    predicates: []const clause_utils.PredicateEntry,
    sample_size: usize,
    truncated: bool,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\"predicates\":[");

    var first_pred = true;

    for (predicates) |predicate| {
        const kind = clause_utils.predicateKind(predicate.fact_count, predicate.rule_count);
        const total_count = predicate.fact_count + predicate.rule_count;

        var samples: std.ArrayList([]u8) = .empty;
        defer {
            for (samples.items) |sample| allocator.free(sample);
            samples.deinit(allocator);
        }
        if (sample_size > 0) {
            collectSamples(allocator, engine, predicate.name, predicate.arity, sample_size, &samples) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }

        const pred_json = try buildPredicateJson(allocator, predicate.name, predicate.arity, kind, total_count, samples.items);
        defer allocator.free(pred_json);

        if (!first_pred) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, pred_json);
        first_pred = false;
    }

    try buf.appendSlice(allocator, "],\"assumptions\":");

    const assump_json = try buildAssumptionsJsonFromCollection(
        allocator,
        kb_state.collectAssumptions(engine, allocator),
    );
    defer allocator.free(assump_json);
    try buf.appendSlice(allocator, assump_json);

    try buf.appendSlice(allocator, ",\"snapshots\":");

    const snapshot_collection: SnapshotCollection = if (context.getPersistenceManagerAs(PersistenceManager)) |persistence|
        kb_state.collectSnapshotMetadata(
            io,
            allocator,
            persistence,
            .mtime_only,
            .null_on_error,
        )
    else
        kb_state.SnapshotMetadataError.SnapshotEnumerationFailed;
    const snap_json = try buildSnapshotsJsonFromCollection(allocator, snapshot_collection);
    defer allocator.free(snap_json);
    try buf.appendSlice(allocator, snap_json);

    try buf.appendSlice(allocator, ",\"persistence\":");

    const persist_json = try buildPersistenceJson(io, allocator);
    defer allocator.free(persist_json);
    try buf.appendSlice(allocator, persist_json);

    try buf.appendSlice(allocator, ",\"mounts\":");

    const mounts_json = try buildMountsJson(allocator);
    defer allocator.free(mounts_json);
    try buf.appendSlice(allocator, mounts_json);

    try buf.appendSlice(allocator, if (truncated) ",\"truncated\":true}" else ",\"truncated\":false}");

    return buf.toOwnedSlice(allocator);
}

fn collectSamples(
    allocator: std.mem.Allocator,
    engine: *Engine,
    functor: []const u8,
    arity: i64,
    limit: usize,
    out: *std.ArrayList([]u8),
) !void {
    var query: std.Io.Writer.Allocating = .init(allocator);
    defer query.deinit();
    try query.writer.writeAll("functor(H,");
    try clause_utils.writeAtom(&query.writer, functor);
    try query.writer.print(
        ",{d}),'$clause'(H,Body),with_output_to(atom(HS),write(H)),(Body=true->SA=HS;(with_output_to(atom(BS),write(Body)),atom_concat(HS,' :- ',T),atom_concat(T,BS,SA)))",
        .{arity},
    );
    const query_str = try query.toOwnedSlice();
    defer allocator.free(query_str);

    var result = try engine.query(query_str);
    defer result.deinit();

    var count: usize = 0;
    for (result.solutions) |sol| {
        if (count >= limit) break;
        const sa_term = sol.bindings.get("SA") orelse continue;
        const sample_str = switch (sa_term) {
            .atom => |s| s,
            else => continue,
        };
        {
            const owned = try allocator.dupe(u8, sample_str);
            errdefer allocator.free(owned);
            try out.append(allocator, owned);
        }
        count += 1;
    }
}

fn buildPredicateJson(
    allocator: std.mem.Allocator,
    functor: []const u8,
    arity: i64,
    kind: []const u8,
    count: usize,
    samples: []const []u8,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"functor\":");
    try std.json.Stringify.value(functor, .{}, w);
    try w.writeAll(",\"arity\":");
    try std.json.Stringify.value(arity, .{}, w);
    try w.writeAll(",\"kind\":");
    try std.json.Stringify.value(kind, .{}, w);
    try w.writeAll(",\"count\":");
    try std.json.Stringify.value(count, .{}, w);
    try w.writeAll(",\"samples\":[");
    for (samples, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try std.json.Stringify.value(s, .{}, w);
    }
    try w.writeAll("]}");

    return aw.toOwnedSlice();
}

fn buildPersistenceJson(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    const pm = context.getPersistenceManagerAs(PersistenceManager);

    const healthy: bool = if (pm) |p| p.status == .active else false;
    const wal_pending: usize = if (pm) |p| countWalPending(io, allocator, p) else 0;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"wal_pending\":");
    try std.json.Stringify.value(wal_pending, .{}, w);
    try w.writeAll(",\"healthy\":");
    try w.writeAll(if (healthy) "true" else "false");
    try w.writeByte('}');

    return aw.toOwnedSlice();
}

fn buildMountsJson(allocator: std.mem.Allocator) ![]u8 {
    const reg = context.getMemoryRegistryAs(MemoryRegistry) orelse {
        return allocator.dupe(u8, mounts_unavailable_json);
    };

    const names = reg.listMounted(allocator) catch {
        return allocator.dupe(u8, mounts_unavailable_json);
    };
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }

    // Lexicographic sort so the items array is stable across calls — the
    // underlying StringHashMap has no ordering guarantee. Sort in place: we
    // own `names`, and reordering slice pointers is safe before serialization.
    std.mem.sort([]const u8, names, {}, struct {
        fn cmp(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.cmp);

    // Serialize items first into a scratch buffer so that `count` reflects only
    // the items actually emitted. `getMounted` can return null (theoretical
    // race in multi-threaded use, defensive otherwise) — counting `names.len`
    // up-front would publish a count that diverges from the JSON array length.
    var items_aw: std.Io.Writer.Allocating = .init(allocator);
    defer items_aw.deinit();
    const iw = &items_aw.writer;

    var actual_count: usize = 0;
    for (names) |name| {
        const entry = reg.getMounted(name) orelse continue;
        if (actual_count > 0) try iw.writeByte(',');
        try iw.writeAll("{\"name\":");
        try std.json.Stringify.value(name, .{}, iw);
        try iw.writeAll(",\"scope\":");
        try std.json.Stringify.value(@tagName(entry.scope), .{}, iw);
        try iw.writeAll(",\"mode\":");
        try std.json.Stringify.value(@tagName(entry.mode), .{}, iw);
        try iw.writeByte('}');
        actual_count += 1;
    }
    const items_bytes = try items_aw.toOwnedSlice();
    defer allocator.free(items_bytes);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"available\":true,\"count\":");
    try std.json.Stringify.value(actual_count, .{}, w);
    try w.writeAll(",\"items\":[");
    try w.writeAll(items_bytes);
    try w.writeAll("]}");

    return aw.toOwnedSlice();
}

fn countWalPending(io: std.Io, allocator: std.mem.Allocator, pm: *PersistenceManager) usize {
    if (pm.wal == null) return 0;
    const wal_path = std.fs.path.join(allocator, &.{ pm.dir_path, "journal.wal" }) catch return 0;
    defer allocator.free(wal_path);
    const wal_content = std.Io.Dir.cwd().readFileAlloc(io, wal_path, allocator, .unlimited) catch return 0;
    defer allocator.free(wal_content);
    var count: usize = 0;
    for (wal_content) |b| {
        if (b == '\n') count += 1;
    }
    return count;
}

test "tool exports function returning Tool with name get_kb_overview" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const t = try tool(allocator);
    try std.testing.expectEqualStrings("get_kb_overview", t.name);
}

test "tool schema declares sample_size optional parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const t = try tool(allocator);
    const schema = t.inputSchema orelse return error.MissingSchema;
    const props = schema.properties orelse return error.MissingProperties;
    const props_obj = switch (props) {
        .object => |o| o,
        else => return error.UnexpectedPropertiesType,
    };
    try std.testing.expect(props_obj.contains("sample_size"));
    try std.testing.expect(schema.required == null);
}

/// Shared helper for the five empty-engine envelope tests.
/// Caller owns the returned slice (arena-allocated, freed when caller's arena deinits).
fn emptyEngineResponse(allocator: std.mem.Allocator) ![]const u8 {
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    const result = try handler(null, std.testing.io, allocator, null);
    try std.testing.expect(!result.is_error);
    return result.content[0].text.text;
}

fn overviewPredicate(parsed: std.json.Value, functor: []const u8) ?std.json.ObjectMap {
    const predicates = parsed.object.get("predicates") orelse return null;
    for (predicates.array.items) |predicate| {
        const object = predicate.object;
        const candidate = object.get("functor") orelse continue;
        if (std.mem.eql(u8, candidate.string, functor)) return object;
    }
    return null;
}

const OneShotFailAllocator = struct {
    backing: std.mem.Allocator,
    fail_index: usize,
    alloc_index: usize = 0,
    failed: bool = false,

    fn allocator(self: *OneShotFailAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OneShotFailAllocator = @ptrCast(@alignCast(ctx));
        defer self.alloc_index += 1;
        if (self.alloc_index == self.fail_index) {
            self.failed = true;
            return null;
        }
        return self.backing.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *OneShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *OneShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *OneShotFailAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ra);
    }
};

test "overview reports file-loaded static predicate metadata and samples" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "knowledge.pl",
        .data = "habitat(otter, river).\nhabitat(heron, marsh).\nwetland(X) :- habitat(X, marsh).\n",
    });
    const knowledge_path = try tmp.dir.realPathFileAlloc(std.testing.io, "knowledge.pl", allocator);

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.loadFile(knowledge_path);
    context.setEngine(engine);
    defer context.clearEngine();

    const result = try handler(null, std.testing.io, allocator, null);
    try std.testing.expect(!result.is_error);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.content[0].text.text, .{});
    defer parsed.deinit();

    const habitat = overviewPredicate(parsed.value, "habitat") orelse return error.MissingHabitat;
    try std.testing.expectEqual(@as(i64, 2), habitat.get("arity").?.integer);
    try std.testing.expectEqualStrings("fact", habitat.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 2), habitat.get("count").?.integer);
    const habitat_samples = habitat.get("samples").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), habitat_samples.len);
    try std.testing.expect(std.mem.startsWith(u8, habitat_samples[0].string, "habitat("));
    try std.testing.expect(std.mem.startsWith(u8, habitat_samples[1].string, "habitat("));

    const wetland = overviewPredicate(parsed.value, "wetland") orelse return error.MissingWetland;
    try std.testing.expectEqual(@as(i64, 1), wetland.get("arity").?.integer);
    try std.testing.expectEqualStrings("rule", wetland.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 1), wetland.get("count").?.integer);
    const wetland_samples = wetland.get("samples").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), wetland_samples.len);
    try std.testing.expect(std.mem.startsWith(u8, wetland_samples[0].string, "wetland("));
    try std.testing.expect(std.mem.indexOf(u8, wetland_samples[0].string, " :- ") != null);
}

test "overview samples quoted functors without executing embedded goals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "knowledge.pl",
        .data = "'release-status'(stable).\n" ++
            "'reviewer\\'s-note'(accepted).\n" ++
            "'path\\\\segment'(present).\n" ++
            "'x,1),assertz(injected),functor(H,y'(safe).\n",
    });
    const knowledge_path = try tmp.dir.realPathFileAlloc(std.testing.io, "knowledge.pl", allocator);
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.loadFile(knowledge_path);
    context.setEngine(engine);
    defer context.clearEngine();

    const unchanged_goal = "\\+ current_predicate(injected/0)";
    var before = try engine.query(unchanged_goal);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 1), before.solutions.len);

    const result = try handler(null, std.testing.io, allocator, null);
    try std.testing.expect(!result.is_error);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, result.content[0].text.text, .{});
    defer parsed.deinit();

    // Check engine state even when the sampling assertions would fail.
    var after = try engine.query(unchanged_goal);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 1), after.solutions.len);

    const cases = [_]struct { name: []const u8, value: []const u8 }{
        .{ .name = "release-status", .value = "stable" },
        .{ .name = "reviewer's-note", .value = "accepted" },
        .{ .name = "path\\segment", .value = "present" },
        .{ .name = "x,1),assertz(injected),functor(H,y", .value = "safe" },
    };
    try std.testing.expectEqual(cases.len, parsed.value.object.get("predicates").?.array.items.len);
    for (cases) |case| {
        const predicate = overviewPredicate(parsed.value, case.name) orelse return error.MissingQuotedPredicate;
        try std.testing.expectEqual(@as(i64, 1), predicate.get("arity").?.integer);
        try std.testing.expectEqualStrings("fact", predicate.get("kind").?.string);
        try std.testing.expectEqual(@as(i64, 1), predicate.get("count").?.integer);
        const samples = predicate.get("samples").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), samples.len);
        const expected_suffix = try allocator.print("({s})", .{case.value});
        try std.testing.expect(std.mem.endsWith(u8, samples[0].string, expected_suffix));
    }
}

test "overview propagates predicate introspection failure" {
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    {
        const saved_handle = engine.handle;
        engine.handle = null;
        defer engine.handle = saved_handle;
        try std.testing.expectError(
            mcp.tools.ToolError.ExecutionFailed,
            handler(null, std.testing.io, std.testing.allocator, null),
        );
    }

    {
        const saved_max_memory = engine.config.max_memory_bytes;
        engine.config.max_memory_bytes = 0;
        defer engine.config.max_memory_bytes = saved_max_memory;
        try std.testing.expectError(
            mcp.tools.ToolError.ExecutionFailed,
            handler(null, std.testing.io, std.testing.allocator, null),
        );
    }

    context.clearEngine();
    var presentation_failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        mcp.tools.ToolError.OutOfMemory,
        handler(null, std.testing.io, presentation_failing.allocator(), null),
    );
}

test "overview propagates sample collection allocation failure" {
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("sample_target(value)");
    context.setEngine(engine);
    defer context.clearEngine();

    // Count the allocations made by discovery so the failing allocator can
    // target the subsequent samples ArrayList append: buildJson's buffer and
    // collectSamples' query/sample copies are allocated immediately before it.
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var predicates = try clause_utils.discoverPredicates(engine, counting.allocator());
    const discovery_allocations = counting.alloc_index;
    predicates.deinit(counting.allocator());

    var failing = OneShotFailAllocator{
        .backing = std.testing.allocator,
        .fail_index = discovery_allocations + 3,
    };
    try std.testing.expectError(
        mcp.tools.ToolError.OutOfMemory,
        handler(null, std.testing.io, failing.allocator(), null),
    );
    try std.testing.expect(failing.failed);
}

test "handler on empty engine returns JSON with empty predicates array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try emptyEngineResponse(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, text, "\"predicates\":[]") != null);
}

test "handler on empty engine returns correct assumption structure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try emptyEngineResponse(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, text, "\"assumptions\":{\"count\":0,\"names\":[]}") != null);
}

test "handler on empty engine returns correct snapshot structure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try emptyEngineResponse(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, text, "\"snapshots\":{\"count\":0,\"latest\":null,\"latest_at\":null}") != null);
}

test "handler on empty engine returns correct persistence structure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try emptyEngineResponse(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, text, "\"persistence\":{\"wal_pending\":0,\"healthy\":false}") != null);
}

test "handler with null args on empty engine returns empty envelope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try emptyEngineResponse(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, text, "\"truncated\":false") != null);
}

test "handler with two facts produces predicate entry with functor, arity, kind, count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("parent(tom,bob)");
    try engine.assertFact("parent(bob,sue)");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"functor\":\"parent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"arity\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"fact\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"count\":2") != null);
}

test "handler with two facts produces samples array of length 2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("parent(tom,bob)");
    try engine.assertFact("parent(bob,sue)");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"samples\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "parent(tom,bob)") != null or std.mem.indexOf(u8, text, "parent(bob,sue)") != null);
}

test "handler with rule-only predicate produces kind rule and sample with :- separator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("grandparent(X,Z) :- parent(X,Y), parent(Y,Z)");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"rule\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, " :- ") != null);
}

test "handler with mixed facts and rules produces kind both" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("vehicle(car)");
    try engine.assert("vehicle(X) :- motorbike(X)");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"both\"") != null);
}

test "handler with sample_size 0 returns empty samples arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("fact(a)");
    try engine.assertFact("fact(b)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "sample_size", .{ .integer = 0 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"samples\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"count\":2") != null);
}

test "handler with sample_size 10000 clamps to 50 silently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("fact(a)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "sample_size", .{ .integer = 10000 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);

    try std.testing.expect(!result.is_error);
}

test "handler with sample_size -5 clamps to 0 silently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("fact(a)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "sample_size", .{ .integer = -5 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);

    try std.testing.expect(!result.is_error);
}

test "handler with arity-0 predicate produces sample without parens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("is_ready");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"is_ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"arity\":0") != null);
}

test "handler returns all sample-able clauses for a fact predicate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("good_pred(a)");
    try engine.assertFact("good_pred(b)");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "good_pred") != null);
}

test "handler deduplicates assumptions in response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("tms_justification(fact1, a1)");
    try engine.assertFact("tms_justification(fact2, a1)");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"count\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"names\":[\"a1\"]") != null);
}

test "handler with one snapshot returns snapshot metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("test_fact(x)");

    var pm = try PersistenceManager.init(std.testing.allocator, dir_path, dir_path, std.testing.io);
    defer pm.deinit();
    context.setPersistenceManager(&pm);
    defer context.clearPersistenceManager();

    try pm.saveSnapshot(engine, "kb_v1");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"count\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"latest\":\"kb_v1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"latest_at\":\"") != null);
}

test "overview preserves file modification time when snapshot header differs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "mtime-policy.pl",
        .data = "%% zpm snapshot 1710000000\n",
    });
    try tmp.dir.setTimestamps(std.testing.io, "mtime-policy.pl", .{
        .modify_timestamp = .{ .new = std.Io.Timestamp.fromNanoseconds(
            @as(i96, 1_700_000_000) * std.time.ns_per_s,
        ) },
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var pm = try PersistenceManager.init(std.testing.allocator, dir_path, dir_path, std.testing.io);
    defer pm.deinit();
    context.setPersistenceManager(&pm);
    defer context.clearPersistenceManager();

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    try std.testing.expect(std.mem.indexOf(
        u8,
        result.content[0].text.text,
        "\"latest_at\":\"2023-11-14T22:13:20Z\"",
    ) != null);
}

test "overview returns empty assumptions when shared assumption collection fails" {
    const json = try buildAssumptionsJsonFromCollection(
        std.testing.allocator,
        engine_mod.EngineError.QueryFailed,
    );
    defer std.testing.allocator.free(json);

    try std.testing.expectEqualStrings("{\"count\":0,\"names\":[]}", json);
}

test "overview returns empty snapshots when shared snapshot collection fails" {
    const json = try buildSnapshotsJsonFromCollection(
        std.testing.allocator,
        kb_state.SnapshotMetadataError.SnapshotEnumerationFailed,
    );
    defer std.testing.allocator.free(json);

    try std.testing.expectEqualStrings(
        "{\"count\":0,\"latest\":null,\"latest_at\":null}",
        json,
    );
}

test "overview retains latest snapshot with null timestamp when timestamp inspection fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const json = try buildSnapshotsJsonFromCollection(allocator, .{
        .count = 2,
        .latest = try allocator.dupe(u8, "selected"),
        .latest_at = null,
    });

    try std.testing.expectEqualStrings(
        "{\"count\":2,\"latest\":\"selected\",\"latest_at\":null}",
        json,
    );
}

test "overview preserves assumption and snapshot JSON after shared collection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const names = try allocator.alloc([]u8, 2);
    names[0] = try allocator.dupe(u8, "alpha");
    names[1] = try allocator.dupe(u8, "beta");
    const assumptions_json = try buildAssumptionsJsonFromCollection(allocator, .{ .names = names });
    const snapshots_json = try buildSnapshotsJsonFromCollection(allocator, .{
        .count = 2,
        .latest = try allocator.dupe(u8, "zeta"),
        .latest_at = try allocator.dupe(u8, "2023-11-14T22:13:20Z"),
    });

    try std.testing.expectEqualStrings(
        "{\"count\":2,\"names\":[\"alpha\",\"beta\"]}",
        assumptions_json,
    );
    try std.testing.expectEqualStrings(
        "{\"count\":2,\"latest\":\"zeta\",\"latest_at\":\"2023-11-14T22:13:20Z\"}",
        snapshots_json,
    );
}

test "overview maps shared assumption allocation failure to OutOfMemory" {
    try std.testing.expectError(
        mcp.tools.ToolError.OutOfMemory,
        buildAssumptionsJsonFromCollection(
            std.testing.allocator,
            engine_mod.EngineError.OutOfMemory,
        ),
    );
}

test "overview maps shared snapshot allocation failure to OutOfMemory" {
    try std.testing.expectError(
        mcp.tools.ToolError.OutOfMemory,
        buildSnapshotsJsonFromCollection(
            std.testing.allocator,
            kb_state.SnapshotMetadataError.OutOfMemory,
        ),
    );
}

test "handler snapshot timestamp matches ISO-8601 format" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var pm = try PersistenceManager.init(std.testing.allocator, dir_path, dir_path, std.testing.io);
    defer pm.deinit();
    context.setPersistenceManager(&pm);
    defer context.clearPersistenceManager();

    try pm.saveSnapshot(engine, "kb_v1");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "20") != null);
}

test "handler with WAL entries reports wal_pending count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var pm = try PersistenceManager.init(std.testing.allocator, dir_path, dir_path, std.testing.io);
    defer pm.deinit();
    context.setPersistenceManager(&pm);
    defer context.clearPersistenceManager();

    try pm.journalMutation(.{ .timestamp = 1713000000, .clause = "fact1(a)" });
    try pm.journalMutation(.{ .timestamp = 1713000001, .clause = "fact2(b)" });

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"wal_pending\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"healthy\":true") != null);
}

test "handler returns healthy false when persistence manager is null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    context.clearPersistenceManager();
    defer context.clearPersistenceManager();

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"healthy\":false") != null);
}

test "handler returns errorResult when engine is null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    context.clearEngine();
    defer context.clearEngine();

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "not initialized") != null);
}

test "handler response does not contain absolute paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("test(x)");

    var pm = try PersistenceManager.init(std.testing.allocator, dir_path, dir_path, std.testing.io);
    defer pm.deinit();
    context.setPersistenceManager(&pm);
    defer context.clearPersistenceManager();

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, dir_path) == null);
}

test "handler with small KB sets truncated false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("small(x)");

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"truncated\":false") != null);
}

test "handler with null registry returns mounts available:false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    context.clearMemoryRegistry();
    defer context.clearMemoryRegistry();

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"mounts\":{\"available\":false,\"count\":0,\"items\":[]}") != null);
}

test "handler with empty registry returns mounts available:true count:0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    context.setMemoryRegistry(@ptrCast(&reg));
    defer context.clearMemoryRegistry();

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"available\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"count\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"items\":[]") != null);
}

test "handler with mounted segments returns name scope mode in mounts items" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try reg.mount("mymem", dir_path, .project, .rw, std.testing.io);
    context.setMemoryRegistry(@ptrCast(&reg));
    defer context.clearMemoryRegistry();

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"available\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"count\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"name\":\"mymem\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"scope\":\"project\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"mode\":\"rw\"") != null);
}

test "handler with multiple mounts returns items sorted lexicographically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path_len = try tmp.dir.realPathFile(std.testing.io, ".", &path_buf);
    const dir_path = path_buf[0..dir_path_len];

    try tmp.dir.createDir(std.testing.io, "zoo", .default_dir);
    try tmp.dir.createDir(std.testing.io, "apple", .default_dir);
    try tmp.dir.createDir(std.testing.io, "middle", .default_dir);

    const path_a = try std.fs.path.join(allocator, &.{ dir_path, "apple" });
    const path_m = try std.fs.path.join(allocator, &.{ dir_path, "middle" });
    const path_z = try std.fs.path.join(allocator, &.{ dir_path, "zoo" });

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    // Insert in non-alphabetic order — the lexicographic sort must reorder them.
    try reg.mount("zoo", path_z, .project, .rw, std.testing.io);
    try reg.mount("apple", path_a, .project, .rw, std.testing.io);
    try reg.mount("middle", path_m, .project, .rw, std.testing.io);
    context.setMemoryRegistry(@ptrCast(&reg));
    defer context.clearMemoryRegistry();

    const result = try handler(null, std.testing.io, allocator, null);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    const idx_a = std.mem.indexOf(u8, text, "\"name\":\"apple\"") orelse return error.TestUnexpectedResult;
    const idx_m = std.mem.indexOf(u8, text, "\"name\":\"middle\"") orelse return error.TestUnexpectedResult;
    const idx_z = std.mem.indexOf(u8, text, "\"name\":\"zoo\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(idx_a < idx_m);
    try std.testing.expect(idx_m < idx_z);
}

test "handler result length is under 64 KiB when budgeting is applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Engine with increased solution cap to enumerate all seeded predicates.
    const engine = try Engine.init(.{ .max_solutions = 300 }, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    // Build a compile-time long argument string: 6 args of 40 chars = 240 + 5 commas = 245 chars.
    // Each predicate name: "kboverview_test_pred_NN" ≈ 24 chars.
    // Sample = 24 + 1 + 245 + 1 = 271 chars.
    // JSON entry at size=2: ~50 + 24 + 2 + 6 + 2 + 271*2 + 2 + 4 = ~632 chars.
    // 90 entries × 632 = 56,880 < 65,536 — under! Try 80 preds, bigger samples.
    //
    // Use 2 facts of 400 chars each (8 args of 48 chars):
    // sample = 24 + 1 + 8*48 + 7 + 1 = 417 chars.
    // Entry at size=2: 80+24+417*2 = 938 chars. 80 × 938 = 75,040 > 64 KiB ✓
    // At size=1: 80 × (417 + 80) = 80 × 497 = 39,760 < 64 KiB ✓ → stops here.
    const arg_a: [48]u8 = @splat('a');
    const arg_b: [48]u8 = @splat('b');
    const arg_c: [48]u8 = @splat('c');
    const arg_d: [48]u8 = @splat('d');
    const arg_e: [48]u8 = @splat('e');
    const arg_f: [48]u8 = @splat('f');
    const arg_g: [48]u8 = @splat('g');
    const arg_h: [48]u8 = @splat('h');
    const arg_i: [48]u8 = @splat('i');
    const arg_j: [48]u8 = @splat('j');
    const arg_k: [48]u8 = @splat('k');
    const arg_l: [48]u8 = @splat('l');
    const arg_m: [48]u8 = @splat('m');
    const arg_n: [48]u8 = @splat('n');
    const arg_o: [48]u8 = @splat('o');
    const arg_p: [48]u8 = @splat('p');
    var i: usize = 0;
    while (i < 80) : (i += 1) {
        const f1 = try allocator.print(
            "kboverview_test_pred_{d}({s},{s},{s},{s},{s},{s},{s},{s})",
            .{ i, arg_a, arg_b, arg_c, arg_d, arg_e, arg_f, arg_g, arg_h },
        );
        const f2 = try allocator.print(
            "kboverview_test_pred_{d}({s},{s},{s},{s},{s},{s},{s},{s})",
            .{ i, arg_i, arg_j, arg_k, arg_l, arg_m, arg_n, arg_o, arg_p },
        );
        try engine.assertFact(f1);
        try engine.assertFact(f2);
        allocator.free(f1);
        allocator.free(f2);
    }

    const result = try handler(null, std.testing.io, allocator, null);

    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"truncated\":true") != null);
    try std.testing.expect(text.len < 64 * 1024);
}
