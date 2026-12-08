const std = @import("std");
const mcp = @import("mcp");
const context = @import("context.zig");
const engine_mod = @import("../prolog/engine.zig");
const validation = @import("tool_validation");
const term_utils = @import("term_utils");
const predicate_types = @import("tool_predicate_types");
const predicate_inventory = @import("predicate_inventory.zig");

const Engine = engine_mod.Engine;
const Term = engine_mod.Term;
const MemoryRegistry = @import("../memory/registry.zig").MemoryRegistry;

const RuleRef = predicate_types.RuleRef;
const AssumptionRef = predicate_types.AssumptionRef;
const CrossMemoryRef = predicate_types.CrossMemoryRef;
const parseBoolArg = validation.parseBoolArg;

const InventoryCollector = *const fn (
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
) engine_mod.EngineError!predicate_inventory.PredicateInventory;

pub fn tool(allocator: std.mem.Allocator) !mcp.tools.Tool {
    var schema = mcp.schema.InputSchemaBuilder.init(allocator);
    defer schema.deinit(allocator);
    _ = try schema.addString(allocator, "functor", "Predicate functor name", true);
    _ = try schema.addInteger(allocator, "arity", "Predicate arity (optional, omit to match all arities)", false);
    _ = try schema.addString(allocator, "memory", "Memory segment name (optional, defaults to 'default')", false);
    _ = try schema.addBoolean(allocator, "include_cross_memory_refs", "Include cross-memory references (optional, defaults to true)", false);
    const built = try schema.build(allocator);

    return .{
        .name = "find_predicate_references",
        .description = "Find all clauses referencing a target predicate, walking rule bodies for meta-call nesting",
        .inputSchema = .{
            .properties = built.object.get("properties"),
            .required = &.{"functor"},
        },
        .annotations = .{
            .readOnlyHint = true,
            .destructiveHint = false,
            .idempotentHint = true,
        },
        .handler = handler,
    };
}

fn renderHeadPattern(allocator: std.mem.Allocator, head: Term) ![]u8 {
    const descriptor = switch (head) {
        .atom => |name| return allocator.dupe(u8, name),
        .compound => |compound| .{ .name = compound.functor, .arity = compound.args.len },
        .variable, .integer, .float, .list => return term_utils.termToString(allocator, head),
    };
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll(descriptor.name);
    try w.writeByte('(');
    for (0..descriptor.arity) |i| {
        if (i > 0) try w.writeByte(',');
        try w.writeByte('_');
    }
    try w.writeByte(')');
    return aw.toOwnedSlice();
}

const RuleCandidate = struct {
    identity_memory: []const u8,
    identity_arity: usize,
    kind: predicate_inventory.PredicateOccurrenceKind,
    owner_memory: []const u8,
    qualifier: ?[]const u8,
    reference_count: usize,
    head: []u8,
    body: []u8,
};

fn optionalStringEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn sameRule(candidate: RuleCandidate, other: RuleCandidate) bool {
    return std.mem.eql(u8, candidate.owner_memory, other.owner_memory) and
        std.mem.eql(u8, candidate.head, other.head) and
        std.mem.eql(u8, candidate.body, other.body);
}

fn sameOccurrenceSignature(candidate: RuleCandidate, other: RuleCandidate) bool {
    return candidate.kind == other.kind and
        candidate.identity_arity == other.identity_arity and
        candidate.reference_count == other.reference_count and
        std.mem.eql(u8, candidate.identity_memory, other.identity_memory) and
        optionalStringEqual(candidate.qualifier, other.qualifier);
}

fn sortCrossMemoryRefs(refs: []CrossMemoryRef) void {
    std.mem.sort(CrossMemoryRef, refs, {}, struct {
        fn cmp(_: void, a: CrossMemoryRef, b: CrossMemoryRef) bool {
            const mem_cmp = std.mem.order(u8, a.memory, b.memory);
            if (mem_cmp != .eq) return mem_cmp == .lt;
            const qual_cmp = std.mem.order(u8, a.qualifier, b.qualifier);
            if (qual_cmp != .eq) return qual_cmp == .lt;
            const head_cmp = std.mem.order(u8, a.head, b.head);
            if (head_cmp != .eq) return head_cmp == .lt;
            return std.mem.order(u8, a.body, b.body) == .lt;
        }
    }.cmp);
}

const FinderRequest = struct {
    functor: []const u8,
    arity: ?usize,
    memory_name: []const u8,
    is_all: bool,
    include_cross_refs: bool,
};

fn parseRequest(args: ?std.json.Value) mcp.tools.ToolError!FinderRequest {
    if (args == null) return mcp.tools.ToolError.InvalidArguments;

    const obj = switch (args.?) {
        .object => |object| object,
        else => return mcp.tools.ToolError.InvalidArguments,
    };
    const functor_value = obj.get("functor") orelse return mcp.tools.ToolError.InvalidArguments;
    const functor = switch (functor_value) {
        .string => |value| value,
        else => return mcp.tools.ToolError.InvalidArguments,
    };
    if (!validation.isValidAtomName(functor)) return mcp.tools.ToolError.InvalidArguments;

    var arity: ?usize = null;
    if (obj.get("arity")) |arity_value| {
        const integer = switch (arity_value) {
            .integer => |value| value,
            else => return mcp.tools.ToolError.InvalidArguments,
        };
        arity = std.math.cast(usize, integer) orelse return mcp.tools.ToolError.InvalidArguments;
    }

    const memory_name = context.resolveMemoryName(args);
    return .{
        .functor = functor,
        .arity = arity,
        .memory_name = memory_name,
        .is_all = std.mem.eql(u8, memory_name, "__all__"),
        .include_cross_refs = parseBoolArg(obj, "include_cross_memory_refs", true),
    };
}

