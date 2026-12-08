const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("mcp");
const context = @import("context.zig");
const engine_mod = @import("../prolog/engine.zig");
const Engine = engine_mod.Engine;
const PersistenceManager = @import("../persistence/manager.zig").PersistenceManager;
const JournalEntry = @import("../persistence/wal.zig").JournalEntry;
const nowSeconds = @import("../persistence/wal.zig").nowSeconds;
const validation = @import("tool_validation");
const clause_utils = @import("tool_clause_utils");
const predicate_inventory = @import("predicate_inventory.zig");
const find_predicate_references = @import("find_predicate_references.zig");
const Capture = engine_mod.Capture;

const PredicateIdentity = predicate_inventory.PredicateIdentity;
const PredicateOccurrenceKind = predicate_inventory.PredicateOccurrenceKind;
const MemoryMode = @import("../memory/registry.zig").MemoryMode;
const MemoryRegistry = @import("../memory/registry.zig").MemoryRegistry;
const transaction = @import("../persistence/transaction.zig");
const AtomicMemoryTransaction = transaction.AtomicMemoryTransaction;
const CoordinatorGeneration = transaction.CoordinatorGeneration;
const PendingRecovery = transaction.PendingRecovery;
const RecoveryCallbacks = transaction.RecoveryCallbacks;
const TransactionCallbacks = transaction.TransactionCallbacks;
const TransactionCoordinator = transaction.TransactionCoordinator;
const TransactionInspectionCallbacks = transaction.TransactionInspectionCallbacks;
const TransactionParticipant = transaction.TransactionParticipant;
const TransactionPlanResult = transaction.TransactionPlanResult;
const TransactionRuntime = transaction.TransactionRuntime;

pub const ClauseRewrite = struct {
    kind: PredicateOccurrenceKind,
    owner_memory: []const u8,
    before: engine_mod.Term,
    after: engine_mod.Term,
    reference_count: usize,
};

pub const RenameCounts = struct {
    renamed_facts: usize,
    renamed_rule_heads: usize,
    rewritten_rule_bodies_count: usize,
    assumption_justifications: usize,
    qualified_references: usize,
};

pub const MemoryRenamePlan = struct {
    memory: []const u8,
    mode: MemoryMode,
    rewrites: []ClauseRewrite,
    before_image: []JournalEntry,
    after_image: []JournalEntry,
};

pub const RenamePlan = struct {
    source: PredicateIdentity,
    destination: PredicateIdentity,
    participants: []MemoryRenamePlan,
    read_only_impacts: []MemoryRenamePlan,
    preserved_assumption_names: [][]const u8,
    counts: RenameCounts,
    diff: []ClauseRewrite,

    pub fn deinit(self: *RenamePlan, allocator: std.mem.Allocator) void {
        freeIdentity(allocator, self.source);
        freeIdentity(allocator, self.destination);
        for (self.participants) |participant| freeMemoryPlan(allocator, participant);
        allocator.free(self.participants);
        for (self.read_only_impacts) |impact| freeMemoryPlan(allocator, impact);
        allocator.free(self.read_only_impacts);
        for (self.preserved_assumption_names) |name| allocator.free(name);
        allocator.free(self.preserved_assumption_names);
        for (self.diff) |rewrite| freeClauseRewrite(allocator, rewrite);
        allocator.free(self.diff);
        self.* = undefined;
    }
};

const RenameRequest = struct {
    old_functor: []const u8,
    new_functor: []const u8,
    arity: ?usize,
    memory: []const u8,
    dry_run: bool,
    propagate: bool,
};

const ClauseRecord = struct {
    head: engine_mod.Term,
    body: engine_mod.Term,
};

const PlanBuilder = struct {
    memory: []const u8,
    mode: MemoryMode,
    rewrites: std.ArrayList(ClauseRewrite) = .empty,
    before_image: std.ArrayList(JournalEntry) = .empty,
    after_image: std.ArrayList(JournalEntry) = .empty,

    fn deinit(self: *PlanBuilder, allocator: std.mem.Allocator) void {
        allocator.free(self.memory);
        for (self.rewrites.items) |rewrite| freeClauseRewrite(allocator, rewrite);
        self.rewrites.deinit(allocator);
        freeJournalList(allocator, &self.before_image);
        freeJournalList(allocator, &self.after_image);
    }

    fn finish(self: *PlanBuilder, allocator: std.mem.Allocator) error{OutOfMemory}!MemoryRenamePlan {
        const rewrites = self.rewrites.toOwnedSlice(allocator) catch return error.OutOfMemory;
        errdefer {
            for (rewrites) |rewrite| freeClauseRewrite(allocator, rewrite);
            allocator.free(rewrites);
        }
        const before_image = self.before_image.toOwnedSlice(allocator) catch return error.OutOfMemory;
        errdefer freeJournalEntries(allocator, before_image);
        const after_image = self.after_image.toOwnedSlice(allocator) catch return error.OutOfMemory;
        const result = MemoryRenamePlan{
            .memory = self.memory,
            .mode = self.mode,
            .rewrites = rewrites,
            .before_image = before_image,
            .after_image = after_image,
        };
        self.* = .{ .memory = &.{}, .mode = .rw };
        return result;
    }
};

const Indicator = struct {
    functor: []const u8,
    arity: usize,
    is_assumption: bool,
};

const cloneTerm = engine_mod.cloneOwnedTerm;
const freeTerm = engine_mod.deinitOwnedTerm;

fn freeIdentity(allocator: std.mem.Allocator, identity: PredicateIdentity) void {
    allocator.free(identity.memory);
    allocator.free(identity.functor);
}

fn termEqual(left: engine_mod.Term, right: engine_mod.Term) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .atom => |value| std.mem.eql(u8, value, right.atom),
        .variable => |value| std.mem.eql(u8, value, right.variable),
        .integer => |value| value == right.integer,
        .float => |value| value == right.float,
        .compound => |compound| blk: {
            if (!std.mem.eql(u8, compound.functor, right.compound.functor) or compound.args.len != right.compound.args.len) break :blk false;
            for (compound.args, right.compound.args) |left_arg, right_arg| {
                if (!termEqual(left_arg, right_arg)) break :blk false;
            }
            break :blk true;
        },
        .list => |items| blk: {
            if (items.len != right.list.len) break :blk false;
            for (items, right.list) |left_item, right_item| {
                if (!termEqual(left_item, right_item)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn termOrder(left: engine_mod.Term, right: engine_mod.Term) std.math.Order {
    const left_tag = @backingInt(std.meta.activeTag(left));
    const right_tag = @backingInt(std.meta.activeTag(right));
    if (left_tag != right_tag) return std.math.order(left_tag, right_tag);
    return switch (left) {
        .atom => |value| std.mem.order(u8, value, right.atom),
        .variable => |value| std.mem.order(u8, value, right.variable),
        .integer => |value| std.math.order(value, right.integer),
        .float => |value| std.math.order(@as(u64, @bitCast(value)), @as(u64, @bitCast(right.float))),
        .compound => |compound| blk: {
            var order = std.mem.order(u8, compound.functor, right.compound.functor);
            if (order != .eq) break :blk order;
            order = std.math.order(compound.args.len, right.compound.args.len);
            if (order != .eq) break :blk order;
            for (compound.args, right.compound.args) |left_arg, right_arg| {
                order = termOrder(left_arg, right_arg);
                if (order != .eq) break :blk order;
            }
            break :blk .eq;
        },
        .list => |items| blk: {
            var order = std.math.order(items.len, right.list.len);
            if (order != .eq) break :blk order;
            for (items, right.list) |left_item, right_item| {
                order = termOrder(left_item, right_item);
                if (order != .eq) break :blk order;
            }
            break :blk .eq;
        },
    };
}

fn freeClauseRewrite(allocator: std.mem.Allocator, rewrite: ClauseRewrite) void {
    allocator.free(rewrite.owner_memory);
    freeTerm(allocator, rewrite.before);
    freeTerm(allocator, rewrite.after);
}

fn cloneClauseRewrite(allocator: std.mem.Allocator, rewrite: ClauseRewrite) error{OutOfMemory}!ClauseRewrite {
    const owner = allocator.dupe(u8, rewrite.owner_memory) catch return error.OutOfMemory;
    errdefer allocator.free(owner);
    const before = try cloneTerm(allocator, rewrite.before);
    errdefer freeTerm(allocator, before);
    const after = try cloneTerm(allocator, rewrite.after);
    return .{
        .kind = rewrite.kind,
        .owner_memory = owner,
        .before = before,
        .after = after,
        .reference_count = rewrite.reference_count,
    };
}

fn freeJournalEntries(allocator: std.mem.Allocator, entries: []JournalEntry) void {
    for (entries) |entry| allocator.free(entry.clause);
    allocator.free(entries);
}

fn freeJournalList(allocator: std.mem.Allocator, entries: *std.ArrayList(JournalEntry)) void {
    for (entries.items) |entry| allocator.free(entry.clause);
    entries.deinit(allocator);
}

fn freeMemoryPlan(allocator: std.mem.Allocator, plan: MemoryRenamePlan) void {
    allocator.free(plan.memory);
    for (plan.rewrites) |rewrite| freeClauseRewrite(allocator, rewrite);
    allocator.free(plan.rewrites);
    freeJournalEntries(allocator, plan.before_image);
    freeJournalEntries(allocator, plan.after_image);
}

fn deinitClauseRecords(allocator: std.mem.Allocator, clauses: []ClauseRecord) void {
    for (clauses) |clause| {
        freeTerm(allocator, clause.head);
        freeTerm(allocator, clause.body);
    }
    allocator.free(clauses);
}

fn writeTerm(writer: *std.Io.Writer, term: engine_mod.Term) !void {
    switch (term) {
        .atom => |value| try clause_utils.writeAtom(writer, value),
        .variable => |value| try writer.writeAll(value),
        .integer => |value| try writer.print("{d}", .{value}),
        .float => |value| try writer.print("{d}", .{value}),
        .list => |items| {
            try writer.writeByte('[');
            for (items, 0..) |item, index| {
                if (index != 0) try writer.writeAll(", ");
                try writeTerm(writer, item);
            }
            try writer.writeByte(']');
        },
        .compound => |compound| {
            if (compound.args.len == 2 and (std.mem.eql(u8, compound.functor, ":") or
                std.mem.eql(u8, compound.functor, ",") or std.mem.eql(u8, compound.functor, ";") or
                std.mem.eql(u8, compound.functor, "->") or std.mem.eql(u8, compound.functor, "*->")))
            {
                try writer.writeByte('(');
                try writeTerm(writer, compound.args[0]);
                try writer.print(" {s} ", .{compound.functor});
                try writeTerm(writer, compound.args[1]);
                try writer.writeByte(')');
            } else if (compound.args.len == 1 and std.mem.eql(u8, compound.functor, "\\+")) {
                try writer.writeAll("\\+(");
                try writeTerm(writer, compound.args[0]);
                try writer.writeByte(')');
            } else {
                try clause_utils.writeAtom(writer, compound.functor);
                try writer.writeByte('(');
                for (compound.args, 0..) |arg, index| {
                    if (index != 0) try writer.writeAll(", ");
                    try writeTerm(writer, arg);
                }
                try writer.writeByte(')');
            }
        },
    }
}

fn renderTerm(allocator: std.mem.Allocator, term: engine_mod.Term) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    writeTerm(&output.writer, term) catch return error.OutOfMemory;
    return output.toOwnedSlice() catch return error.OutOfMemory;
}

fn renderClause(allocator: std.mem.Allocator, head: engine_mod.Term, body: engine_mod.Term) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    writeTerm(&output.writer, head) catch return error.OutOfMemory;
    const is_fact = switch (body) {
        .atom => |value| std.mem.eql(u8, value, "true"),
        else => false,
    };
    if (!is_fact) {
        output.writer.writeAll(" :- ") catch return error.OutOfMemory;
        writeTerm(&output.writer, body) catch return error.OutOfMemory;
    }
    output.writer.writeByte('.') catch return error.OutOfMemory;
    return output.toOwnedSlice() catch return error.OutOfMemory;
}

fn makeClauseTerm(allocator: std.mem.Allocator, head: engine_mod.Term, body: ?engine_mod.Term) error{OutOfMemory}!engine_mod.Term {
    if (body == null) return cloneTerm(allocator, head);
    const functor = allocator.dupe(u8, ":-") catch return error.OutOfMemory;
    errdefer allocator.free(functor);
    const args = allocator.alloc(engine_mod.Term, 2) catch return error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (args[0..built]) |arg| freeTerm(allocator, arg);
        allocator.free(args);
    }
    args[0] = try cloneTerm(allocator, head);
    built = 1;
    args[1] = try cloneTerm(allocator, body.?);
    return .{ .compound = .{ .functor = functor, .args = args } };
}

fn clauseHead(term: engine_mod.Term) engine_mod.Term {
    return switch (term) {
        .compound => |compound| if (std.mem.eql(u8, compound.functor, ":-") and compound.args.len == 2) compound.args[0] else term,
        else => term,
    };
}

fn headIndicator(head: engine_mod.Term) ?Indicator {
    return switch (head) {
        .atom => |functor| .{ .functor = functor, .arity = 0, .is_assumption = std.mem.eql(u8, functor, "tms_justification") },
        .compound => |compound| .{ .functor = compound.functor, .arity = compound.args.len, .is_assumption = std.mem.eql(u8, compound.functor, "tms_justification") },
        else => null,
    };
}

fn buildClauseListQuery(allocator: std.mem.Allocator, functor: []const u8, arity: usize) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;
    writer.writeAll("findall([") catch return error.OutOfMemory;
    for (0..arity) |index| {
        if (index != 0) writer.writeByte(',') catch return error.OutOfMemory;
        writer.print("A{d}", .{index}) catch return error.OutOfMemory;
    }
    if (arity != 0) writer.writeByte(',') catch return error.OutOfMemory;
    writer.writeAll("Body],clause(") catch return error.OutOfMemory;
    clause_utils.writeAtom(writer, functor) catch return error.OutOfMemory;
    if (arity != 0) {
        writer.writeByte('(') catch return error.OutOfMemory;
        for (0..arity) |index| {
            if (index != 0) writer.writeByte(',') catch return error.OutOfMemory;
            writer.print("A{d}", .{index}) catch return error.OutOfMemory;
        }
        writer.writeByte(')') catch return error.OutOfMemory;
    }
    writer.writeAll(",Body),Clauses)") catch return error.OutOfMemory;
    return output.toOwnedSlice() catch return error.OutOfMemory;
}

fn readIndicatorClauses(
    allocator: std.mem.Allocator,
    engine: *Engine,
    functor: []const u8,
    arity: usize,
) engine_mod.EngineError![]ClauseRecord {
    const query = buildClauseListQuery(allocator, functor, arity) catch return error.OutOfMemory;
    defer allocator.free(query);
    var result = try engine.query(query);
    defer result.deinit();
    if (result.solutions.len == 0) return allocator.alloc(ClauseRecord, 0) catch return error.OutOfMemory;
    const clauses_term = result.solutions[0].bindings.get("Clauses") orelse return error.InvalidJson;
    const items = switch (clauses_term) {
        .list => |value| value,
        else => return error.InvalidJson,
    };
    const clauses = allocator.alloc(ClauseRecord, items.len) catch return error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (clauses[0..built]) |clause| {
            freeTerm(allocator, clause.head);
            freeTerm(allocator, clause.body);
        }
        allocator.free(clauses);
    }
    while (built < items.len) : (built += 1) {
        const fields = switch (items[built]) {
            .list => |value| value,
            else => return error.InvalidJson,
        };
        if (fields.len != arity + 1) return error.InvalidJson;
        const head: engine_mod.Term = if (arity == 0)
            .{ .atom = functor }
        else
            .{ .compound = .{ .functor = functor, .args = fields[0..arity] } };
        clauses[built].head = try cloneTerm(allocator, head);
        errdefer freeTerm(allocator, clauses[built].head);
        clauses[built].body = try cloneTerm(allocator, fields[arity]);
    }
    return clauses;
}

fn identityMatches(identity: PredicateIdentity, source: PredicateIdentity) bool {
    return identity.arity == source.arity and
        std.mem.eql(u8, identity.memory, source.memory) and
        std.mem.eql(u8, identity.functor, source.functor);
}

fn makeAssumptionTerm(
    allocator: std.mem.Allocator,
    fact: engine_mod.Term,
    assumption_name: []const u8,
    source: PredicateIdentity,
    new_functor: []const u8,
    rewrite: bool,
) error{OutOfMemory}!engine_mod.Term {
    const functor = allocator.dupe(u8, "tms_justification") catch return error.OutOfMemory;
    errdefer allocator.free(functor);
    const args = allocator.alloc(engine_mod.Term, 2) catch return error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (args[0..built]) |arg| freeTerm(allocator, arg);
        allocator.free(args);
    }
    args[0] = if (rewrite)
        try predicate_inventory.rewriteCallableTerm(allocator, fact, source.memory, source, new_functor)
    else
        try cloneTerm(allocator, fact);
    built = 1;
    args[1] = .{ .atom = allocator.dupe(u8, assumption_name) catch return error.OutOfMemory };
    return .{ .compound = .{ .functor = functor, .args = args } };
}

fn makeOccurrenceRewrite(
    allocator: std.mem.Allocator,
    occurrence: predicate_inventory.PredicateOccurrence,
    source: PredicateIdentity,
    new_functor: []const u8,
) error{OutOfMemory}!ClauseRewrite {
    const owner = allocator.dupe(u8, occurrence.owner_memory) catch return error.OutOfMemory;
    errdefer allocator.free(owner);

    const before = if (occurrence.kind == .assumption_justification)
        try makeAssumptionTerm(
            allocator,
            occurrence.head,
            occurrence.assumption_name.?,
            source,
            new_functor,
            false,
        )
    else
        try makeClauseTerm(allocator, occurrence.head, occurrence.body);
    errdefer freeTerm(allocator, before);

    const after = if (occurrence.kind == .assumption_justification)
        try makeAssumptionTerm(
            allocator,
            occurrence.head,
            occurrence.assumption_name.?,
            source,
            new_functor,
            true,
        )
    else blk: {
        const new_head = try predicate_inventory.rewriteCallableTerm(
            allocator,
            occurrence.head,
            occurrence.owner_memory,
            source,
            new_functor,
        );
        errdefer freeTerm(allocator, new_head);
        const new_body = if (occurrence.body) |body|
            try predicate_inventory.rewriteCallableTerm(
                allocator,
                body,
                occurrence.owner_memory,
                source,
                new_functor,
            )
        else
            null;
        defer if (new_body) |body| freeTerm(allocator, body);
        const clause = try makeClauseTerm(allocator, new_head, new_body);
        freeTerm(allocator, new_head);
        break :blk clause;
    };

    return .{
        .kind = occurrence.kind,
        .owner_memory = owner,
        .before = before,
        .after = after,
        .reference_count = occurrence.reference_count,
    };
}

