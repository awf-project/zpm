const std = @import("std");
const context = @import("context.zig");
const engine_mod = @import("../prolog/engine.zig");
const registry_mod = @import("../memory/registry.zig");
const term_utils = @import("term_utils");

const cloneTerm = engine_mod.cloneOwnedTerm;
const deinitOwnedTerm = engine_mod.deinitOwnedTerm;

pub const PredicateIdentity = struct {
    memory: []const u8,
    functor: []const u8,
    arity: usize,
};

pub const PredicateOccurrenceKind = enum {
    fact,
    rule_head,
    rule_body,
    assumption_justification,
    qualified_reference,
};

pub const PredicateOccurrence = struct {
    identity: PredicateIdentity,
    kind: PredicateOccurrenceKind,
    owner_memory: []const u8,
    qualifier: ?[]const u8,
    head: engine_mod.Term,
    body: ?engine_mod.Term,
    assumption_name: ?[]const u8,
    reference_count: usize,
};

pub const PredicateInventory = struct {
    occurrences: []PredicateOccurrence,

    pub fn deinit(self: *PredicateInventory, allocator: std.mem.Allocator) void {
        for (self.occurrences) |occurrence| deinitOccurrence(allocator, occurrence);
        allocator.free(self.occurrences);
    }
};

const MatchGroup = struct {
    memory: []const u8,
    qualifier: ?[]const u8,
    arity: usize,
    count: usize,
};

const PredicateDescriptor = struct {
    functor: []const u8,
    arity: usize,
};

const SortableOccurrence = struct {
    occurrence: PredicateOccurrence,
    head_key: []u8,
    body_key: ?[]u8,
};

const discovery_query =
    "findall(F/A,(current_predicate(F/A),functor(H,F,A)," ++
    "\\+ predicate_property(H,built_in),\\+ predicate_property(H,imported_from(_))," ++
    "once('$clause'(H,_))),Predicates)";

fn deinitOccurrence(allocator: std.mem.Allocator, occurrence: PredicateOccurrence) void {
    allocator.free(occurrence.identity.memory);
    allocator.free(occurrence.identity.functor);
    allocator.free(occurrence.owner_memory);
    if (occurrence.qualifier) |qualifier| allocator.free(qualifier);
    deinitOwnedTerm(allocator, occurrence.head);
    if (occurrence.body) |body| deinitOwnedTerm(allocator, body);
    if (occurrence.assumption_name) |assumption_name| allocator.free(assumption_name);
}

fn deinitOccurrenceList(allocator: std.mem.Allocator, occurrences: *std.ArrayList(PredicateOccurrence)) void {
    for (occurrences.items) |occurrence| deinitOccurrence(allocator, occurrence);
    occurrences.deinit(allocator);
}

fn cloneNormalizedTerm(
    allocator: std.mem.Allocator,
    term: engine_mod.Term,
    variables: *std.StringHashMap(usize),
    next_variable: *usize,
) error{OutOfMemory}!engine_mod.Term {
    return switch (term) {
        .atom => |value| .{ .atom = allocator.dupe(u8, value) catch return error.OutOfMemory },
        .variable => |value| blk: {
            const index = variables.get(value) orelse index: {
                const new_index = next_variable.*;
                variables.put(value, new_index) catch return error.OutOfMemory;
                next_variable.* += 1;
                break :index new_index;
            };
            const normalized = std.fmt.allocPrint(allocator, "_V{d}", .{index}) catch return error.OutOfMemory;
            break :blk .{ .variable = normalized };
        },
        .integer => |value| .{ .integer = value },
        .float => |value| .{ .float = value },
        .compound => |compound| blk: {
            const functor = allocator.dupe(u8, compound.functor) catch return error.OutOfMemory;
            errdefer allocator.free(functor);
            const args = allocator.alloc(engine_mod.Term, compound.args.len) catch return error.OutOfMemory;
            var built: usize = 0;
            errdefer {
                for (args[0..built]) |arg| deinitOwnedTerm(allocator, arg);
                allocator.free(args);
            }
            while (built < compound.args.len) : (built += 1) {
                args[built] = try cloneNormalizedTerm(allocator, compound.args[built], variables, next_variable);
            }
            break :blk .{ .compound = .{ .functor = functor, .args = args } };
        },
        .list => |items| blk: {
            const copy = allocator.alloc(engine_mod.Term, items.len) catch return error.OutOfMemory;
            var built: usize = 0;
            errdefer {
                for (copy[0..built]) |item| deinitOwnedTerm(allocator, item);
                allocator.free(copy);
            }
            while (built < items.len) : (built += 1) {
                copy[built] = try cloneNormalizedTerm(allocator, items[built], variables, next_variable);
            }
            break :blk .{ .list = copy };
        },
    };
}

fn appendOccurrence(
    allocator: std.mem.Allocator,
    occurrences: *std.ArrayList(PredicateOccurrence),
    identity_memory: []const u8,
    identity_functor: []const u8,
    identity_arity: usize,
    kind: PredicateOccurrenceKind,
    owner_memory: []const u8,
    qualifier: ?[]const u8,
    head: engine_mod.Term,
    body: ?engine_mod.Term,
    assumption_name: ?[]const u8,
    reference_count: usize,
) engine_mod.EngineError!void {
    std.debug.assert(reference_count > 0);

    const memory_copy = allocator.dupe(u8, identity_memory) catch return error.OutOfMemory;
    errdefer allocator.free(memory_copy);
    const functor_copy = allocator.dupe(u8, identity_functor) catch return error.OutOfMemory;
    errdefer allocator.free(functor_copy);
    const owner_copy = allocator.dupe(u8, owner_memory) catch return error.OutOfMemory;
    errdefer allocator.free(owner_copy);
    const qualifier_copy = if (qualifier) |value|
        allocator.dupe(u8, value) catch return error.OutOfMemory
    else
        null;
    errdefer if (qualifier_copy) |value| allocator.free(value);
    const assumption_copy = if (assumption_name) |value|
        allocator.dupe(u8, value) catch return error.OutOfMemory
    else
        null;
    errdefer if (assumption_copy) |value| allocator.free(value);

    var variables = std.StringHashMap(usize).init(allocator);
    defer variables.deinit();
    var next_variable: usize = 0;
    const head_copy = try cloneNormalizedTerm(allocator, head, &variables, &next_variable);
    errdefer deinitOwnedTerm(allocator, head_copy);
    const body_copy = if (body) |value|
        try cloneNormalizedTerm(allocator, value, &variables, &next_variable)
    else
        null;
    errdefer if (body_copy) |value| deinitOwnedTerm(allocator, value);

    occurrences.append(allocator, .{
        .identity = .{ .memory = memory_copy, .functor = functor_copy, .arity = identity_arity },
        .kind = kind,
        .owner_memory = owner_copy,
        .qualifier = qualifier_copy,
        .head = head_copy,
        .body = body_copy,
        .assumption_name = assumption_copy,
        .reference_count = reference_count,
    }) catch return error.OutOfMemory;
}