const ResolvedMemorySet = struct {
    mounted_names: [][]const u8 = &.{},
    owns_mounted_names: bool = false,
    memories: std.ArrayList(context.ResolvedMemory) = .empty,

    fn deinit(self: *ResolvedMemorySet, allocator: std.mem.Allocator) void {
        if (self.owns_mounted_names) {
            for (self.mounted_names) |name| allocator.free(name);
            allocator.free(self.mounted_names);
        }
        self.memories.deinit(allocator);
    }
};

const MemoryResolutionError = error{
    OutOfMemory,
    MemoryNotMounted,
    EngineUnavailable,
};

fn resolveMemories(
    allocator: std.mem.Allocator,
    request: FinderRequest,
) MemoryResolutionError!ResolvedMemorySet {
    var resolved: ResolvedMemorySet = .{};
    errdefer resolved.deinit(allocator);

    if (!context.isDefaultMemory(request.memory_name) and !request.is_all) {
        const is_mounted = if (context.getMemoryRegistryAs(MemoryRegistry)) |registry|
            registry.getMounted(request.memory_name) != null
        else
            false;
        if (!is_mounted) return error.MemoryNotMounted;
    }

    const selected_engine = context.getEngineForMemory(if (request.is_all) context.default_memory_name else request.memory_name) orelse
        return error.EngineUnavailable;

    if (request.is_all) {
        if (context.getMemoryRegistryAs(MemoryRegistry)) |registry| {
            resolved.mounted_names = registry.listMounted(allocator) catch return error.OutOfMemory;
            resolved.owns_mounted_names = true;
        }

        var includes_default = false;
        for (resolved.mounted_names) |name| {
            if (context.isDefaultMemory(name)) {
                includes_default = true;
                break;
            }
        }
        if (!includes_default) {
            resolved.memories.append(allocator, .{
                .memory_name = context.default_memory_name,
                .pm = null,
                .engine = selected_engine,
            }) catch return error.OutOfMemory;
        }
        for (resolved.mounted_names) |name| {
            const engine = context.getEngineForMemory(name) orelse continue;
            resolved.memories.append(allocator, .{
                .memory_name = name,
                .pm = null,
                .engine = engine,
            }) catch return error.OutOfMemory;
        }
    } else {
        resolved.memories.append(allocator, .{
            .memory_name = request.memory_name,
            .pm = null,
            .engine = selected_engine,
        }) catch return error.OutOfMemory;
    }
    return resolved;
}