fn memoryMode(registry: *MemoryRegistry, memory: []const u8) ?MemoryMode {
    const entry = registry.getMounted(memory) orelse return null;
    return entry.mode;
}

fn resolvedMemory(
    engine: *Engine,
    manager: *PersistenceManager,
    registry: *MemoryRegistry,
    memory: []const u8,
) ?context.ResolvedMemory {
    if (context.isDefaultMemory(memory)) {
        if (registry.getMounted(memory) == null) return null;
        return .{ .memory_name = context.default_memory_name, .engine = engine, .pm = manager };
    }
    const entry = registry.getMounted(memory) orelse return null;
    return .{ .memory_name = entry.name, .engine = entry.engine, .pm = &entry.pm };
}

fn collectMountedMemories(
    allocator: std.mem.Allocator,
    engine: *Engine,
    manager: *PersistenceManager,
    registry: *MemoryRegistry,
) error{OutOfMemory}![]context.ResolvedMemory {
    const names = registry.listMounted(allocator) catch return error.OutOfMemory;
    defer {
        for (names) |name| allocator.free(name);
        allocator.free(names);
    }
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    const memories = allocator.alloc(context.ResolvedMemory, names.len) catch return error.OutOfMemory;
    var built: usize = 0;
    errdefer allocator.free(memories);
    for (names) |name| {
        const resolved = resolvedMemory(engine, manager, registry, name) orelse continue;
        memories[built] = resolved;
        built += 1;
    }
    if (built != memories.len) return error.OutOfMemory;
    return memories;
}

fn getOrCreateBuilder(
    allocator: std.mem.Allocator,
    builders: *std.ArrayList(PlanBuilder),
    memory: []const u8,
    mode: MemoryMode,
) error{OutOfMemory}!*PlanBuilder {
    for (builders.items) |*builder| {
        if (std.mem.eql(u8, builder.memory, memory)) return builder;
    }
    const owned_memory = allocator.dupe(u8, memory) catch return error.OutOfMemory;
    errdefer allocator.free(owned_memory);
    builders.append(allocator, .{ .memory = owned_memory, .mode = mode }) catch return error.OutOfMemory;
    return &builders.items[builders.items.len - 1];
}

fn appendRewrite(
    allocator: std.mem.Allocator,
    builders: *std.ArrayList(PlanBuilder),
    memory: []const u8,
    mode: MemoryMode,
    rewrite: ClauseRewrite,
) error{OutOfMemory}!void {
    errdefer freeClauseRewrite(allocator, rewrite);
    const builder = try getOrCreateBuilder(allocator, builders, memory, mode);
    builder.rewrites.append(allocator, rewrite) catch return error.OutOfMemory;
}

fn appendIndicator(
    allocator: std.mem.Allocator,
    indicators: *std.ArrayList(Indicator),
    indicator: Indicator,
) error{OutOfMemory}!void {
    for (indicators.items) |existing| {
        if (existing.arity == indicator.arity and std.mem.eql(u8, existing.functor, indicator.functor)) return;
    }
    const owned_functor = allocator.dupe(u8, indicator.functor) catch return error.OutOfMemory;
    errdefer allocator.free(owned_functor);
    indicators.append(allocator, .{
        .functor = owned_functor,
        .arity = indicator.arity,
        .is_assumption = indicator.is_assumption,
    }) catch return error.OutOfMemory;
}

fn renderPattern(allocator: std.mem.Allocator, functor: []const u8, arity: usize) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    clause_utils.writeAtom(&output.writer, functor) catch return error.OutOfMemory;
    if (arity != 0) {
        output.writer.writeByte('(') catch return error.OutOfMemory;
        for (0..arity) |index| {
            if (index != 0) output.writer.writeByte(',') catch return error.OutOfMemory;
            output.writer.writeByte('_') catch return error.OutOfMemory;
        }
        output.writer.writeByte(')') catch return error.OutOfMemory;
    }
    return output.toOwnedSlice() catch return error.OutOfMemory;
}

fn appendJournalEntry(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(JournalEntry),
    operation: @import("../persistence/wal.zig").Operation,
    clause: []const u8,
) error{OutOfMemory}!void {
    const owned = allocator.dupe(u8, clause) catch return error.OutOfMemory;
    errdefer allocator.free(owned);
    entries.append(allocator, .{ .timestamp = nowSeconds(), .op = operation, .clause = owned }) catch return error.OutOfMemory;
}

fn rewriteClauseRecord(
    allocator: std.mem.Allocator,
    clause: ClauseRecord,
    owner_memory: []const u8,
    source: PredicateIdentity,
    new_functor: []const u8,
    assumption_indicator: bool,
) error{OutOfMemory}!ClauseRecord {
    if (assumption_indicator) {
        const compound = switch (clause.head) {
            .compound => |value| value,
            else => return error.OutOfMemory,
        };
        if (compound.args.len != 2) return error.OutOfMemory;
        const head_functor = allocator.dupe(u8, compound.functor) catch return error.OutOfMemory;
        errdefer allocator.free(head_functor);
        const args = allocator.alloc(engine_mod.Term, 2) catch return error.OutOfMemory;
        var built: usize = 0;
        errdefer {
            for (args[0..built]) |arg| freeTerm(allocator, arg);
            allocator.free(args);
        }
        args[0] = try predicate_inventory.rewriteCallableTerm(allocator, compound.args[0], owner_memory, source, new_functor);
        built = 1;
        args[1] = try cloneTerm(allocator, compound.args[1]);
        built = 2;
        const body = try cloneTerm(allocator, clause.body);
        return .{ .head = .{ .compound = .{ .functor = head_functor, .args = args } }, .body = body };
    }
    const head = try predicate_inventory.rewriteCallableTerm(allocator, clause.head, owner_memory, source, new_functor);
    errdefer freeTerm(allocator, head);
    const body = try predicate_inventory.rewriteCallableTerm(allocator, clause.body, owner_memory, source, new_functor);
    return .{ .head = head, .body = body };
}

fn appendImageGroup(
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(JournalEntry),
    pattern_functor: []const u8,
    pattern_arity: usize,
    clauses: []const ClauseRecord,
    owner_memory: []const u8,
    source: PredicateIdentity,
    new_functor: []const u8,
    rewrite: bool,
    assumption_indicator: bool,
) error{OutOfMemory}!void {
    const pattern = try renderPattern(allocator, pattern_functor, pattern_arity);
    defer allocator.free(pattern);
    try appendJournalEntry(allocator, entries, .retractall, pattern);
    for (clauses) |clause| {
        var rewritten: ?ClauseRecord = null;
        defer if (rewritten) |owned| {
            freeTerm(allocator, owned.head);
            freeTerm(allocator, owned.body);
        };
        const selected = if (rewrite) blk: {
            rewritten = try rewriteClauseRecord(
                allocator,
                clause,
                owner_memory,
                source,
                new_functor,
                assumption_indicator,
            );
            break :blk rewritten.?;
        } else clause;
        const rendered = try renderClause(allocator, selected.head, selected.body);
        defer allocator.free(rendered);
        try appendJournalEntry(allocator, entries, .assert, rendered);
    }
}

fn populateImages(
    allocator: std.mem.Allocator,
    builder: *PlanBuilder,
    engine: *Engine,
    source: PredicateIdentity,
    new_functor: []const u8,
) engine_mod.EngineError!void {
    var indicators: std.ArrayList(Indicator) = .empty;
    defer {
        for (indicators.items) |indicator| allocator.free(indicator.functor);
        indicators.deinit(allocator);
    }
    for (builder.rewrites.items) |rewrite| {
        const indicator = headIndicator(clauseHead(rewrite.before)) orelse return error.InvalidJson;
        appendIndicator(allocator, &indicators, indicator) catch return error.OutOfMemory;
    }
    std.mem.sort(Indicator, indicators.items, {}, struct {
        fn lessThan(_: void, left: Indicator, right: Indicator) bool {
            const order = std.mem.order(u8, left.functor, right.functor);
            if (order != .eq) return order == .lt;
            return left.arity < right.arity;
        }
    }.lessThan);

    for (indicators.items) |indicator| {
        const clauses = try readIndicatorClauses(allocator, engine, indicator.functor, indicator.arity);
        defer deinitClauseRecords(allocator, clauses);
        const is_source = std.mem.eql(u8, builder.memory, source.memory) and
            std.mem.eql(u8, indicator.functor, source.functor) and indicator.arity == source.arity;
        if (is_source) {
            appendImageGroup(
                allocator,
                &builder.before_image,
                source.functor,
                source.arity,
                clauses,
                builder.memory,
                source,
                new_functor,
                false,
                false,
            ) catch return error.OutOfMemory;
            appendImageGroup(
                allocator,
                &builder.before_image,
                new_functor,
                source.arity,
                &.{},
                builder.memory,
                source,
                new_functor,
                false,
                false,
            ) catch return error.OutOfMemory;
            appendImageGroup(
                allocator,
                &builder.after_image,
                source.functor,
                source.arity,
                &.{},
                builder.memory,
                source,
                new_functor,
                false,
                false,
            ) catch return error.OutOfMemory;
            appendImageGroup(
                allocator,
                &builder.after_image,
                new_functor,
                source.arity,
                clauses,
                builder.memory,
                source,
                new_functor,
                true,
                false,
            ) catch return error.OutOfMemory;
        } else {
            appendImageGroup(
                allocator,
                &builder.before_image,
                indicator.functor,
                indicator.arity,
                clauses,
                builder.memory,
                source,
                new_functor,
                false,
                indicator.is_assumption,
            ) catch return error.OutOfMemory;
            appendImageGroup(
                allocator,
                &builder.after_image,
                indicator.functor,
                indicator.arity,
                clauses,
                builder.memory,
                source,
                new_functor,
                true,
                indicator.is_assumption,
            ) catch return error.OutOfMemory;
        }
    }
}

fn rewriteLessThan(_: void, left: ClauseRewrite, right: ClauseRewrite) bool {
    var order = std.mem.order(u8, left.owner_memory, right.owner_memory);
    if (order != .eq) return order == .lt;
    if (left.kind != right.kind) return @backingInt(left.kind) < @backingInt(right.kind);
    order = termOrder(left.before, right.before);
    if (order != .eq) return order == .lt;
    order = termOrder(left.after, right.after);
    if (order != .eq) return order == .lt;
    return left.reference_count < right.reference_count;
}

fn builderLessThan(_: void, left: PlanBuilder, right: PlanBuilder) bool {
    return std.mem.order(u8, left.memory, right.memory) == .lt;
}

fn appendDiffRewrite(
    allocator: std.mem.Allocator,
    diff: *std.ArrayList(ClauseRewrite),
    rewrite: ClauseRewrite,
) error{OutOfMemory}!void {
    const cloned = try cloneClauseRewrite(allocator, rewrite);
    errdefer freeClauseRewrite(allocator, cloned);
    diff.append(allocator, cloned) catch return error.OutOfMemory;
}

fn coalesceSortedDiff(allocator: std.mem.Allocator, diff: *std.ArrayList(ClauseRewrite)) void {
    var unique_len: usize = 0;
    for (diff.items) |rewrite| {
        if (unique_len != 0) {
            const previous = &diff.items[unique_len - 1];
            if (previous.kind == rewrite.kind and
                std.mem.eql(u8, previous.owner_memory, rewrite.owner_memory) and
                termEqual(previous.before, rewrite.before) and
                termEqual(previous.after, rewrite.after))
            {
                previous.reference_count += rewrite.reference_count;
                freeClauseRewrite(allocator, rewrite);
                continue;
            }
        }
        diff.items[unique_len] = rewrite;
        unique_len += 1;
    }
    diff.items = diff.items[0..unique_len];
}

fn addAssumptionName(
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    rewrite: ClauseRewrite,
) error{OutOfMemory}!void {
    if (rewrite.kind != .assumption_justification) return;
    const compound = switch (rewrite.before) {
        .compound => |value| value,
        else => return,
    };
    if (compound.args.len != 2) return;
    const name = switch (compound.args[1]) {
        .atom => |value| value,
        else => return,
    };
    for (names.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    const owned_name = allocator.dupe(u8, name) catch return error.OutOfMemory;
    errdefer allocator.free(owned_name);
    names.append(allocator, owned_name) catch return error.OutOfMemory;
}

fn finalizePlan(
    allocator: std.mem.Allocator,
    request: RenameRequest,
    effective_arity: usize,
    participant_builders: *std.ArrayList(PlanBuilder),
    impact_builders: *std.ArrayList(PlanBuilder),
) error{OutOfMemory}!RenamePlan {
    std.mem.sort(PlanBuilder, participant_builders.items, {}, builderLessThan);
    std.mem.sort(PlanBuilder, impact_builders.items, {}, builderLessThan);
    for (participant_builders.items) |*builder| std.mem.sort(ClauseRewrite, builder.rewrites.items, {}, rewriteLessThan);
    for (impact_builders.items) |*builder| std.mem.sort(ClauseRewrite, builder.rewrites.items, {}, rewriteLessThan);

    var diff_list: std.ArrayList(ClauseRewrite) = .empty;
    errdefer {
        for (diff_list.items) |rewrite| freeClauseRewrite(allocator, rewrite);
        diff_list.deinit(allocator);
    }
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    for (participant_builders.items) |builder| {
        for (builder.rewrites.items) |rewrite| {
            try appendDiffRewrite(allocator, &diff_list, rewrite);
            try addAssumptionName(allocator, &names, rewrite);
        }
    }
    for (impact_builders.items) |builder| {
        if (!std.mem.eql(u8, builder.memory, request.memory)) continue;
        for (builder.rewrites.items) |rewrite| {
            try appendDiffRewrite(allocator, &diff_list, rewrite);
            try addAssumptionName(allocator, &names, rewrite);
        }
    }
    std.mem.sort(ClauseRewrite, diff_list.items, {}, rewriteLessThan);
    coalesceSortedDiff(allocator, &diff_list);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);

    var counts = RenameCounts{
        .renamed_facts = 0,
        .renamed_rule_heads = 0,
        .rewritten_rule_bodies_count = 0,
        .assumption_justifications = 0,
        .qualified_references = 0,
    };
    for (diff_list.items) |rewrite| switch (rewrite.kind) {
        .fact => counts.renamed_facts += rewrite.reference_count,
        .rule_head => counts.renamed_rule_heads += rewrite.reference_count,
        .rule_body => counts.rewritten_rule_bodies_count += rewrite.reference_count,
        .assumption_justification => counts.assumption_justifications += rewrite.reference_count,
        .qualified_reference => {
            counts.rewritten_rule_bodies_count += rewrite.reference_count;
            counts.qualified_references += rewrite.reference_count;
        },
    };

    const source_memory = allocator.dupe(u8, request.memory) catch return error.OutOfMemory;
    errdefer allocator.free(source_memory);
    const source_functor = allocator.dupe(u8, request.old_functor) catch return error.OutOfMemory;
    errdefer allocator.free(source_functor);
    const destination_memory = allocator.dupe(u8, request.memory) catch return error.OutOfMemory;
    errdefer allocator.free(destination_memory);
    const destination_functor = allocator.dupe(u8, request.new_functor) catch return error.OutOfMemory;
    errdefer allocator.free(destination_functor);

    const participants = allocator.alloc(MemoryRenamePlan, participant_builders.items.len) catch return error.OutOfMemory;
    var participant_count: usize = 0;
    errdefer {
        for (participants[0..participant_count]) |participant| freeMemoryPlan(allocator, participant);
        allocator.free(participants);
    }
    while (participant_count < participant_builders.items.len) : (participant_count += 1) {
        participants[participant_count] = try participant_builders.items[participant_count].finish(allocator);
    }

    const impacts = allocator.alloc(MemoryRenamePlan, impact_builders.items.len) catch return error.OutOfMemory;
    var impact_count: usize = 0;
    errdefer {
        for (impacts[0..impact_count]) |impact| freeMemoryPlan(allocator, impact);
        allocator.free(impacts);
    }
    while (impact_count < impact_builders.items.len) : (impact_count += 1) {
        impacts[impact_count] = try impact_builders.items[impact_count].finish(allocator);
    }

    const diff = diff_list.toOwnedSlice(allocator) catch return error.OutOfMemory;
    errdefer {
        for (diff) |rewrite| freeClauseRewrite(allocator, rewrite);
        allocator.free(diff);
    }
    const preserved_names = names.toOwnedSlice(allocator) catch return error.OutOfMemory;
    return .{
        .source = .{ .memory = source_memory, .functor = source_functor, .arity = effective_arity },
        .destination = .{ .memory = destination_memory, .functor = destination_functor, .arity = effective_arity },
        .participants = participants,
        .read_only_impacts = impacts,
        .preserved_assumption_names = preserved_names,
        .counts = counts,
        .diff = diff,
    };
}

fn makeEmptyPlan(
    allocator: std.mem.Allocator,
    request: RenameRequest,
    effective_arity: usize,
) error{OutOfMemory}!RenamePlan {
    var participants: std.ArrayList(PlanBuilder) = .empty;
    var impacts: std.ArrayList(PlanBuilder) = .empty;
    return finalizePlan(allocator, request, effective_arity, &participants, &impacts);
}