fn isSameOptionalString(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn addMatch(
    allocator: std.mem.Allocator,
    groups: *std.ArrayList(MatchGroup),
    memory: []const u8,
    qualifier: ?[]const u8,
    arity: usize,
) error{OutOfMemory}!void {
    for (groups.items) |*group| {
        if (group.arity == arity and
            std.mem.eql(u8, group.memory, memory) and
            isSameOptionalString(group.qualifier, qualifier))
        {
            group.count += 1;
            return;
        }
    }
    groups.append(allocator, .{
        .memory = memory,
        .qualifier = qualifier,
        .arity = arity,
        .count = 1,
    }) catch return error.OutOfMemory;
}

fn matchesTarget(functor: []const u8, arity: usize, target_functor: []const u8, target_arity: ?usize) bool {
    return std.mem.eql(u8, functor, target_functor) and (target_arity == null or target_arity.? == arity);
}

fn isCallableArgument(functor: []const u8, index: usize) bool {
    if (std.mem.eql(u8, functor, "setup_call_catcher_cleanup")) {
        return index == 0 or index == 1 or index == 3;
    }
    if (std.mem.eql(u8, functor, ",") or
        std.mem.eql(u8, functor, ";") or
        std.mem.eql(u8, functor, "->") or
        std.mem.eql(u8, functor, "*->") or
        std.mem.eql(u8, functor, "setup_call_cleanup") or
        std.mem.eql(u8, functor, "call_cleanup") or
        std.mem.eql(u8, functor, "forall"))
    {
        return true;
    }
    if (std.mem.eql(u8, functor, "\\+") or
        std.mem.eql(u8, functor, "once") or
        std.mem.eql(u8, functor, "ignore") or
        std.mem.eql(u8, functor, "not") or
        std.mem.eql(u8, functor, "call"))
    {
        return index == 0;
    }
    if (std.mem.eql(u8, functor, "catch")) return index == 0 or index == 2;
    if (std.mem.eql(u8, functor, "findall") or
        std.mem.eql(u8, functor, "bagof") or
        std.mem.eql(u8, functor, "setof"))
    {
        return index == 1;
    }
    return false;
}

fn collectCallableMatches(
    allocator: std.mem.Allocator,
    term: engine_mod.Term,
    effective_memory: []const u8,
    effective_qualifier: ?[]const u8,
    extra_arity: usize,
    target_functor: []const u8,
    target_arity: ?usize,
    groups: *std.ArrayList(MatchGroup),
) error{OutOfMemory}!void {
    switch (term) {
        .atom => |value| {
            if (matchesTarget(value, extra_arity, target_functor, target_arity)) {
                try addMatch(allocator, groups, effective_memory, effective_qualifier, extra_arity);
            }
        },
        .compound => |compound| {
            if (std.mem.eql(u8, compound.functor, ":") and compound.args.len == 2) {
                switch (compound.args[0]) {
                    .atom => |qualifier| {
                        const is_user = std.mem.eql(u8, qualifier, "user");
                        try collectCallableMatches(
                            allocator,
                            compound.args[1],
                            if (is_user) effective_memory else qualifier,
                            if (is_user) effective_qualifier else qualifier,
                            extra_arity,
                            target_functor,
                            target_arity,
                            groups,
                        );
                    },
                    else => {},
                }
                return;
            }

            const callable_arity = compound.args.len + extra_arity;
            if (matchesTarget(compound.functor, callable_arity, target_functor, target_arity)) {
                try addMatch(allocator, groups, effective_memory, effective_qualifier, callable_arity);
            }
            for (compound.args, 0..) |arg, index| {
                if (!isCallableArgument(compound.functor, index)) continue;
                const nested_extra = if (std.mem.eql(u8, compound.functor, "call") and index == 0)
                    compound.args.len - 1
                else
                    0;
                try collectCallableMatches(
                    allocator,
                    arg,
                    effective_memory,
                    effective_qualifier,
                    nested_extra,
                    target_functor,
                    target_arity,
                    groups,
                );
            }
        },
        .variable, .integer, .float, .list => {},
    }
}

fn writeQuotedAtom(writer: *std.Io.Writer, atom: []const u8) !void {
    const can_write_bare = bare: {
        if (atom.len == 0 or !std.ascii.isLower(atom[0])) break :bare false;
        for (atom[1..]) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '_') break :bare false;
        }
        break :bare true;
    };
    if (can_write_bare) return writer.writeAll(atom);

    try writer.writeByte('\'');
    for (atom) |byte| switch (byte) {
        '\\', '\'' => {
            try writer.writeByte('\\');
            try writer.writeByte(byte);
        },
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('\'');
}

fn buildClauseListQuery(
    allocator: std.mem.Allocator,
    functor: []const u8,
    arity: usize,
) error{OutOfMemory}![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    const writer = &allocating.writer;
    writer.writeAll("findall([") catch return error.OutOfMemory;
    for (0..arity) |index| {
        if (index > 0) writer.writeByte(',') catch return error.OutOfMemory;
        writer.print("A{d}", .{index}) catch return error.OutOfMemory;
    }
    if (arity > 0) writer.writeByte(',') catch return error.OutOfMemory;
    writer.writeAll("Body],clause(") catch return error.OutOfMemory;
    writeQuotedAtom(writer, functor) catch return error.OutOfMemory;
    if (arity > 0) {
        writer.writeByte('(') catch return error.OutOfMemory;
        for (0..arity) |index| {
            if (index > 0) writer.writeByte(',') catch return error.OutOfMemory;
            writer.print("A{d}", .{index}) catch return error.OutOfMemory;
        }
        writer.writeByte(')') catch return error.OutOfMemory;
    }
    writer.writeAll(",Body),Clauses)") catch return error.OutOfMemory;
    return allocating.toOwnedSlice() catch return error.OutOfMemory;
}