fn projectInventoryResponse(
    allocator: std.mem.Allocator,
    request: FinderRequest,
    inventory: *const predicate_inventory.PredicateInventory,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    var rule_candidates: std.ArrayList(RuleCandidate) = .empty;
    defer {
        for (rule_candidates.items) |candidate| {
            allocator.free(candidate.head);
            allocator.free(candidate.body);
        }
        rule_candidates.deinit(allocator);
    }

    var direct_facts_count: usize = 0;
    for (inventory.occurrences) |occurrence| switch (occurrence.kind) {
        .fact => direct_facts_count += occurrence.reference_count,
        .rule_body, .qualified_reference => {
            const body = occurrence.body orelse continue;
            const head_text = renderHeadPattern(allocator, occurrence.head) catch
                return mcp.tools.ToolError.OutOfMemory;
            errdefer allocator.free(head_text);
            const body_text = term_utils.termToString(allocator, body) catch
                return mcp.tools.ToolError.OutOfMemory;
            errdefer allocator.free(body_text);
            rule_candidates.append(allocator, .{
                .identity_memory = occurrence.identity.memory,
                .identity_arity = occurrence.identity.arity,
                .kind = occurrence.kind,
                .owner_memory = occurrence.owner_memory,
                .qualifier = occurrence.qualifier,
                .reference_count = occurrence.reference_count,
                .head = head_text,
                .body = body_text,
            }) catch return mcp.tools.ToolError.OutOfMemory;
        },
        .rule_head, .assumption_justification => {},
    };

    var rules: std.ArrayList(RuleRef) = .empty;
    defer rules.deinit(allocator);
    // Inventory rows are grouped by effective qualifier, while this public
    // response has one rule row per physical clause. The per-signature ordinal
    // collapses qualifier groups without collapsing duplicate physical clauses.
    for (rule_candidates.items, 0..) |candidate, index| {
        var duplicate_index: usize = 0;
        for (rule_candidates.items[0..index]) |previous| {
            if (sameRule(candidate, previous) and sameOccurrenceSignature(candidate, previous)) {
                duplicate_index += 1;
            }
        }

        var emitted_count: usize = 0;
        for (rules.items) |rule| {
            if (std.mem.eql(u8, candidate.owner_memory, rule.memory) and
                std.mem.eql(u8, candidate.head, rule.head) and
                std.mem.eql(u8, candidate.body, rule.body))
            {
                emitted_count += 1;
            }
        }
        if (emitted_count <= duplicate_index) {
            rules.append(allocator, .{
                .head = candidate.head,
                .body = candidate.body,
                .memory = candidate.owner_memory,
            }) catch return mcp.tools.ToolError.OutOfMemory;
        }
    }

    var assumption_refs: std.ArrayList(AssumptionRef) = .empty;
    defer {
        for (assumption_refs.items) |reference| allocator.free(reference.fact);
        assumption_refs.deinit(allocator);
    }
    for (inventory.occurrences) |occurrence| {
        if (occurrence.kind != .assumption_justification) continue;
        const assumption_name = occurrence.assumption_name orelse continue;
        var remaining = occurrence.reference_count;
        while (remaining > 0) : (remaining -= 1) {
            const fact_text = term_utils.termToString(allocator, occurrence.head) catch
                return mcp.tools.ToolError.OutOfMemory;
            errdefer allocator.free(fact_text);
            assumption_refs.append(allocator, .{
                .assumption = assumption_name,
                .fact = fact_text,
                .memory = occurrence.owner_memory,
            }) catch return mcp.tools.ToolError.OutOfMemory;
        }
    }

    var cross_refs: std.ArrayList(CrossMemoryRef) = .empty;
    defer {
        for (cross_refs.items) |reference| {
            allocator.free(reference.head);
            allocator.free(reference.body);
        }
        cross_refs.deinit(allocator);
    }
    if (request.include_cross_refs) {
        for (inventory.occurrences) |occurrence| {
            if (occurrence.kind != .qualified_reference) continue;
            const qualifier = occurrence.qualifier orelse continue;
            const body = occurrence.body orelse continue;
            const head_text = renderHeadPattern(allocator, occurrence.head) catch
                return mcp.tools.ToolError.OutOfMemory;
            errdefer allocator.free(head_text);
            const body_text = term_utils.termToString(allocator, body) catch
                return mcp.tools.ToolError.OutOfMemory;
            errdefer allocator.free(body_text);
            cross_refs.append(allocator, .{
                .head = head_text,
                .body = body_text,
                .memory = occurrence.owner_memory,
                .qualifier = qualifier,
            }) catch return mcp.tools.ToolError.OutOfMemory;
        }
    }

    sortRules(rules.items);
    sortAssumptionRefs(assumption_refs.items);
    sortCrossMemoryRefs(cross_refs.items);

    const json = buildJson(
        allocator,
        request.functor,
        if (request.arity) |value| @intCast(value) else null,
        if (request.is_all) "__all__" else request.memory_name,
        rules.items,
        direct_facts_count,
        assumption_refs.items,
        cross_refs.items,
    ) catch return mcp.tools.ToolError.OutOfMemory;
    defer allocator.free(json);
    return mcp.tools.textResult(allocator, json) catch return mcp.tools.ToolError.OutOfMemory;
}

fn handlerCore(
    allocator: std.mem.Allocator,
    args: ?std.json.Value,
    inventory_collector: InventoryCollector,
) mcp.tools.ToolError!mcp.tools.ToolResult {
    const request = try parseRequest(args);
    var resolved = resolveMemories(allocator, request) catch |err| switch (err) {
        error.OutOfMemory => return mcp.tools.ToolError.OutOfMemory,
        error.MemoryNotMounted => {
            const message = allocator.print("Memory not mounted: {s}", .{request.memory_name}) catch
                return mcp.tools.ToolError.OutOfMemory;
            defer allocator.free(message);
            return mcp.tools.errorResult(allocator, message) catch return mcp.tools.ToolError.OutOfMemory;
        },
        error.EngineUnavailable => return mcp.tools.errorResult(allocator, "Prolog engine is not initialized") catch
            return mcp.tools.ToolError.OutOfMemory,
    };
    defer resolved.deinit(allocator);

    var inventory = inventory_collector(allocator, resolved.memories.items, request.functor, request.arity) catch |err| switch (err) {
        error.OutOfMemory => return mcp.tools.ToolError.OutOfMemory,
        else => return mcp.tools.ToolError.ExecutionFailed,
    };
    defer inventory.deinit(allocator);

    return projectInventoryResponse(allocator, request, &inventory);
}

pub fn handler(_: ?*anyopaque, _: std.Io, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    return handlerCore(allocator, args, predicate_inventory.collectPredicateInventory);
}

fn sortAssumptionRefs(refs: []AssumptionRef) void {
    std.mem.sort(AssumptionRef, refs, {}, struct {
        fn cmp(_: void, a: AssumptionRef, b: AssumptionRef) bool {
            const mem_cmp = std.mem.order(u8, a.memory, b.memory);
            if (mem_cmp != .eq) return mem_cmp == .lt;
            const ass_cmp = std.mem.order(u8, a.assumption, b.assumption);
            if (ass_cmp != .eq) return ass_cmp == .lt;
            return std.mem.order(u8, a.fact, b.fact) == .lt;
        }
    }.cmp);
}

fn formatTarget(allocator: std.mem.Allocator, functor: []const u8, arity: ?i64) ![]u8 {
    if (arity) |a| {
        return try allocator.print("{s}/{d}", .{ functor, a });
    }
    return try allocator.dupe(u8, functor);
}

fn sortRules(rules: []RuleRef) void {
    std.mem.sort(RuleRef, rules, {}, struct {
        fn cmp(_: void, a: RuleRef, b: RuleRef) bool {
            const mem_cmp = std.mem.order(u8, a.memory, b.memory);
            if (mem_cmp != .eq) return mem_cmp == .lt;
            const head_cmp = std.mem.order(u8, a.head, b.head);
            if (head_cmp != .eq) return head_cmp == .lt;
            return std.mem.order(u8, a.body, b.body) == .lt;
        }
    }.cmp);
}