fn renderRewriteTerm(allocator: std.mem.Allocator, term: engine_mod.Term) error{OutOfMemory}![]u8 {
    const compound = switch (term) {
        .compound => |value| value,
        else => return renderTerm(allocator, term),
    };
    if (!std.mem.eql(u8, compound.functor, ":-") or compound.args.len != 2) return renderTerm(allocator, term);
    const rendered = try renderClause(allocator, compound.args[0], compound.args[1]);
    if (rendered.len == 0) return rendered;
    const without_dot = allocator.dupe(u8, rendered[0 .. rendered.len - 1]) catch {
        allocator.free(rendered);
        return error.OutOfMemory;
    };
    allocator.free(rendered);
    return without_dot;
}

fn kindName(kind: PredicateOccurrenceKind) []const u8 {
    return switch (kind) {
        .fact => "fact",
        .rule_head => "rule_head",
        .rule_body => "rule_body",
        .assumption_justification => "assumption_justification",
        .qualified_reference => "qualified_reference",
    };
}

fn writeImpactEntry(
    writer: *std.Io.Writer,
    memory: []const u8,
    reference_count: usize,
    rewritten_rule_count: ?usize,
    reason: ?[]const u8,
) !void {
    try writer.writeAll("{\"memory\":");
    try std.json.Stringify.value(memory, .{}, writer);
    try writer.writeAll(",\"reference_count\":");
    try std.json.Stringify.value(reference_count, .{}, writer);
    if (rewritten_rule_count) |count| {
        try writer.writeAll(",\"rewritten_rule_count\":");
        try std.json.Stringify.value(count, .{}, writer);
    }
    if (reason) |value| {
        try writer.writeAll(",\"reason\":");
        try std.json.Stringify.value(value, .{}, writer);
        try writer.writeAll(",\"refs\":");
        try std.json.Stringify.value(reference_count, .{}, writer);
    }
    try writer.writeByte('}');
}

fn qualifiedReferenceCount(plan: MemoryRenamePlan) usize {
    var count: usize = 0;
    for (plan.rewrites) |rewrite| {
        if (rewrite.kind == .qualified_reference) count += rewrite.reference_count;
    }
    return count;
}

fn qualifiedRuleCount(plan: MemoryRenamePlan) usize {
    var count: usize = 0;
    for (plan.rewrites) |rewrite| {
        if (rewrite.kind == .qualified_reference) count += 1;
    }
    return count;
}

fn writeReadonlyImpactEntries(
    writer: *std.Io.Writer,
    plan: *const RenamePlan,
    request: RenameRequest,
) !void {
    try writer.writeByte('[');
    var written: usize = 0;
    if (request.propagate) {
        for (plan.read_only_impacts) |impact| {
            if (std.mem.eql(u8, impact.memory, request.memory) or impact.mode != .ro) continue;
            const refs = qualifiedReferenceCount(impact);
            if (refs == 0) continue;
            if (written != 0) try writer.writeByte(',');
            try writeImpactEntry(writer, impact.memory, refs, null, "memory is read-only");
            written += 1;
        }
    }
    try writer.writeByte(']');
}

fn writeCrossMemoryImpact(
    writer: *std.Io.Writer,
    plan: *const RenamePlan,
    request: RenameRequest,
) !void {
    try writer.writeAll("\"cross_memory_impact\":{\"rewritten\":[");
    var written: usize = 0;
    for (plan.participants) |participant| {
        if (std.mem.eql(u8, participant.memory, request.memory)) continue;
        const refs = qualifiedReferenceCount(participant);
        if (refs == 0) continue;
        if (written != 0) try writer.writeByte(',');
        try writeImpactEntry(writer, participant.memory, refs, qualifiedRuleCount(participant), null);
        written += 1;
    }
    try writer.writeAll("],\"skipped_readonly\":");
    try writeReadonlyImpactEntries(writer, plan, request);
    try writer.writeByte('}');
}

fn writeWarnings(writer: *std.Io.Writer, plan: *const RenamePlan, request: RenameRequest) !void {
    try writer.writeAll("\"warnings\":[");
    var written: usize = 0;
    if (!request.propagate) {
        for (plan.read_only_impacts) |impact| {
            if (std.mem.eql(u8, impact.memory, request.memory)) continue;
            const refs = qualifiedReferenceCount(impact);
            if (refs == 0) continue;
            if (written != 0) try writer.writeByte(',');
            try writeImpactEntry(writer, impact.memory, refs, null, "cross-memory propagation disabled");
            written += 1;
        }
    }
    try writer.writeByte(']');
}

fn writeSkippedReadonly(writer: *std.Io.Writer, plan: *const RenamePlan, request: RenameRequest) !void {
    try writer.writeAll("\"skipped_readonly\":");
    try writeReadonlyImpactEntries(writer, plan, request);
}

fn writeBodyProjections(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    plan: *const RenamePlan,
) !void {
    try writer.writeAll("\"rewritten_rule_bodies\":[");
    var written: usize = 0;
    const collections = [_][]const MemoryRenamePlan{ plan.participants, plan.read_only_impacts };
    for (collections, 0..) |plans, collection_index| {
        for (plans) |memory_plan| {
            if (collection_index == 1 and !std.mem.eql(u8, memory_plan.memory, plan.source.memory)) continue;
            for (memory_plan.rewrites) |rewrite| {
                if (rewrite.kind != .rule_body and rewrite.kind != .qualified_reference) continue;
                const before_clause = switch (rewrite.before) {
                    .compound => |compound| compound,
                    else => continue,
                };
                const after_clause = switch (rewrite.after) {
                    .compound => |compound| compound,
                    else => continue,
                };
                if (!std.mem.eql(u8, before_clause.functor, ":-") or before_clause.args.len != 2 or
                    !std.mem.eql(u8, after_clause.functor, ":-") or after_clause.args.len != 2) continue;
                const head = try renderTerm(allocator, before_clause.args[0]);
                defer allocator.free(head);
                const old_body = try renderTerm(allocator, before_clause.args[1]);
                defer allocator.free(old_body);
                const new_body = try renderTerm(allocator, after_clause.args[1]);
                defer allocator.free(new_body);
                if (written != 0) try writer.writeByte(',');
                try writer.writeAll("{\"head\":");
                try std.json.Stringify.value(head, .{}, writer);
                try writer.writeAll(",\"old_body\":");
                try std.json.Stringify.value(old_body, .{}, writer);
                try writer.writeAll(",\"new_body\":");
                try std.json.Stringify.value(new_body, .{}, writer);
                try writer.writeByte('}');
                written += 1;
            }
        }
    }
    try writer.writeByte(']');
}

fn collectAffectedRuleIds(
    allocator: std.mem.Allocator,
    plan: *const RenamePlan,
) error{OutOfMemory}![][]const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (ids.items) |id| allocator.free(id);
        ids.deinit(allocator);
    }
    const collections = [_][]const MemoryRenamePlan{ plan.participants, plan.read_only_impacts };
    for (collections, 0..) |plans, collection_index| {
        for (plans) |memory_plan| {
            if (collection_index == 1 and !std.mem.eql(u8, memory_plan.memory, plan.source.memory)) continue;
            for (memory_plan.rewrites) |rewrite| {
                if (rewrite.kind != .rule_head and rewrite.kind != .rule_body and rewrite.kind != .qualified_reference) continue;
                const head = clauseHead(rewrite.before);
                const rendered = try renderTerm(allocator, head);
                var duplicate = false;
                for (ids.items) |existing| {
                    if (std.mem.eql(u8, existing, rendered)) {
                        duplicate = true;
                        break;
                    }
                }
                if (duplicate) allocator.free(rendered) else ids.append(allocator, rendered) catch {
                    allocator.free(rendered);
                    return error.OutOfMemory;
                };
            }
        }
    }
    std.mem.sort([]const u8, ids.items, {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return ids.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn buildCanonicalResponse(
    allocator: std.mem.Allocator,
    plan: *const RenamePlan,
    request: RenameRequest,
    response_arity: ?usize,
) error{OutOfMemory}![]u8 {
    const affected_rule_ids = try collectAffectedRuleIds(allocator, plan);
    defer {
        for (affected_rule_ids) |id| allocator.free(id);
        allocator.free(affected_rule_ids);
    }
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;
    writer.writeAll("{\"old_functor\":") catch return error.OutOfMemory;
    std.json.Stringify.value(request.old_functor, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"new_functor\":") catch return error.OutOfMemory;
    std.json.Stringify.value(request.new_functor, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"memory\":") catch return error.OutOfMemory;
    std.json.Stringify.value(request.memory, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"arity\":") catch return error.OutOfMemory;
    if (response_arity) |arity| std.json.Stringify.value(arity, .{}, writer) catch return error.OutOfMemory else writer.writeAll("null") catch return error.OutOfMemory;
    writer.writeAll(",\"dry_run\":") catch return error.OutOfMemory;
    std.json.Stringify.value(request.dry_run, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"renamed_facts\":") catch return error.OutOfMemory;
    std.json.Stringify.value(plan.counts.renamed_facts, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"renamed_rule_heads\":") catch return error.OutOfMemory;
    std.json.Stringify.value(plan.counts.renamed_rule_heads, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"rewritten_rule_bodies_count\":") catch return error.OutOfMemory;
    std.json.Stringify.value(plan.counts.rewritten_rule_bodies_count, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"preserved_assumption_names\":[") catch return error.OutOfMemory;
    for (plan.preserved_assumption_names, 0..) |name, index| {
        if (index != 0) writer.writeByte(',') catch return error.OutOfMemory;
        std.json.Stringify.value(name, .{}, writer) catch return error.OutOfMemory;
    }
    writer.writeAll("],\"diff\":[") catch return error.OutOfMemory;
    for (plan.diff, 0..) |rewrite, index| {
        if (index != 0) writer.writeByte(',') catch return error.OutOfMemory;
        const before = try renderRewriteTerm(allocator, rewrite.before);
        defer allocator.free(before);
        const after = try renderRewriteTerm(allocator, rewrite.after);
        defer allocator.free(after);
        writer.writeAll("{\"kind\":") catch return error.OutOfMemory;
        std.json.Stringify.value(kindName(rewrite.kind), .{}, writer) catch return error.OutOfMemory;
        writer.writeAll(",\"owner_memory\":") catch return error.OutOfMemory;
        std.json.Stringify.value(rewrite.owner_memory, .{}, writer) catch return error.OutOfMemory;
        writer.writeAll(",\"before\":") catch return error.OutOfMemory;
        std.json.Stringify.value(before, .{}, writer) catch return error.OutOfMemory;
        writer.writeAll(",\"after\":") catch return error.OutOfMemory;
        std.json.Stringify.value(after, .{}, writer) catch return error.OutOfMemory;
        writer.writeAll(",\"reference_count\":") catch return error.OutOfMemory;
        std.json.Stringify.value(rewrite.reference_count, .{}, writer) catch return error.OutOfMemory;
        writer.writeByte('}') catch return error.OutOfMemory;
    }
    writer.writeAll("],") catch return error.OutOfMemory;
    writeCrossMemoryImpact(writer, plan, request) catch return error.OutOfMemory;
    writer.writeByte(',') catch return error.OutOfMemory;
    writeWarnings(writer, plan, request) catch return error.OutOfMemory;

    writer.writeAll(",\"renamed_rules\":") catch return error.OutOfMemory;
    std.json.Stringify.value(plan.counts.renamed_rule_heads, .{}, writer) catch return error.OutOfMemory;
    writer.writeAll(",\"preserved_assumptions\":") catch return error.OutOfMemory;
    std.json.Stringify.value(plan.preserved_assumption_names.len, .{}, writer) catch return error.OutOfMemory;
    writer.writeByte(',') catch return error.OutOfMemory;
    writeBodyProjections(allocator, writer, plan) catch return error.OutOfMemory;
    writer.writeAll(",\"affected_rule_ids\":[") catch return error.OutOfMemory;
    for (affected_rule_ids, 0..) |id, index| {
        if (index != 0) writer.writeByte(',') catch return error.OutOfMemory;
        std.json.Stringify.value(id, .{}, writer) catch return error.OutOfMemory;
    }
    writer.writeAll("],") catch return error.OutOfMemory;
    writeSkippedReadonly(writer, plan, request) catch return error.OutOfMemory;
    writer.writeByte('}') catch return error.OutOfMemory;
    return output.toOwnedSlice() catch return error.OutOfMemory;
}

fn ownedTextResult(
    allocator: std.mem.Allocator,
    text: []const u8,
    is_error: bool,
) error{OutOfMemory}!mcp.tools.ToolResult {
    const content = allocator.alloc(mcp.types.ContentBlock, 1) catch return error.OutOfMemory;
    errdefer allocator.free(content);
    const owned_text = allocator.dupe(u8, text) catch return error.OutOfMemory;
    content[0] = .{ .text = .{ .text = owned_text } };
    return .{ .content = content, .is_error = is_error };
}

fn ownedJsonResult(
    allocator: std.mem.Allocator,
    json: []u8,
) error{OutOfMemory}!mcp.tools.ToolResult {
    errdefer allocator.free(json);
    const content = allocator.alloc(mcp.types.ContentBlock, 1) catch return error.OutOfMemory;
    content[0] = .{ .text = .{ .text = json } };
    return .{ .content = content };
}

fn freeOwnedResult(allocator: std.mem.Allocator, result: mcp.tools.ToolResult) void {
    for (result.content) |content| switch (content) {
        .text => |value| allocator.free(value.text),
        else => {},
    };
    allocator.free(result.content);
}

const PlanBuildError = engine_mod.EngineError || error{OutOfMemory};

fn hasSourceHead(inventory: *const predicate_inventory.PredicateInventory, source: PredicateIdentity) bool {
    for (inventory.occurrences) |occurrence| {
        if ((occurrence.kind == .fact or occurrence.kind == .rule_head) and identityMatches(occurrence.identity, source)) return true;
    }
    return false;
}

fn destinationExists(
    inventory: *const predicate_inventory.PredicateInventory,
    memory: []const u8,
    functor: []const u8,
    arity: usize,
) bool {
    for (inventory.occurrences) |occurrence| {
        if ((occurrence.kind == .fact or occurrence.kind == .rule_head) and
            occurrence.identity.arity == arity and
            std.mem.eql(u8, occurrence.identity.memory, memory) and
            std.mem.eql(u8, occurrence.identity.functor, functor)) return true;
    }
    return false;
}

fn sourceArities(
    allocator: std.mem.Allocator,
    inventory: *const predicate_inventory.PredicateInventory,
    memory: []const u8,
    functor: []const u8,
) error{OutOfMemory}![]usize {
    var arities: std.ArrayList(usize) = .empty;
    errdefer arities.deinit(allocator);
    for (inventory.occurrences) |occurrence| {
        if (occurrence.kind != .fact and occurrence.kind != .rule_head) continue;
        if (!std.mem.eql(u8, occurrence.identity.memory, memory) or
            !std.mem.eql(u8, occurrence.identity.functor, functor)) continue;
        var exists = false;
        for (arities.items) |arity| {
            if (arity == occurrence.identity.arity) {
                exists = true;
                break;
            }
        }
        if (!exists) arities.append(allocator, occurrence.identity.arity) catch return error.OutOfMemory;
    }
    std.mem.sort(usize, arities.items, {}, std.sort.asc(usize));
    return arities.toOwnedSlice(allocator) catch return error.OutOfMemory;
}

fn buildPlanFromInventory(
    allocator: std.mem.Allocator,
    request: RenameRequest,
    effective_arity: usize,
    inventory: *const predicate_inventory.PredicateInventory,
    engine: *Engine,
    manager: *PersistenceManager,
    registry: *MemoryRegistry,
) PlanBuildError!RenamePlan {
    const source = PredicateIdentity{
        .memory = request.memory,
        .functor = request.old_functor,
        .arity = effective_arity,
    };
    var participants: std.ArrayList(PlanBuilder) = .empty;
    defer {
        for (participants.items) |*builder| builder.deinit(allocator);
        participants.deinit(allocator);
    }
    var impacts: std.ArrayList(PlanBuilder) = .empty;
    defer {
        for (impacts.items) |*builder| builder.deinit(allocator);
        impacts.deinit(allocator);
    }

    for (inventory.occurrences) |occurrence| {
        if (!identityMatches(occurrence.identity, source)) continue;
        const owner_mode = memoryMode(registry, occurrence.owner_memory) orelse return error.QueryFailed;
        const is_external_qualified = occurrence.kind == .qualified_reference and
            !std.mem.eql(u8, occurrence.owner_memory, request.memory);
        const change = if (is_external_qualified)
            request.propagate and owner_mode == .rw
        else
            owner_mode == .rw;
        const rewrite = try makeOccurrenceRewrite(allocator, occurrence, source, request.new_functor);
        if (change) {
            try appendRewrite(allocator, &participants, occurrence.owner_memory, owner_mode, rewrite);
        } else {
            try appendRewrite(allocator, &impacts, occurrence.owner_memory, owner_mode, rewrite);
        }
    }

    for (participants.items) |*builder| {
        const memory = resolvedMemory(engine, manager, registry, builder.memory) orelse return error.QueryFailed;
        try populateImages(allocator, builder, memory.engine orelse return error.QueryFailed, source, request.new_functor);
    }
    return finalizePlan(allocator, request, effective_arity, &participants, &impacts);
}

const HandlerContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    request: RenameRequest,
    engine: *Engine,
    manager: *PersistenceManager,
    registry: *MemoryRegistry,
    kb_dir: []const u8,
    plan: ?RenamePlan = null,
    result: ?mcp.tools.ToolResult = null,

    fn deinit(self: *HandlerContext) void {
        if (self.plan) |*plan| plan.deinit(self.allocator);
        if (self.result) |result| freeOwnedResult(self.allocator, result);
        self.plan = null;
        self.result = null;
    }

    fn takeResult(self: *HandlerContext) ?mcp.tools.ToolResult {
        const result = self.result;
        self.result = null;
        return result;
    }

    fn setError(self: *HandlerContext, message: []const u8) error{OutOfMemory}!void {
        self.result = try ownedTextResult(self.allocator, message, true);
    }

    fn setFormattedError(self: *HandlerContext, comptime format: []const u8, values: anytype) error{OutOfMemory}!void {
        const message = std.fmt.allocPrint(self.allocator, format, values) catch return error.OutOfMemory;
        defer self.allocator.free(message);
        try self.setError(message);
    }

    fn resolveParticipant(raw: *anyopaque, memory: []const u8) ?TransactionRuntime {
        const self: *HandlerContext = @ptrCast(@alignCast(raw));
        const resolved = resolvedMemory(self.engine, self.manager, self.registry, memory) orelse return null;
        return .{
            .memory = resolved.memory_name,
            .engine = resolved.engine orelse return null,
            .manager = resolved.pm orelse return null,
        };
    }

    fn onPending(raw: *anyopaque, pending: *const PendingRecovery) error{OutOfMemory}!void {
        const self: *HandlerContext = @ptrCast(@alignCast(raw));
        const state = switch (pending.state) {
            .prepared => "prepared",
            .committed => "committed",
            .aborted => "aborted",
            .recovered => return error.OutOfMemory,
        };
        try self.setFormattedError(
            "Atomic rename recovery pending: memory={s}; state={s}",
            .{ pending.memory, state },
        );
    }

    fn refresh(raw: *anyopaque) anyerror!void {
        const self: *HandlerContext = @ptrCast(@alignCast(raw));
        self.registry.refreshFromDurableState(
            self.engine,
            self.manager,
            self.kb_dir,
            self.io,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReconstructionFailed => error.RefreshFailed,
        };
    }

    fn prepare(self: *HandlerContext) anyerror!void {
        const target_mode = memoryMode(self.registry, self.request.memory) orelse {
            try self.setFormattedError("Memory not mounted: {s}", .{self.request.memory});
            return;
        };
        if (!self.request.dry_run and target_mode == .ro) {
            try self.setError("Memory is read-only");
            return;
        }

        const memories = try collectMountedMemories(
            self.allocator,
            self.engine,
            self.manager,
            self.registry,
        );
        defer self.allocator.free(memories);
        var inventory = try predicate_inventory.collectPredicateInventory(
            self.allocator,
            memories,
            self.request.old_functor,
            self.request.arity,
        );
        defer inventory.deinit(self.allocator);

        var effective_arity = self.request.arity;
        if (effective_arity == null) {
            const arities = try sourceArities(
                self.allocator,
                &inventory,
                self.request.memory,
                self.request.old_functor,
            );
            defer self.allocator.free(arities);
            if (arities.len > 1) {
                var message: std.Io.Writer.Allocating = .init(self.allocator);
                defer message.deinit();
                try message.writer.writeAll("old_functor exists at multiple arities: [");
                for (arities, 0..) |arity, index| {
                    if (index != 0) try message.writer.writeAll(", ");
                    try message.writer.print("{d}", .{arity});
                }
                try message.writer.writeAll("]; specify arity explicitly");
                const text = try message.toOwnedSlice();
                defer self.allocator.free(text);
                try self.setError(text);
                return;
            }
            if (arities.len == 1) effective_arity = arities[0];
        }

        if (effective_arity == null) {
            var empty_plan = try makeEmptyPlan(self.allocator, self.request, 0);
            errdefer empty_plan.deinit(self.allocator);
            const json = try buildCanonicalResponse(self.allocator, &empty_plan, self.request, null);
            self.result = try ownedJsonResult(self.allocator, json);
            self.plan = empty_plan;
            return;
        }

        const source = PredicateIdentity{
            .memory = self.request.memory,
            .functor = self.request.old_functor,
            .arity = effective_arity.?,
        };
        if (!hasSourceHead(&inventory, source)) {
            var empty_plan = try makeEmptyPlan(self.allocator, self.request, effective_arity.?);
            errdefer empty_plan.deinit(self.allocator);
            const json = try buildCanonicalResponse(self.allocator, &empty_plan, self.request, self.request.arity);
            self.result = try ownedJsonResult(self.allocator, json);
            self.plan = empty_plan;
            return;
        }

        var destination_inventory = try predicate_inventory.collectPredicateInventory(
            self.allocator,
            memories,
            self.request.new_functor,
            effective_arity,
        );
        defer destination_inventory.deinit(self.allocator);
        if (destinationExists(
            &destination_inventory,
            self.request.memory,
            self.request.new_functor,
            effective_arity.?,
        )) {
            try self.setError("new_functor already has clauses in target memory: rename would cause collision");
            return;
        }

        var plan = try buildPlanFromInventory(
            self.allocator,
            self.request,
            effective_arity.?,
            &inventory,
            self.engine,
            self.manager,
            self.registry,
        );
        errdefer plan.deinit(self.allocator);
        const json = try buildCanonicalResponse(self.allocator, &plan, self.request, effective_arity);
        self.result = try ownedJsonResult(self.allocator, json);
        self.plan = plan;
    }

    fn inspect(raw: *anyopaque, _: std.mem.Allocator) anyerror!void {
        const self: *HandlerContext = @ptrCast(@alignCast(raw));
        try self.prepare();
    }

    fn planTransaction(raw: *anyopaque, allocator: std.mem.Allocator) anyerror!TransactionPlanResult {
        const self: *HandlerContext = @ptrCast(@alignCast(raw));
        try self.prepare();
        const plan = if (self.plan) |*value| value else return .no_apply;
        if (self.result == null or self.result.?.is_error or plan.participants.len == 0) return .no_apply;
        const participants = try allocator.alloc(TransactionParticipant, plan.participants.len);
        defer allocator.free(participants);
        for (plan.participants, participants) |memory_plan, *participant| {
            participant.* = .{
                .memory = memory_plan.memory,
                .before_image = memory_plan.before_image,
                .after_image = memory_plan.after_image,
            };
        }
        const sequence = rename_transaction_sequence.fetchAdd(1, .monotonic);
        var id_buffer: [64]u8 = undefined;
        const transaction_id = try std.fmt.bufPrint(&id_buffer, "rename-{d}", .{sequence});
        return .{ .apply = try AtomicMemoryTransaction.init(allocator, transaction_id, participants) };
    }

    fn inspectionCallbacks(self: *HandlerContext) TransactionInspectionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolveParticipant,
            .on_pending = onPending,
            .refresh = refresh,
            .inspect = inspect,
        };
    }

    fn transactionCallbacks(self: *HandlerContext) TransactionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolveParticipant,
            .on_pending = onPending,
            .refresh = refresh,
            .plan = planTransaction,
        };
    }
};