fn candidate(term: engine_mod.Term) ?PredicateDescriptor {
    const compound = switch (term) {
        .compound => |value| value,
        else => return null,
    };
    if (!std.mem.eql(u8, compound.functor, "/") or compound.args.len != 2) return null;
    const functor = switch (compound.args[0]) {
        .atom => |value| value,
        else => return null,
    };
    const raw_arity = switch (compound.args[1]) {
        .integer => |value| value,
        else => return null,
    };
    if (raw_arity < 0) return null;
    return .{ .functor = functor, .arity = @intCast(raw_arity) };
}

fn shouldSkipCandidate(functor: []const u8) bool {
    return functor.len == 0 or
        functor[0] == '$' or
        std.mem.eql(u8, functor, "tms_justification") or
        std.mem.eql(u8, functor, "zpm_source") or
        std.mem.eql(u8, functor, "portray");
}

fn collectClauses(
    allocator: std.mem.Allocator,
    memory: context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
    occurrences: *std.ArrayList(PredicateOccurrence),
) engine_mod.EngineError!void {
    const engine = memory.engine orelse return error.QueryFailed;
    var predicate_result = try engine.query(discovery_query);
    defer predicate_result.deinit();
    if (predicate_result.solutions.len == 0) return;
    const predicates = predicate_result.solutions[0].bindings.get("Predicates") orelse return error.InvalidJson;
    const predicate_items = switch (predicates) {
        .list => |items| items,
        else => return error.InvalidJson,
    };

    for (predicate_items) |predicate_term| {
        const descriptor = candidate(predicate_term) orelse continue;
        if (shouldSkipCandidate(descriptor.functor)) continue;

        const query = try buildClauseListQuery(allocator, descriptor.functor, descriptor.arity);
        defer allocator.free(query);
        var clause_result = try engine.query(query);
        defer clause_result.deinit();
        if (clause_result.solutions.len == 0) continue;
        const clauses = clause_result.solutions[0].bindings.get("Clauses") orelse return error.InvalidJson;
        const clause_items = switch (clauses) {
            .list => |items| items,
            else => return error.InvalidJson,
        };

        for (clause_items) |clause_term| {
            const fields = switch (clause_term) {
                .list => |items| items,
                else => return error.InvalidJson,
            };
            if (fields.len != descriptor.arity + 1) return error.InvalidJson;
            const body = fields[descriptor.arity];
            const is_fact = switch (body) {
                .atom => |value| std.mem.eql(u8, value, "true"),
                else => false,
            };
            const head: engine_mod.Term = if (descriptor.arity == 0)
                .{ .atom = descriptor.functor }
            else
                .{ .compound = .{ .functor = descriptor.functor, .args = fields[0..descriptor.arity] } };

            if (matchesTarget(descriptor.functor, descriptor.arity, target_functor, target_arity)) {
                try appendOccurrence(
                    allocator,
                    occurrences,
                    memory.memory_name,
                    descriptor.functor,
                    descriptor.arity,
                    if (is_fact) .fact else .rule_head,
                    memory.memory_name,
                    null,
                    head,
                    if (is_fact) null else body,
                    null,
                    1,
                );
            }

            if (!is_fact) {
                var groups: std.ArrayList(MatchGroup) = .empty;
                defer groups.deinit(allocator);
                try collectCallableMatches(
                    allocator,
                    body,
                    memory.memory_name,
                    null,
                    0,
                    target_functor,
                    target_arity,
                    &groups,
                );
                for (groups.items) |group| {
                    try appendOccurrence(
                        allocator,
                        occurrences,
                        group.memory,
                        target_functor,
                        group.arity,
                        if (group.qualifier == null) .rule_body else .qualified_reference,
                        memory.memory_name,
                        group.qualifier,
                        head,
                        body,
                        null,
                        group.count,
                    );
                }
            }
        }
    }
}

fn collectAssumptions(
    allocator: std.mem.Allocator,
    memory: context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
    occurrences: *std.ArrayList(PredicateOccurrence),
) engine_mod.EngineError!void {
    const engine = memory.engine orelse return error.QueryFailed;
    var result = try engine.query(
        "findall([Fact,Name],tms_justification(Fact,Name),Justifications)",
    );
    defer result.deinit();
    if (result.solutions.len == 0) return;
    const justifications = result.solutions[0].bindings.get("Justifications") orelse return error.InvalidJson;
    const items = switch (justifications) {
        .list => |value| value,
        else => return error.InvalidJson,
    };
    for (items) |item| {
        const fields = switch (item) {
            .list => |value| value,
            else => return error.InvalidJson,
        };
        if (fields.len != 2) return error.InvalidJson;
        const fact = fields[0];
        const identity: PredicateDescriptor = switch (fact) {
            .atom => |functor| .{ .functor = functor, .arity = @as(usize, 0) },
            .compound => |compound| .{ .functor = compound.functor, .arity = compound.args.len },
            else => continue,
        };
        if (!matchesTarget(identity.functor, identity.arity, target_functor, target_arity)) continue;
        const assumption_name = switch (fields[1]) {
            .atom => |value| value,
            else => continue,
        };
        try appendOccurrence(
            allocator,
            occurrences,
            memory.memory_name,
            identity.functor,
            identity.arity,
            .assumption_justification,
            memory.memory_name,
            null,
            fact,
            null,
            assumption_name,
            1,
        );
    }
}