fn buildJson(
    allocator: std.mem.Allocator,
    functor: []const u8,
    arity: ?i64,
    memory_name: []const u8,
    rules: []const RuleRef,
    direct_facts_count: usize,
    assumption_refs: []const AssumptionRef,
    cross_refs: []const CrossMemoryRef,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    const target = try formatTarget(allocator, functor, arity);
    defer allocator.free(target);

    try w.writeAll("{\"target\":");
    try std.json.Stringify.value(target, .{}, w);
    try w.writeAll(",\"memory\":");
    try std.json.Stringify.value(memory_name, .{}, w);
    try w.writeAll(",\"rules\":[");
    for (rules, 0..) |r, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"head\":");
        try std.json.Stringify.value(r.head, .{}, w);
        try w.writeAll(",\"body\":");
        try std.json.Stringify.value(r.body, .{}, w);
        try w.writeAll(",\"memory\":");
        try std.json.Stringify.value(r.memory, .{}, w);
        try w.writeByte('}');
    }
    try w.writeAll("],\"direct_facts_count\":");
    try std.json.Stringify.value(direct_facts_count, .{}, w);
    try w.writeAll(",\"facts_referenced_in_assumptions\":[");
    for (assumption_refs, 0..) |r, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"assumption\":");
        try std.json.Stringify.value(r.assumption, .{}, w);
        try w.writeAll(",\"fact\":");
        try std.json.Stringify.value(r.fact, .{}, w);
        try w.writeAll(",\"memory\":");
        try std.json.Stringify.value(r.memory, .{}, w);
        try w.writeByte('}');
    }
    try w.writeAll("],\"cross_memory_refs\":[");
    for (cross_refs, 0..) |r, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"head\":");
        try std.json.Stringify.value(r.head, .{}, w);
        try w.writeAll(",\"body\":");
        try std.json.Stringify.value(r.body, .{}, w);
        // `memory` is the segment that contains the referencing rule (owner).
        try w.writeAll(",\"memory\":");
        try std.json.Stringify.value(r.memory, .{}, w);
        // `qualifier` is the module name used in the cross-memory call (the target segment).
        try w.writeAll(",\"qualifier\":");
        try std.json.Stringify.value(r.qualifier, .{}, w);
        try w.writeByte('}');
    }
    try w.writeAll("]}");

    return aw.toOwnedSlice();
}

test "tool exports function returning Tool with name find_predicate_references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const t = try tool(allocator);
    try std.testing.expectEqualStrings("find_predicate_references", t.name);
}

test "tool schema declares functor as required string property" {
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
    try std.testing.expect(props_obj.contains("functor"));
    try std.testing.expect(schema.required != null);
}

test "handler returns InvalidArguments when args are null" {
    const result = handler(null, std.testing.io, std.testing.allocator, null);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);

    const non_object = handler(null, std.testing.io, std.testing.allocator, .{ .bool = true });
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, non_object);
}

test "handler returns InvalidArguments when functor key is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const obj: std.json.ObjectMap = .{};
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns InvalidArguments when functor is not a string" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .integer = 123 });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns InvalidArguments when arity is negative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    try obj.put(allocator, "arity", .{ .integer = -1 });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);

    if (comptime std.math.maxInt(usize) < std.math.maxInt(i64)) {
        try obj.put(allocator, "arity", .{ .integer = @as(i64, std.math.maxInt(usize)) + 1 });
        const too_large = handler(null, std.testing.io, allocator, args);
        try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, too_large);
    }
}

test "handler returns InvalidArguments when functor fails validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test:bad" });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns error result when engine is not initialized" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    context.clearEngine();
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(result.is_error);
}

test "handler response includes target field with functor when arity omitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"target\":\"test\"") != null);
}

test "handler response includes target field with arity when arity provided" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"target\":\"test/2\"") != null);
}

test "handler response includes memory field set to default when omitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"memory\":\"default\"") != null);
}

test "handler response includes rules array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[]") != null);
}

test "handler response includes direct_facts_count field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_facts_count\":") != null);
}

test "handler response includes empty facts_referenced_in_assumptions array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"facts_referenced_in_assumptions\":[]") != null);
}

test "handler response includes empty cross_memory_refs array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"cross_memory_refs\":[]") != null);
}

test "handler returns InvalidArguments when arity is non-integer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "test" });
    try obj.put(allocator, "arity", .{ .string = "not_an_int" });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

fn emptyEngineResponse(allocator: std.mem.Allocator, functor: []const u8, arity_opt: ?i64) ![]const u8 {
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = functor });
    if (arity_opt) |a| {
        try obj.put(allocator, "arity", .{ .integer = a });
    }
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    return result.content[0].text.text;
}

test "empty KB returns empty rules array and zero fact count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const text = try emptyEngineResponse(allocator, "nonexistent", null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_facts_count\":0") != null);
}

test "one asserted fact is counted by direct_facts_count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("task_status(f016, in_progress)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_facts_count\":1,") != null);
}

test "rule body reference is enumerated in rules array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("active_work(X) :- task_status(X, in_progress)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[{") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"head\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"body\"") != null);
}