var rename_transaction_sequence = std.atomic.Value(u64).init(1);

fn parseStrictBool(obj: std.json.ObjectMap, key: []const u8, default_value: bool) mcp.tools.ToolError!bool {
    const value = obj.get(key) orelse return default_value;
    return switch (value) {
        .bool => |boolean| boolean,
        .string => |text| if (std.mem.eql(u8, text, "true"))
            true
        else if (std.mem.eql(u8, text, "false"))
            false
        else
            mcp.tools.ToolError.InvalidArguments,
        else => mcp.tools.ToolError.InvalidArguments,
    };
}

fn isProtectedISOOperator(name: []const u8, arity: ?usize) bool {
    if (arity) |known_arity| {
        const operator_arity = std.math.cast(i64, known_arity) orelse return false;
        return clause_utils.isISOOperator(name, operator_arity);
    }
    return clause_utils.isISOOperator(name, 0) or
        clause_utils.isISOOperator(name, 1) or
        clause_utils.isISOOperator(name, 2);
}

fn mapCoordinatorError(err: transaction.TransactionError) mcp.tools.ToolError {
    return switch (err) {
        error.OutOfMemory => mcp.tools.ToolError.OutOfMemory,
        else => mcp.tools.ToolError.ExecutionFailed,
    };
}

pub fn handler(_: ?*anyopaque, io: std.Io, allocator: std.mem.Allocator, args: ?std.json.Value) mcp.tools.ToolError!mcp.tools.ToolResult {
    const value = args orelse return mcp.tools.ToolError.InvalidArguments;
    const object = switch (value) {
        .object => |map| map,
        else => return mcp.tools.ToolError.InvalidArguments,
    };
    const old_value = object.get("old_functor") orelse return mcp.tools.ToolError.InvalidArguments;
    const old_functor = switch (old_value) {
        .string => |text| text,
        else => return mcp.tools.ToolError.InvalidArguments,
    };
    const new_value = object.get("new_functor") orelse return mcp.tools.ToolError.InvalidArguments;
    const new_functor = switch (new_value) {
        .string => |text| text,
        else => return mcp.tools.ToolError.InvalidArguments,
    };

    var arity: ?usize = null;
    if (object.get("arity")) |arity_value| {
        const integer = switch (arity_value) {
            .integer => |number| number,
            else => return mcp.tools.ToolError.InvalidArguments,
        };
        arity = std.math.cast(usize, integer) orelse return mcp.tools.ToolError.InvalidArguments;
    }
    const dry_run = try parseStrictBool(object, "dry_run", false);
    const propagate = try parseStrictBool(object, "propagate_cross_memory_refs", false);
    const memory = if (object.get("memory")) |memory_value| switch (memory_value) {
        .string => |text| if (text.len == 0) context.default_memory_name else text,
        else => return mcp.tools.ToolError.InvalidArguments,
    } else context.default_memory_name;

    if (isProtectedISOOperator(old_functor, arity)) {
        return mcp.tools.errorResult(allocator, "old_functor is an ISO standard operator and cannot be renamed") catch mcp.tools.ToolError.OutOfMemory;
    }
    if (isProtectedISOOperator(new_functor, arity)) {
        return mcp.tools.errorResult(allocator, "new_functor is an ISO standard operator and cannot be used as a rename target") catch mcp.tools.ToolError.OutOfMemory;
    }
    if (!validation.isValidAtomName(old_functor) or !validation.isValidAtomName(new_functor)) return mcp.tools.ToolError.InvalidArguments;
    if (std.mem.eql(u8, old_functor, new_functor)) {
        return mcp.tools.errorResult(allocator, "old_functor and new_functor are identical: self-rename is a no-op") catch mcp.tools.ToolError.OutOfMemory;
    }

    const engine = context.getEngine() orelse return mcp.tools.ToolError.ExecutionFailed;
    const registry = context.getMemoryRegistryAs(MemoryRegistry) orelse return mcp.tools.ToolError.ExecutionFailed;
    const manager = context.getPersistenceManagerAs(PersistenceManager) orelse return mcp.tools.ToolError.ExecutionFailed;
    const coordinator = context.getTransactionCoordinatorAs(TransactionCoordinator) orelse return mcp.tools.ToolError.ExecutionFailed;
    const observed_generation = context.getObservedCoordinatorGenerationAs(CoordinatorGeneration) orelse return mcp.tools.ToolError.ExecutionFailed;
    const kb_dir = context.getKbDir() orelse return mcp.tools.ToolError.ExecutionFailed;

    var callback_context = HandlerContext{
        .allocator = allocator,
        .io = io,
        .request = .{
            .old_functor = old_functor,
            .new_functor = new_functor,
            .arity = arity,
            .memory = memory,
            .dry_run = dry_run,
            .propagate = propagate,
        },
        .engine = engine,
        .manager = manager,
        .registry = registry,
        .kb_dir = kb_dir,
    };
    defer callback_context.deinit();

    if (dry_run) {
        _ = coordinator.inspect(observed_generation, callback_context.inspectionCallbacks()) catch |err| {
            if (err == error.RecoveryPending) {
                return callback_context.takeResult() orelse mcp.tools.ToolError.ExecutionFailed;
            }
            return mapCoordinatorError(err);
        };
    } else {
        const run_result = coordinator.run(observed_generation, callback_context.transactionCallbacks()) catch |err| {
            if (err == error.RecoveryPending) {
                return callback_context.takeResult() orelse mcp.tools.ToolError.ExecutionFailed;
            }
            return mapCoordinatorError(err);
        };
        if (callback_context.result) |result| {
            const expects_apply = !result.is_error and callback_context.plan != null and callback_context.plan.?.participants.len != 0;
            if (run_result.applied != expects_apply) return mcp.tools.ToolError.ExecutionFailed;
        } else if (run_result.applied) {
            return mcp.tools.ToolError.ExecutionFailed;
        }
    }
    return callback_context.takeResult() orelse mcp.tools.ToolError.ExecutionFailed;
}

pub fn tool(allocator: std.mem.Allocator) !mcp.tools.Tool {
    var schema = mcp.schema.InputSchemaBuilder.init(allocator);
    defer schema.deinit(allocator);
    _ = try schema.addString(allocator, "old_functor", "Predicate functor to rename", true);
    _ = try schema.addString(allocator, "new_functor", "New predicate functor name", true);
    _ = try schema.addInteger(allocator, "arity", "Predicate arity (optional, omit to match all arities)", false);
    _ = try schema.addString(allocator, "memory", "Target memory segment (optional, defaults to 'default')", false);
    _ = try schema.addBoolean(allocator, "dry_run", "Preview changes without mutation (optional, defaults to false)", false);
    _ = try schema.addBoolean(allocator, "propagate_cross_memory_refs", "Propagate rename to cross-memory references (optional, defaults to false)", false);
    const built = try schema.build(allocator);

    return .{
        .name = "rename_predicate",
        .description = "Rename a predicate functor throughout a memory segment, optionally previewing changes with dry-run",
        .inputSchema = .{
            .properties = built.object.get("properties"),
            .required = &.{ "old_functor", "new_functor" },
        },
        .annotations = .{
            .readOnlyHint = false,
            .destructiveHint = true,
            .idempotentHint = false,
        },
        .handler = handler,
    };
}

const TestRuntime = struct {
    tmp: std.testing.TmpDir,
    data_path: []u8,
    kb_path: []u8,
    manager: PersistenceManager,
    registry: MemoryRegistry,
    coordinator: *TransactionCoordinator,
    generation: CoordinatorGeneration = 0,

    fn init(engine: *Engine) !TestRuntime {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        try tmp.dir.createDir(std.testing.io, "data", .default_dir);
        try tmp.dir.createDir(std.testing.io, "kb", .default_dir);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kb/knowledge.pl", .data = "" });
        var data_buffer: [std.fs.max_path_bytes]u8 = undefined;
        var kb_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const data_len = try tmp.dir.realPathFile(std.testing.io, "data", &data_buffer);
        const kb_len = try tmp.dir.realPathFile(std.testing.io, "kb", &kb_buffer);
        const data_path = try std.testing.allocator.dupe(u8, data_buffer[0..data_len]);
        errdefer std.testing.allocator.free(data_path);
        const kb_path = try std.testing.allocator.dupe(u8, kb_buffer[0..kb_len]);
        errdefer std.testing.allocator.free(kb_path);
        var manager = try PersistenceManager.init(std.testing.allocator, data_path, kb_path, std.testing.io);
        errdefer manager.deinit();
        var registry = MemoryRegistry.init(std.testing.allocator);
        errdefer registry.deinit();
        try registry.mountShared("default", kb_path, .project, .rw, engine, std.testing.io);
        const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_path, std.testing.io);
        return .{
            .tmp = tmp,
            .data_path = data_path,
            .kb_path = kb_path,
            .manager = manager,
            .registry = registry,
            .coordinator = coordinator,
        };
    }

    fn install(self: *TestRuntime, engine: *Engine) void {
        context.setEngine(engine);
        context.setPersistenceManager(@ptrCast(&self.manager));
        context.setMemoryRegistry(@ptrCast(&self.registry));
        context.setTransactionCoordinator(@ptrCast(self.coordinator));
        context.setObservedCoordinatorGeneration(@ptrCast(&self.generation));
        context.setKbDir(self.kb_path);
    }

    fn mountMemory(self: *TestRuntime, name: []const u8, mode: MemoryMode) !void {
        try self.tmp.dir.createDir(std.testing.io, name, .default_dir);
        const knowledge_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/knowledge.pl", .{name});
        defer std.testing.allocator.free(knowledge_path);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = knowledge_path, .data = "" });
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path_len = try self.tmp.dir.realPathFile(std.testing.io, name, &path_buffer);
        try self.registry.mount(name, path_buffer[0..path_len], .project, mode, std.testing.io);
    }

    fn deinit(self: *TestRuntime) void {
        context.clearObservedCoordinatorGeneration();
        context.clearTransactionCoordinator();
        context.clearMemoryRegistry();
        context.clearPersistenceManager();
        context.clearEngine();
        context.clearKbDir();
        self.coordinator.deinit();
        self.registry.deinit();
        self.manager.deinit();
        std.testing.allocator.free(self.kb_path);
        std.testing.allocator.free(self.data_path);
        self.tmp.cleanup();
    }
};

const HandlerTestFixture = struct {
    arena: std.heap.ArenaAllocator,
    engine: *Engine,
    runtime: TestRuntime,

    fn init() !HandlerTestFixture {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const engine = try Engine.init(.{}, std.testing.io);
        errdefer engine.deinit();
        var runtime = try TestRuntime.init(engine);
        errdefer runtime.deinit();
        return .{ .arena = arena, .engine = engine, .runtime = runtime };
    }

    fn install(self: *HandlerTestFixture) void {
        self.runtime.install(self.engine);
    }

    fn allocator(self: *HandlerTestFixture) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn request(
        self: *HandlerTestFixture,
        old_functor: []const u8,
        new_functor: []const u8,
        arity: ?i64,
    ) !std.json.ObjectMap {
        const test_allocator = self.allocator();
        var object: std.json.ObjectMap = .{};
        try object.put(test_allocator, "old_functor", .{ .string = old_functor });
        try object.put(test_allocator, "new_functor", .{ .string = new_functor });
        if (arity) |value| try object.put(test_allocator, "arity", .{ .integer = value });
        return object;
    }

    fn deinit(self: *HandlerTestFixture) void {
        self.runtime.deinit();
        self.engine.deinit();
        self.arena.deinit();
    }
};

const CoordinatorErrorOrigin = enum {
    lock_failed,
    corrupt_record,
    recovery_failed,
    refresh_failed,
    planning_failed,
    participant_flush_failed,
};

const pending_seed_before = [_]JournalEntry{
    .{ .timestamp = 1, .op = .retractall, .clause = "rename_source(_)" },
    .{ .timestamp = 1, .op = .assert, .clause = "rename_source(item)." },
};