fn writeCanonicalBytes(writer: *std.Io.Writer, value: []const u8) !void {
    for (value) |byte| switch (byte) {
        0 => try writer.writeAll(&.{ 1, 1 }),
        1 => try writer.writeAll(&.{ 1, 2 }),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte(0);
}

fn writeCanonicalTerm(writer: *std.Io.Writer, term: engine_mod.Term) !void {
    switch (term) {
        .atom => |value| {
            try writer.writeByte('A');
            try writeCanonicalBytes(writer, value);
        },
        .variable => |value| {
            try writer.writeByte('V');
            try writeCanonicalBytes(writer, value);
        },
        .integer => |value| try writer.print("I{d};", .{value}),
        .float => |value| {
            const bits: u64 = @bitCast(value);
            try writer.print("F{x};", .{bits});
        },
        .compound => |compound| {
            try writer.writeByte('C');
            try writeCanonicalBytes(writer, compound.functor);
            try writer.print("{d}[", .{compound.args.len});
            for (compound.args) |arg| try writeCanonicalTerm(writer, arg);
            try writer.writeAll("];");
        },
        .list => |items| {
            try writer.print("L{d}[", .{items.len});
            for (items) |item| try writeCanonicalTerm(writer, item);
            try writer.writeAll("];");
        },
    }
}

fn canonicalTerm(allocator: std.mem.Allocator, term: engine_mod.Term) error{OutOfMemory}![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    writeCanonicalTerm(&allocating.writer, term) catch return error.OutOfMemory;
    return allocating.toOwnedSlice() catch return error.OutOfMemory;
}

fn optionalStringOrder(a: ?[]const u8, b: ?[]const u8) std.math.Order {
    if (a == null and b == null) return .eq;
    if (a == null) return .lt;
    if (b == null) return .gt;
    return std.mem.order(u8, a.?, b.?);
}

fn optionalBytesOrder(a: ?[]u8, b: ?[]u8) std.math.Order {
    if (a == null and b == null) return .eq;
    if (a == null) return .lt;
    if (b == null) return .gt;
    return std.mem.order(u8, a.?, b.?);
}

fn sortableLessThan(_: void, a: SortableOccurrence, b: SortableOccurrence) bool {
    var order = std.mem.order(u8, a.occurrence.identity.memory, b.occurrence.identity.memory);
    if (order != .eq) return order == .lt;
    order = std.mem.order(u8, a.occurrence.identity.functor, b.occurrence.identity.functor);
    if (order != .eq) return order == .lt;
    if (a.occurrence.identity.arity != b.occurrence.identity.arity)
        return a.occurrence.identity.arity < b.occurrence.identity.arity;
    order = std.mem.order(u8, a.occurrence.owner_memory, b.occurrence.owner_memory);
    if (order != .eq) return order == .lt;
    if (a.occurrence.kind != b.occurrence.kind)
        return @backingInt(a.occurrence.kind) < @backingInt(b.occurrence.kind);
    order = optionalStringOrder(a.occurrence.qualifier, b.occurrence.qualifier);
    if (order != .eq) return order == .lt;
    order = std.mem.order(u8, a.head_key, b.head_key);
    if (order != .eq) return order == .lt;
    order = optionalBytesOrder(a.body_key, b.body_key);
    if (order != .eq) return order == .lt;
    order = optionalStringOrder(a.occurrence.assumption_name, b.occurrence.assumption_name);
    if (order != .eq) return order == .lt;
    return a.occurrence.reference_count < b.occurrence.reference_count;
}

fn finishInventory(
    allocator: std.mem.Allocator,
    occurrences: *std.ArrayList(PredicateOccurrence),
) engine_mod.EngineError!PredicateInventory {
    const sortable = allocator.alloc(SortableOccurrence, occurrences.items.len) catch return error.OutOfMemory;
    var built: usize = 0;
    defer {
        for (sortable[0..built]) |entry| {
            allocator.free(entry.head_key);
            if (entry.body_key) |body_key| allocator.free(body_key);
        }
        allocator.free(sortable);
    }
    while (built < occurrences.items.len) : (built += 1) {
        const occurrence = occurrences.items[built];
        const head_key = try canonicalTerm(allocator, occurrence.head);
        errdefer allocator.free(head_key);
        const body_key = if (occurrence.body) |body| try canonicalTerm(allocator, body) else null;
        sortable[built] = .{
            .occurrence = occurrence,
            .head_key = head_key,
            .body_key = body_key,
        };
    }
    std.mem.sort(SortableOccurrence, sortable, {}, sortableLessThan);

    const owned = allocator.alloc(PredicateOccurrence, sortable.len) catch return error.OutOfMemory;
    for (sortable, owned) |entry, *destination| destination.* = entry.occurrence;
    occurrences.deinit(allocator);
    occurrences.* = .empty;
    return .{ .occurrences = owned };
}

pub fn collectPredicateInventory(
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
    target_functor: []const u8,
    target_arity: ?usize,
) engine_mod.EngineError!PredicateInventory {
    var occurrences: std.ArrayList(PredicateOccurrence) = .empty;
    errdefer deinitOccurrenceList(allocator, &occurrences);

    for (memories) |memory| {
        try collectClauses(allocator, memory, target_functor, target_arity, &occurrences);
        try collectAssumptions(allocator, memory, target_functor, target_arity, &occurrences);
    }
    return finishInventory(allocator, &occurrences);
}

fn rewriteCallable(
    allocator: std.mem.Allocator,
    term: engine_mod.Term,
    effective_memory: []const u8,
    extra_arity: usize,
    source: PredicateIdentity,
    new_functor: []const u8,
) error{OutOfMemory}!engine_mod.Term {
    return switch (term) {
        .atom => |value| .{ .atom = allocator.dupe(
            u8,
            if (std.mem.eql(u8, effective_memory, source.memory) and
                std.mem.eql(u8, value, source.functor) and
                extra_arity == source.arity)
                new_functor
            else
                value,
        ) catch return error.OutOfMemory },
        .variable, .integer, .float, .list => try cloneTerm(allocator, term),
        .compound => |compound| blk: {
            const output_functor = if (std.mem.eql(u8, effective_memory, source.memory) and
                std.mem.eql(u8, compound.functor, source.functor) and
                compound.args.len + extra_arity == source.arity)
                new_functor
            else
                compound.functor;
            const functor_copy = allocator.dupe(u8, output_functor) catch return error.OutOfMemory;
            errdefer allocator.free(functor_copy);
            const args = allocator.alloc(engine_mod.Term, compound.args.len) catch return error.OutOfMemory;
            var built: usize = 0;
            errdefer {
                for (args[0..built]) |arg| deinitOwnedTerm(allocator, arg);
                allocator.free(args);
            }

            while (built < compound.args.len) : (built += 1) {
                const arg = compound.args[built];
                if (std.mem.eql(u8, compound.functor, ":") and compound.args.len == 2 and built == 1) {
                    args[built] = switch (compound.args[0]) {
                        .atom => |qualifier| try rewriteCallable(
                            allocator,
                            arg,
                            if (std.mem.eql(u8, qualifier, "user")) effective_memory else qualifier,
                            extra_arity,
                            source,
                            new_functor,
                        ),
                        else => try cloneTerm(allocator, arg),
                    };
                } else if (isCallableArgument(compound.functor, built)) {
                    const nested_extra = if (std.mem.eql(u8, compound.functor, "call") and built == 0)
                        compound.args.len - 1
                    else
                        0;
                    args[built] = try rewriteCallable(
                        allocator,
                        arg,
                        effective_memory,
                        nested_extra,
                        source,
                        new_functor,
                    );
                } else {
                    args[built] = try cloneTerm(allocator, arg);
                }
            }
            break :blk .{ .compound = .{ .functor = functor_copy, .args = args } };
        },
    };
}

pub fn rewriteCallableTerm(
    allocator: std.mem.Allocator,
    term: engine_mod.Term,
    owner_memory: []const u8,
    source: PredicateIdentity,
    new_functor: []const u8,
) error{OutOfMemory}!engine_mod.Term {
    return rewriteCallable(allocator, term, owner_memory, 0, source, new_functor);
}

fn deinitTestTerm(allocator: std.mem.Allocator, term: engine_mod.Term) void {
    switch (term) {
        .atom => |value| allocator.free(value),
        .variable => |value| allocator.free(value),
        .integer, .float => {},
        .compound => |compound| {
            allocator.free(compound.functor);
            for (compound.args) |arg| deinitTestTerm(allocator, arg);
            allocator.free(compound.args);
        },
        .list => |items| {
            for (items) |item| deinitTestTerm(allocator, item);
            allocator.free(items);
        },
    }
}

fn expectTermEqual(expected: engine_mod.Term, actual: engine_mod.Term) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .atom => |value| try std.testing.expectEqualStrings(value, actual.atom),
        .variable => |value| try std.testing.expectEqualStrings(value, actual.variable),
        .integer => |value| try std.testing.expectEqual(value, actual.integer),
        .float => |value| try std.testing.expectEqual(value, actual.float),
        .compound => |compound| {
            try std.testing.expectEqualStrings(compound.functor, actual.compound.functor);
            try std.testing.expectEqual(compound.args.len, actual.compound.args.len);
            for (compound.args, actual.compound.args) |expected_arg, actual_arg| {
                try expectTermEqual(expected_arg, actual_arg);
            }
        },
        .list => |items| {
            try std.testing.expectEqual(items.len, actual.list.len);
            for (items, actual.list) |expected_item, actual_item| {
                try expectTermEqual(expected_item, actual_item);
            }
        },
    }
}