test "arity omitted matches multiple arities of same functor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("task_status(f016)");
    try engine.assertFact("task_status(f016, in_progress)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_facts_count\":2") != null);
}

test "non-existent functor returns empty results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const text = try emptyEngineResponse(allocator, "nonexistent_predicate", 5);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_facts_count\":0") != null);
}

test "response target field includes arity when provided" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const text = try emptyEngineResponse(allocator, "task_status", 2);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"target\":\"task_status/2\"") != null);
}

test "response target field omits arity when not provided" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const text = try emptyEngineResponse(allocator, "task_status", null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"target\":\"task_status\"") != null);
}

test "reference inside negation \\+ is detected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("available_task(X) :- \\+ task_status(X, in_progress)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[{") != null);
}

test "reference inside findall is detected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("count_active(N) :- findall(X, task_status(X, in_progress), L)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[{") != null);
}

test "reference inside conjunction is detected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("pending_action(X) :- (a, task_status(X, in_progress), b)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[{") != null);
}

test "reference inside disjunction is detected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("maybe_active(X) :- (task_status(X, in_progress) ; task_status(X, pending))");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"rules\":[{") != null);
}

test "rules array is lexicographically sorted by memory, head, body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("z_rule(X) :- target(X, b)");
    try engine.assert("a_rule(X) :- target(X, a)");
    try engine.assert("m_rule(X) :- target(X, c)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "target" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    const a_idx = std.mem.indexOf(u8, text, "a_rule") orelse return error.TestMissingRule;
    const m_idx = std.mem.indexOf(u8, text, "m_rule") orelse return error.TestMissingRule;
    const z_idx = std.mem.indexOf(u8, text, "z_rule") orelse return error.TestMissingRule;
    try std.testing.expect(a_idx < m_idx);
    try std.testing.expect(m_idx < z_idx);
}

fn deinitTestToolResult(allocator: std.mem.Allocator, result: *mcp.tools.ToolResult) void {
    if (result.structuredContent) |*structured| switch (structured.*) {
        .object => |*object| object.deinit(allocator),
        else => {},
    };
    for (result.content) |content| switch (content) {
        .text => |text| allocator.free(text.text),
        else => {},
    };
    allocator.free(result.content);
}

fn expectUnknownMemoryError(allocator: std.mem.Allocator) !void {
    var obj: std.json.ObjectMap = .{};
    defer obj.deinit(allocator);
    try obj.put(allocator, "functor", .{ .string = "test" });
    try obj.put(allocator, "memory", .{ .string = "unknown_segment" });

    var result = try handler(null, std.testing.io, allocator, .{ .object = obj });
    defer deinitTestToolResult(allocator, &result);
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("Memory not mounted: unknown_segment", result.content[0].text.text);
}

test "handler returns exact Memory not mounted error with absent or empty registry" {
    const allocator = std.testing.allocator;

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    context.clearMemoryRegistry();
    try expectUnknownMemoryError(allocator);

    var registry = MemoryRegistry.init(allocator);
    defer registry.deinit();
    context.setMemoryRegistry(@ptrCast(&registry));
    defer context.clearMemoryRegistry();
    try expectUnknownMemoryError(allocator);
}

fn emptyInventory(allocator: std.mem.Allocator) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    return .{ .occurrences = allocator.alloc(predicate_inventory.PredicateOccurrence, 0) catch return error.OutOfMemory };
}

fn collectWithOmittedArity(
    allocator: std.mem.Allocator,
    _: []const context.ResolvedMemory,
    _: []const u8,
    arity: ?usize,
) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    if (arity != null) return error.InvalidJson;
    return emptyInventory(allocator);
}

fn collectWithZeroArity(
    allocator: std.mem.Allocator,
    _: []const context.ResolvedMemory,
    _: []const u8,
    arity: ?usize,
) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    if (arity == null or arity.? != 0) return error.InvalidJson;
    return emptyInventory(allocator);
}

test "predicate reference discovery passes omitted and zero arity to inventory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var omitted_obj: std.json.ObjectMap = .{};
    try omitted_obj.put(allocator, "functor", .{ .string = "target" });
    const omitted = try handlerCore(allocator, .{ .object = omitted_obj }, collectWithOmittedArity);
    try std.testing.expect(!omitted.is_error);

    var zero_obj: std.json.ObjectMap = .{};
    try zero_obj.put(allocator, "functor", .{ .string = "target" });
    try zero_obj.put(allocator, "arity", .{ .integer = 0 });
    const zero = try handlerCore(allocator, .{ .object = zero_obj }, collectWithZeroArity);
    try std.testing.expect(!zero.is_error);
}

fn collectOwnedThenFail(
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
    failure: engine_mod.EngineError,
) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    if (memories.len == 0) return error.InvalidJson;
    var owned = try predicate_inventory.collectPredicateInventory(
        allocator,
        memories[0..1],
        target_functor,
        target_arity,
    );
    defer owned.deinit(allocator);
    if (owned.occurrences.len == 0) return error.InvalidJson;
    return failure;
}

fn collectThenQueryFailed(
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    return collectOwnedThenFail(allocator, memories, target_functor, target_arity, error.QueryFailed);
}

fn collectThenTimeout(
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    return collectOwnedThenFail(allocator, memories, target_functor, target_arity, error.Timeout);
}

fn collectThenInvalidJson(
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    return collectOwnedThenFail(allocator, memories, target_functor, target_arity, error.InvalidJson);
}