const pending_seed_after = [_]JournalEntry{
    .{ .timestamp = 2, .op = .retractall, .clause = "rename_source(_)" },
    .{ .timestamp = 2, .op = .assert, .clause = "rename_destination(item)." },
};

const PendingSeedContext = struct {
    memory: []const u8 = "default",

    fn resolveParticipant(_: *anyopaque, _: []const u8) ?TransactionRuntime {
        return null;
    }

    fn onPending(_: *anyopaque, _: *const PendingRecovery) error{OutOfMemory}!void {}

    fn refresh(_: *anyopaque) anyerror!void {}

    fn plan(raw: *anyopaque, allocator: std.mem.Allocator) anyerror!TransactionPlanResult {
        const self: *PendingSeedContext = @ptrCast(@alignCast(raw));
        const participants = [_]TransactionParticipant{.{
            .memory = self.memory,
            .before_image = &pending_seed_before,
            .after_image = &pending_seed_after,
        }};
        return .{ .apply = try AtomicMemoryTransaction.init(allocator, "retained-rename", &participants) };
    }

    fn callbacks(self: *PendingSeedContext) TransactionCallbacks {
        return .{
            .context = self,
            .resolve_participant = resolveParticipant,
            .on_pending = onPending,
            .refresh = refresh,
            .plan = plan,
        };
    }
};

const RecoveryRuntimeContext = struct {
    engine: *Engine,
    manager: *PersistenceManager,

    fn resolveParticipant(raw: *anyopaque, memory: []const u8) ?TransactionRuntime {
        const self: *RecoveryRuntimeContext = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, memory, "default")) return null;
        return .{ .memory = "default", .engine = self.engine, .manager = self.manager };
    }

    fn callbacks(self: *RecoveryRuntimeContext) RecoveryCallbacks {
        return .{ .context = self, .resolve_participant = resolveParticipant };
    }
};

const RollbackRecoveryContext = struct {
    default_engine: *Engine,
    default_manager: *PersistenceManager,
    observer_engine: *Engine,
    observer_manager: *PersistenceManager,

    fn resolveParticipant(raw: *anyopaque, memory: []const u8) ?TransactionRuntime {
        const self: *RollbackRecoveryContext = @ptrCast(@alignCast(raw));
        if (context.isDefaultMemory(memory)) {
            return .{
                .memory = context.default_memory_name,
                .engine = self.default_engine,
                .manager = self.default_manager,
            };
        }
        if (std.mem.eql(u8, memory, "observer")) {
            return .{
                .memory = "observer",
                .engine = self.observer_engine,
                .manager = self.observer_manager,
            };
        }
        return null;
    }

    fn callbacks(self: *RollbackRecoveryContext) RecoveryCallbacks {
        return .{ .context = self, .resolve_participant = resolveParticipant };
    }
};

const HandlerRollbackBoundary = enum {
    before_first_flush,
    after_participant_flush,
    before_commit_sync,
    during_compensation,
};

fn readOptionalTestFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    allocator: std.mem.Allocator,
) !?[]u8 {
    return dir.readFileAlloc(std.testing.io, sub_path, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn expectOptionalTestFileUnchanged(
    dir: std.Io.Dir,
    sub_path: []const u8,
    before: ?[]const u8,
) !void {
    const after = try readOptionalTestFile(dir, sub_path, std.testing.allocator);
    defer if (after) |bytes| std.testing.allocator.free(bytes);
    if (before) |expected| {
        try std.testing.expect(after != null);
        try std.testing.expectEqualSlices(u8, expected, after.?);
    } else {
        try std.testing.expect(after == null);
    }
}

fn expectRenamePredicateCount(engine: *Engine, goal: []const u8, expected: usize) !void {
    var result = try engine.query(goal);
    defer result.deinit();
    try std.testing.expectEqual(expected, result.solutions.len);
}

fn expectSingleErrorText(result: mcp.tools.ToolResult, expected: []const u8) !void {
    try std.testing.expect(result.is_error);
    try std.testing.expectEqual(@as(usize, 1), result.content.len);
    try std.testing.expectEqualStrings(expected, result.content[0].text.text);
}

fn parseRenameResponse(
    allocator: std.mem.Allocator,
    result: mcp.tools.ToolResult,
) !std.json.Parsed(std.json.Value) {
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqual(@as(usize, 1), result.content.len);
    return std.json.parseFromSlice(std.json.Value, allocator, result.content[0].text.text, .{});
}

fn exerciseCoordinatorErrorMapping(origin: CoordinatorErrorOrigin, dry_run: bool) !void {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "data", .default_dir);
    try tmp.dir.createDir(std.testing.io, "kb", .default_dir);
    if (origin == .planning_failed) {
        try tmp.dir.createDir(std.testing.io, "planning_memory", .default_dir);
        try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "planning_memory/knowledge.pl",
            .data = "",
        });
    }

    var data_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var kb_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var planning_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_path_len = try tmp.dir.realPathFile(std.testing.io, "data", &data_path_buffer);
    const data_path = data_path_buffer[0..data_path_len];
    const kb_path_len = try tmp.dir.realPathFile(std.testing.io, "kb", &kb_path_buffer);
    const kb_path = kb_path_buffer[0..kb_path_len];
    const planning_path = if (origin == .planning_failed) blk: {
        const len = try tmp.dir.realPathFile(std.testing.io, "planning_memory", &planning_path_buffer);
        break :blk planning_path_buffer[0..len];
    } else null;

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    try engine.assertFact("rename_source(item).");

    var manager = try PersistenceManager.init(std.testing.allocator, data_path, kb_path, std.testing.io);
    defer manager.deinit();

    var alternate_engine: ?*Engine = null;
    defer if (alternate_engine) |mounted| mounted.deinit();
    if (origin == .refresh_failed) alternate_engine = try Engine.init(.{}, std.testing.io);

    var registry = MemoryRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.mountShared(
        "default",
        kb_path,
        .project,
        .rw,
        alternate_engine orelse engine,
        std.testing.io,
    );
    if (planning_path) |path| {
        try registry.mount("planning_memory", path, .project, .rw, std.testing.io);
        registry.getMounted("planning_memory").?.engine.simulateHandleFailure();

        const planning_entry = registry.getMounted("planning_memory").?;
        const memories = [_]context.ResolvedMemory{
            .{ .memory_name = "default", .pm = &manager, .engine = engine },
            .{ .memory_name = planning_entry.name, .pm = &planning_entry.pm, .engine = planning_entry.engine },
        };
        try std.testing.expectError(
            error.QueryFailed,
            predicate_inventory.collectPredicateInventory(
                std.testing.allocator,
                &memories,
                "rename_source",
                1,
            ),
        );
    }

    const coordinator = try TransactionCoordinator.init(std.testing.allocator, data_path, std.testing.io);
    defer coordinator.deinit();
    var observed_generation: CoordinatorGeneration = if (origin == .refresh_failed) 17 else 0;
    const observed_before = observed_generation;

    context.clearEngine();
    context.clearPersistenceManager();
    context.clearMemoryRegistry();
    context.clearTransactionCoordinator();
    context.clearObservedCoordinatorGeneration();
    context.clearKbDir();
    context.setEngine(engine);
    context.setPersistenceManager(@ptrCast(&manager));
    context.setMemoryRegistry(@ptrCast(&registry));
    context.setTransactionCoordinator(@ptrCast(coordinator));
    context.setObservedCoordinatorGeneration(@ptrCast(&observed_generation));
    context.setKbDir(kb_path);
    defer {
        context.clearObservedCoordinatorGeneration();
        context.clearTransactionCoordinator();
        context.clearMemoryRegistry();
        context.clearPersistenceManager();
        context.clearEngine();
        context.clearKbDir();
    }

    switch (origin) {
        .lock_failed => coordinator.faults.fail_lock = true,
        .corrupt_record => try tmp.dir.writeFile(std.testing.io, .{
            .sub_path = "data/memory-transaction.json",
            .data = "{not-json",
        }),
        .recovery_failed => {
            var seed_context = PendingSeedContext{};
            var seed_generation: CoordinatorGeneration = 0;
            try std.testing.expectError(
                error.RecoveryPending,
                coordinator.run(&seed_generation, seed_context.callbacks()),
            );
            try tmp.dir.deleteFile(std.testing.io, "data/journal.wal");
            try tmp.dir.createDir(std.testing.io, "data/journal.wal", .default_dir);
        },
        .refresh_failed => {},
        .planning_failed => {},
        .participant_flush_failed => coordinator.faults.fail_flush_at = 0,
    }

    const record_before = try readOptionalTestFile(tmp.dir, "data/memory-transaction.json", std.testing.allocator);
    defer if (record_before) |bytes| std.testing.allocator.free(bytes);
    const generation_before = try readOptionalTestFile(tmp.dir, "data/memory-transaction.generation", std.testing.allocator);
    defer if (generation_before) |bytes| std.testing.allocator.free(bytes);
    const wal_before = if (origin == .recovery_failed)
        null
    else
        try readOptionalTestFile(tmp.dir, "data/journal.wal", std.testing.allocator);
    defer if (wal_before) |bytes| std.testing.allocator.free(bytes);
    const planning_wal_before = if (origin == .planning_failed)
        try readOptionalTestFile(tmp.dir, "planning_memory/journal.wal", std.testing.allocator)
    else
        null;
    defer if (planning_wal_before) |bytes| std.testing.allocator.free(bytes);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "rename_source" });
    try object.put(allocator, "new_functor", .{ .string = "rename_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "dry_run", .{ .bool = dry_run });

    try std.testing.expectError(
        mcp.tools.ToolError.ExecutionFailed,
        handler(null, std.testing.io, allocator, .{ .object = object }),
    );

    try expectRenamePredicateCount(engine, "rename_source(item).", 1);
    try expectRenamePredicateCount(engine, "rename_destination(item).", 0);
    try std.testing.expectEqual(observed_before, observed_generation);
    if (origin == .participant_flush_failed) {
        const aborted_record = try readOptionalTestFile(
            tmp.dir,
            "data/memory-transaction.json",
            std.testing.allocator,
        );
        defer if (aborted_record) |bytes| std.testing.allocator.free(bytes);
        try std.testing.expect(aborted_record != null);
        try std.testing.expect(std.mem.indexOf(u8, aborted_record.?, "\"state\":\"aborted\"") != null);
    } else {
        try expectOptionalTestFileUnchanged(tmp.dir, "data/memory-transaction.json", record_before);
    }
    try expectOptionalTestFileUnchanged(tmp.dir, "data/memory-transaction.generation", generation_before);

    if (origin == .recovery_failed) {
        const wal_stat = try tmp.dir.statFile(std.testing.io, "data/journal.wal", .{});
        try std.testing.expectEqual(std.Io.File.Kind.directory, wal_stat.kind);
        try tmp.dir.deleteDir(std.testing.io, "data/journal.wal");
        (try tmp.dir.createFile(std.testing.io, "data/journal.wal", .{})).close(std.testing.io);

        var recovery_context = RecoveryRuntimeContext{ .engine = engine, .manager = &manager };
        var recovered = try coordinator.recoverPending(recovery_context.callbacks());
        defer recovered.deinit(std.testing.allocator);
        switch (recovered) {
            .complete => |generation| try std.testing.expectEqual(@as(CoordinatorGeneration, 0), generation),
            .pending_unavailable => return error.UnexpectedPendingRecovery,
        }
        try expectRenamePredicateCount(engine, "rename_source(item).", 1);
        try expectRenamePredicateCount(engine, "rename_destination(item).", 0);
    } else if (origin == .participant_flush_failed) {
        const restarted_engine = try Engine.init(.{}, std.testing.io);
        defer restarted_engine.deinit();
        var restarted_manager = try PersistenceManager.init(
            std.testing.allocator,
            data_path,
            kb_path,
            std.testing.io,
        );
        defer restarted_manager.deinit();
        try restarted_manager.restore(restarted_engine);
        try expectRenamePredicateCount(restarted_engine, "rename_source(item).", 1);
        try expectRenamePredicateCount(restarted_engine, "rename_destination(item).", 0);
    } else {
        try expectOptionalTestFileUnchanged(tmp.dir, "data/journal.wal", wal_before);
    }
    if (origin == .planning_failed) {
        try expectOptionalTestFileUnchanged(
            tmp.dir,
            "planning_memory/journal.wal",
            planning_wal_before,
        );
    }
}

test "rename predicate maps CorruptRecord to ExecutionFailed" {
    inline for (.{ false, true }) |dry_run| {
        try exerciseCoordinatorErrorMapping(.corrupt_record, dry_run);
    }
}

test "rename predicate maps coordinator lock failure to ExecutionFailed" {
    inline for (.{ false, true }) |dry_run| {
        try exerciseCoordinatorErrorMapping(.lock_failed, dry_run);
    }
}

test "rename predicate maps RecoveryFailed to ExecutionFailed" {
    inline for (.{ false, true }) |dry_run| {
        try exerciseCoordinatorErrorMapping(.recovery_failed, dry_run);
    }
}

test "rename predicate maps RefreshFailed to ExecutionFailed" {
    inline for (.{ false, true }) |dry_run| {
        try exerciseCoordinatorErrorMapping(.refresh_failed, dry_run);
    }
}

test "rename predicate maps PlanningFailed to ExecutionFailed" {
    inline for (.{ false, true }) |dry_run| {
        try exerciseCoordinatorErrorMapping(.planning_failed, dry_run);
    }
}

test "rename predicate reports pending recovery through preview and apply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);
    try engine.assertFact("pending_source(item).");

    var seed = PendingSeedContext{ .memory = "offline_memory" };
    var seed_generation: CoordinatorGeneration = 0;
    try std.testing.expectError(
        error.RecoveryPending,
        runtime.coordinator.run(&seed_generation, seed.callbacks()),
    );
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), seed_generation);

    const record_before = try runtime.tmp.dir.readFileAlloc(
        std.testing.io,
        "data/memory-transaction.json",
        allocator,
        .unlimited,
    );
    inline for (.{ true, false }) |dry_run| {
        var object: std.json.ObjectMap = .{};
        try object.put(allocator, "old_functor", .{ .string = "pending_source" });
        try object.put(allocator, "new_functor", .{ .string = "pending_destination" });
        try object.put(allocator, "arity", .{ .integer = 1 });
        try object.put(allocator, "dry_run", .{ .bool = dry_run });

        const result = try handler(null, std.testing.io, allocator, .{ .object = object });
        try expectSingleErrorText(
            result,
            "Atomic rename recovery pending: memory=offline_memory; state=prepared",
        );
        try std.testing.expect(result.structuredContent == null);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), runtime.generation);
        try expectRenamePredicateCount(engine, "pending_source(item).", 1);
        try expectRenamePredicateCount(engine, "pending_destination(item).", 0);

        const record_after = try runtime.tmp.dir.readFileAlloc(
            std.testing.io,
            "data/memory-transaction.json",
            allocator,
            .unlimited,
        );
        try std.testing.expectEqualSlices(u8, record_before, record_after);
    }
}

fn exerciseHandlerRollbackBoundary(boundary: HandlerRollbackBoundary) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    try runtime.mountMemory("observer", .rw);
    runtime.install(engine);
    const observer = runtime.registry.getMounted("observer").?;

    try engine.assertFact("rollback_source(item).");
    try engine.assertFact("tms_justification(rollback_source(item), rollback_assumption).");
    try observer.engine.assertFact("observed(X) :- default:rollback_source(X).");
    const default_seed = [_]JournalEntry{
        .{ .timestamp = 1, .op = .assert, .clause = "rollback_source(item)." },
        .{ .timestamp = 1, .op = .assert, .clause = "tms_justification(rollback_source(item), rollback_assumption)." },
    };
    try runtime.manager.journalMutations(&default_seed);
    const observer_seed = [_]JournalEntry{.{
        .timestamp = 1,
        .op = .assert,
        .clause = "observed(X) :- default:rollback_source(X).",
    }};
    try observer.pm.journalMutations(&observer_seed);

    switch (boundary) {
        .before_first_flush => runtime.coordinator.faults.fail_flush_at = 0,
        .after_participant_flush => runtime.coordinator.faults.fail_flush_at = 1,
        .before_commit_sync => runtime.coordinator.faults.fail_commit = true,
        .during_compensation => {
            runtime.coordinator.faults.fail_commit = true;
            runtime.coordinator.faults.fail_compensation_after = 1;
        },
    }

    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "rollback_source" });
    try object.put(allocator, "new_functor", .{ .string = "rollback_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "propagate_cross_memory_refs", .{ .bool = true });
    try std.testing.expectError(
        mcp.tools.ToolError.ExecutionFailed,
        handler(null, std.testing.io, allocator, .{ .object = object }),
    );

    if (boundary == .during_compensation) {
        runtime.coordinator.faults.fail_commit = false;
        runtime.coordinator.faults.fail_compensation_after = null;
        var recovery_context = RollbackRecoveryContext{
            .default_engine = engine,
            .default_manager = &runtime.manager,
            .observer_engine = observer.engine,
            .observer_manager = &observer.pm,
        };
        var recovered = try runtime.coordinator.recoverPending(recovery_context.callbacks());
        defer recovered.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), recovered.complete);
    }

    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), runtime.generation);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), try runtime.coordinator.currentGeneration());
    try expectRenamePredicateCount(engine, "rollback_source(item).", 1);
    try expectRenamePredicateCount(engine, "rollback_destination(item).", 0);
    try expectRenamePredicateCount(
        engine,
        "tms_justification(rollback_source(item), rollback_assumption).",
        1,
    );
    try expectRenamePredicateCount(
        engine,
        "tms_justification(rollback_destination(item), rollback_assumption).",
        0,
    );
    try expectRenamePredicateCount(
        observer.engine,
        "clause(observed(X), default:rollback_source(X)).",
        1,
    );

    const restarted_default = try Engine.init(.{}, std.testing.io);
    defer restarted_default.deinit();
    var reopened_default = try PersistenceManager.init(
        std.testing.allocator,
        runtime.data_path,
        runtime.kb_path,
        std.testing.io,
    );
    defer reopened_default.deinit();
    try reopened_default.restore(restarted_default);
    try expectRenamePredicateCount(restarted_default, "rollback_source(item).", 1);
    try expectRenamePredicateCount(restarted_default, "rollback_destination(item).", 0);
    try expectRenamePredicateCount(
        restarted_default,
        "tms_justification(rollback_source(item), rollback_assumption).",
        1,
    );

    const restarted_observer = try Engine.init(.{}, std.testing.io);
    defer restarted_observer.deinit();
    var reopened_observer = try PersistenceManager.init(
        std.testing.allocator,
        observer.pm.dir_path,
        observer.pm.snapshot_dir_path,
        std.testing.io,
    );
    defer reopened_observer.deinit();
    try reopened_observer.restore(restarted_observer);
    try expectRenamePredicateCount(
        restarted_observer,
        "clause(observed(X), default:rollback_source(X)).",
        1,
    );
    try expectRenamePredicateCount(
        restarted_observer,
        "clause(observed(X), default:rollback_destination(X)).",
        0,
    );
}