fn expectOptionalStringEqual(expected: ?[]const u8, actual: ?[]const u8) !void {
    try std.testing.expectEqual(expected == null, actual == null);
    if (expected) |value| try std.testing.expectEqualStrings(value, actual.?);
}

fn expectOccurrenceEqual(expected: PredicateOccurrence, actual: PredicateOccurrence) !void {
    try std.testing.expectEqualStrings(expected.identity.memory, actual.identity.memory);
    try std.testing.expectEqualStrings(expected.identity.functor, actual.identity.functor);
    try std.testing.expectEqual(expected.identity.arity, actual.identity.arity);
    try std.testing.expectEqual(expected.kind, actual.kind);
    try std.testing.expectEqualStrings(expected.owner_memory, actual.owner_memory);
    try expectOptionalStringEqual(expected.qualifier, actual.qualifier);
    try expectTermEqual(expected.head, actual.head);
    try std.testing.expectEqual(expected.body == null, actual.body == null);
    if (expected.body) |body| try expectTermEqual(body, actual.body.?);
    try expectOptionalStringEqual(expected.assumption_name, actual.assumption_name);
    try std.testing.expectEqual(expected.reference_count, actual.reference_count);
}

fn occurrenceByKindAndOwner(
    inventory: *const PredicateInventory,
    kind: PredicateOccurrenceKind,
    owner_memory: []const u8,
) ?*const PredicateOccurrence {
    for (inventory.occurrences) |*occurrence| {
        if (occurrence.kind == kind and std.mem.eql(u8, occurrence.owner_memory, owner_memory)) {
            return occurrence;
        }
    }
    return null;
}

fn occurrenceByHeadFunctor(
    inventory: *const PredicateInventory,
    functor: []const u8,
) ?*const PredicateOccurrence {
    for (inventory.occurrences) |*occurrence| {
        switch (occurrence.head) {
            .compound => |head| if (std.mem.eql(u8, head.functor, functor)) return occurrence,
            else => {},
        }
    }
    return null;
}

fn expectSharedShapeOccurrence(occurrence: PredicateOccurrence) !void {
    const head = occurrence.head.compound;
    try std.testing.expectEqualStrings("shared_shape", head.functor);
    try std.testing.expectEqual(@as(usize, 5), head.args.len);
    const shared = head.args[0].variable;
    try std.testing.expectEqualStrings("marker", head.args[1].atom);
    const items = head.args[2].list;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqualStrings(shared, items[0].variable);
    try std.testing.expect(!std.mem.eql(u8, shared, items[1].variable));
    try std.testing.expectEqual(@as(i64, 7), head.args[3].integer);
    try std.testing.expectEqualStrings("item", head.args[4].compound.functor);
    try std.testing.expectEqualStrings(shared, head.args[4].compound.args[0].variable);

    const conjunction = occurrence.body.?.compound;
    try std.testing.expectEqualStrings(",", conjunction.functor);
    try std.testing.expectEqualStrings(shared, conjunction.args[0].compound.args[0].variable);
    try std.testing.expectEqualStrings(items[1].variable, conjunction.args[1].compound.args[0].variable);
}

fn expectDistinctShapeOccurrence(occurrence: PredicateOccurrence) !void {
    const head = occurrence.head.compound;
    try std.testing.expectEqualStrings("distinct_shape", head.functor);
    try std.testing.expectEqual(@as(usize, 5), head.args.len);
    const first = head.args[0].variable;
    try std.testing.expectEqualStrings("marker", head.args[1].atom);
    const items = head.args[2].list;
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expect(!std.mem.eql(u8, first, items[0].variable));
    try std.testing.expect(!std.mem.eql(u8, first, items[1].variable));
    try std.testing.expect(!std.mem.eql(u8, items[0].variable, items[1].variable));
    try std.testing.expectEqual(@as(i64, 7), head.args[3].integer);
    const item_variable = head.args[4].compound.args[0].variable;
    try std.testing.expect(!std.mem.eql(u8, first, item_variable));
    try std.testing.expect(!std.mem.eql(u8, items[0].variable, item_variable));
    try std.testing.expect(!std.mem.eql(u8, items[1].variable, item_variable));

    const conjunction = occurrence.body.?.compound;
    try std.testing.expectEqualStrings(",", conjunction.functor);
    try std.testing.expectEqualStrings(first, conjunction.args[0].compound.args[0].variable);
    try std.testing.expectEqualStrings(items[0].variable, conjunction.args[1].compound.args[0].variable);
}