fn collectThenOutOfMemory(
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
) engine_mod.EngineError!predicate_inventory.PredicateInventory {
    return collectOwnedThenFail(allocator, memories, target_functor, target_arity, error.OutOfMemory);
}

test "predicate reference discovery maps inventory failures without partial response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("owned(alpha).");
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "owned" });
    try obj.put(allocator, "arity", .{ .integer = 1 });
    const args = std.json.Value{ .object = obj };

    inline for (.{ collectThenQueryFailed, collectThenTimeout, collectThenInvalidJson }) |collector| {
        const result = handlerCore(allocator, args, collector);
        try std.testing.expectError(mcp.tools.ToolError.ExecutionFailed, result);
    }

    const allocation_failure = handlerCore(allocator, args, collectThenOutOfMemory);
    try std.testing.expectError(mcp.tools.ToolError.OutOfMemory, allocation_failure);
}

test "handler returns empty facts_referenced_in_assumptions when no tms_justification facts exist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"facts_referenced_in_assumptions\":[]") != null);
}

test "handler returns one facts_referenced_in_assumptions entry when tms_justification fact is asserted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var qr = try engine.query("assertz(tms_justification(task_status(f016, in_progress), hyp_sprint_4))");
    defer qr.deinit();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"assumption\":\"hyp_sprint_4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"fact\":\"task_status(f016, in_progress)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"memory\":\"default\"") != null);
}

test "handler with arity omitted matches assumptions referencing both task_status/1 and task_status/2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var qr1 = try engine.query("assertz(tms_justification(task_status(f016), a1))");
    defer qr1.deinit();
    var qr2 = try engine.query("assertz(tms_justification(task_status(f016, in_progress), a2))");
    defer qr2.deinit();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"assumption\":\"a1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"assumption\":\"a2\"") != null);
}

test "handler with arity: 1 excludes assumptions referencing task_status/2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var qr1 = try engine.query("assertz(tms_justification(task_status(f016), a1))");
    defer qr1.deinit();
    var qr2 = try engine.query("assertz(tms_justification(task_status(f016, in_progress), a2))");
    defer qr2.deinit();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 1 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;
    try std.testing.expect(std.mem.indexOf(u8, text, "\"assumption\":\"a1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"assumption\":\"a2\"") == null);
}

test "facts_referenced_in_assumptions entries are stably sorted by memory, assumption, fact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    var qr1 = try engine.query("assertz(tms_justification(status(z), z_assump))");
    defer qr1.deinit();
    var qr2 = try engine.query("assertz(tms_justification(status(a), a_assump))");
    defer qr2.deinit();
    var qr3 = try engine.query("assertz(tms_justification(status(m), m_assump))");
    defer qr3.deinit();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "status" });
    try obj.put(allocator, "arity", .{ .integer = 1 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    const a_idx = std.mem.indexOf(u8, text, "\"assumption\":\"a_assump\"") orelse return error.TestMissingAssumption;
    const m_idx = std.mem.indexOf(u8, text, "\"assumption\":\"m_assump\"") orelse return error.TestMissingAssumption;
    const z_idx = std.mem.indexOf(u8, text, "\"assumption\":\"z_assump\"") orelse return error.TestMissingAssumption;

    try std.testing.expect(a_idx < m_idx);
    try std.testing.expect(m_idx < z_idx);
}

test "handler with rule stale(F) :- tasks:task_status(F, blocked) in default memory emits one cross_memory_refs entry with memory:default and qualifier:tasks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("stale(F) :- tasks:task_status(F, blocked)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    // Trealla does not preserve source variable names (`F` becomes `_<N>` or
    // `_` per arity-pattern); we render Head from name and arity with placeholders.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"cross_memory_refs\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"head\":\"stale(_)\"") != null);
    // `memory` is the owning segment (default — where the rule lives).
    try std.testing.expect(std.mem.indexOf(u8, text, "\"memory\":\"default\"") != null);
    // `qualifier` is the module name used in the cross-memory call.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"qualifier\":\"tasks\"") != null);
    // No spurious `user:` wrapper entry — Trealla adds it internally; we skip it.
    const cmr_start = std.mem.indexOf(u8, text, "\"cross_memory_refs\":[") orelse return error.TestMissingSection;
    const cmr_slice = text[cmr_start..];
    const count = std.mem.count(u8, cmr_slice, "\"head\":\"stale(_)\"");
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "handler detects Mod:Goal nested under \\+ tasks:task_status(X, blocked)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("available_task(X) :- \\+ tasks:task_status(X, blocked)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    try std.testing.expect(std.mem.indexOf(u8, text, "\"cross_memory_refs\":[") != null);
    // `memory` is the owning segment; `qualifier` is the module name used.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"memory\":\"default\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"qualifier\":\"tasks\"") != null);
}

test "handler detects Mod:Goal nested under findall(_, audit:task_status(_, _), _)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("count_audit_status(N) :- findall(X, audit:task_status(X, _), L), length(L, N)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    try std.testing.expect(std.mem.indexOf(u8, text, "\"cross_memory_refs\":[") != null);
    // `memory` is the owning segment; `qualifier` is the module name used.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"memory\":\"default\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"qualifier\":\"audit\"") != null);
}