test "rename predicate rolls back after persistence failure" {
    inline for (.{
        HandlerRollbackBoundary.before_first_flush,
        HandlerRollbackBoundary.after_participant_flush,
        HandlerRollbackBoundary.before_commit_sync,
        HandlerRollbackBoundary.during_compensation,
    }) |boundary| {
        try exerciseHandlerRollbackBoundary(boundary);
    }
}

test "handler returns InvalidArguments when args are null" {
    const result = handler(null, std.testing.io, std.testing.allocator, null);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns InvalidArguments when old_functor key is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "new_functor", .{ .string = "bar" });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns InvalidArguments when new_functor key is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns InvalidArguments when old_functor is invalid atom name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "Invalid" });
    try obj.put(allocator, "new_functor", .{ .string = "bar" });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns InvalidArguments when new_functor is invalid atom name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    try obj.put(allocator, "new_functor", .{ .string = "Invalid" });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "handler returns InvalidArguments when arity is negative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    try obj.put(allocator, "new_functor", .{ .string = "bar" });
    try obj.put(allocator, "arity", .{ .integer = -1 });
    const args = std.json.Value{ .object = obj };

    const result = handler(null, std.testing.io, allocator, args);
    try std.testing.expectError(mcp.tools.ToolError.InvalidArguments, result);
}

test "rename predicate rejects invalid arguments without mutation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);
    try engine.assertFact("validation_source(keep).");

    try std.testing.expectError(
        mcp.tools.ToolError.InvalidArguments,
        handler(null, std.testing.io, allocator, .{ .null = {} }),
    );
    try std.testing.expectError(
        mcp.tools.ToolError.InvalidArguments,
        handler(null, std.testing.io, allocator, .{ .string = "not-an-object" }),
    );

    const InvalidCase = struct {
        key: []const u8,
        value: std.json.Value,
    };
    const cases = [_]InvalidCase{
        .{ .key = "old_functor", .value = .null },
        .{ .key = "old_functor", .value = .{ .integer = 1 } },
        .{ .key = "new_functor", .value = .null },
        .{ .key = "new_functor", .value = .{ .integer = 1 } },
        .{ .key = "old_functor", .value = .{ .string = "" } },
        .{ .key = "new_functor", .value = .{ .string = "" } },
        .{ .key = "arity", .value = .{ .string = "1" } },
        .{ .key = "arity", .value = .{ .float = 1.5 } },
        .{ .key = "dry_run", .value = .{ .integer = 1 } },
        .{ .key = "dry_run", .value = .{ .string = " true " } },
        .{ .key = "dry_run", .value = .{ .string = "TRUE" } },
        .{ .key = "propagate_cross_memory_refs", .value = .{ .integer = 0 } },
        .{ .key = "propagate_cross_memory_refs", .value = .{ .string = "yes" } },
    };
    for (cases) |case| {
        var object: std.json.ObjectMap = .{};
        try object.put(allocator, "old_functor", .{ .string = "validation_source" });
        try object.put(allocator, "new_functor", .{ .string = "validation_destination" });
        try object.put(allocator, case.key, case.value);
        try std.testing.expectError(
            mcp.tools.ToolError.InvalidArguments,
            handler(null, std.testing.io, allocator, .{ .object = object }),
        );
        try expectRenamePredicateCount(engine, "validation_source(keep).", 1);
        try expectRenamePredicateCount(engine, "validation_destination(keep).", 0);
    }
}

test "rename predicate rejects unavailable runtime resources without mutation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);
    try engine.assertFact("resource_source(item).");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "resource_source" });
    try obj.put(allocator, "new_functor", .{ .string = "resource_destination" });
    try obj.put(allocator, "arity", .{ .integer = 1 });
    const args = std.json.Value{ .object = obj };

    const MissingResource = enum {
        engine,
        registry,
        persistence_manager,
        transaction_coordinator,
        observed_generation,
    };
    const missing_resources = [_]MissingResource{
        .engine,
        .registry,
        .persistence_manager,
        .transaction_coordinator,
        .observed_generation,
    };
    for (missing_resources) |missing| {
        runtime.install(engine);
        switch (missing) {
            .engine => context.clearEngine(),
            .registry => context.clearMemoryRegistry(),
            .persistence_manager => context.clearPersistenceManager(),
            .transaction_coordinator => context.clearTransactionCoordinator(),
            .observed_generation => context.clearObservedCoordinatorGeneration(),
        }
        try std.testing.expectError(
            mcp.tools.ToolError.ExecutionFailed,
            handler(null, std.testing.io, allocator, args),
        );
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), runtime.generation);
        try expectRenamePredicateCount(engine, "resource_source(item).", 1);
        try expectRenamePredicateCount(engine, "resource_destination(item).", 0);
        const record = try readOptionalTestFile(
            runtime.tmp.dir,
            "data/memory-transaction.json",
            std.testing.allocator,
        );
        defer if (record) |bytes| std.testing.allocator.free(bytes);
        try std.testing.expect(record == null);
    }
    runtime.install(engine);
}

test "rename predicate rejects protected builtins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "=" });
    try obj.put(allocator, "new_functor", .{ .string = "bar" });
    try obj.put(allocator, "arity", .{ .integer = 2 });
    const args = std.json.Value{ .object = obj };

    const old_result = try handler(null, std.testing.io, allocator, args);
    try expectSingleErrorText(old_result, "old_functor is an ISO standard operator and cannot be renamed");

    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    try obj.put(allocator, "new_functor", .{ .string = "=" });
    const new_result = try handler(null, std.testing.io, allocator, .{ .object = obj });
    try expectSingleErrorText(new_result, "new_functor is an ISO standard operator and cannot be used as a rename target");

    var omitted_arity: std.json.ObjectMap = .{};
    try omitted_arity.put(allocator, "old_functor", .{ .string = "foo" });
    try omitted_arity.put(allocator, "new_functor", .{ .string = "=" });
    context.clearTransactionCoordinator();
    context.clearObservedCoordinatorGeneration();
    const omitted_arity_result = try handler(
        null,
        std.testing.io,
        allocator,
        .{ .object = omitted_arity },
    );
    try expectSingleErrorText(
        omitted_arity_result,
        "new_functor is an ISO standard operator and cannot be used as a rename target",
    );
}

test "handler returns error when old_functor equals new_functor with same arity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    try obj.put(allocator, "new_functor", .{ .string = "foo" });
    try obj.put(allocator, "arity", .{ .integer = 1 });
    const args = std.json.Value{ .object = obj };

    context.clearTransactionCoordinator();
    context.clearObservedCoordinatorGeneration();
    const result = try handler(null, std.testing.io, allocator, args);
    try expectSingleErrorText(result, "old_functor and new_functor are identical: self-rename is a no-op");
}

test "rename predicate rejects an existing destination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);

    try engine.assertFact("foo(1).");
    try engine.assertFact("bar(1).");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    try obj.put(allocator, "new_functor", .{ .string = "bar" });
    try obj.put(allocator, "arity", .{ .integer = 1 });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try expectSingleErrorText(result, "new_functor already has clauses in target memory: rename would cause collision");
    try expectRenamePredicateCount(engine, "foo(1).", 1);
    try expectRenamePredicateCount(engine, "bar(1).", 1);
}

test "rename predicate requires arity for ambiguous functors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);

    try engine.assertFact("foo(1).");
    try engine.assertFact("foo(2, 3).");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    try obj.put(allocator, "new_functor", .{ .string = "bar" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try expectSingleErrorText(
        result,
        "old_functor exists at multiple arities: [1, 2]; specify arity explicitly",
    );
    try expectRenamePredicateCount(engine, "foo(1).", 1);
    try expectRenamePredicateCount(engine, "foo(2, 3).", 1);
}

test "rename predicate rejects an unmounted target without mutation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);

    try engine.assertFact("foo(1).");
    const record_before = try readOptionalTestFile(
        runtime.tmp.dir,
        "data/memory-transaction.json",
        allocator,
    );
    const wal_before = try readOptionalTestFile(runtime.tmp.dir, "data/journal.wal", allocator);
    const generation_before = try readOptionalTestFile(
        runtime.tmp.dir,
        "data/memory-transaction.generation",
        allocator,
    );

    inline for (.{ true, false }) |dry_run| {
        var object: std.json.ObjectMap = .{};
        try object.put(allocator, "old_functor", .{ .string = "foo" });
        try object.put(allocator, "new_functor", .{ .string = "bar" });
        try object.put(allocator, "memory", .{ .string = "offline_memory" });
        try object.put(allocator, "dry_run", .{ .bool = dry_run });
        const result = try handler(null, std.testing.io, allocator, .{ .object = object });
        try expectSingleErrorText(result, "Memory not mounted: offline_memory");
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), runtime.generation);
        try expectRenamePredicateCount(engine, "foo(1).", 1);
        try expectRenamePredicateCount(engine, "bar(1).", 0);
        try expectOptionalTestFileUnchanged(
            runtime.tmp.dir,
            "data/memory-transaction.json",
            record_before,
        );
        try expectOptionalTestFileUnchanged(runtime.tmp.dir, "data/journal.wal", wal_before);
        try expectOptionalTestFileUnchanged(
            runtime.tmp.dir,
            "data/memory-transaction.generation",
            generation_before,
        );
    }
}

test "rename predicate missing source is a deterministic preview and apply no-op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);

    const record_before = try readOptionalTestFile(
        runtime.tmp.dir,
        "data/memory-transaction.json",
        allocator,
    );
    const wal_before = try readOptionalTestFile(runtime.tmp.dir, "data/journal.wal", allocator);
    inline for (.{ true, false }) |dry_run| {
        var object: std.json.ObjectMap = .{};
        try object.put(allocator, "old_functor", .{ .string = "foo" });
        try object.put(allocator, "new_functor", .{ .string = "bar" });
        try object.put(allocator, "dry_run", .{ .bool = dry_run });
        const result = try handler(null, std.testing.io, allocator, .{ .object = object });
        var parsed = try parseRenameResponse(allocator, result);
        defer parsed.deinit();
        const response = parsed.value.object;
        try std.testing.expect(response.get("arity").? == .null);
        try std.testing.expectEqual(@as(usize, 0), response.get("diff").?.array.items.len);
        try std.testing.expectEqual(@as(i64, 0), response.get("renamed_facts").?.integer);
        try std.testing.expectEqual(@as(i64, 0), response.get("renamed_rule_heads").?.integer);
        try std.testing.expectEqual(@as(i64, 0), response.get("rewritten_rule_bodies_count").?.integer);
        try std.testing.expectEqual(@as(CoordinatorGeneration, 0), runtime.generation);
        try expectOptionalTestFileUnchanged(
            runtime.tmp.dir,
            "data/memory-transaction.json",
            record_before,
        );
        try expectOptionalTestFileUnchanged(runtime.tmp.dir, "data/journal.wal", wal_before);
    }
}

test "rename predicate atomically preserves facts rules and assumptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);

    try engine.assertFact("foo(1).");
    try engine.assertFact("foo(2).");
    try engine.assertFact("foo(X) :- source(X).");
    try engine.assertFact("source(1).");
    try engine.assertFact("dependent(X) :- foo(X).");
    try engine.assertFact("tms_justification(foo(1), baseline).");

    var obj: std.json.ObjectMap = .{};
    try obj.put(allocator, "old_functor", .{ .string = "foo" });
    try obj.put(allocator, "new_functor", .{ .string = "bar" });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    var parsed = try parseRenameResponse(allocator, result);
    defer parsed.deinit();
    const response = parsed.value.object;
    const canonical_fields = [_][]const u8{
        "old_functor",
        "new_functor",
        "memory",
        "arity",
        "dry_run",
        "renamed_facts",
        "renamed_rule_heads",
        "rewritten_rule_bodies_count",
        "preserved_assumption_names",
        "diff",
        "cross_memory_impact",
        "warnings",
    };
    for (canonical_fields) |field| try std.testing.expect(response.contains(field));
    try std.testing.expect(response.get("old_functor").? == .string);
    try std.testing.expect(response.get("new_functor").? == .string);
    try std.testing.expect(response.get("memory").? == .string);
    try std.testing.expect(response.get("arity").? == .integer);
    try std.testing.expect(response.get("dry_run").? == .bool);
    try std.testing.expect(response.get("renamed_facts").? == .integer);
    try std.testing.expect(response.get("renamed_rule_heads").? == .integer);
    try std.testing.expect(response.get("rewritten_rule_bodies_count").? == .integer);
    try std.testing.expect(response.get("preserved_assumption_names").? == .array);
    try std.testing.expect(response.get("diff").? == .array);
    try std.testing.expect(response.get("cross_memory_impact").? == .object);
    try std.testing.expect(response.get("warnings").? == .array);
    try std.testing.expectEqualStrings("default", response.get("memory").?.string);
    try std.testing.expectEqual(false, response.get("dry_run").?.bool);
    try expectRenamePredicateCount(engine, "foo(1).", 0);
    // Both the renamed fact and renamed rule head prove bar(1).
    try expectRenamePredicateCount(engine, "bar(1).", 2);
    try expectRenamePredicateCount(engine, "tms_justification(bar(1), baseline).", 1);
}

test "handler renames multiple facts and returns correct renamed_facts count" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");
    try engine.assertFact("foo(2).");
    try engine.assertFact("foo(3).");

    const obj = try fixture.request("foo", "bar", 1);
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
}

test "handler mutations persist in KB after execution" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");

    const obj = try fixture.request("foo", "bar", 1);
    const args = std.json.Value{ .object = obj };

    _ = try handler(null, std.testing.io, allocator, args);

    var qr = try engine.query("bar(1).");
    defer qr.deinit();
    try std.testing.expectEqual(@as(usize, 1), qr.solutions.len);
}

test "rename predicate previews changes without mutation" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");

    var obj = try fixture.request("foo", "bar", 1);
    try obj.put(allocator, "dry_run", .{ .bool = true });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    var parsed = try parseRenameResponse(allocator, result);
    defer parsed.deinit();
    try std.testing.expectEqual(true, parsed.value.object.get("dry_run").?.bool);
    try std.testing.expect(parsed.value.object.contains("diff"));
    try std.testing.expect(parsed.value.object.contains("cross_memory_impact"));

    var qr = try engine.query("foo(1).");
    defer qr.deinit();
    try std.testing.expectEqual(@as(usize, 1), qr.solutions.len);
}

test "handler dry_run response has same fields as real run" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");

    var obj = try fixture.request("foo", "bar", 1);
    try obj.put(allocator, "dry_run", .{ .bool = true });
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    try std.testing.expect(result.content.len > 0);
}

test "handler rewrite rule bodies matching old_functor" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("bar(x) :- foo(x).");

    const obj = try fixture.request("foo", "baz", 1);
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
}

test "handler rewrite TMS justifications referencing old_functor" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");
    try engine.assertFact("tms_justification(foo(1), baseline).");

    const obj = try fixture.request("foo", "bar", 1);
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
}

test "handler preserves TMS assumption identifiers during rewrite" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");
    try engine.assertFact("tms_justification(foo(1), baseline).");

    const obj = try fixture.request("foo", "bar", 1);
    const args = std.json.Value{ .object = obj };

    _ = try handler(null, std.testing.io, allocator, args);

    var qr = try engine.query("tms_justification(bar(1), baseline).");
    defer qr.deinit();
    try std.testing.expectEqual(@as(usize, 1), qr.solutions.len);
}

test "handler response includes preserved_assumptions field" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");

    const obj = try fixture.request("foo", "bar", null);
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    try std.testing.expect(result.content.len > 0);
    const text = result.content[0].text.text;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.contains("preserved_assumptions"));
}

test "handler response includes cross_memory_impact field with empty rewritten" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");

    const obj = try fixture.request("foo", "bar", null);
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    try std.testing.expect(result.content.len > 0);
    const text = result.content[0].text.text;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.contains("cross_memory_impact"));
}

test "handler response includes warnings field" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    fixture.install();
    const allocator = fixture.allocator();
    const engine = fixture.engine;

    try engine.assertFact("foo(1).");

    const obj = try fixture.request("foo", "bar", null);
    const args = std.json.Value{ .object = obj };

    const result = try handler(null, std.testing.io, allocator, args);
    try std.testing.expect(!result.is_error);
    try std.testing.expect(result.content.len > 0);
    const text = result.content[0].text.text;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.contains("warnings"));
}

test "rename predicate reports read-only target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    try runtime.mountMemory("readonly_target", .ro);
    runtime.install(engine);
    const target = runtime.registry.getMounted("readonly_target").?;
    try target.engine.assertFact("readonly_source(item).");

    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "readonly_source" });
    try object.put(allocator, "new_functor", .{ .string = "readonly_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "memory", .{ .string = "readonly_target" });
    try object.put(allocator, "dry_run", .{ .bool = true });

    const preview = try handler(null, std.testing.io, allocator, .{ .object = object });
    var parsed = try parseRenameResponse(allocator, preview);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("diff").?.array.items.len > 0);
    try expectRenamePredicateCount(target.engine, "readonly_source(item).", 1);
    try expectRenamePredicateCount(target.engine, "readonly_destination(item).", 0);

    try object.put(allocator, "dry_run", .{ .bool = false });
    const applied = try handler(null, std.testing.io, allocator, .{ .object = object });
    try expectSingleErrorText(applied, "Memory is read-only");
    try expectRenamePredicateCount(target.engine, "readonly_source(item).", 1);
    try expectRenamePredicateCount(target.engine, "readonly_destination(item).", 0);
}