fn expectTermText(expected: []const u8, term: engine_mod.Term) !void {
    const text = try term_utils.termToString(std.testing.allocator, term);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

fn makeTestConjunction(allocator: std.mem.Allocator, goals: []const engine_mod.Term) !engine_mod.Term {
    std.debug.assert(goals.len > 0);
    var result = goals[goals.len - 1];
    var index = goals.len - 1;
    while (index > 0) {
        index -= 1;
        const args = try allocator.alloc(engine_mod.Term, 2);
        args[0] = goals[index];
        args[1] = result;
        result = .{ .compound = .{ .functor = ",", .args = args } };
    }
    return result;
}

fn flattenTestConjunction(
    allocator: std.mem.Allocator,
    term: engine_mod.Term,
    goals: *std.ArrayList(engine_mod.Term),
) !void {
    switch (term) {
        .compound => |compound| {
            if (std.mem.eql(u8, compound.functor, ",") and compound.args.len == 2) {
                try flattenTestConjunction(allocator, compound.args[0], goals);
                try flattenTestConjunction(allocator, compound.args[1], goals);
                return;
            }
        },
        else => {},
    }
    try goals.append(allocator, term);
}

fn expectCollectionError(
    expected: engine_mod.EngineError,
    allocator: std.mem.Allocator,
    memories: []const context.ResolvedMemory,
) !void {
    const result = collectPredicateInventory(allocator, memories, "owned", 1);
    if (result) |inventory_value| {
        var inventory = inventory_value;
        inventory.deinit(allocator);
        return error.TestExpectedCollectionError;
    } else |actual| {
        try std.testing.expectEqual(expected, actual);
    }
}

test "predicate rename inventory finds facts rule heads rule bodies and assumptions" {
    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    errdefer engine.deinit();

    try engine.assertFact("status(alpha).");
    try engine.assert("status(X) :- source(X).");
    try engine.assert("active(X) :- status(X), status(X).");
    var assumption_result = try engine.query("assertz(tms_justification(status(alpha), stable_assumption))");
    assumption_result.deinit();

    var memory_name = [_]u8{ 'd', 'e', 'f', 'a', 'u', 'l', 't' };
    var target_functor = [_]u8{ 's', 't', 'a', 't', 'u', 's' };
    const memories = [_]context.ResolvedMemory{.{
        .memory_name = memory_name[0..],
        .pm = null,
        .engine = engine,
    }};

    var inventory = try collectPredicateInventory(
        std.testing.allocator,
        &memories,
        target_functor[0..],
        1,
    );
    engine.deinit();
    defer inventory.deinit(std.testing.allocator);

    memory_name[0] = 'x';
    target_functor[0] = 'x';

    try std.testing.expectEqual(@as(usize, 4), inventory.occurrences.len);
    for (inventory.occurrences) |occurrence| {
        try std.testing.expectEqualStrings("default", occurrence.identity.memory);
        try std.testing.expectEqualStrings("status", occurrence.identity.functor);
        try std.testing.expectEqual(@as(usize, 1), occurrence.identity.arity);
        try std.testing.expectEqualStrings("default", occurrence.owner_memory);
        try std.testing.expect(occurrence.reference_count > 0);
    }

    const fact = occurrenceByKindAndOwner(&inventory, .fact, "default") orelse
        return error.TestMissingFactOccurrence;
    try std.testing.expectEqual(@as(usize, 1), fact.reference_count);
    try expectTermText("status(alpha)", fact.head);
    try std.testing.expect(fact.body == null);

    const rule_head = occurrenceByKindAndOwner(&inventory, .rule_head, "default") orelse
        return error.TestMissingRuleHeadOccurrence;
    try std.testing.expectEqual(@as(usize, 1), rule_head.reference_count);
    try std.testing.expect(rule_head.body != null);

    const rule_body = occurrenceByKindAndOwner(&inventory, .rule_body, "default") orelse
        return error.TestMissingRuleBodyOccurrence;
    try std.testing.expectEqual(@as(usize, 2), rule_body.reference_count);
    try std.testing.expect(rule_body.body != null);

    const assumption = occurrenceByKindAndOwner(&inventory, .assumption_justification, "default") orelse
        return error.TestMissingAssumptionOccurrence;
    try std.testing.expectEqualStrings("stable_assumption", assumption.assumption_name.?);
    try expectTermText("status(alpha)", assumption.head);
}

test "predicate rename inventory finds qualified references in mounted memories" {
    var writable_dir = std.testing.tmpDir(.{});
    defer writable_dir.cleanup();
    var readonly_dir = std.testing.tmpDir(.{});
    defer readonly_dir.cleanup();

    var writable_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const writable_path_len = try writable_dir.dir.realPathFile(std.testing.io, ".", &writable_path_buf);
    const writable_path = writable_path_buf[0..writable_path_len];
    var readonly_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const readonly_path_len = try readonly_dir.dir.realPathFile(std.testing.io, ".", &readonly_path_buf);
    const readonly_path = readonly_path_buf[0..readonly_path_len];

    var registry = registry_mod.MemoryRegistry.init(std.testing.allocator);
    errdefer registry.deinit();
    try registry.mount("writer", writable_path, .project, .rw, std.testing.io);
    try registry.mount("archive", readonly_path, .project, .ro, std.testing.io);

    const writer = registry.getMounted("writer").?;
    const archive = registry.getMounted("archive").?;
    try std.testing.expectEqual(registry_mod.MemoryMode.rw, writer.mode);
    try std.testing.expectEqual(registry_mod.MemoryMode.ro, archive.mode);

    try writer.engine.assert("writer_rule(X) :- target:old(X), target:old(X), target:old(X, extra).");
    try writer.engine.assert("catcher_data :- setup_call_catcher_cleanup(true, true, target:old(hidden), true).");
    try archive.engine.assert("archive_rule(X) :- target:old(X).");

    const memories = [_]context.ResolvedMemory{
        .{ .memory_name = writer.name, .pm = &writer.pm, .engine = writer.engine },
        .{ .memory_name = archive.name, .pm = &archive.pm, .engine = archive.engine },
    };
    var inventory = try collectPredicateInventory(std.testing.allocator, &memories, "old", 1);
    registry.deinit();
    defer inventory.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), inventory.occurrences.len);
    const writer_reference = occurrenceByKindAndOwner(&inventory, .qualified_reference, "writer") orelse
        return error.TestMissingWriterReference;
    try std.testing.expectEqualStrings("target", writer_reference.identity.memory);
    try std.testing.expectEqualStrings("old", writer_reference.identity.functor);
    try std.testing.expectEqual(@as(usize, 1), writer_reference.identity.arity);
    try std.testing.expectEqualStrings("target", writer_reference.qualifier.?);
    try std.testing.expectEqual(@as(usize, 2), writer_reference.reference_count);

    const archive_reference = occurrenceByKindAndOwner(&inventory, .qualified_reference, "archive") orelse
        return error.TestMissingArchiveReference;
    try std.testing.expectEqualStrings("target", archive_reference.identity.memory);
    try std.testing.expectEqualStrings("target", archive_reference.qualifier.?);
    try std.testing.expectEqual(@as(usize, 1), archive_reference.reference_count);
}