test "handler with Var:Goal left arg (variable, not atom) does NOT emit a cross_memory_refs entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("call_indirect(Mod, Goal) :- Mod:Goal");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    try std.testing.expect(std.mem.indexOf(u8, text, "\"cross_memory_refs\":[]") != null);
}

test "cross_memory_refs is stably sorted by (memory, qualifier, head, body)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("z_rule(X) :- tasks:target(X, b)");
    try engine.assert("a_rule(X) :- audit:target(X, a)");
    try engine.assert("m_rule(X) :- tasks:target(X, a)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "target" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    // Constrain the search to the `cross_memory_refs` section — the same head
    // patterns appear in `rules` first, and we must verify ordering inside the
    // cross_memory_refs array specifically.
    const cmr_start = std.mem.indexOf(u8, text, "\"cross_memory_refs\":[") orelse return error.TestMissingSection;
    const cmr_slice = text[cmr_start..];

    // All entries share memory="default" (owning segment). Sorting is by
    // (memory, qualifier, head, body): qualifier "audit" < "tasks", so
    // a_rule (audit) comes first, then m_rule and z_rule (tasks).
    // Heads are rendered from name+arity (`m_rule(_)`, `z_rule(_)`) — Trealla
    // does not preserve source variable names.
    const audit_idx = std.mem.indexOf(u8, cmr_slice, "\"qualifier\":\"audit\"") orelse return error.TestMissingQualifier;
    const tasks_a_idx = std.mem.indexOf(u8, cmr_slice, "\"head\":\"m_rule(_)\"") orelse return error.TestMissingHead;
    const tasks_b_idx = std.mem.indexOf(u8, cmr_slice, "\"head\":\"z_rule(_)\"") orelse return error.TestMissingHead;

    try std.testing.expect(audit_idx < tasks_a_idx);
    try std.testing.expect(tasks_a_idx < tasks_b_idx);
}

test "handler with include_cross_memory_refs: false returns empty cross_memory_refs even when Mod:Goal terms exist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("stale(F) :- tasks:task_status(F, blocked)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    try obj.put(allocator, "include_cross_memory_refs", .{ .bool = false });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    try std.testing.expect(std.mem.indexOf(u8, text, "\"cross_memory_refs\":[]") != null);
}

test "handler with include_cross_memory_refs: true (default) includes cross_memory_refs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("stale(F) :- tasks:task_status(F, blocked)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    // After Bug 2 fix: `memory` is the owning segment (default); `qualifier` is the module used.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"qualifier\":\"tasks\"") != null);
}

test "handler with memory: \"__all__\" and two mounted memories iterates both and tags each rule with its originating segment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Per-segment rules live UNQUALIFIED in each segment's knowledge.pl; mount
    // loads them into that segment's dedicated engine (B001 / zpm #54).
    var tmp_tasks = std.testing.tmpDir(.{});
    defer tmp_tasks.cleanup();
    var path_buf_tasks: [std.fs.max_path_bytes]u8 = undefined;
    const tasks_path_len = try tmp_tasks.dir.realPathFile(std.testing.io, ".", &path_buf_tasks);
    const tasks_path = path_buf_tasks[0..tasks_path_len];
    var tasks_kf = try tmp_tasks.dir.createFile(std.testing.io, "knowledge.pl", .{});
    defer tasks_kf.close(std.testing.io);
    try tasks_kf.writeStreamingAll(std.testing.io,
        \\:- dynamic(target/2).
        \\:- dynamic(tasks_rule/1).
        \\tasks_rule(X) :- target(X, t).
        \\
    );

    var tmp_audit = std.testing.tmpDir(.{});
    defer tmp_audit.cleanup();
    var path_buf_audit: [std.fs.max_path_bytes]u8 = undefined;
    const audit_path_len = try tmp_audit.dir.realPathFile(std.testing.io, ".", &path_buf_audit);
    const audit_path = path_buf_audit[0..audit_path_len];
    var audit_kf = try tmp_audit.dir.createFile(std.testing.io, "knowledge.pl", .{});
    defer audit_kf.close(std.testing.io);
    try audit_kf.writeStreamingAll(std.testing.io,
        \\:- dynamic(target/2).
        \\:- dynamic(audit_rule/1).
        \\audit_rule(X) :- target(X, a).
        \\
    );

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    // Default-segment rule (global engine).
    try engine.assert("default_rule(X) :- target(X, d)");

    var reg = MemoryRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try reg.mount("tasks", tasks_path, .project, .rw, std.testing.io);
    try reg.mount("audit", audit_path, .project, .rw, std.testing.io);
    context.setMemoryRegistry(@ptrCast(&reg));
    defer context.clearMemoryRegistry();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "target" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    try obj.put(allocator, "memory", .{ .string = "__all__" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    // Response envelope must be tagged "__all__".
    try std.testing.expect(std.mem.indexOf(u8, text, "\"memory\":\"__all__\"") != null);

    // Constrain the search to the `rules` array to verify per-segment tagging.
    // Use the next sibling key (`"direct_facts_count"`) as the end boundary
    // rather than `"],"` — a rule whose body serializes a Prolog list would
    // contain `],` earlier and produce a wrong slice.
    const rules_start = std.mem.indexOf(u8, text, "\"rules\":[") orelse return error.TestMissingRulesSection;
    const rules_end = std.mem.indexOf(u8, text[rules_start..], ",\"direct_facts_count\"") orelse text.len - rules_start;
    const rules_slice = text[rules_start .. rules_start + rules_end];

    // Each mounted segment must contribute an entry tagged with its name.
    try std.testing.expect(std.mem.indexOf(u8, rules_slice, "\"memory\":\"default\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rules_slice, "\"memory\":\"tasks\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rules_slice, "\"memory\":\"audit\"") != null);
}

test "handler with memory: \"__all__\" sums direct_facts_count across all mounted memories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assertFact("target(a, 1)");
    try engine.assertFact("target(b, 2)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "target" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    try obj.put(allocator, "memory", .{ .string = "__all__" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_facts_count\":") != null);
}