test "rename predicate propagates writable cross-memory references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    try runtime.mountMemory("writer", .rw);
    runtime.install(engine);
    const writer = runtime.registry.getMounted("writer").?;
    try engine.assertFact("cross_source(item).");
    try writer.engine.assertFact("observed(X) :- default:cross_source(X).");

    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "cross_source" });
    try object.put(allocator, "new_functor", .{ .string = "cross_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "propagate_cross_memory_refs", .{ .bool = true });
    const result = try handler(null, std.testing.io, allocator, .{ .object = object });
    var parsed = try parseRenameResponse(allocator, result);
    defer parsed.deinit();
    const rewritten = parsed.value.object.get("cross_memory_impact").?.object.get("rewritten").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rewritten.len);
    try std.testing.expectEqualStrings("writer", rewritten[0].object.get("memory").?.string);
    try std.testing.expectEqual(@as(i64, 1), rewritten[0].object.get("reference_count").?.integer);
    try std.testing.expectEqual(@as(i64, 1), rewritten[0].object.get("rewritten_rule_count").?.integer);

    const memories = [_]context.ResolvedMemory{
        .{ .memory_name = "default", .pm = &runtime.manager, .engine = engine },
        .{ .memory_name = writer.name, .pm = &writer.pm, .engine = writer.engine },
    };
    var inventory = try predicate_inventory.collectPredicateInventory(
        allocator,
        &memories,
        "cross_destination",
        1,
    );
    defer inventory.deinit(allocator);
    var found = false;
    for (inventory.occurrences) |occurrence| {
        if (occurrence.kind == .qualified_reference and
            std.mem.eql(u8, occurrence.owner_memory, "writer") and
            std.mem.eql(u8, occurrence.identity.memory, "default")) found = true;
    }
    try std.testing.expect(found);
}

test "rename predicate reports untouched read-only references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    try runtime.mountMemory("archive", .ro);
    runtime.install(engine);
    const archive = runtime.registry.getMounted("archive").?;
    try engine.assertFact("archived_source(item).");
    try archive.engine.assertFact("archived_view(X) :- default:archived_source(X).");

    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "archived_source" });
    try object.put(allocator, "new_functor", .{ .string = "archived_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "propagate_cross_memory_refs", .{ .bool = true });
    const result = try handler(null, std.testing.io, allocator, .{ .object = object });
    var parsed = try parseRenameResponse(allocator, result);
    defer parsed.deinit();
    const skipped = parsed.value.object.get("cross_memory_impact").?.object.get("skipped_readonly").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), skipped.len);
    try std.testing.expectEqualStrings("archive", skipped[0].object.get("memory").?.string);
    try std.testing.expectEqual(@as(i64, 1), skipped[0].object.get("refs").?.integer);
    try expectJsonValueEqual(
        allocator,
        parsed.value.object.get("cross_memory_impact").?.object.get("skipped_readonly").?,
        parsed.value.object.get("skipped_readonly").?,
    );
    try std.testing.expectEqual(@as(i64, 1), skipped[0].object.get("reference_count").?.integer);
    try std.testing.expectEqualStrings("memory is read-only", skipped[0].object.get("reason").?.string);

    const memories = [_]context.ResolvedMemory{.{
        .memory_name = archive.name,
        .pm = &archive.pm,
        .engine = archive.engine,
    }};
    var inventory = try predicate_inventory.collectPredicateInventory(
        allocator,
        &memories,
        "archived_source",
        1,
    );
    defer inventory.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), inventory.occurrences.len);
    try std.testing.expectEqual(PredicateOccurrenceKind.qualified_reference, inventory.occurrences[0].kind);
}

fn expectJsonValueEqual(
    allocator: std.mem.Allocator,
    expected: std.json.Value,
    actual: std.json.Value,
) !void {
    var expected_writer: std.Io.Writer.Allocating = .init(allocator);
    defer expected_writer.deinit();
    try std.json.Stringify.value(expected, .{}, &expected_writer.writer);
    var actual_writer: std.Io.Writer.Allocating = .init(allocator);
    defer actual_writer.deinit();
    try std.json.Stringify.value(actual, .{}, &actual_writer.writer);
    try std.testing.expectEqualStrings(expected_writer.written(), actual_writer.written());
}

fn expectNoDiagnosticDisclosure(text: []const u8) !void {
    const forbidden = [_][]const u8{
        "confidential_payload",
        "api_key_123",
        "/home/private/project",
        "journal.wal",
        "knowledge.pl",
    };
    for (forbidden) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, text, needle) == null);
    }
}

fn exerciseDeterministicAggregateCounts(propagate: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    try runtime.mountMemory("observer", .rw);
    runtime.install(engine);
    const observer = runtime.registry.getMounted("observer").?;
    try engine.assertFact("count_source(item).");
    try engine.assertFact("count_source(item).");
    try engine.assertFact("count_source(X) :- seed(X).");
    try engine.assertFact("local_rule(X) :- count_source(X), count_source(X).");
    try engine.assertFact("local_rule(X) :- count_source(X), count_source(X).");
    try engine.assertFact("tms_justification(count_source(item), shared_assumption).");
    try engine.assertFact("tms_justification(count_source(other), shared_assumption).");
    try engine.assertFact("unrelated_clause(confidential_payload).");
    try engine.assertFact("credential(api_key_123).");
    try engine.assertFact("filesystem_path('/home/private/project').");
    try observer.engine.assertFact(
        "observer_rule(X) :- default:count_source(X), default:count_source(X).",
    );
    try observer.engine.assertFact(
        "observer_single_rule(X) :- default:count_source(X).",
    );

    var finder_object: std.json.ObjectMap = .{};
    try finder_object.put(allocator, "functor", .{ .string = "count_source" });
    try finder_object.put(allocator, "arity", .{ .integer = 1 });
    try finder_object.put(allocator, "memory", .{ .string = "__all__" });

    var capture = Capture.init(std.testing.allocator);
    try capture.begin(true);
    defer capture.end();
    const finder_result = try find_predicate_references.handler(
        null,
        std.testing.io,
        allocator,
        .{ .object = finder_object },
    );
    var finder = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        finder_result.content[0].text.text,
        .{},
    );
    defer finder.deinit();
    try std.testing.expectEqual(
        @as(i64, 2),
        finder.value.object.get("direct_facts_count").?.integer,
    );
    try std.testing.expectEqual(
        @as(usize, 4),
        finder.value.object.get("rules").?.array.items.len,
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        finder.value.object.get("facts_referenced_in_assumptions").?.array.items.len,
    );
    try std.testing.expectEqual(
        @as(usize, 2),
        finder.value.object.get("cross_memory_refs").?.array.items.len,
    );

    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "count_source" });
    try object.put(allocator, "new_functor", .{ .string = "count_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "propagate_cross_memory_refs", .{ .bool = propagate });
    try object.put(allocator, "dry_run", .{ .bool = true });
    const preview_result = try handler(null, std.testing.io, allocator, .{ .object = object });
    var preview = try parseRenameResponse(allocator, preview_result);
    defer preview.deinit();
    try object.put(allocator, "dry_run", .{ .bool = false });
    const apply_result = try handler(null, std.testing.io, allocator, .{ .object = object });
    var applied = try parseRenameResponse(allocator, apply_result);
    defer applied.deinit();

    const preview_response = preview.value.object;
    const applied_response = applied.value.object;
    const parity_fields = [_][]const u8{
        "renamed_facts",
        "renamed_rule_heads",
        "rewritten_rule_bodies_count",
        "preserved_assumption_names",
        "diff",
        "cross_memory_impact",
        "warnings",
        "renamed_rules",
        "preserved_assumptions",
        "rewritten_rule_bodies",
        "affected_rule_ids",
        "skipped_readonly",
    };
    for (parity_fields) |field| {
        try expectJsonValueEqual(
            allocator,
            preview_response.get(field).?,
            applied_response.get(field).?,
        );
    }

    try std.testing.expectEqual(@as(i64, 2), applied_response.get("renamed_facts").?.integer);
    try std.testing.expectEqual(@as(i64, 1), applied_response.get("renamed_rule_heads").?.integer);
    try std.testing.expectEqual(
        @as(i64, if (propagate) 7 else 4),
        applied_response.get("rewritten_rule_bodies_count").?.integer,
    );
    try std.testing.expectEqual(
        applied_response.get("renamed_rule_heads").?.integer,
        applied_response.get("renamed_rules").?.integer,
    );
    const names = applied_response.get("preserved_assumption_names").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("shared_assumption", names[0].string);
    try std.testing.expectEqual(
        @as(i64, @intCast(names.len)),
        applied_response.get("preserved_assumptions").?.integer,
    );

    const body_projections = applied_response.get("rewritten_rule_bodies").?.array.items;
    try std.testing.expectEqual(@as(usize, if (propagate) 4 else 2), body_projections.len);
    var local_projection_count: usize = 0;
    var observer_projection_count: usize = 0;
    for (body_projections) |projection| {
        const head = projection.object.get("head").?.string;
        if (std.mem.eql(u8, head, "local_rule(_V0)")) {
            local_projection_count += 1;
        } else if (std.mem.eql(u8, head, "observer_rule(_V0)") or
            std.mem.eql(u8, head, "observer_single_rule(_V0)"))
        {
            observer_projection_count += 1;
        } else {
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(std.mem.indexOf(
            u8,
            projection.object.get("old_body").?.string,
            "count_source",
        ) != null);
        try std.testing.expect(std.mem.indexOf(
            u8,
            projection.object.get("new_body").?.string,
            "count_destination",
        ) != null);
    }
    try std.testing.expectEqual(@as(usize, 2), local_projection_count);
    try std.testing.expectEqual(@as(usize, if (propagate) 2 else 0), observer_projection_count);

    const affected_rule_ids = applied_response.get("affected_rule_ids").?.array.items;
    try std.testing.expectEqual(@as(usize, if (propagate) 4 else 2), affected_rule_ids.len);
    try std.testing.expectEqualStrings("count_source(_V0)", affected_rule_ids[0].string);
    try std.testing.expectEqualStrings("local_rule(_V0)", affected_rule_ids[1].string);
    if (propagate) {
        try std.testing.expectEqualStrings("observer_rule(_V0)", affected_rule_ids[2].string);
        try std.testing.expectEqualStrings("observer_single_rule(_V0)", affected_rule_ids[3].string);
    }

    const diff = applied_response.get("diff").?.array.items;
    try std.testing.expectEqual(@as(usize, if (propagate) 7 else 5), diff.len);
    const expected_kinds = [_][]const u8{
        "fact",
        "rule_head",
        "rule_body",
        "assumption_justification",
        "assumption_justification",
    };
    const expected_reference_counts = [_]i64{ 2, 1, 4, 1, 1 };
    for (expected_kinds, expected_reference_counts, 0..) |kind, reference_count, index| {
        try std.testing.expectEqualStrings(kind, diff[index].object.get("kind").?.string);
        try std.testing.expectEqualStrings("default", diff[index].object.get("owner_memory").?.string);
        try std.testing.expectEqual(reference_count, diff[index].object.get("reference_count").?.integer);
        try std.testing.expect(std.mem.indexOf(
            u8,
            diff[index].object.get("before").?.string,
            "count_source",
        ) != null);
        try std.testing.expect(std.mem.indexOf(
            u8,
            diff[index].object.get("after").?.string,
            "count_destination",
        ) != null);
    }
    if (propagate) {
        try std.testing.expectEqualStrings(
            "qualified_reference",
            diff[5].object.get("kind").?.string,
        );
        try std.testing.expectEqualStrings("observer", diff[5].object.get("owner_memory").?.string);
        try std.testing.expectEqual(@as(i64, 2), diff[5].object.get("reference_count").?.integer);
        try std.testing.expectEqualStrings(
            "qualified_reference",
            diff[6].object.get("kind").?.string,
        );
        try std.testing.expectEqualStrings("observer", diff[6].object.get("owner_memory").?.string);
        try std.testing.expectEqual(@as(i64, 1), diff[6].object.get("reference_count").?.integer);
        const rewritten = applied_response.get("cross_memory_impact").?.object
            .get("rewritten").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), rewritten.len);
        try std.testing.expectEqualStrings("observer", rewritten[0].object.get("memory").?.string);
        try std.testing.expectEqual(@as(i64, 3), rewritten[0].object.get("reference_count").?.integer);
        try std.testing.expectEqual(@as(i64, 2), rewritten[0].object.get("rewritten_rule_count").?.integer);
        try std.testing.expectEqual(@as(usize, 0), applied_response.get("warnings").?.array.items.len);
    } else {
        const warnings = applied_response.get("warnings").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), warnings.len);
        try std.testing.expectEqualStrings("observer", warnings[0].object.get("memory").?.string);
        try std.testing.expectEqual(@as(i64, 3), warnings[0].object.get("reference_count").?.integer);
        try std.testing.expectEqual(@as(i64, 3), warnings[0].object.get("refs").?.integer);
        try std.testing.expectEqualStrings(
            "cross-memory propagation disabled",
            warnings[0].object.get("reason").?.string,
        );
    }

    try expectRenamePredicateCount(engine, "count_source(item).", 0);
    try expectRenamePredicateCount(
        engine,
        "tms_justification(count_destination(item), shared_assumption).",
        1,
    );
    try expectRenamePredicateCount(
        observer.engine,
        "clause(observer_rule(X), (default:count_destination(X), default:count_destination(X))).",
        if (propagate) 1 else 0,
    );
    try expectRenamePredicateCount(
        observer.engine,
        "clause(observer_single_rule(X), default:count_destination(X)).",
        if (propagate) 1 else 0,
    );

    const captured_stdout = try capture.readAndReset();
    defer std.testing.allocator.free(captured_stdout);
    const captured_stderr = try capture.readStderr();
    defer std.testing.allocator.free(captured_stderr);
    capture.end();
    try expectNoDiagnosticDisclosure(finder_result.content[0].text.text);
    try expectNoDiagnosticDisclosure(preview_result.content[0].text.text);
    try expectNoDiagnosticDisclosure(apply_result.content[0].text.text);
    try expectNoDiagnosticDisclosure(captured_stdout);
    try expectNoDiagnosticDisclosure(captured_stderr);
}

fn expectDuplicateExternalRuleCount() !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    try runtime.mountMemory("observer", .rw);
    runtime.install(engine);
    const observer = runtime.registry.getMounted("observer").?;
    try engine.assertFact("duplicate_source(item).");
    try observer.engine.assertFact(
        "duplicate_observer(X) :- default:duplicate_source(X).",
    );
    try observer.engine.assertFact(
        "duplicate_observer(X) :- default:duplicate_source(X).",
    );

    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "duplicate_source" });
    try object.put(allocator, "new_functor", .{ .string = "duplicate_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "propagate_cross_memory_refs", .{ .bool = true });
    try object.put(allocator, "dry_run", .{ .bool = true });
    const result = try handler(null, std.testing.io, allocator, .{ .object = object });
    var parsed = try parseRenameResponse(allocator, result);
    defer parsed.deinit();
    const rewritten = parsed.value.object.get("cross_memory_impact").?.object
        .get("rewritten").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rewritten.len);
    try std.testing.expectEqual(@as(i64, 2), rewritten[0].object.get("reference_count").?.integer);
    try std.testing.expectEqual(@as(i64, 2), rewritten[0].object.get("rewritten_rule_count").?.integer);
}

test "rename predicate reports deterministic aggregate counts" {
    inline for (.{ false, true }) |propagate| {
        try exerciseDeterministicAggregateCounts(propagate);
    }
    try expectDuplicateExternalRuleCount();
}

fn allocationFailureCase(fail_index: usize) !void {
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    defer runtime.deinit();
    runtime.install(engine);
    try engine.assertFact("allocation_source(item).");
    try engine.assertFact("allocation_rule(X) :- allocation_source(X).");
    try engine.assertFact("tms_justification(allocation_source(item), allocation_assumption).");

    var object: std.json.ObjectMap = .{};
    defer object.deinit(std.testing.allocator);
    try object.put(std.testing.allocator, "old_functor", .{ .string = "allocation_source" });
    try object.put(std.testing.allocator, "new_functor", .{ .string = "allocation_destination" });
    try object.put(std.testing.allocator, "arity", .{ .integer = 1 });
    const wal_before = try readOptionalTestFile(
        runtime.tmp.dir,
        "data/journal.wal",
        std.testing.allocator,
    );
    defer if (wal_before) |bytes| std.testing.allocator.free(bytes);

    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = fail_index },
    );
    try std.testing.expectError(
        mcp.tools.ToolError.OutOfMemory,
        handler(null, std.testing.io, failing.allocator(), .{ .object = object }),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), runtime.generation);
    try expectRenamePredicateCount(engine, "allocation_source(item).", 1);
    try expectRenamePredicateCount(engine, "allocation_destination(item).", 0);
    try expectRenamePredicateCount(
        engine,
        "tms_justification(allocation_source(item), allocation_assumption).",
        1,
    );
    try expectRenamePredicateCount(
        engine,
        "tms_justification(allocation_destination(item), allocation_assumption).",
        0,
    );
    const record = try readOptionalTestFile(
        runtime.tmp.dir,
        "data/memory-transaction.json",
        std.testing.allocator,
    );
    defer if (record) |bytes| std.testing.allocator.free(bytes);
    try std.testing.expect(record == null);
    try expectOptionalTestFileUnchanged(runtime.tmp.dir, "data/journal.wal", wal_before);
}

