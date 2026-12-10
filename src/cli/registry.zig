const std = @import("std");
const mcp = @import("mcp");

const echo = @import("../tools/echo.zig");
const remember_fact = @import("../tools/remember_fact.zig");
const define_rule = @import("../tools/define_rule.zig");
const query_logic = @import("../tools/query_logic.zig");
const trace_dependency = @import("../tools/trace_dependency.zig");
const verify_consistency = @import("../tools/verify_consistency.zig");
const explain_why = @import("../tools/explain_why.zig");
const get_knowledge_schema = @import("../tools/get_knowledge_schema.zig");
const forget_fact = @import("../tools/forget_fact.zig");
const clear_context = @import("../tools/clear_context.zig");
const update_fact = @import("../tools/update_fact.zig");
const upsert_fact = @import("../tools/upsert_fact.zig");
const assume_fact = @import("../tools/assume_fact.zig");
const retract_assumption = @import("../tools/retract_assumption.zig");
const get_belief_status = @import("../tools/get_belief_status.zig");
const get_justification = @import("../tools/get_justification.zig");
const list_assumptions = @import("../tools/list_assumptions.zig");
const retract_assumptions = @import("../tools/retract_assumptions.zig");
const save_snapshot = @import("../tools/save_snapshot.zig");
const restore_snapshot = @import("../tools/restore_snapshot.zig");
const list_snapshots = @import("../tools/list_snapshots.zig");
const get_persistence_status = @import("../tools/get_persistence_status.zig");
const create_memory = @import("../tools/create_memory.zig");
const mount_memory = @import("../tools/mount_memory.zig");
const unmount_memory = @import("../tools/unmount_memory.zig");
const list_memories = @import("../tools/list_memories.zig");
const get_kb_overview = @import("../tools/get_kb_overview.zig");
const find_predicate_references = @import("../tools/find_predicate_references.zig");
const rename_predicate = @import("../tools/rename_predicate.zig");
const check_kb_initialized = @import("../tools/check_kb_initialized.zig");

pub const ParamKind = enum { string, integer };

pub const ParamSpec = struct {
    /// JSON key consumed by the MCP tool handler (e.g. "fact", "max_depth").
    /// The CLI long flag is derived by replacing `_` with `-`.
    mcp_key: []const u8,
    help: []const u8,
    required: bool,
    kind: ParamKind = .string,
    positional: bool = false,
    short: ?u8 = null,
};

pub const ToolDef = struct {
    cli_name: []const u8,
    mcp_name: []const u8,
    description: []const u8,
    build: *const fn (std.mem.Allocator) anyerror!mcp.tools.Tool,
    params: []const ParamSpec = &.{},
};

fn buildGetPersistenceStatus(_: std.mem.Allocator) anyerror!mcp.tools.Tool {
    return get_persistence_status.tool;
}

fn buildListMemories(_: std.mem.Allocator) anyerror!mcp.tools.Tool {
    return list_memories.tool;
}