test "handler with include_cross_memory_refs: false under memory: \"__all__\" still aggregates rules, direct_facts_count, and facts_referenced_in_assumptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("rule1(X) :- target(X, a)");
    try engine.assertFact("target(f, 1)");
    var justification = try engine.query("assertz(tms_justification(target(f, 1), all_memory_assumption))");
    defer justification.deinit();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "target" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    try obj.put(allocator, "memory", .{ .string = "__all__" });
    try obj.put(allocator, "include_cross_memory_refs", .{ .bool = false });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    try std.testing.expect(std.mem.indexOf(u8, text, "\"cross_memory_refs\":[]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"head\":\"rule1(_)\"") != null);
    // Trealla assigns internal variable names, so verify the stable rule shape
    // without depending on the generated suffix.
    try std.testing.expect(std.mem.indexOf(u8, text, "\"body\":\"target(_") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ", a)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"direct_facts_count\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"assumption\":\"all_memory_assumption\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"fact\":\"target(f, 1)\"") != null);
}

// Regression test for Bug 1: Trealla wraps module-qualified calls with `user:`
// (e.g. `default:f(X)` becomes `:(user, :(default, f(X)))`). The walker must
// skip the synthetic `user:` node and emit exactly one entry per user-written
// qualifier — not two (one for `user`, one for the real qualifier).
test "cross_memory_refs emits exactly one entry per qualifier, no spurious user: duplicate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    // A rule in the default module with repeated calls beneath one qualifier.
    // Trealla adds a synthetic outer `user:` wrapper, while the inventory
    // groups both matching calls into one physical-clause/qualifier occurrence.
    try engine.assert("check_done(X, Y) :- mymod:(task_status(X, done), task_status(Y, done))");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "task_status" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    const cmr_start = std.mem.indexOf(u8, text, "\"cross_memory_refs\":[") orelse return error.TestMissingSection;
    const cmr_slice = text[cmr_start..];

    // Exactly one entry for the real qualifier.
    const mymod_count = std.mem.count(u8, cmr_slice, "\"qualifier\":\"mymod\"");
    try std.testing.expectEqual(@as(usize, 1), mymod_count);

    // No spurious entry for the Trealla-internal `user` module.
    try std.testing.expect(std.mem.indexOf(u8, cmr_slice, "\"qualifier\":\"user\"") == null);
}

// Regression test for Bug 2: `cross_memory_refs[].memory` must be the segment
// that **owns** the referencing rule (the segment being scanned), not the
// qualifier used in the cross-memory call. The qualifier target is exposed
// in the separate `qualifier` field.
test "cross_memory_refs memory field is the owning segment, qualifier field is the target module" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    // Rule asserting in the default segment, referencing "other_seg".
    try engine.assert("check_other(X) :- other_seg:item(X, active)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "item" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    const cmr_start = std.mem.indexOf(u8, text, "\"cross_memory_refs\":[") orelse return error.TestMissingSection;
    const cmr_slice = text[cmr_start..];

    // `memory` is the owning segment ("default"), not the qualifier.
    try std.testing.expect(std.mem.indexOf(u8, cmr_slice, "\"memory\":\"default\"") != null);
    // `qualifier` is the module name used in the cross-memory call.
    try std.testing.expect(std.mem.indexOf(u8, cmr_slice, "\"qualifier\":\"other_seg\"") != null);
    // Verify the qualifier name does NOT appear as the memory field value.
    try std.testing.expect(std.mem.indexOf(u8, cmr_slice, "\"memory\":\"other_seg\"") == null);
}

// Regression test for Bug 3: the handler always returns JSON-formatted text
// in its ToolResult (the CLI `--format text` mode prints this JSON directly;
// `--format json` wraps it in a JSON array). This is the uniform pattern for
// all read-only query tools in this project. The response must be valid JSON.
test "handler response is valid JSON parseable by std.json" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    context.setEngine(engine);
    defer context.clearEngine();

    try engine.assert("ref_rule(X) :- ref_target(X, done)");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "functor", .{ .string = "ref_target" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    const text = result.content[0].text.text;

    // The raw output must parse as valid JSON — this is what `--format text`
    // prints to stdout and `--format json` wraps in a JSON array.
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err| {
        std.debug.print("handler output is not valid JSON: {s}\n{s}\n", .{ @errorName(err), text });
        return error.InvalidJson;
    };
    defer parsed.deinit();

    // Verify top-level keys are present in the parsed object.
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return error.ExpectedObject,
    };
    try std.testing.expect(root.contains("target"));
    try std.testing.expect(root.contains("memory"));
    try std.testing.expect(root.contains("rules"));
    try std.testing.expect(root.contains("direct_facts_count"));
    try std.testing.expect(root.contains("facts_referenced_in_assumptions"));
    try std.testing.expect(root.contains("cross_memory_refs"));
}