fn atomicTransactionAllocationFailureCase() !void {
    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    var runtime_active = true;
    defer if (runtime_active) runtime.deinit();

    runtime.coordinator.deinit();
    var coordinator_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    runtime.coordinator = try TransactionCoordinator.init(
        coordinator_allocator.allocator(),
        runtime.data_path,
        std.testing.io,
    );
    runtime.install(engine);
    try engine.assertFact("allocation_source(item).");
    try engine.assertFact("allocation_rule(X) :- allocation_source(X).");
    try engine.assertFact("tms_justification(allocation_source(item), allocation_assumption).");

    var object: std.json.ObjectMap = .{};
    defer object.deinit(std.testing.allocator);
    try object.put(std.testing.allocator, "old_functor", .{ .string = "allocation_source" });
    try object.put(std.testing.allocator, "new_functor", .{ .string = "allocation_destination" });
    try object.put(std.testing.allocator, "arity", .{ .integer = 1 });

    // The first coordinator-owned allocation in the plan callback is the
    // temporary participant projection; the next is inside
    // AtomicMemoryTransaction.init.  Failing that exact allocation proves the
    // coordinator allocator boundary without sampling handler allocations.
    coordinator_allocator.fail_index = coordinator_allocator.alloc_index + 1;
    try std.testing.expectError(
        mcp.tools.ToolError.OutOfMemory,
        handler(null, std.testing.io, std.testing.allocator, .{ .object = object }),
    );
    try std.testing.expect(coordinator_allocator.has_induced_failure);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), runtime.generation);
    try expectRenamePredicateCount(engine, "allocation_source(item).", 1);
    try expectRenamePredicateCount(engine, "allocation_destination(item).", 0);
    try expectRenamePredicateCount(
        engine,
        "tms_justification(allocation_source(item), allocation_assumption).",
        1,
    );
    const record = try readOptionalTestFile(
        runtime.tmp.dir,
        "data/memory-transaction.json",
        std.testing.allocator,
    );
    defer if (record) |bytes| std.testing.allocator.free(bytes);
    try std.testing.expect(record == null);

    runtime.deinit();
    runtime_active = false;
    try std.testing.expectEqual(
        coordinator_allocator.allocated_bytes,
        coordinator_allocator.freed_bytes,
    );
}

test "rename predicate releases partial plan and response on allocation failure" {
    var rejection_object: std.json.ObjectMap = .{};
    defer rejection_object.deinit(std.testing.allocator);
    try rejection_object.put(std.testing.allocator, "old_functor", .{ .string = "same_name" });
    try rejection_object.put(std.testing.allocator, "new_functor", .{ .string = "same_name" });
    var rejection_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        mcp.tools.ToolError.OutOfMemory,
        handler(
            null,
            std.testing.io,
            rejection_allocator.allocator(),
            .{ .object = rejection_object },
        ),
    );
    try std.testing.expectEqual(
        rejection_allocator.allocated_bytes,
        rejection_allocator.freed_bytes,
    );

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var runtime = try TestRuntime.init(engine);
    var runtime_active = true;
    defer if (runtime_active) runtime.deinit();
    runtime.install(engine);
    try engine.assertFact("allocation_source(item).");
    try engine.assertFact("allocation_rule(X) :- allocation_source(X).");
    try engine.assertFact("tms_justification(allocation_source(item), allocation_assumption).");
    var object: std.json.ObjectMap = .{};
    defer object.deinit(std.testing.allocator);
    try object.put(std.testing.allocator, "old_functor", .{ .string = "allocation_source" });
    try object.put(std.testing.allocator, "new_functor", .{ .string = "allocation_destination" });
    try object.put(std.testing.allocator, "arity", .{ .integer = 1 });
    var counting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const complete = try handler(null, std.testing.io, counting.allocator(), .{ .object = object });
    freeOwnedResult(counting.allocator(), complete);
    const allocation_count = counting.alloc_index;
    try std.testing.expect(allocation_count > 8);
    try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);

    runtime.deinit();
    runtime_active = false;
    for (0..allocation_count) |failure_point| try allocationFailureCase(failure_point);
    try atomicTransactionAllocationFailureCase();
}

test "rename predicate serializes overlapping transactions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "data", .default_dir);
    try tmp.dir.createDir(std.testing.io, "kb", .default_dir);
    var data_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var kb_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const data_len = try tmp.dir.realPathFile(std.testing.io, "data", &data_buffer);
    const kb_len = try tmp.dir.realPathFile(std.testing.io, "kb", &kb_buffer);
    const data_path = data_buffer[0..data_len];
    const kb_path = kb_buffer[0..kb_len];

    const first_engine = try Engine.init(.{}, std.testing.io);
    defer first_engine.deinit();
    const stale_engine = try Engine.init(.{}, std.testing.io);
    defer stale_engine.deinit();
    try first_engine.assertFact("serial_first(item).");
    try stale_engine.assertFact("serial_first(item).");

    var first_manager = try PersistenceManager.init(allocator, data_path, kb_path, std.testing.io);
    defer first_manager.deinit();
    var stale_manager = try PersistenceManager.init(allocator, data_path, kb_path, std.testing.io);
    defer stale_manager.deinit();
    var first_registry = MemoryRegistry.init(allocator);
    defer first_registry.deinit();
    var stale_registry = MemoryRegistry.init(allocator);
    defer stale_registry.deinit();
    try first_registry.mountShared("default", kb_path, .project, .rw, first_engine, std.testing.io);
    try stale_registry.mountShared("default", kb_path, .project, .rw, stale_engine, std.testing.io);
    const first_coordinator = try TransactionCoordinator.init(allocator, data_path, std.testing.io);
    defer first_coordinator.deinit();
    const stale_coordinator = try TransactionCoordinator.init(allocator, data_path, std.testing.io);
    defer stale_coordinator.deinit();
    var first_generation: CoordinatorGeneration = 0;
    var stale_generation: CoordinatorGeneration = 0;
    defer {
        context.clearObservedCoordinatorGeneration();
        context.clearTransactionCoordinator();
        context.clearMemoryRegistry();
        context.clearPersistenceManager();
        context.clearEngine();
        context.clearKbDir();
    }

    context.setEngine(first_engine);
    context.setPersistenceManager(@ptrCast(&first_manager));
    context.setMemoryRegistry(@ptrCast(&first_registry));
    context.setTransactionCoordinator(@ptrCast(first_coordinator));
    context.setObservedCoordinatorGeneration(@ptrCast(&first_generation));
    context.setKbDir(kb_path);

    var first: std.json.ObjectMap = .{};
    try first.put(allocator, "old_functor", .{ .string = "serial_first" });
    try first.put(allocator, "new_functor", .{ .string = "serial_second" });
    try first.put(allocator, "arity", .{ .integer = 1 });
    _ = try handler(null, std.testing.io, allocator, .{ .object = first });
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), first_generation);
    try std.testing.expectEqual(@as(CoordinatorGeneration, 0), stale_generation);
    try expectRenamePredicateCount(stale_engine, "serial_first(item).", 1);
    try expectRenamePredicateCount(stale_engine, "serial_second(item).", 0);

    context.setEngine(stale_engine);
    context.setPersistenceManager(@ptrCast(&stale_manager));
    context.setMemoryRegistry(@ptrCast(&stale_registry));
    context.setTransactionCoordinator(@ptrCast(stale_coordinator));
    context.setObservedCoordinatorGeneration(@ptrCast(&stale_generation));
    var second: std.json.ObjectMap = .{};
    try second.put(allocator, "old_functor", .{ .string = "serial_second" });
    try second.put(allocator, "new_functor", .{ .string = "serial_third" });
    try second.put(allocator, "arity", .{ .integer = 1 });
    _ = try handler(null, std.testing.io, allocator, .{ .object = second });
    try std.testing.expectEqual(@as(CoordinatorGeneration, 2), stale_generation);
    try expectRenamePredicateCount(stale_engine, "serial_first(item).", 0);
    try expectRenamePredicateCount(stale_engine, "serial_second(item).", 0);
    try expectRenamePredicateCount(stale_engine, "serial_third(item).", 1);

    const restarted_engine = try Engine.init(.{}, std.testing.io);
    defer restarted_engine.deinit();
    var restarted_manager = try PersistenceManager.init(allocator, data_path, kb_path, std.testing.io);
    defer restarted_manager.deinit();
    try restarted_manager.restore(restarted_engine);
    try expectRenamePredicateCount(restarted_engine, "serial_first(item).", 0);
    try expectRenamePredicateCount(restarted_engine, "serial_second(item).", 0);
    try expectRenamePredicateCount(restarted_engine, "serial_third(item).", 1);
}

fn isForbiddenBenchmarkFilesystemType(fs_type: []const u8) bool {
    return std.mem.eql(u8, fs_type, "tmpfs") or
        std.mem.eql(u8, fs_type, "ramfs") or
        std.mem.eql(u8, fs_type, "devtmpfs") or
        std.mem.eql(u8, fs_type, "hugetlbfs");
}

fn requireDiskBackedBenchmarkPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) !void {
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ "findmnt", "-no", "FSTYPE", "-T", path },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) return error.BenchmarkFilesystemCheckFailed;
    const fs_type = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (fs_type.len == 0) return error.BenchmarkFilesystemCheckFailed;
    if (isForbiddenBenchmarkFilesystemType(fs_type)) return error.InvalidBenchmarkFilesystem;
    std.debug.print("administrative-scale filesystem={s}\n", .{fs_type});
}

fn administrativeScaleIteration(root_dir: []const u8, iteration: usize) !u64 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var nonce: u64 = undefined;
    std.testing.io.random(std.mem.asBytes(&nonce));
    const run_dir = try std.fmt.allocPrint(allocator, "{s}/run-{d}-{x}", .{ root_dir, iteration, nonce });
    try std.Io.Dir.cwd().createDir(std.testing.io, run_dir, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, run_dir) catch {};
    const data_dir = try std.fmt.allocPrint(allocator, "{s}/data", .{run_dir});
    const default_dir = try std.fmt.allocPrint(allocator, "{s}/memory-00", .{run_dir});
    try std.Io.Dir.cwd().createDir(std.testing.io, data_dir, .default_dir);
    try std.Io.Dir.cwd().createDir(std.testing.io, default_dir, .default_dir);

    const engine = try Engine.init(.{}, std.testing.io);
    defer engine.deinit();
    var manager = try PersistenceManager.init(allocator, data_dir, default_dir, std.testing.io);
    defer manager.deinit();
    var registry = MemoryRegistry.init(allocator);
    defer registry.deinit();
    try registry.mountShared("default", default_dir, .project, .rw, engine, std.testing.io);
    const coordinator = try TransactionCoordinator.init(allocator, data_dir, std.testing.io);
    defer coordinator.deinit();
    var generation: CoordinatorGeneration = 0;
    defer {
        context.clearObservedCoordinatorGeneration();
        context.clearTransactionCoordinator();
        context.clearMemoryRegistry();
        context.clearPersistenceManager();
        context.clearEngine();
        context.clearKbDir();
    }

    var facts: [1000]JournalEntry = undefined;
    for (&facts, 0..) |*entry, index| {
        entry.* = .{
            .timestamp = 1,
            .clause = try std.fmt.allocPrint(allocator, "bench_source({d}).", .{index}),
        };
    }
    try manager.journalMutations(&facts);
    try manager.restore(engine);
    for (1..10) |memory_index| {
        const memory_name = try std.fmt.allocPrint(allocator, "memory_{d:0>2}", .{memory_index});
        const memory_dir = try std.fmt.allocPrint(allocator, "{s}/memory-{d:0>2}", .{
            run_dir,
            memory_index,
        });
        try std.Io.Dir.cwd().createDir(std.testing.io, memory_dir, .default_dir);
        try registry.mount(memory_name, memory_dir, .project, .rw, std.testing.io);
        const mounted = registry.getMounted(memory_name).?;
        var rules: [100]JournalEntry = undefined;
        for (&rules, 0..) |*entry, reference_index| {
            var clause_writer: std.Io.Writer.Allocating = .init(allocator);
            try clause_writer.writer.print(
                "bench_ref_{d:0>2}_{d:0>3}(X) :- ",
                .{ memory_index, reference_index },
            );
            for (0..10) |call_index| {
                if (call_index != 0) try clause_writer.writer.writeAll(", ");
                try clause_writer.writer.writeAll("default:bench_source(X)");
            }
            try clause_writer.writer.writeByte('.');
            entry.* = .{ .timestamp = 1, .clause = try clause_writer.toOwnedSlice() };
        }
        try mounted.pm.journalMutations(&rules);
        try mounted.pm.restore(mounted.engine);
    }

    const memories = try collectMountedMemories(allocator, engine, &manager, &registry);
    var inventory = try predicate_inventory.collectPredicateInventory(
        allocator,
        memories,
        "bench_source",
        1,
    );
    defer inventory.deinit(allocator);
    var exact_occurrences: usize = 0;
    for (inventory.occurrences) |occurrence| exact_occurrences += occurrence.reference_count;
    try std.testing.expectEqual(@as(usize, 10_000), exact_occurrences);
    try std.testing.expectEqual(@as(usize, 10), registry.mounted.count());

    context.setEngine(engine);
    context.setPersistenceManager(@ptrCast(&manager));
    context.setMemoryRegistry(@ptrCast(&registry));
    context.setTransactionCoordinator(@ptrCast(coordinator));
    context.setObservedCoordinatorGeneration(@ptrCast(&generation));
    context.setKbDir(default_dir);

    var object: std.json.ObjectMap = .{};
    try object.put(allocator, "old_functor", .{ .string = "bench_source" });
    try object.put(allocator, "new_functor", .{ .string = "bench_destination" });
    try object.put(allocator, "arity", .{ .integer = 1 });
    try object.put(allocator, "propagate_cross_memory_refs", .{ .bool = true });

    const started = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    const result = try handler(null, std.testing.io, allocator, .{ .object = object });
    const finished = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    var parsed = try parseRenameResponse(allocator, result);
    defer parsed.deinit();
    const response = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1000), response.get("renamed_facts").?.integer);
    try std.testing.expectEqual(
        @as(i64, 9000),
        response.get("rewritten_rule_bodies_count").?.integer,
    );
    try std.testing.expectEqual(@as(usize, 1900), response.get("diff").?.array.items.len);
    try std.testing.expectEqual(
        @as(usize, 9),
        response.get("cross_memory_impact").?.object.get("rewritten").?.array.items.len,
    );
    try std.testing.expectEqual(@as(CoordinatorGeneration, 1), generation);
    return @intCast(try std.math.divCeil(i128, finished - started, std.time.ns_per_ms));
}

test "rename predicate completes administrative scale workload within contract" {
    try std.testing.expect(isForbiddenBenchmarkFilesystemType("tmpfs"));
    try std.testing.expect(isForbiddenBenchmarkFilesystemType("ramfs"));
    try std.testing.expect(isForbiddenBenchmarkFilesystemType("devtmpfs"));
    try std.testing.expect(isForbiddenBenchmarkFilesystemType("hugetlbfs"));
    try std.testing.expect(!isForbiddenBenchmarkFilesystemType("ext4"));

    const raw = std.c.getenv("ZPM_BENCH_DATA_DIR") orelse return error.SkipZigTest;
    const data_dir = std.mem.span(raw);
    try std.testing.expect(std.fs.path.isAbsolute(data_dir));
    try requireDiskBackedBenchmarkPath(std.testing.allocator, std.testing.io, data_dir);
    try std.testing.expectEqual(std.builtin.OptimizeMode.ReleaseSafe, builtin.mode);

    std.debug.print(
        "administrative-scale fixture: memories=10 occurrences=10000 warmups=3 measured=20\n",
        .{},
    );
    for (0..3) |warmup| _ = try administrativeScaleIteration(data_dir, warmup);

    var durations: [20]u64 = undefined;
    for (&durations, 0..) |*duration, index| {
        duration.* = try administrativeScaleIteration(data_dir, index + 3);
        std.debug.print("administrative-scale duration[{d}]={d}ms\n", .{ index, duration.* });
    }
    std.mem.sort(u64, &durations, {}, std.sort.asc(u64));
    const nearest_rank: usize = 19;
    const p95 = durations[nearest_rank - 1];
    std.debug.print(
        "administrative-scale runs=20 nearest-rank={d} p95={d}ms\n",
        .{ nearest_rank, p95 },
    );
    try std.testing.expect(p95 <= 5000);
}

test "rename predicate accepts exact CLI booleans for preview and propagation" {
    var fixture = try HandlerTestFixture.init();
    defer fixture.deinit();
    try fixture.runtime.mountMemory("observer", .rw);
    fixture.install();
    const allocator = fixture.allocator();
    const observer = fixture.runtime.registry.getMounted("observer").?;
    try fixture.engine.assertFact("cli_source(item).");
    try observer.engine.assertFact("view(X) :- default:cli_source(X).");

    var request = try fixture.request("cli_source", "cli_target", 1);
    try request.put(allocator, "dry_run", .{ .string = "true" });
    try request.put(allocator, "propagate_cross_memory_refs", .{ .string = "false" });
    const preview = try handler(null, std.testing.io, allocator, .{ .object = request });
    var preview_json = try parseRenameResponse(allocator, preview);
    defer preview_json.deinit();
    const projected = preview_json.value.object;
    try std.testing.expect(projected.get("dry_run").?.bool);
    try std.testing.expectEqual(@as(usize, 0), projected.get("cross_memory_impact").?.object.get("rewritten").?.array.items.len);
    const warnings = projected.get("warnings").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), warnings.len);
    try std.testing.expectEqualStrings("observer", warnings[0].object.get("memory").?.string);
    try expectRenamePredicateCount(fixture.engine, "cli_source(item).", 1);

    try request.put(allocator, "dry_run", .{ .string = "false" });
    try request.put(allocator, "propagate_cross_memory_refs", .{ .string = "true" });
    const apply = try handler(null, std.testing.io, allocator, .{ .object = request });
    var applied_json = try parseRenameResponse(allocator, apply);
    defer applied_json.deinit();
    const applied = applied_json.value.object;
    try std.testing.expect(!applied.get("dry_run").?.bool);
    const rewritten = applied.get("cross_memory_impact").?.object.get("rewritten").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rewritten.len);
    try std.testing.expectEqualStrings("observer", rewritten[0].object.get("memory").?.string);
    try expectRenamePredicateCount(fixture.engine, "cli_source(item).", 0);
    try expectRenamePredicateCount(fixture.engine, "cli_target(item).", 1);
}