test "predicate rename inventory sorts occurrences deterministically" {
    const forward_engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer forward_engine.deinit();
    const reverse_engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer reverse_engine.deinit();

    try forward_engine.assertFact("old(beta).");
    try forward_engine.assert("duplicate_rule(X) :- old(X), old(X).");
    try forward_engine.assert("shared_shape(A, marker, [A, B], 7, item(A)) :- old(A), old(B).");
    try forward_engine.assert("distinct_shape(C, marker, [D, E], 7, item(F)) :- old(C), old(D).");
    try forward_engine.assertFact("old(alpha).");
    try forward_engine.assert("duplicate_rule(X) :- old(X), old(X).");

    try reverse_engine.assert("duplicate_rule(X) :- old(X), old(X).");
    try reverse_engine.assertFact("old(alpha).");
    try reverse_engine.assert("distinct_shape(V, marker, [W, X], 7, item(Y)) :- old(V), old(W).");
    try reverse_engine.assert("shared_shape(Q, marker, [Q, R], 7, item(Q)) :- old(Q), old(R).");
    try reverse_engine.assert("duplicate_rule(X) :- old(X), old(X).");
    try reverse_engine.assertFact("old(beta).");

    const forward_memories = [_]context.ResolvedMemory{.{
        .memory_name = "default",
        .pm = null,
        .engine = forward_engine,
    }};
    const reverse_memories = [_]context.ResolvedMemory{.{
        .memory_name = "default",
        .pm = null,
        .engine = reverse_engine,
    }};

    var forward = try collectPredicateInventory(std.testing.allocator, &forward_memories, "old", 1);
    defer forward.deinit(std.testing.allocator);
    var reverse = try collectPredicateInventory(std.testing.allocator, &reverse_memories, "old", 1);
    defer reverse.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 6), forward.occurrences.len);
    try std.testing.expectEqual(forward.occurrences.len, reverse.occurrences.len);
    for (forward.occurrences, reverse.occurrences) |expected, actual| {
        try expectOccurrenceEqual(expected, actual);
    }

    try std.testing.expectEqual(PredicateOccurrenceKind.fact, forward.occurrences[0].kind);
    try std.testing.expectEqual(PredicateOccurrenceKind.fact, forward.occurrences[1].kind);
    try expectTermText("old(alpha)", forward.occurrences[0].head);
    try expectTermText("old(beta)", forward.occurrences[1].head);
    for (forward.occurrences[2..]) |occurrence| {
        try std.testing.expectEqual(PredicateOccurrenceKind.rule_body, occurrence.kind);
        try std.testing.expectEqual(@as(usize, 2), occurrence.reference_count);
    }

    const shared = occurrenceByHeadFunctor(&forward, "shared_shape") orelse
        return error.TestMissingSharedShapeOccurrence;
    try expectSharedShapeOccurrence(shared.*);
    const distinct = occurrenceByHeadFunctor(&forward, "distinct_shape") orelse
        return error.TestMissingDistinctShapeOccurrence;
    try expectDistinctShapeOccurrence(distinct.*);
}

test "predicate term rewrite changes only matching callable identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var external_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    const external_old: engine_mod.Term = .{ .compound = .{ .functor = "old", .args = &external_old_args } };

    var target_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var target_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &target_old_args } },
    };
    const target_old: engine_mod.Term = .{ .compound = .{ .functor = ":", .args = &target_qualifier_args } };

    var other_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var other_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "other" },
        .{ .compound = .{ .functor = "old", .args = &other_old_args } },
    };
    const other_old: engine_mod.Term = .{ .compound = .{ .functor = ":", .args = &other_qualifier_args } };

    var other_arity_args = [_]engine_mod.Term{ .{ .variable = "X" }, .{ .variable = "Y" } };
    var other_arity_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &other_arity_args } },
    };
    const other_arity: engine_mod.Term = .{ .compound = .{ .functor = ":", .args = &other_arity_qualifier_args } };

    var quoted_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var payload_args = [_]engine_mod.Term{.{ .compound = .{ .functor = "old", .args = &quoted_old_args } }};
    const quoted_data: engine_mod.Term = .{ .compound = .{ .functor = "payload", .args = &payload_args } };

    var negated_target_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var negated_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &negated_target_old_args } },
    };
    var negation_args = [_]engine_mod.Term{.{ .compound = .{ .functor = ":", .args = &negated_qualifier_args } }};
    const negation: engine_mod.Term = .{ .compound = .{ .functor = "\\+", .args = &negation_args } };

    var disjunction_target_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var disjunction_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &disjunction_target_old_args } },
    };
    var disjunction_external_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var disjunction_args = [_]engine_mod.Term{
        .{ .compound = .{ .functor = ":", .args = &disjunction_qualifier_args } },
        .{ .compound = .{ .functor = "old", .args = &disjunction_external_old_args } },
    };
    const disjunction: engine_mod.Term = .{ .compound = .{ .functor = ";", .args = &disjunction_args } };

    var meta_target_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var meta_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &meta_target_old_args } },
    };
    var call_args = [_]engine_mod.Term{.{ .compound = .{ .functor = ":", .args = &meta_qualifier_args } }};
    const meta_call: engine_mod.Term = .{ .compound = .{ .functor = "call", .args = &call_args } };

    var variable_qualified_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var variable_qualifier_args = [_]engine_mod.Term{
        .{ .variable = "Memory" },
        .{ .compound = .{ .functor = "old", .args = &variable_qualified_old_args } },
    };
    const variable_qualified_old: engine_mod.Term = .{ .compound = .{ .functor = ":", .args = &variable_qualifier_args } };

    var nested_target_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var nested_target_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &nested_target_old_args } },
    };
    var synthetic_user_args = [_]engine_mod.Term{
        .{ .atom = "user" },
        .{ .compound = .{ .functor = ":", .args = &nested_target_qualifier_args } },
    };
    const synthetic_user_wrapper: engine_mod.Term = .{ .compound = .{ .functor = ":", .args = &synthetic_user_args } };

    var setup_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var setup_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &setup_old_args } },
    };
    var goal_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var goal_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &goal_old_args } },
    };
    var catcher_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var catcher_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &catcher_old_args } },
    };
    var cleanup_old_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var cleanup_qualifier_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &cleanup_old_args } },
    };
    var setup_call_catcher_cleanup_args = [_]engine_mod.Term{
        .{ .compound = .{ .functor = ":", .args = &setup_qualifier_args } },
        .{ .compound = .{ .functor = ":", .args = &goal_qualifier_args } },
        .{ .compound = .{ .functor = ":", .args = &catcher_qualifier_args } },
        .{ .compound = .{ .functor = ":", .args = &cleanup_qualifier_args } },
    };
    const setup_call_catcher_cleanup: engine_mod.Term = .{
        .compound = .{ .functor = "setup_call_catcher_cleanup", .args = &setup_call_catcher_cleanup_args },
    };

    const goals = [_]engine_mod.Term{
        external_old,
        target_old,
        other_old,
        other_arity,
        quoted_data,
        negation,
        disjunction,
        meta_call,
        variable_qualified_old,
        synthetic_user_wrapper,
        setup_call_catcher_cleanup,
        .{ .atom = "old" },
    };
    const input = try makeTestConjunction(arena.allocator(), &goals);
    const before = try term_utils.termToString(std.testing.allocator, input);
    defer std.testing.allocator.free(before);

    const source = PredicateIdentity{ .memory = "target", .functor = "old", .arity = 1 };
    const rewritten = try rewriteCallableTerm(std.testing.allocator, input, "external", source, "renamed");
    defer deinitTestTerm(std.testing.allocator, rewritten);

    const after_input = try term_utils.termToString(std.testing.allocator, input);
    defer std.testing.allocator.free(after_input);
    try std.testing.expectEqualStrings(before, after_input);

    var rewritten_goals: std.ArrayList(engine_mod.Term) = .empty;
    defer rewritten_goals.deinit(std.testing.allocator);
    try flattenTestConjunction(std.testing.allocator, rewritten, &rewritten_goals);
    try std.testing.expectEqual(@as(usize, 12), rewritten_goals.items.len);

    const expected = [_][]const u8{
        "old(X)",
        ":(target, renamed(X))",
        ":(other, old(X))",
        ":(target, old(X, Y))",
        "payload(old(X))",
        "\\+(:(target, renamed(X)))",
        ";(:(target, renamed(X)), old(X))",
        "call(:(target, renamed(X)))",
        ":(Memory, old(X))",
        ":(user, :(target, renamed(X)))",
        "setup_call_catcher_cleanup(:(target, renamed(X)), :(target, renamed(X)), :(target, old(X)), :(target, renamed(X)))",
        "old",
    };
    for (expected, rewritten_goals.items) |expected_text, goal| {
        try expectTermText(expected_text, goal);
    }
}