const tool_defs = [_]ToolDef{
    .{
        .cli_name = "echo",
        .mcp_name = "echo",
        .description = "Echo back the input message",
        .build = &echo.tool,
        .params = &.{
            .{ .mcp_key = "message", .help = "The message to echo back", .required = true },
        },
    },
    .{
        .cli_name = "remember-fact",
        .mcp_name = "remember_fact",
        .description = "Assert a Prolog fact into the knowledge base",
        .build = &remember_fact.tool,
        .params = &.{
            .{ .mcp_key = "fact", .help = "A Prolog fact to assert (e.g. 'parent(tom, bob)')", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "define-rule",
        .mcp_name = "define_rule",
        .description = "Assert a Prolog rule into the knowledge base",
        .build = &define_rule.tool,
        .params = &.{
            .{ .mcp_key = "head", .help = "The head of the Prolog rule (e.g. 'grandparent(X, Z)')", .required = true, .positional = true },
            .{ .mcp_key = "body", .help = "The body of the Prolog rule (e.g. 'parent(X, Y), parent(Y, Z)')", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "query-logic",
        .mcp_name = "query_logic",
        .description = "Execute a Prolog goal and return variable bindings",
        .build = &query_logic.tool,
        .params = &.{
            .{ .mcp_key = "goal", .help = "A Prolog goal to evaluate (e.g. 'parent(X, bob)')", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "trace-dependency",
        .mcp_name = "trace_dependency",
        .description = "Trace transitive dependents of an atom via path/2 rules",
        .build = &trace_dependency.tool,
        .params = &.{
            .{ .mcp_key = "start_node", .help = "The reference atom whose dependents are traced", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "verify-consistency",
        .mcp_name = "verify_consistency",
        .description = "Check the knowledge base for integrity violations",
        .build = &verify_consistency.tool,
        .params = &.{
            .{ .mcp_key = "scope", .help = "Optional scope pattern for filtering violation predicates", .required = false },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "explain-why",
        .mcp_name = "explain_why",
        .description = "Trace the proof tree for a fact as structured JSON",
        .build = &explain_why.tool,
        .params = &.{
            .{ .mcp_key = "fact", .help = "The Prolog fact to explain (e.g. 'grandparent(tom, jim)')", .required = true },
            .{ .mcp_key = "max_depth", .help = "Maximum proof tree depth (default: unlimited)", .required = false, .kind = .integer },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "get-knowledge-schema",
        .mcp_name = "get_knowledge_schema",
        .description = "Introspect all defined predicates and their arities",
        .build = &get_knowledge_schema.tool,
        .params = &.{
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "forget-fact",
        .mcp_name = "forget_fact",
        .description = "Retract a Prolog fact from the knowledge base",
        .build = &forget_fact.tool,
        .params = &.{
            .{ .mcp_key = "fact", .help = "The Prolog fact to retract (e.g. 'parent(tom, bob)')", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "clear-context",
        .mcp_name = "clear_context",
        .description = "Retract all facts matching a Prolog term pattern",
        .build = &clear_context.tool,
        .params = &.{
            .{ .mcp_key = "category", .help = "A Prolog term pattern passed to retractall/1 (e.g. 'task_status(_,_)')", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "update-fact",
        .mcp_name = "update_fact",
        .description = "Atomically replace an existing Prolog fact",
        .build = &update_fact.tool,
        .params = &.{
            .{ .mcp_key = "old_fact", .help = "The existing Prolog fact to retract", .required = true },
            .{ .mcp_key = "new_fact", .help = "The new Prolog fact to assert in its place", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "upsert-fact",
        .mcp_name = "upsert_fact",
        .description = "Insert or replace a Prolog fact",
        .build = &upsert_fact.tool,
        .params = &.{
            .{ .mcp_key = "fact", .help = "The Prolog fact to upsert (replaces clauses with same functor and first arg)", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "assume-fact",
        .mcp_name = "assume_fact",
        .description = "Assert a fact under a named assumption (TMS-tracked)",
        .build = &assume_fact.tool,
        .params = &.{
            .{ .mcp_key = "fact", .help = "The Prolog fact to assert under the assumption", .required = true, .positional = true },
            .{ .mcp_key = "assumption", .help = "The assumption name (lowercase, alphanumeric with underscores)", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "retract-assumption",
        .mcp_name = "retract_assumption",
        .description = "Retract an assumption and propagate removal",
        .build = &retract_assumption.tool,
        .params = &.{
            .{ .mcp_key = "assumption", .help = "The assumption name to retract", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "get-belief-status",
        .mcp_name = "get_belief_status",
        .description = "Query whether a belief is currently supported",
        .build = &get_belief_status.tool,
        .params = &.{
            .{ .mcp_key = "fact", .help = "The Prolog fact to check belief status for", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "get-justification",
        .mcp_name = "get_justification",
        .description = "Return all facts supported by a given assumption",
        .build = &get_justification.tool,
        .params = &.{
            .{ .mcp_key = "assumption", .help = "The assumption name to get justifications for", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "list-assumptions",
        .mcp_name = "list_assumptions",
        .description = "Return all registered named assumptions",
        .build = &list_assumptions.tool,
        .params = &.{
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "retract-assumptions",
        .mcp_name = "retract_assumptions",
        .description = "Retract all assumptions matching a glob pattern",
        .build = &retract_assumptions.tool,
        .params = &.{
            .{ .mcp_key = "pattern", .help = "Glob-style pattern to match assumption names (e.g. 'hyp_*')", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (default: 'default')", .required = false },
        },
    },
    .{
        .cli_name = "save-snapshot",
        .mcp_name = "save_snapshot",
        .description = "Persist the knowledge base to a named snapshot file",
        .build = &save_snapshot.tool,
        .params = &.{
            .{ .mcp_key = "name", .help = "The name for the snapshot file", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "restore-snapshot",
        .mcp_name = "restore_snapshot",
        .description = "Restore the knowledge base from a named snapshot",
        .build = &restore_snapshot.tool,
        .params = &.{
            .{ .mcp_key = "name", .help = "The name of the snapshot to restore", .required = true },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "list-snapshots",
        .mcp_name = "list_snapshots",
        .description = "List all available knowledge base snapshots",
        .build = &list_snapshots.tool,
        .params = &.{
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
        },
    },
    .{
        .cli_name = "get-persistence-status",
        .mcp_name = "get_persistence_status",
        .description = "Query persistence subsystem health and status",
        .build = &buildGetPersistenceStatus,
        .params = &.{},
    },
    .{
        .cli_name = "create-memory",
        .mcp_name = "create_memory",
        .description = "Create a new named memory module with an isolated Prolog namespace",
        .build = &create_memory.tool,
        .params = &.{
            .{ .mcp_key = "name", .help = "Memory name (lowercase, alphanumeric with underscores)", .required = true },
            .{ .mcp_key = "scope", .help = "Memory scope: project or global (default: project)", .required = false },
        },
    },
    .{
        .cli_name = "mount-memory",
        .mcp_name = "mount_memory",
        .description = "Mount an existing named memory module into the active engine",
        .build = &mount_memory.tool,
        .params = &.{
            .{ .mcp_key = "name", .help = "Memory name to mount", .required = true },
            .{ .mcp_key = "mode", .help = "Mount mode: rw or ro (default: rw)", .required = false },
        },
    },
    .{
        .cli_name = "unmount-memory",
        .mcp_name = "unmount_memory",
        .description = "Unmount a named memory module from the active engine",
        .build = &unmount_memory.tool,
        .params = &.{
            .{ .mcp_key = "name", .help = "Memory name to unmount", .required = true },
        },
    },
    .{
        .cli_name = "list-memories",
        .mcp_name = "list_memories",
        .description = "List all known memory modules with their scope, mode, and mount status",
        .build = &buildListMemories,
        .params = &.{},
    },
    .{
        .cli_name = "get-kb-overview",
        .mcp_name = "get_kb_overview",
        .description = "Single-call overview of the knowledge base: predicates, assumptions, snapshots, persistence",
        .build = &get_kb_overview.tool,
        .params = &.{
            .{ .mcp_key = "sample_size", .help = "Max sample clauses to return per predicate (default 2, clamped to [0, 50])", .required = false, .kind = .integer },
        },
    },
    .{
        .cli_name = "find-predicate-references",
        .mcp_name = "find_predicate_references",
        .description = "Find all clauses referencing a target predicate, walking rule bodies for meta-call nesting",
        .build = &find_predicate_references.tool,
        .params = &.{
            .{ .mcp_key = "functor", .help = "Predicate functor name", .required = true },
            .{ .mcp_key = "arity", .help = "Predicate arity (optional, omit to match all arities)", .required = false, .kind = .integer },
            .{ .mcp_key = "memory", .help = "Memory segment name (optional, defaults to 'default')", .required = false },
            .{ .mcp_key = "include_cross_memory_refs", .help = "Include cross-memory references (optional, defaults to true)", .required = false, .kind = .string }, // CLI path sends "true"/"false" string; MCP path sends JSON boolean directly
        },
    },
    .{
        .cli_name = "rename-predicate",
        .mcp_name = "rename_predicate",
        .description = "Rename a predicate across the knowledge base. Rewrites all facts, rule bodies, and truth maintenance justifications.",
        .build = &rename_predicate.tool,
        .params = &.{
            .{ .mcp_key = "old_functor", .help = "The functor name to rename", .required = true },
            .{ .mcp_key = "new_functor", .help = "The new functor name", .required = true },
            .{ .mcp_key = "arity", .help = "The arity to rename (optional; if omitted and multiple arities exist, an error is returned)", .required = false, .kind = .integer },
            .{ .mcp_key = "memory", .help = "Target memory segment (optional, defaults to default memory)", .required = false },
            .{ .mcp_key = "dry_run", .help = "Preview the changes without applying them (optional, defaults to false)", .required = false, .kind = .string },
            .{ .mcp_key = "propagate_cross_memory_refs", .help = "Propagate rename across memory boundaries (optional, defaults to false)", .required = false, .kind = .string },
        },
    },
    .{
        .cli_name = "check-kb-initialized",
        .mcp_name = "check_kb_initialized",
        .description = "Diagnose knowledge-base initialization for a project",
        .build = &check_kb_initialized.tool,
        .params = &.{
            .{ .mcp_key = "project_root", .help = "Optional project root to inspect", .required = false },
        },
    },
};

/// Comptime-friendly view of the registry, used by app.zig to inline-instantiate
/// `ToolCommand(def)` for each entry. The runtime `all()` helper still exists
/// for non-comptime callers.
pub const tool_defs_for_app = tool_defs;

pub fn all() []const ToolDef {
    return &tool_defs;
}

test "registry exposes every declared tool exactly once" {
    const tools = all();
    for (tools, 0..) |tool, index| {
        for (tools[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, tool.mcp_name, other.mcp_name));
            try std.testing.expect(!std.mem.eql(u8, tool.cli_name, other.cli_name));
        }
    }
}

test "check-kb-initialized registry entry exposes the MCP and CLI contract" {
    var matches: usize = 0;

    for (all()) |def| {
        if (!std.mem.eql(u8, def.mcp_name, "check_kb_initialized")) continue;

        matches += 1;
        try std.testing.expectEqualStrings("check-kb-initialized", def.cli_name);
        try std.testing.expectEqual(@intFromPtr(&check_kb_initialized.tool), @intFromPtr(def.build));
        try std.testing.expectEqual(@as(usize, 1), def.params.len);

        const param = def.params[0];
        try std.testing.expectEqualStrings("project_root", param.mcp_key);
        try std.testing.expectEqual(ParamKind.string, param.kind);
        try std.testing.expect(!param.required);
        try std.testing.expect(!param.positional);
        try std.testing.expectEqual(@as(?u8, null), param.short);
    }

    try std.testing.expectEqual(@as(usize, 1), matches);
}

test "echo build returns tool with mcp name echo" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (tool_defs) |def| {
        if (std.mem.eql(u8, def.cli_name, "echo")) {
            const t = try def.build(arena.allocator());
            try std.testing.expectEqualStrings("echo", t.name);
            return;
        }
    }
    return error.ToolNotFound;
}

test "registry composition directly calls migrated public builders" {
    const expected = .{
        .{ "get-knowledge-schema", &get_knowledge_schema.tool },
        .{ "list-assumptions", &list_assumptions.tool },
        .{ "list-snapshots", &list_snapshots.tool },
    };

    inline for (expected) |entry| {
        for (all()) |def| {
            if (!std.mem.eql(u8, def.cli_name, entry[0])) continue;
            try std.testing.expectEqual(@intFromPtr(entry[1]), @intFromPtr(def.build));
            break;
        } else return error.ToolNotFound;
    }
}

test "remember-fact build returns tool with mcp name remember_fact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (tool_defs) |def| {
        if (std.mem.eql(u8, def.cli_name, "remember-fact")) {
            const t = try def.build(arena.allocator());
            try std.testing.expectEqualStrings("remember_fact", t.name);
            return;
        }
    }
    return error.ToolNotFound;
}

test "params declared for representative tools" {
    const tools = all();
    for (tools) |def| {
        if (std.mem.eql(u8, def.cli_name, "remember-fact")) {
            try std.testing.expectEqual(@as(usize, 2), def.params.len);
            try std.testing.expectEqualStrings("fact", def.params[0].mcp_key);
            try std.testing.expect(def.params[0].required);
            try std.testing.expectEqual(ParamKind.string, def.params[0].kind);
            try std.testing.expectEqualStrings("memory", def.params[1].mcp_key);
            try std.testing.expect(!def.params[1].required);
        } else if (std.mem.eql(u8, def.cli_name, "define-rule")) {
            try std.testing.expectEqual(@as(usize, 3), def.params.len);
            try std.testing.expectEqualStrings("head", def.params[0].mcp_key);
            try std.testing.expect(def.params[0].positional);
            try std.testing.expectEqualStrings("body", def.params[1].mcp_key);
            try std.testing.expect(!def.params[1].positional);
            try std.testing.expectEqualStrings("memory", def.params[2].mcp_key);
        } else if (std.mem.eql(u8, def.cli_name, "explain-why")) {
            try std.testing.expectEqual(@as(usize, 3), def.params.len);
            try std.testing.expectEqualStrings("max_depth", def.params[1].mcp_key);
            try std.testing.expectEqual(ParamKind.integer, def.params[1].kind);
            try std.testing.expect(!def.params[1].required);
            try std.testing.expectEqualStrings("memory", def.params[2].mcp_key);
        } else if (std.mem.eql(u8, def.cli_name, "list-assumptions")) {
            try std.testing.expectEqual(@as(usize, 1), def.params.len);
            try std.testing.expectEqualStrings("memory", def.params[0].mcp_key);
        } else if (std.mem.eql(u8, def.cli_name, "assume-fact")) {
            try std.testing.expectEqual(@as(usize, 3), def.params.len);
            try std.testing.expectEqualStrings("fact", def.params[0].mcp_key);
            try std.testing.expect(def.params[0].positional);
            try std.testing.expectEqualStrings("memory", def.params[2].mcp_key);
        }
    }
}

test "get-knowledge-schema ToolDef declares optional string memory CLI parameter" {
    for (all()) |def| {
        if (!std.mem.eql(u8, def.cli_name, "get-knowledge-schema")) continue;
        try std.testing.expectEqual(@as(usize, 1), def.params.len);
        try std.testing.expectEqualStrings("memory", def.params[0].mcp_key);
        try std.testing.expectEqual(ParamKind.string, def.params[0].kind);
        try std.testing.expect(!def.params[0].required);
        return;
    }
    return error.ToolNotFound;
}

const affected_memory_tool_names = &[_][]const u8{
    "query_logic",          "explain_why",       "trace_dependency",
    "verify_consistency",   "get_belief_status", "get_justification",
    "save_snapshot",        "restore_snapshot",  "list_assumptions",
    "get_knowledge_schema", "list_snapshots",
};

test "affected memory-aware tool inventory is complete and unique" {
    try std.testing.expectEqual(@as(usize, 11), affected_memory_tool_names.len);
    for (affected_memory_tool_names, 0..) |mcp_name, index| {
        for (affected_memory_tool_names[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, mcp_name, other));
        }
        for (all()) |def| {
            if (!std.mem.eql(u8, def.mcp_name, mcp_name)) continue;
            for (def.params) |param| {
                if (std.mem.eql(u8, param.mcp_key, "memory")) break;
            } else return error.MissingMemoryParameter;
            break;
        } else return error.ToolNotFound;
    }
}

test "every registry tool declaring CLI memory has matching optional string MCP schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for (all()) |def| {
        const memory_param = for (def.params) |param| {
            if (std.mem.eql(u8, param.mcp_key, "memory")) break param;
        } else continue;
        try std.testing.expectEqual(ParamKind.string, memory_param.kind);
        try std.testing.expect(!memory_param.required);

        const built = try def.build(arena.allocator());
        const schema = built.inputSchema orelse return error.MissingSchema;
        const properties = schema.properties orelse return error.MissingProperties;
        const properties_object = switch (properties) {
            .object => |object| object,
            else => return error.InvalidProperties,
        };
        const memory = properties_object.get("memory") orelse return error.MissingMemoryProperty;
        const memory_object = switch (memory) {
            .object => |object| object,
            else => return error.InvalidMemoryProperty,
        };
        const memory_type = memory_object.get("type") orelse return error.MissingMemoryType;
        try std.testing.expectEqualStrings("string", memory_type.string);
        for (schema.required orelse &.{}) |required| {
            try std.testing.expect(!std.mem.eql(u8, required, "memory"));
        }
    }
}

test "affected memory-aware tools use the canonical memory description" {
    const description = "Target memory segment (optional, defaults to default memory)";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for (affected_memory_tool_names) |mcp_name| {
        for (all()) |def| {
            if (!std.mem.eql(u8, def.mcp_name, mcp_name)) continue;
            const memory_param = for (def.params) |param| {
                if (std.mem.eql(u8, param.mcp_key, "memory")) break param;
            } else return error.MissingMemoryParameter;
            try std.testing.expectEqualStrings(description, memory_param.help);

            const built = try def.build(arena.allocator());
            const schema = built.inputSchema orelse return error.MissingSchema;
            const properties = schema.properties orelse return error.MissingProperties;
            const properties_object = switch (properties) {
                .object => |object| object,
                else => return error.InvalidProperties,
            };
            const memory = properties_object.get("memory") orelse return error.MissingMemoryProperty;
            const memory_object = switch (memory) {
                .object => |object| object,
                else => return error.InvalidMemoryProperty,
            };
            const actual = memory_object.get("description") orelse return error.MissingMemoryDescription;
            try std.testing.expectEqualStrings(description, actual.string);
            break;
        } else return error.ToolNotFound;
    }
}

test "every MCP memory property has matching CLI memory metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for (all()) |def| {
        const built = try def.build(arena.allocator());
        const schema = built.inputSchema orelse continue;
        const properties = schema.properties orelse continue;
        const properties_object = switch (properties) {
            .object => |object| object,
            else => continue,
        };
        if (properties_object.get("memory") == null) continue;

        for (def.params) |param| {
            if (!std.mem.eql(u8, param.mcp_key, "memory")) continue;
            try std.testing.expectEqual(ParamKind.string, param.kind);
            try std.testing.expect(!param.required);
            break;
        } else return error.MissingMemoryParameter;
    }
}

test "echo and get_persistence_status do not have memory param" {
    const excluded_tools = &[_][]const u8{ "echo", "get-persistence-status" };
    const tools = all();
    for (excluded_tools) |expected_name| {
        for (tools) |def| {
            if (std.mem.eql(u8, def.cli_name, expected_name)) {
                for (def.params) |p| {
                    try std.testing.expect(!std.mem.eql(u8, p.mcp_key, "memory"));
                }
                break;
            }
        }
    }
}

test "get-kb-overview build returns tool with mcp name get_kb_overview" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (tool_defs) |def| {
        if (std.mem.eql(u8, def.cli_name, "get-kb-overview")) {
            const t = try def.build(arena.allocator());
            try std.testing.expectEqualStrings("get_kb_overview", t.name);
            return;
        }
    }
    return error.ToolNotFound;
}

test "get-kb-overview ToolDef has sample_size integer param not required" {
    const tools = all();
    for (tools) |def| {
        if (std.mem.eql(u8, def.cli_name, "get-kb-overview")) {
            try std.testing.expectEqual(@as(usize, 1), def.params.len);
            try std.testing.expectEqualStrings("sample_size", def.params[0].mcp_key);
            try std.testing.expectEqual(ParamKind.integer, def.params[0].kind);
            try std.testing.expect(!def.params[0].required);
            return;
        }
    }
    return error.ToolNotFound;
}

test "get-kb-overview pending exception has neither MCP nor CLI memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    for (all()) |def| {
        if (!std.mem.eql(u8, def.cli_name, "get-kb-overview")) continue;
        for (def.params) |param| {
            try std.testing.expect(!std.mem.eql(u8, param.mcp_key, "memory"));
        }

        const built = try def.build(arena.allocator());
        const schema = built.inputSchema orelse return error.MissingSchema;
        const properties = schema.properties orelse return error.MissingProperties;
        const properties_object = switch (properties) {
            .object => |object| object,
            else => return error.InvalidProperties,
        };
        try std.testing.expect(properties_object.get("memory") == null);
        return;
    }
    return error.ToolNotFound;
}

test "find-predicate-references build returns tool with mcp name find_predicate_references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (tool_defs) |def| {
        if (std.mem.eql(u8, def.cli_name, "find-predicate-references")) {
            const t = try def.build(arena.allocator());
            try std.testing.expectEqualStrings("find_predicate_references", t.name);
            return;
        }
    }
    return error.ToolNotFound;
}

test "find-predicate-references ToolDef has 4 params with correct kinds and requirements" {
    const tools = all();
    for (tools) |def| {
        if (std.mem.eql(u8, def.cli_name, "find-predicate-references")) {
            try std.testing.expectEqual(@as(usize, 4), def.params.len);
            try std.testing.expectEqualStrings("functor", def.params[0].mcp_key);
            try std.testing.expect(def.params[0].required);
            try std.testing.expectEqual(ParamKind.string, def.params[0].kind);
            try std.testing.expectEqualStrings("arity", def.params[1].mcp_key);
            try std.testing.expect(!def.params[1].required);
            try std.testing.expectEqual(ParamKind.integer, def.params[1].kind);
            try std.testing.expectEqualStrings("memory", def.params[2].mcp_key);
            try std.testing.expect(!def.params[2].required);
            try std.testing.expectEqual(ParamKind.string, def.params[2].kind);
            try std.testing.expectEqualStrings("include_cross_memory_refs", def.params[3].mcp_key);
            try std.testing.expect(!def.params[3].required);
            try std.testing.expectEqual(ParamKind.string, def.params[3].kind);
            return;
        }
    }
    return error.ToolNotFound;
}

test "rename-predicate build returns tool with mcp name rename_predicate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (tool_defs) |def| {
        if (std.mem.eql(u8, def.cli_name, "rename-predicate")) {
            const t = try def.build(arena.allocator());
            try std.testing.expectEqualStrings("rename_predicate", t.name);
            return;
        }
    }
    return error.ToolNotFound;
}

test "rename predicate registry exposes the stable MCP and CLI contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const tools = all();
    for (tools) |def| {
        if (std.mem.eql(u8, def.cli_name, "rename-predicate")) {
            try std.testing.expectEqualStrings("rename_predicate", def.mcp_name);
            try std.testing.expectEqual(@as(usize, 6), def.params.len);
            try std.testing.expectEqualStrings("old_functor", def.params[0].mcp_key);
            try std.testing.expect(def.params[0].required);
            try std.testing.expectEqual(ParamKind.string, def.params[0].kind);
            try std.testing.expectEqualStrings("new_functor", def.params[1].mcp_key);
            try std.testing.expect(def.params[1].required);
            try std.testing.expectEqual(ParamKind.string, def.params[1].kind);
            try std.testing.expectEqualStrings("arity", def.params[2].mcp_key);
            try std.testing.expect(!def.params[2].required);
            try std.testing.expectEqual(ParamKind.integer, def.params[2].kind);
            try std.testing.expectEqualStrings("memory", def.params[3].mcp_key);
            try std.testing.expect(!def.params[3].required);
            try std.testing.expectEqual(ParamKind.string, def.params[3].kind);
            try std.testing.expectEqualStrings("dry_run", def.params[4].mcp_key);
            try std.testing.expect(!def.params[4].required);
            try std.testing.expectEqual(ParamKind.string, def.params[4].kind);
            try std.testing.expectEqualStrings(
                "Preview the changes without applying them (optional, defaults to false)",
                def.params[4].help,
            );
            try std.testing.expectEqualStrings("propagate_cross_memory_refs", def.params[5].mcp_key);
            try std.testing.expect(!def.params[5].required);
            try std.testing.expectEqual(ParamKind.string, def.params[5].kind);
            try std.testing.expectEqualStrings(
                "Propagate rename across memory boundaries (optional, defaults to false)",
                def.params[5].help,
            );

            const built = try def.build(arena.allocator());
            const schema = built.inputSchema orelse return error.MissingSchema;
            const properties = schema.properties orelse return error.MissingProperties;
            const object = switch (properties) {
                .object => |value| value,
                else => return error.InvalidProperties,
            };
            for ([_][]const u8{ "old_functor", "new_functor", "memory" }) |key| {
                const property = object.get(key) orelse return error.MissingProperty;
                const property_object = switch (property) {
                    .object => |value| value,
                    else => return error.InvalidProperty,
                };
                try std.testing.expectEqualStrings("string", property_object.get("type").?.string);
            }
            const arity = object.get("arity") orelse return error.MissingProperty;
            try std.testing.expectEqualStrings("integer", arity.object.get("type").?.string);
            for ([_][]const u8{ "dry_run", "propagate_cross_memory_refs" }) |key| {
                const property = object.get(key) orelse return error.MissingProperty;
                try std.testing.expectEqualStrings("boolean", property.object.get("type").?.string);
            }
            return;
        }
    }
    return error.ToolNotFound;
}

test "rename-predicate cli_name is not registered with snake_case" {
    const tools = all();
    for (tools) |def| {
        try std.testing.expect(!std.mem.eql(u8, def.cli_name, "rename_predicate"));
    }
}

test "rename-predicate appears exactly once in registry" {
    const tools = all();
    var count: usize = 0;
    for (tools) |def| {
        if (std.mem.eql(u8, def.cli_name, "rename-predicate")) {
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}