test "predicate rename inventory returns query failures without partial results" {
    const healthy_engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer healthy_engine.deinit();
    try healthy_engine.assertFact("owned(healthy).");
    const healthy = context.ResolvedMemory{
        .memory_name = "healthy",
        .pm = null,
        .engine = healthy_engine,
    };

    const query_failure_engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer query_failure_engine.deinit();
    query_failure_engine.simulateHandleFailure();
    const query_failure_memories = [_]context.ResolvedMemory{
        healthy,
        .{ .memory_name = "query_failure", .pm = null, .engine = query_failure_engine },
    };
    try expectCollectionError(error.QueryFailed, std.testing.allocator, &query_failure_memories);

    const timeout_engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer timeout_engine.deinit();
    timeout_engine.config.timeout_ms = 0;
    const timeout_memories = [_]context.ResolvedMemory{
        healthy,
        .{ .memory_name = "timeout", .pm = null, .engine = timeout_engine },
    };
    try expectCollectionError(error.Timeout, std.testing.allocator, &timeout_memories);

    const invalid_json_engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer invalid_json_engine.deinit();
    try invalid_json_engine.loadString(
        \\:- abolish(zpm_emit_solutions/1).
        \\zpm_emit_solutions(_) :- write('[invalid]').
    );
    try std.testing.expectError(error.InvalidJson, invalid_json_engine.query("true"));
    const invalid_json_memories = [_]context.ResolvedMemory{
        healthy,
        .{ .memory_name = "invalid_json", .pm = null, .engine = invalid_json_engine },
    };
    try expectCollectionError(error.InvalidJson, std.testing.allocator, &invalid_json_memories);
}

test "predicate rename inventory releases owned state on allocation failure" {
    const engine = try engine_mod.Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("owned(alpha).");
    try engine.assert("owner_rule(X) :- remote:owned(X), owned(X).");
    var assumption_result = try engine.query("assertz(tms_justification(owned(alpha), retained_assumption))");
    assumption_result.deinit();

    const memories = [_]context.ResolvedMemory{.{
        .memory_name = "default",
        .pm = null,
        .engine = engine,
    }};

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var complete = try collectPredicateInventory(counting.allocator(), &memories, "owned", 1);
    complete.deinit(counting.allocator());
    const allocation_count = counting.alloc_index;
    try std.testing.expect(allocation_count > 4);
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    for (0..allocation_count) |failure_point| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure_point });
        try expectCollectionError(error.OutOfMemory, failing.allocator(), &memories);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "predicate term rewrite reports allocation failure without changing input" {
    var target_args = [_]engine_mod.Term{.{ .variable = "X" }};
    var qualified_args = [_]engine_mod.Term{
        .{ .atom = "target" },
        .{ .compound = .{ .functor = "old", .args = &target_args } },
    };
    var negation_args = [_]engine_mod.Term{.{ .compound = .{ .functor = ":", .args = &qualified_args } }};
    var call_args = [_]engine_mod.Term{.{ .compound = .{ .functor = "\\+", .args = &negation_args } }};
    const input: engine_mod.Term = .{ .compound = .{ .functor = "call", .args = &call_args } };
    const source = PredicateIdentity{ .memory = "target", .functor = "old", .arity = 1 };

    const before = try term_utils.termToString(std.testing.allocator, input);
    defer std.testing.allocator.free(before);

    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const complete = try rewriteCallableTerm(counting.allocator(), input, "default", source, "renamed");
    deinitTestTerm(counting.allocator(), complete);
    const allocation_count = counting.alloc_index;
    try std.testing.expect(allocation_count > 2);
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{
        .fail_index = allocation_count / 2,
    });
    const result = rewriteCallableTerm(failing.allocator(), input, "default", source, "renamed");
    if (result) |rewritten| {
        deinitTestTerm(failing.allocator(), rewritten);
        return error.TestExpectedOutOfMemory;
    } else |actual| {
        try std.testing.expectEqual(error.OutOfMemory, actual);
    }
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);

    const after = try term_utils.termToString(std.testing.allocator, input);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}
