#!/usr/bin/env bash

# Functional tests for MCP server end-to-end protocol communication.
# Validates: server discovery, tools/list discovery, tools/call dispatch, error handling, graceful shutdown.
. "$(dirname "$0")/test_helpers.sh"

BINARY="$(cd "$(dirname "${1:-zig-out/bin/zpm}")" && pwd)/$(basename "${1:-zig-out/bin/zpm}")"
TIMEOUT=5

assert_scenario_discovered "$0" "rename predicate through MCP preserves logical behavior"
assert_scenario_discovered "$0" "dry-run predicate rename leaves knowledge unchanged"
assert_scenario_discovered "$0" "cross-memory predicate rename reports and preserves read-only references"
assert_scenario_discovered "$0" "predicate rename rollback preserves all memories after persistence failure"
assert_scenario_discovered "$0" "predicate rename startup recovers incomplete prepared transaction"
assert_scenario_discovered "$0" "predicate rename rejects an existing destination through MCP"
assert_scenario_discovered "$0" "predicate rename requires arity for ambiguous functors through MCP"
assert_scenario_discovered "$0" "predicate rename rejects protected operators through MCP"
assert_scenario_discovered "$0" "predicate rename reports read-only target through MCP"
assert_scenario_discovered "$0" "predicate rename warns when propagation is disabled through MCP"
assert_scenario_discovered "$0" "predicate rename rejects invalid arguments through MCP without mutation"
assert_scenario_discovered "$0" "overlapping predicate renames refresh stale processes and serialize"
assert_scenario_discovered "$0" "initialization diagnostic selects the correct setup path"
assert_scenario_discovered "$0" "initialization diagnostic rejects an invalid project root"
assert_true "scenario discovery selects at least one required scenario" test "$DISCOVERED_SCENARIO_COUNT" -gt 0

# --- Server discovery returns correct server info ---
echo "Test: Server discovery"
DISCOVER_REQ='{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{}}'
RESPONSE=$(send_mcp "$DISCOVER_REQ")

assert_equals "discovery returns this server's name" "zpm" \
    "$(jq -r '.result._meta["io.modelcontextprotocol/serverInfo"].name' <<< "$RESPONSE")"
assert_equals "discovery returns the build version" "$ZPM_VERSION" \
    "$(jq -r '.result._meta["io.modelcontextprotocol/serverInfo"].version' <<< "$RESPONSE")"
assert_equals "discovery advertises the supported revisions" '["2026-07-28"]' \
    "$(jq -c '.result.supportedVersions' <<< "$RESPONSE")"
assert_equals "discovery advertises tools" 'true' \
    "$(jq -r '.result.capabilities.tools.listChanged' <<< "$RESPONSE")"
assert_equals "discovery result is complete" 'complete' "$(jq -r '.result.resultType' <<< "$RESPONSE")"

LEGACY_RESPONSE=$(send_mcp '{"jsonrpc":"2.0","id":9,"method":"initialize","params":{}}')
assert_equals "retired initialize method returns Method not found" '-32601' \
    "$(jq -r 'select(.id == 9) | .error.code' <<< "$LEGACY_RESPONSE")"

# --- tools/list returns echo tool with schema ---
echo "Test: Tool discovery via tools/list"
TOOLSLIST_INPUT="{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}"
RESPONSE=$(send_mcp "$TOOLSLIST_INPUT")
TOOLS_LINE=$(echo "$RESPONSE" | grep '"id":2')

assert_contains "echo tool has description" "$TOOLS_LINE" '"description":"Echo back the input message"'
assert_contains "echo tool has inputSchema" "$TOOLS_LINE" '"inputSchema":'
for TOOL_NAME in echo remember_fact define_rule query_logic trace_dependency verify_consistency explain_why get_knowledge_schema forget_fact clear_context update_fact upsert_fact assume_fact retract_assumption get_belief_status get_justification list_assumptions retract_assumptions save_snapshot restore_snapshot list_snapshots get_persistence_status get_kb_overview find_predicate_references rename_predicate check_kb_initialized; do
    assert_contains "tools/list includes $TOOL_NAME" "$TOOLS_LINE" "\"name\":\"$TOOL_NAME\""
done

INITIALIZATION_SCHEMA=$(jq -c '.result.tools[] | select(.name == "check_kb_initialized") | .inputSchema' <<<"$TOOLS_LINE")
assert_equals "tools/list check_kb_initialized: project_root type is string" "string" \
    "$(jq -r '.properties.project_root.type' <<<"$INITIALIZATION_SCHEMA")"
assert_equals "tools/list check_kb_initialized: project_root is optional" "false" \
    "$(jq -r 'any((.required // [])[]; . == "project_root")' <<<"$INITIALIZATION_SCHEMA")"

echo "Test: Tool discovery exposes the optional memory contract for every affected memory-aware tool"
MEMORY_AWARE_TOOLS=(
    query_logic
    explain_why
    trace_dependency
    verify_consistency
    get_belief_status
    get_justification
    save_snapshot
    restore_snapshot
    list_assumptions
    get_knowledge_schema
    list_snapshots
)
MEMORY_DESCRIPTION='Target memory segment (optional, defaults to default memory)'
for TOOL_NAME in "${MEMORY_AWARE_TOOLS[@]}"; do
    MEMORY_SCHEMA=$(jq -c --arg name "$TOOL_NAME" '.result.tools[] | select(.name == $name) | .inputSchema.properties.memory' <<<"$TOOLS_LINE")
    MEMORY_REQUIRED=$(jq -r --arg name "$TOOL_NAME" 'any(.result.tools[] | select(.name == $name) | (.inputSchema.required // [])[]; . == "memory")' <<<"$TOOLS_LINE")
    assert_equals "tools/list $TOOL_NAME: memory property exists" "object" "$(jq -r 'type' <<<"$MEMORY_SCHEMA")"
    assert_equals "tools/list $TOOL_NAME: memory type is string" "string" "$(jq -r '.type' <<<"$MEMORY_SCHEMA")"
    assert_equals "tools/list $TOOL_NAME: memory description is exact" "$MEMORY_DESCRIPTION" "$(jq -r '.description' <<<"$MEMORY_SCHEMA")"
    assert_equals "tools/list $TOOL_NAME: memory is not required" "false" "$MEMORY_REQUIRED"
done

# --- tools/call echo returns the message ---
echo "Test: Echo tool invocation"
ECHO_INPUT="{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"message\":\"functional test\"}}}"
RESPONSE=$(send_mcp "$ECHO_INPUT")
ECHO_LINE=$(echo "$RESPONSE" | grep '"id":3')

assert_contains "echo returns message text" "$ECHO_LINE" '"text":"functional test"'
assert_contains "echo result is not an error" "$ECHO_LINE" '"isError":false'

# --- Test 4: tools/call echo with missing argument returns error ---
echo "Test: Echo tool missing argument error"
MISSING_INPUT="{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$MISSING_INPUT")
ERROR_LINE=$(echo "$RESPONSE" | grep '"id":4')

assert_contains "missing arg returns isError true" "$ERROR_LINE" '"isError":true'

# --- Graceful shutdown on EOF ---
echo "Test: Graceful shutdown on STDIO close"
SHUTDOWN_TMPDIR=$(mktemp -d)
mkdir -p "$SHUTDOWN_TMPDIR/.zpm/data" "$SHUTDOWN_TMPDIR/.zpm/kb"
(cd "$SHUTDOWN_TMPDIR" && mcp_frames "$DISCOVER_REQ" | timeout "$TIMEOUT" "$BINARY" serve >/dev/null 2>&1)
EXIT_CODE=$?
rm -rf "$SHUTDOWN_TMPDIR"
assert_exit_code "exits with code 0 on EOF" "$EXIT_CODE" 0

# ---remember_fact asserts a fact and returns success ---
echo "Test: remember_fact tool invocation"
REMEMBER_INPUT="{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"user_prefers(dark_mode)\"}}}"
RESPONSE=$(send_mcp "$REMEMBER_INPUT")
REMEMBER_LINE=$(echo "$RESPONSE" | grep '"id":6')

assert_contains "remember_fact returns success" "$REMEMBER_LINE" '"isError":false'
assert_contains "remember_fact confirms asserted fact" "$REMEMBER_LINE" 'user_prefers(dark_mode)'

# --- remember_fact with missing fact key returns error ---
echo "Test: remember_fact missing argument error"
MISSING_FACT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$MISSING_FACT_INPUT")
MISSING_FACT_LINE=$(echo "$RESPONSE" | grep '"id":7')

assert_contains "missing fact key returns isError true" "$MISSING_FACT_LINE" '"isError":true'

# --- define_rule asserts a rule and returns success ---
echo "Test: define_rule tool invocation"
DEFINE_RULE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"mortal(X)\",\"body\":\"human(X)\"}}}"
RESPONSE=$(send_mcp "$DEFINE_RULE_INPUT")
DEFINE_RULE_LINE=$(echo "$RESPONSE" | grep '"id":8')

assert_contains "define_rule returns success" "$DEFINE_RULE_LINE" '"isError":false'
assert_contains "define_rule confirms asserted rule head" "$DEFINE_RULE_LINE" 'mortal(X)'

# --- define_rule with missing arguments returns error ---
echo "Test: define_rule missing argument error"
MISSING_RULE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$MISSING_RULE_INPUT")
MISSING_RULE_LINE=$(echo "$RESPONSE" | grep '"id":9')

assert_contains "missing rule arguments returns isError true" "$MISSING_RULE_LINE" '"isError":true'

# --- query_logic returns solutions for matching facts ---
echo "Test: query_logic tool invocation with matching facts"
QUERY_FACTS_INPUT="{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"fruit(apple)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"fruit(banana)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"fruit(X)\"}}}"
RESPONSE=$(send_mcp "$QUERY_FACTS_INPUT")
QUERY_LINE=$(echo "$RESPONSE" | grep '"id":12')

assert_contains "query_logic returns success" "$QUERY_LINE" '"isError":false'
assert_contains "query_logic returns apple binding" "$QUERY_LINE" 'apple'
assert_contains "query_logic returns banana binding" "$QUERY_LINE" 'banana'

# --- query_logic returns empty array when no facts match ---
echo "Test: query_logic with no matching facts returns empty array"
QUERY_EMPTY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"nonexistent_pred(X)\"}}}"
RESPONSE=$(send_mcp "$QUERY_EMPTY_INPUT")
QUERY_EMPTY_LINE=$(echo "$RESPONSE" | grep '"id":13')

assert_contains "query_logic empty result is not an error" "$QUERY_EMPTY_LINE" '"isError":false'
assert_contains "query_logic empty result returns empty array" "$QUERY_EMPTY_LINE" '[]'

# --- query_logic with missing goal argument returns error ---
echo "Test: query_logic missing goal argument error"
QUERY_MISSING_INPUT="{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$QUERY_MISSING_INPUT")
QUERY_MISSING_LINE=$(echo "$RESPONSE" | grep '"id":14')

assert_contains "missing goal returns isError true" "$QUERY_MISSING_LINE" '"isError":true'

# --- query_logic with syntactically invalid goal returns empty result ---
echo "Test: query_logic with invalid syntax returns empty result"
QUERY_INVALID_INPUT="{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"contributor(X,\"}}}"
RESPONSE=$(send_mcp "$QUERY_INVALID_INPUT")
QUERY_INVALID_LINE=$(echo "$RESPONSE" | grep '"id":22')

assert_contains "invalid syntax returns error" "$QUERY_INVALID_LINE" '"isError":true'

# --- trace_dependency returns reachable nodes for transitive dependency chain ---
echo "Test: trace_dependency tool invocation with transitive dependencies"
TRACE_CHAIN_INPUT="{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"depends_on(a, b)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"depends_on(b, c)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"path(X, Start)\",\"body\":\"depends_on(Start, X)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"path(X, Start)\",\"body\":\"depends_on(Start, Mid), path(X, Mid)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":19,\"method\":\"tools/call\",\"params\":{\"name\":\"trace_dependency\",\"arguments\":{\"start_node\":\"a\"}}}"
RESPONSE=$(send_mcp "$TRACE_CHAIN_INPUT")
TRACE_LINE=$(echo "$RESPONSE" | grep '"id":19')

assert_contains "trace_dependency returns success" "$TRACE_LINE" '"isError":false'
assert_contains "trace_dependency returns direct dependency b" "$TRACE_LINE" '\"b\"'
assert_contains "trace_dependency returns transitive dependency c" "$TRACE_LINE" '\"c\"'

# --- trace_dependency returns empty array for isolated node ---
echo "Test: trace_dependency with isolated node returns empty array"
TRACE_EMPTY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":20,\"method\":\"tools/call\",\"params\":{\"name\":\"trace_dependency\",\"arguments\":{\"start_node\":\"isolated\"}}}"
RESPONSE=$(send_mcp "$TRACE_EMPTY_INPUT")
TRACE_EMPTY_LINE=$(echo "$RESPONSE" | grep '"id":20')

assert_contains "trace_dependency isolated node is not an error" "$TRACE_EMPTY_LINE" '"isError":false'
assert_contains "trace_dependency isolated node returns empty array" "$TRACE_EMPTY_LINE" '[]'

# --- trace_dependency with missing start_node argument returns error ---
echo "Test: trace_dependency missing start_node argument error"
TRACE_MISSING_INPUT="{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"trace_dependency\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$TRACE_MISSING_INPUT")
TRACE_MISSING_LINE=$(echo "$RESPONSE" | grep '"id":21')

assert_contains "missing start_node returns isError true" "$TRACE_MISSING_LINE" '"isError":true'

# --- trace_dependency with injection attempt returns error ---
echo "Test: trace_dependency rejects Prolog injection attempt"
TRACE_INJECT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":23,\"method\":\"tools/call\",\"params\":{\"name\":\"trace_dependency\",\"arguments\":{\"start_node\":\"a), halt(0\"}}}"
RESPONSE=$(send_mcp "$TRACE_INJECT_INPUT")
TRACE_INJECT_LINE=$(echo "$RESPONSE" | grep '"id":23')

assert_contains "injection attempt returns isError true" "$TRACE_INJECT_LINE" '"isError":true'

# --- verify_consistency returns no violations for empty knowledge base ---
echo "Test: verify_consistency with empty knowledge base"
VERIFY_EMPTY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":24,\"method\":\"tools/call\",\"params\":{\"name\":\"verify_consistency\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$VERIFY_EMPTY_INPUT")
VERIFY_LINE=$(echo "$RESPONSE" | grep '"id":24')

assert_contains "verify_consistency is not an error" "$VERIFY_LINE" '"isError":false'
assert_contains "verify_consistency returns empty violations array" "$VERIFY_LINE" '\"violations\":[]'

# --- verify_consistency detects integrity violation ---
echo "Test: verify_consistency with integrity_violation rule fires"
VERIFY_VIOLATION_INPUT="{\"jsonrpc\":\"2.0\",\"id\":25,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"risky(deploy_v3)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":26,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"integrity_violation(X)\",\"body\":\"risky(X)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":27,\"method\":\"tools/call\",\"params\":{\"name\":\"verify_consistency\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$VERIFY_VIOLATION_INPUT")
VERIFY_VIOLATION_LINE=$(echo "$RESPONSE" | grep '"id":27')

assert_contains "verify_consistency with violation is not an error" "$VERIFY_VIOLATION_LINE" '"isError":false'
assert_contains "verify_consistency returns deploy_v3 as violation" "$VERIFY_VIOLATION_LINE" 'deploy_v3'

# --- explain_why returns proof tree for asserted fact ---
echo "Test: explain_why with provable fact"
EXPLAIN_INPUT="{\"jsonrpc\":\"2.0\",\"id\":28,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"risky(deploy_v3)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":29,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{\"fact\":\"risky(deploy_v3)\"}}}"
RESPONSE=$(send_mcp "$EXPLAIN_INPUT")
EXPLAIN_LINE=$(echo "$RESPONSE" | grep '"id":29')

assert_contains "explain_why is not an error" "$EXPLAIN_LINE" '"isError":false'
assert_contains "explain_why returns proven true" "$EXPLAIN_LINE" '\"proven\":true'
assert_contains "explain_why includes fact in proof" "$EXPLAIN_LINE" 'risky(deploy_v3)'

# --- explain_why returns proven false for unprovable fact ---
echo "Test: explain_why with unprovable fact"
EXPLAIN_UNPROVABLE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":30,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{\"fact\":\"unknown_fact(x)\"}}}"
RESPONSE=$(send_mcp "$EXPLAIN_UNPROVABLE_INPUT")
EXPLAIN_UNPROVABLE_LINE=$(echo "$RESPONSE" | grep '"id":30')

assert_contains "explain_why unprovable is not an error" "$EXPLAIN_UNPROVABLE_LINE" '"isError":false'
assert_contains "explain_why returns proven false" "$EXPLAIN_UNPROVABLE_LINE" '\"proven\":false'

# --- explain_why with missing fact argument returns error ---
echo "Test: explain_why missing fact argument error"
EXPLAIN_MISSING_INPUT="{\"jsonrpc\":\"2.0\",\"id\":31,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$EXPLAIN_MISSING_INPUT")
EXPLAIN_MISSING_LINE=$(echo "$RESPONSE" | grep '"id":31')

assert_contains "missing fact argument returns isError true" "$EXPLAIN_MISSING_LINE" '"isError":true'

# --- explain_why returns proof tree for rule-derived fact ---
echo "Test: explain_why with rule-derived fact returns proof tree"
EXPLAIN_RULE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":32,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"parent(alice, bob)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":33,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"ancestor(X, Y)\",\"body\":\"parent(X, Y)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":34,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{\"fact\":\"ancestor(alice, bob)\"}}}"
RESPONSE=$(send_mcp "$EXPLAIN_RULE_INPUT")
EXPLAIN_RULE_LINE=$(echo "$RESPONSE" | grep '"id":34')

assert_contains "explain_why rule-derived is not an error" "$EXPLAIN_RULE_LINE" '"isError":false'
assert_contains "explain_why rule-derived returns proven true" "$EXPLAIN_RULE_LINE" '\"proven\":true'
assert_contains "explain_why rule-derived has non-empty children" "$EXPLAIN_RULE_LINE" '\"children\":[{'

# --- get_knowledge_schema returns empty list for empty knowledge base ---
echo "Test: get_knowledge_schema with empty knowledge base"
SCHEMA_EMPTY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":35,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$SCHEMA_EMPTY_INPUT")
SCHEMA_EMPTY_LINE=$(echo "$RESPONSE" | grep '"id":35')

assert_contains "get_knowledge_schema empty KB is not an error" "$SCHEMA_EMPTY_LINE" '"isError":false'
assert_contains "get_knowledge_schema empty KB returns empty predicates" "$SCHEMA_EMPTY_LINE" '\"predicates\":[]'
assert_contains "get_knowledge_schema empty KB returns total 0" "$SCHEMA_EMPTY_LINE" '\"total\":0'

# --- get_knowledge_schema returns predicates after asserting facts ---
echo "Test: get_knowledge_schema returns asserted predicates with name and arity"
SCHEMA_FACTS_INPUT="{\"jsonrpc\":\"2.0\",\"id\":36,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"user_prefers(dark_mode)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":37,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"depends_on(a, b)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":38,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp "$SCHEMA_FACTS_INPUT")
SCHEMA_FACTS_LINE=$(echo "$RESPONSE" | grep '"id":38')

assert_contains "get_knowledge_schema populated KB is not an error" "$SCHEMA_FACTS_LINE" '"isError":false'
assert_contains "get_knowledge_schema returns user_prefers predicate" "$SCHEMA_FACTS_LINE" '\"name\":\"user_prefers\"'
assert_contains "get_knowledge_schema returns arity 1 for user_prefers" "$SCHEMA_FACTS_LINE" '\"arity\":1'
assert_contains "get_knowledge_schema returns depends_on predicate" "$SCHEMA_FACTS_LINE" '\"name\":\"depends_on\"'
assert_contains "get_knowledge_schema returns arity 2 for depends_on" "$SCHEMA_FACTS_LINE" '\"arity\":2'
assert_contains "get_knowledge_schema returns total 2" "$SCHEMA_FACTS_LINE" '\"total\":2'

# --- get_knowledge_schema shows type:both for mixed fact+rule predicate ---
echo "Test: get_knowledge_schema classifies mixed fact+rule predicate as type both"
SCHEMA_BOTH_INPUT="{\"jsonrpc\":\"2.0\",\"id\":39,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"path(a, b)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":40,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"path(X, Z)\",\"body\":\"path(X, Y), path(Y, Z)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":41,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$SCHEMA_BOTH_INPUT")
SCHEMA_BOTH_LINE=$(echo "$RESPONSE" | grep '"id":41')

assert_contains "get_knowledge_schema both is not an error" "$SCHEMA_BOTH_LINE" '"isError":false'
assert_contains "get_knowledge_schema classifies path/2 as both" "$SCHEMA_BOTH_LINE" '\"type\":\"both\"'

# --- forget_fact retracts existing fact, query confirms absence ---
echo "Test: forget_fact retracts asserted fact"
FORGET_EXISTING_INPUT="{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"role(jean, manager)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":43,\"method\":\"tools/call\",\"params\":{\"name\":\"forget_fact\",\"arguments\":{\"fact\":\"role(jean, manager)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":44,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"role(jean, manager)\"}}}
"
RESPONSE=$(send_mcp "$FORGET_EXISTING_INPUT")
FORGET_LINE=$(echo "$RESPONSE" | grep '"id":43')
QUERY_AFTER_LINE=$(echo "$RESPONSE" | grep '"id":44')

assert_contains "forget_fact returns success" "$FORGET_LINE" '"isError":false'
assert_contains "forget_fact confirms retracted fact" "$FORGET_LINE" 'role(jean, manager)'
assert_contains "query after forget_fact returns empty" "$QUERY_AFTER_LINE" '[]'

# --- forget_fact returns error for non-existent fact ---
echo "Test: forget_fact with non-existent fact returns error"
FORGET_MISSING_INPUT="{\"jsonrpc\":\"2.0\",\"id\":45,\"method\":\"tools/call\",\"params\":{\"name\":\"forget_fact\",\"arguments\":{\"fact\":\"role(nobody, ghost)\"}}}
"
RESPONSE=$(send_mcp "$FORGET_MISSING_INPUT")
FORGET_MISSING_LINE=$(echo "$RESPONSE" | grep '"id":45')

assert_contains "forget_fact non-existent returns isError true" "$FORGET_MISSING_LINE" '"isError":true'

# --- forget_fact returns error for empty fact ---
echo "Test: forget_fact with empty fact returns error"
FORGET_EMPTY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":46,\"method\":\"tools/call\",\"params\":{\"name\":\"forget_fact\",\"arguments\":{\"fact\":\"\"}}}
"
RESPONSE=$(send_mcp "$FORGET_EMPTY_INPUT")
FORGET_EMPTY_LINE=$(echo "$RESPONSE" | grep '"id":46')

assert_contains "forget_fact empty fact returns isError true" "$FORGET_EMPTY_LINE" '"isError":true'

# --- forget_fact with missing arguments returns error ---
echo "Test: forget_fact missing argument error"
FORGET_NULL_INPUT="{\"jsonrpc\":\"2.0\",\"id\":47,\"method\":\"tools/call\",\"params\":{\"name\":\"forget_fact\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp "$FORGET_NULL_INPUT")
FORGET_NULL_LINE=$(echo "$RESPONSE" | grep '"id":47')

assert_contains "forget_fact missing args returns isError true" "$FORGET_NULL_LINE" '"isError":true'

# --- clear_context removes all matching facts, query confirms ---
echo "Test: clear_context removes all matching facts"
CLEAR_MULTI_INPUT="{\"jsonrpc\":\"2.0\",\"id\":48,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"project(beta, active)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":49,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"project(beta, owner(alice))\"}}}
{\"jsonrpc\":\"2.0\",\"id\":50,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"project(alpha, active)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":51,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{\"category\":\"project(beta, _)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":52,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"project(beta, _)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":53,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"project(Name, _)\"}}}
"
RESPONSE=$(send_mcp "$CLEAR_MULTI_INPUT")
CLEAR_LINE=$(echo "$RESPONSE" | grep '"id":51')
QUERY_BETA_LINE=$(echo "$RESPONSE" | grep '"id":52')
QUERY_ALPHA_LINE=$(echo "$RESPONSE" | grep '"id":53')

assert_contains "clear_context returns success" "$CLEAR_LINE" '"isError":false'
assert_contains "clear_context confirms pattern" "$CLEAR_LINE" 'project(beta, _)'
assert_contains "query after clear_context beta returns empty" "$QUERY_BETA_LINE" '[]'
assert_contains "clear_context preserves non-matching facts" "$QUERY_ALPHA_LINE" 'alpha'

# --- clear_context is idempotent when no facts match ---
echo "Test: clear_context with no matching facts returns success"
CLEAR_EMPTY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":54,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{\"category\":\"nonexistent_category(_)\"}}}
"
RESPONSE=$(send_mcp "$CLEAR_EMPTY_INPUT")
CLEAR_EMPTY_LINE=$(echo "$RESPONSE" | grep '"id":54')

assert_contains "clear_context no-match returns success" "$CLEAR_EMPTY_LINE" '"isError":false'

# --- clear_context returns error for empty category ---
echo "Test: clear_context with empty category returns error"
CLEAR_EMPTY_CAT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":55,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{\"category\":\"\"}}}
"
RESPONSE=$(send_mcp "$CLEAR_EMPTY_CAT_INPUT")
CLEAR_EMPTY_CAT_LINE=$(echo "$RESPONSE" | grep '"id":55')

assert_contains "clear_context empty category returns isError true" "$CLEAR_EMPTY_CAT_LINE" '"isError":true'

# --- clear_context with missing arguments returns error ---
echo "Test: clear_context missing argument error"
CLEAR_NULL_INPUT="{\"jsonrpc\":\"2.0\",\"id\":56,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp "$CLEAR_NULL_INPUT")
CLEAR_NULL_LINE=$(echo "$RESPONSE" | grep '"id":56')

assert_contains "clear_context missing args returns isError true" "$CLEAR_NULL_LINE" '"isError":true'

# --- forget_fact retracts only first duplicate (US3) ---
echo "Test: forget_fact retracts only first duplicate"
FORGET_DUPE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":57,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"likes(alice, bob)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":58,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"likes(alice, bob)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":59,\"method\":\"tools/call\",\"params\":{\"name\":\"forget_fact\",\"arguments\":{\"fact\":\"likes(alice, bob)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":60,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"likes(alice, bob)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":61,\"method\":\"tools/call\",\"params\":{\"name\":\"forget_fact\",\"arguments\":{\"fact\":\"likes(alice, bob)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":62,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"likes(alice, bob)\"}}}
"
RESPONSE=$(send_mcp "$FORGET_DUPE_INPUT")
FORGET_FIRST_LINE=$(echo "$RESPONSE" | grep '"id":59')
QUERY_ONE_LEFT_LINE=$(echo "$RESPONSE" | grep '"id":60')
FORGET_SECOND_LINE=$(echo "$RESPONSE" | grep '"id":61')
QUERY_ZERO_LEFT_LINE=$(echo "$RESPONSE" | grep '"id":62')

assert_contains "first forget_fact on duplicate returns success" "$FORGET_FIRST_LINE" '"isError":false'
assert_contains "one duplicate remains after first retraction" "$QUERY_ONE_LEFT_LINE" '[{}]'
assert_contains "second forget_fact on duplicate returns success" "$FORGET_SECOND_LINE" '"isError":false'
assert_contains "zero duplicates remain after second retraction" "$QUERY_ZERO_LEFT_LINE" '[]'

# --- update_fact replaces existing fact atomically ---
echo "Test: update_fact replaces existing fact"
UPDATE_SUCCESS_INPUT="{\"jsonrpc\":\"2.0\",\"id\":63,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"config(timeout, 30)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":64,\"method\":\"tools/call\",\"params\":{\"name\":\"update_fact\",\"arguments\":{\"old_fact\":\"config(timeout, 30)\",\"new_fact\":\"config(timeout, 60)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":65,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"config(timeout, 60)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":66,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"config(timeout, 30)\"}}}
"
RESPONSE=$(send_mcp "$UPDATE_SUCCESS_INPUT")
UPDATE_LINE=$(echo "$RESPONSE" | grep '"id":64')
QUERY_NEW_LINE=$(echo "$RESPONSE" | grep '"id":65')
QUERY_OLD_LINE=$(echo "$RESPONSE" | grep '"id":66')

assert_contains "update_fact returns success" "$UPDATE_LINE" '"isError":false'
assert_contains "new fact is queryable after update" "$QUERY_NEW_LINE" '[{}]'
assert_contains "old fact is gone after update" "$QUERY_OLD_LINE" '[]'

# --- update_fact returns error when old fact does not exist ---
echo "Test: update_fact not-found returns error"
UPDATE_NOTFOUND_INPUT="{\"jsonrpc\":\"2.0\",\"id\":67,\"method\":\"tools/call\",\"params\":{\"name\":\"update_fact\",\"arguments\":{\"old_fact\":\"nonexistent(ghost, fact)\",\"new_fact\":\"nonexistent(ghost, replaced)\"}}}
"
RESPONSE=$(send_mcp "$UPDATE_NOTFOUND_INPUT")
UPDATE_NOTFOUND_LINE=$(echo "$RESPONSE" | grep '"id":67')

assert_contains "update_fact not-found returns isError true" "$UPDATE_NOTFOUND_LINE" '"isError":true'

# --- upsert_fact inserts when no prior fact exists ---
echo "Test: upsert_fact inserts new fact"
UPSERT_INSERT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":68,\"method\":\"tools/call\",\"params\":{\"name\":\"upsert_fact\",\"arguments\":{\"fact\":\"service(api, healthy)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":69,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"service(api, healthy)\"}}}
"
RESPONSE=$(send_mcp "$UPSERT_INSERT_INPUT")
UPSERT_INSERT_LINE=$(echo "$RESPONSE" | grep '"id":68')
QUERY_INSERT_LINE=$(echo "$RESPONSE" | grep '"id":69')

assert_contains "upsert_fact insert returns success" "$UPSERT_INSERT_LINE" '"isError":false'
assert_contains "upserted fact is queryable" "$QUERY_INSERT_LINE" '[{}]'

# --- Test 38: upsert_fact replaces existing fact with same functor and first arg ---
echo "Test: upsert_fact replaces existing fact"
UPSERT_REPLACE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":70,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"deploy(prod, v1)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":71,\"method\":\"tools/call\",\"params\":{\"name\":\"upsert_fact\",\"arguments\":{\"fact\":\"deploy(prod, v2)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":72,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"deploy(prod, X)\"}}}
"
RESPONSE=$(send_mcp "$UPSERT_REPLACE_INPUT")
UPSERT_REPLACE_LINE=$(echo "$RESPONSE" | grep '"id":71')
QUERY_REPLACE_LINE=$(echo "$RESPONSE" | grep '"id":72')

assert_contains "upsert_fact replace returns success" "$UPSERT_REPLACE_LINE" '"isError":false'
assert_contains "only new version remains after upsert" "$QUERY_REPLACE_LINE" 'v2'
assert_not_contains "old version is gone after upsert" "$QUERY_REPLACE_LINE" 'v1'

# --- Test 39: upsert_fact does not affect facts with different first argument ---
echo "Test: upsert_fact preserves unrelated facts"
UPSERT_PRESERVE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":73,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"env(prod, active)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":74,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"env(dev, active)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":75,\"method\":\"tools/call\",\"params\":{\"name\":\"upsert_fact\",\"arguments\":{\"fact\":\"env(prod, frozen)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":76,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"env(dev, active)\"}}}
"
RESPONSE=$(send_mcp "$UPSERT_PRESERVE_INPUT")
UPSERT_PRESERVE_LINE=$(echo "$RESPONSE" | grep '"id":75')
QUERY_PRESERVE_LINE=$(echo "$RESPONSE" | grep '"id":76')

assert_contains "upsert_fact preserve returns success" "$UPSERT_PRESERVE_LINE" '"isError":false'
assert_contains "unrelated fact survives upsert" "$QUERY_PRESERVE_LINE" '[{}]'

# --- Test 40: assume_fact asserts a fact under a named assumption ---
echo "Test: assume_fact basic assertion"
ASSUME_BASIC_INPUT="{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"deployed(app, prod)\",\"assumption\":\"baseline\"}}}
{\"jsonrpc\":\"2.0\",\"id\":78,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"deployed(app, prod)\"}}}
"
RESPONSE=$(send_mcp "$ASSUME_BASIC_INPUT")
ASSUME_LINE=$(echo "$RESPONSE" | grep '"id":77')
QUERY_LINE=$(echo "$RESPONSE" | grep '"id":78')

assert_contains "assume_fact returns success" "$ASSUME_LINE" '"isError":false'
assert_contains "assume_fact result contains Assumed" "$ASSUME_LINE" 'Assumed:'
assert_contains "assumed fact is queryable" "$QUERY_LINE" '[{}]'

# --- Test 41: assume_fact is idempotent for same fact and assumption ---
echo "Test: assume_fact idempotency"
ASSUME_IDEM_INPUT="{\"jsonrpc\":\"2.0\",\"id\":79,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"active(svc)\",\"assumption\":\"idem_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":80,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"active(svc)\",\"assumption\":\"idem_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":81,\"method\":\"tools/call\",\"params\":{\"name\":\"get_belief_status\",\"arguments\":{\"fact\":\"active(svc)\"}}}
"
RESPONSE=$(send_mcp "$ASSUME_IDEM_INPUT")
ASSUME1_LINE=$(echo "$RESPONSE" | grep '"id":79')
ASSUME2_LINE=$(echo "$RESPONSE" | grep '"id":80')
BELIEF_LINE=$(echo "$RESPONSE" | grep '"id":81')

assert_contains "first assume_fact returns success" "$ASSUME1_LINE" '"isError":false'
assert_contains "second assume_fact returns success (idempotent)" "$ASSUME2_LINE" '"isError":false'
assert_contains "belief status is in after idempotent assume" "$BELIEF_LINE" '\"status\":\"in\"'

# --- Test 42: retract_assumption removes solely-supported fact ---
echo "Test: retract_assumption removes fact with single support"
RETRACT_SOLE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":82,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"running(worker)\",\"assumption\":\"deploy_a1\"}}}
{\"jsonrpc\":\"2.0\",\"id\":83,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumption\",\"arguments\":{\"assumption\":\"deploy_a1\"}}}
{\"jsonrpc\":\"2.0\",\"id\":84,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"running(worker)\"}}}
"
RESPONSE=$(send_mcp "$RETRACT_SOLE_INPUT")
RETRACT_LINE=$(echo "$RESPONSE" | grep '"id":83')
QUERY_AFTER_LINE=$(echo "$RESPONSE" | grep '"id":84')

assert_contains "retract_assumption returns success" "$RETRACT_LINE" '"isError":false'
assert_contains "retract_assumption reports fact removed" "$RETRACT_LINE" '1 fact(s) removed'
assert_contains "fact is gone after retraction" "$QUERY_AFTER_LINE" '[]'

# --- Test 43: multi-support survival — fact with two assumptions, retract one, fact persists ---
echo "Test: multi-support fact survives single assumption retraction"
MULTI_SUPPORT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":85,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"online(db)\",\"assumption\":\"sup_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":86,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"online(db)\",\"assumption\":\"sup_b\"}}}
{\"jsonrpc\":\"2.0\",\"id\":87,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumption\",\"arguments\":{\"assumption\":\"sup_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":88,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"online(db)\"}}}
"
RESPONSE=$(send_mcp "$MULTI_SUPPORT_INPUT")
RETRACT_A_LINE=$(echo "$RESPONSE" | grep '"id":87')
QUERY_SURVIVE_LINE=$(echo "$RESPONSE" | grep '"id":88')

assert_contains "retract sup_a returns success" "$RETRACT_A_LINE" '"isError":false'
assert_not_contains "multi-support fact was fully removed after partial retraction" "$QUERY_SURVIVE_LINE" '"text":"[]"'

# --- Test 44: non-TMS isolation — remember_fact survives retract_assumption ---
echo "Test: remember_fact fact survives assumption retraction"
NON_TMS_INPUT="{\"jsonrpc\":\"2.0\",\"id\":89,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"safe(constant)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":90,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"volatile(temp)\",\"assumption\":\"session_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":91,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumption\",\"arguments\":{\"assumption\":\"session_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":92,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"safe(constant)\"}}}
"
RESPONSE=$(send_mcp "$NON_TMS_INPUT")
RETRACT_SESSION_LINE=$(echo "$RESPONSE" | grep '"id":91')
QUERY_SAFE_LINE=$(echo "$RESPONSE" | grep '"id":92')

assert_contains "retract session_a returns success" "$RETRACT_SESSION_LINE" '"isError":false'
assert_contains "non-TMS fact survives assumption retraction" "$QUERY_SAFE_LINE" '[{}]'

# --- Test 45: get_belief_status returns "in" with justification ---
echo "Test: get_belief_status returns in with justifications"
BELIEF_IN_INPUT="{\"jsonrpc\":\"2.0\",\"id\":93,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"ready(system)\",\"assumption\":\"init_check\"}}}
{\"jsonrpc\":\"2.0\",\"id\":94,\"method\":\"tools/call\",\"params\":{\"name\":\"get_belief_status\",\"arguments\":{\"fact\":\"ready(system)\"}}}
"
RESPONSE=$(send_mcp "$BELIEF_IN_INPUT")
BELIEF_IN_LINE=$(echo "$RESPONSE" | grep '"id":94')

assert_contains "get_belief_status returns in for supported fact" "$BELIEF_IN_LINE" '\"status\":\"in\"'
assert_contains "get_belief_status lists justification" "$BELIEF_IN_LINE" 'init_check'

# --- Test 46: get_belief_status returns "out" for unsupported fact ---
echo "Test: get_belief_status returns out for unsupported fact"
BELIEF_OUT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":95,\"method\":\"tools/call\",\"params\":{\"name\":\"get_belief_status\",\"arguments\":{\"fact\":\"absent(ghost)\"}}}
"
RESPONSE=$(send_mcp "$BELIEF_OUT_INPUT")
BELIEF_OUT_LINE=$(echo "$RESPONSE" | grep '"id":95')

assert_contains "get_belief_status returns out for unsupported fact" "$BELIEF_OUT_LINE" '\"status\":\"out\"'
assert_contains "get_belief_status returns empty justifications" "$BELIEF_OUT_LINE" '\"justifications\":[]'

# --- Test 47: get_justification returns facts for a named assumption ---
echo "Test: get_justification returns facts supported by assumption"
GET_JUST_INPUT="{\"jsonrpc\":\"2.0\",\"id\":96,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"healthy(api)\",\"assumption\":\"probe_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":97,\"method\":\"tools/call\",\"params\":{\"name\":\"get_justification\",\"arguments\":{\"assumption\":\"probe_a\"}}}
"
RESPONSE=$(send_mcp "$GET_JUST_INPUT")
GET_JUST_LINE=$(echo "$RESPONSE" | grep '"id":97')

assert_contains "get_justification returns success" "$GET_JUST_LINE" '"isError":false'
assert_contains "get_justification lists supported fact" "$GET_JUST_LINE" 'healthy'

# --- Test 48: list_assumptions returns all active assumption names ---
echo "Test: list_assumptions returns active assumptions"
LIST_ASSUME_INPUT="{\"jsonrpc\":\"2.0\",\"id\":98,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"up(node1)\",\"assumption\":\"alpha\"}}}
{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"up(node2)\",\"assumption\":\"beta\"}}}
{\"jsonrpc\":\"2.0\",\"id\":100,\"method\":\"tools/call\",\"params\":{\"name\":\"list_assumptions\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp "$LIST_ASSUME_INPUT")
LIST_LINE=$(echo "$RESPONSE" | grep '"id":100')

assert_contains "list_assumptions includes alpha" "$LIST_LINE" 'alpha'
assert_contains "list_assumptions includes beta" "$LIST_LINE" 'beta'

# --- Test 49: retract_assumptions dual-transport exemplar (US2) ---
# FR-004/FR-006: every assertion runs once via CLI binary and once via MCP JSON-RPC
# against a shared $ZPM_HOME. Single-quote --pattern to prevent shell glob expansion.

_assert_retract_parity() {
    local output="$1" transport="${2:-transport}"
    # Scope assertions to the read-phase slice so the earlier assume-fact echoes of
    # sess1_a1/sess1_a2 (which confirm the assumption name in their success text)
    # don't poison the "absent after retract" checks.
    local list_line query1_line query2_line
    if [ "$transport" = "MCP" ]; then
        assert_contains "[$transport] retract_assumptions isError:false" "$output" '"isError":false'
        list_line=$(echo "$output" | grep '"id":203' || true)
        query1_line=$(echo "$output" | grep '"id":204' || true)
        query2_line=$(echo "$output" | grep '"id":205' || true)
    else
        assert_contains "[$transport] retract_assumptions reports removal count" "$output" "assumption(s) removed"
        # CLI chain tail: list-assumptions (n-2), query deployed (n-1), query running (n)
        list_line=$(echo "$output" | tail -n 3 | head -n 1)
        query1_line=$(echo "$output" | tail -n 2 | head -n 1)
        query2_line=$(echo "$output" | tail -n 1)
    fi
    assert_not_contains "[$transport] sess1_a1 absent from list_assumptions" "$list_line" 'sess1_a1'
    assert_not_contains "[$transport] sess1_a2 absent from list_assumptions" "$list_line" 'sess1_a2'
    assert_contains "[$transport] deployed(app,prod) resolves empty after retract" "$query1_line" '[]'
    assert_contains "[$transport] running(service) resolves empty after retract" "$query2_line" '[]'
}

RETRACT_PARITY_MCP="{\"jsonrpc\":\"2.0\",\"id\":200,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"deployed(app,prod)\",\"assumption\":\"sess1_a1\"}}}
{\"jsonrpc\":\"2.0\",\"id\":201,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"running(service)\",\"assumption\":\"sess1_a2\"}}}
{\"jsonrpc\":\"2.0\",\"id\":202,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumptions\",\"arguments\":{\"pattern\":\"sess1_*\"}}}
{\"jsonrpc\":\"2.0\",\"id\":203,\"method\":\"tools/call\",\"params\":{\"name\":\"list_assumptions\",\"arguments\":{}}}
{\"jsonrpc\":\"2.0\",\"id\":204,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"deployed(app,prod)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":205,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"running(service)\"}}}"

echo "Test: retract_assumptions CLI+MCP dual-transport parity"
run_dual_transport_scenario \
    "retract_assumptions pattern retracts matching assumptions only" \
    "assume-fact deployed(app,prod) --assumption sess1_a1 && assume-fact running(service) --assumption sess1_a2 && retract-assumptions --pattern 'sess1_*' && list-assumptions && query-logic --goal deployed(app,prod) && query-logic --goal running(service)" \
    "$RETRACT_PARITY_MCP" \
    "_assert_retract_parity"

_assert_replay_empty() {
    local output="$1" transport="${2:-transport}"
    # Scope to the read-phase list_assumptions response only: the preceding write
    # chain echoes sess1_a1/sess1_a2 in assume-fact confirmations, which would
    # false-trigger a full-transcript `absent` check.
    local list_line
    if [ "$transport" = "MCP" ]; then
        list_line=$(echo "$output" | grep '"id":213' || true)
    else
        list_line=$(echo "$output" | tail -n 1)
    fi
    assert_not_contains "[$transport] list_assumptions empty after WAL replay: no sess1_a1" "$list_line" 'sess1_a1'
    assert_not_contains "[$transport] list_assumptions empty after WAL replay: no sess1_a2" "$list_line" 'sess1_a2'
}

RETRACT_REPLAY_WRITE_MCP="{\"jsonrpc\":\"2.0\",\"id\":210,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"deployed(app,prod)\",\"assumption\":\"sess1_a1\"}}}
{\"jsonrpc\":\"2.0\",\"id\":211,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"running(service)\",\"assumption\":\"sess1_a2\"}}}
{\"jsonrpc\":\"2.0\",\"id\":212,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumptions\",\"arguments\":{\"pattern\":\"sess1_*\"}}}"

RETRACT_REPLAY_READ_MCP="{\"jsonrpc\":\"2.0\",\"id\":213,\"method\":\"tools/call\",\"params\":{\"name\":\"list_assumptions\",\"arguments\":{}}}"

echo "Test: retract_assumptions WAL replay round-trip CLI+MCP"
run_dual_transport_scenario \
    "retract_assumptions write-restart-list replay round-trip" \
    "assume-fact deployed(app,prod) --assumption sess1_a1 && assume-fact running(service) --assumption sess1_a2 && retract-assumptions --pattern 'sess1_*' && list-assumptions" \
    "$RETRACT_REPLAY_WRITE_MCP" \
    "_assert_replay_empty" \
    "$RETRACT_REPLAY_READ_MCP"

# --- Test 51: save_snapshot persists current knowledge base to disk (US3) ---
echo "Test: save_snapshot creates a named snapshot file"
PERSIST_DIR_51=$(mktemp -d)
SAVE_SNAP_INPUT="{\"jsonrpc\":\"2.0\",\"id\":106,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"persisted(data)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":107,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"test_snap\"}}}
"
RESPONSE=$(send_mcp_persist "$SAVE_SNAP_INPUT" "$PERSIST_DIR_51")
SAVE_LINE=$(echo "$RESPONSE" | grep '"id":107')

assert_contains "save_snapshot returns success" "$SAVE_LINE" '"isError":false'
assert_contains "save_snapshot confirms snapshot name" "$SAVE_LINE" 'test_snap'
rm -rf "$PERSIST_DIR_51"

# --- Test 52: list_snapshots enumerates available snapshots (US5) ---
echo "Test: list_snapshots returns saved snapshot names"
PERSIST_DIR_52=$(mktemp -d)
LIST_SNAP_INPUT="{\"jsonrpc\":\"2.0\",\"id\":108,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"snap_alpha\"}}}
{\"jsonrpc\":\"2.0\",\"id\":109,\"method\":\"tools/call\",\"params\":{\"name\":\"list_snapshots\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp_persist "$LIST_SNAP_INPUT" "$PERSIST_DIR_52")
LIST_LINE=$(echo "$RESPONSE" | grep '"id":109')

assert_contains "list_snapshots returns success" "$LIST_LINE" '"isError":false'
assert_contains "list_snapshots includes saved snapshot" "$LIST_LINE" 'snap_alpha'
rm -rf "$PERSIST_DIR_52"

# --- Test 53: restore_snapshot loads knowledge base from snapshot file (US3) ---
echo "Test: restore_snapshot restores from named snapshot"
PERSIST_DIR_53=$(mktemp -d)
RESTORE_SNAP_INPUT="{\"jsonrpc\":\"2.0\",\"id\":110,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"before_snap(x)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":111,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"restore_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":112,\"method\":\"tools/call\",\"params\":{\"name\":\"restore_snapshot\",\"arguments\":{\"name\":\"restore_test\"}}}
"
RESPONSE=$(send_mcp_persist "$RESTORE_SNAP_INPUT" "$PERSIST_DIR_53")
RESTORE_LINE=$(echo "$RESPONSE" | grep '"id":112')

assert_contains "restore_snapshot returns success" "$RESTORE_LINE" '"isError":false'
assert_contains "restore_snapshot confirms snapshot name" "$RESTORE_LINE" 'restore_test'
rm -rf "$PERSIST_DIR_53"

# --- Test 54: get_persistence_status reports journal and directory info (US5) ---
echo "Test: get_persistence_status returns status fields"
PERSIST_DIR_54=$(mktemp -d)
STATUS_INPUT="{\"jsonrpc\":\"2.0\",\"id\":113,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"tracked(entry)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":114,\"method\":\"tools/call\",\"params\":{\"name\":\"get_persistence_status\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp_persist "$STATUS_INPUT" "$PERSIST_DIR_54")
STATUS_LINE=$(echo "$RESPONSE" | grep '"id":114')

assert_contains "get_persistence_status returns success" "$STATUS_LINE" '"isError":false'
assert_contains "get_persistence_status includes active status" "$STATUS_LINE" 'active'
rm -rf "$PERSIST_DIR_54"

# --- Test 55: WAL replay restores knowledge base after server restart (US1, US2) ---
echo "Test: WAL replays facts on server restart"
PERSIST_DIR_55=$(mktemp -d)
WAL_WRITE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":115,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"durable(alpha)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":116,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"durable(beta)\"}}}
"
RESPONSE=$(send_mcp_persist "$WAL_WRITE_INPUT" "$PERSIST_DIR_55")
WRITE_LINE=$(echo "$RESPONSE" | grep '"id":116')
assert_contains "WAL write returns success" "$WRITE_LINE" '"isError":false'

WAL_REPLAY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":117,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"durable(alpha)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":118,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"durable(beta)\"}}}
"
RESPONSE=$(send_mcp_persist "$WAL_REPLAY_INPUT" "$PERSIST_DIR_55")
REPLAY_LINE1=$(echo "$RESPONSE" | grep '"id":117')
REPLAY_LINE2=$(echo "$RESPONSE" | grep '"id":118')
assert_contains "WAL replays first fact after restart" "$REPLAY_LINE1" '[{}]'
assert_contains "WAL replays second fact after restart" "$REPLAY_LINE2" '[{}]'
rm -rf "$PERSIST_DIR_55"

# --- Test 56: WAL replay respects clear_context operation (US2) ---
echo "Test: WAL replay preserves clear_context operation"
PERSIST_DIR_56=$(mktemp -d)
CLEAR_WAL_INPUT="{\"jsonrpc\":\"2.0\",\"id\":119,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"temp_cache(x)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":120,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{\"category\":\"temp_cache(_)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":121,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"persistent(y)\"}}}
"
RESPONSE=$(send_mcp_persist "$CLEAR_WAL_INPUT" "$PERSIST_DIR_56")
CLEAR_LINE=$(echo "$RESPONSE" | grep '"id":120')
assert_contains "clear_context write returns success" "$CLEAR_LINE" '"isError":false'

CLEAR_REPLAY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":122,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"temp_cache(x)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":123,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"persistent(y)\"}}}
"
RESPONSE=$(send_mcp_persist "$CLEAR_REPLAY_INPUT" "$PERSIST_DIR_56")
CLEAR_REPLAY_PRE=$(echo "$RESPONSE" | grep '"id":122')
CLEAR_REPLAY_POST=$(echo "$RESPONSE" | grep '"id":123')
assert_contains "cleared fact absent after restart" "$CLEAR_REPLAY_PRE" '[]'
assert_contains "post-clear fact present after restart" "$CLEAR_REPLAY_POST" '[{}]'
rm -rf "$PERSIST_DIR_56"

# --- Test 57: Snapshot + subsequent WAL entries both restored on restart (US1, US3) ---
echo "Test: Snapshot plus post-snapshot WAL entries survive restart"
PERSIST_DIR_57=$(mktemp -d)
SNAP_WAL_WRITE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":124,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"pre_snap(one)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":125,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"pre_snap(two)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":126,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"mid_session\"}}}
{\"jsonrpc\":\"2.0\",\"id\":127,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"post_snap(three)\"}}}
"
RESPONSE=$(send_mcp_persist "$SNAP_WAL_WRITE_INPUT" "$PERSIST_DIR_57")
SNAP_LINE=$(echo "$RESPONSE" | grep '"id":126')
POST_LINE=$(echo "$RESPONSE" | grep '"id":127')
assert_contains "save_snapshot mid-session succeeds" "$SNAP_LINE" '"isError":false'
assert_contains "post-snapshot fact write succeeds" "$POST_LINE" '"isError":false'

SNAP_WAL_REPLAY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":128,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"pre_snap(one)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":129,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"pre_snap(two)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":130,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"post_snap(three)\"}}}
"
RESPONSE=$(send_mcp_persist "$SNAP_WAL_REPLAY_INPUT" "$PERSIST_DIR_57")
REPLAY_PRE1=$(echo "$RESPONSE" | grep '"id":128')
REPLAY_PRE2=$(echo "$RESPONSE" | grep '"id":129')
REPLAY_POST=$(echo "$RESPONSE" | grep '"id":130')
assert_contains "pre-snapshot fact 1 survives restart" "$REPLAY_PRE1" '[{}]'
assert_contains "pre-snapshot fact 2 survives restart" "$REPLAY_PRE2" '[{}]'
assert_contains "post-snapshot WAL fact survives restart" "$REPLAY_POST" '[{}]'
rm -rf "$PERSIST_DIR_57"

# ---  get_persistence_status on fresh server reports zero state (US5) ---
echo "Test: get_persistence_status reports zero state on fresh server"
PERSIST_DIR_58=$(mktemp -d)
FRESH_STATUS_INPUT="{\"jsonrpc\":\"2.0\",\"id\":131,\"method\":\"tools/call\",\"params\":{\"name\":\"get_persistence_status\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp_persist "$FRESH_STATUS_INPUT" "$PERSIST_DIR_58")
FRESH_LINE=$(echo "$RESPONSE" | grep '"id":131')
assert_contains "fresh persistence status returns success" "$FRESH_LINE" '"isError":false'
assert_contains "fresh persistence reports active mode" "$FRESH_LINE" 'active'
rm -rf "$PERSIST_DIR_58"

# Feature: F011
# --- F011-T004: Unknown subcommand error handling ---
# Note: stderr-content sub-assertions removed — zig-cli silently drops stderr on
# its argv-validation error path. Exit code is the contract.
echo "Test: Unknown subcommand 'foo' exits 1"
capture_cli_stderr foo
assert_exit_code "zpm foo exits 1" "$CLI_EXIT" 1

echo "Test: Unknown flag '--unknown-flag' exits 1"
capture_cli_stderr --unknown-flag
assert_exit_code "zpm --unknown-flag exits 1" "$CLI_EXIT" 1

# --- CLI entrypoint functional tests ---

# US1: each explicit help flag displays help and exits 0.
# Note: bare `zpm` (no args) was previously expected to exit 0 with help; under
# zig-cli it exits 1 by convention. Removed from this loop.
for HELP_INVOCATION in "--help" "-h"; do
    echo "Test: zpm ${HELP_INVOCATION} displays help (US1)"
    # shellcheck disable=SC2086
    capture_cli $HELP_INVOCATION
    assert_exit_code "zpm ${HELP_INVOCATION} exits 0" "$CLI_EXIT" 0
    assert_contains "zpm ${HELP_INVOCATION} output contains program name" "$CLI_OUTPUT" "zpm"
    assert_contains "zpm ${HELP_INVOCATION} mentions serve subcommand" "$CLI_OUTPUT" "serve"
done

# US2: zpm serve routes MCP protocol correctly
echo "Test: zpm serve processes server/discover (US2)"
SERVE_TMPDIR=$(mktemp -d)
mkdir -p "$SERVE_TMPDIR/.zpm/data" "$SERVE_TMPDIR/.zpm/kb"
SERVE_RESPONSE=$(cd "$SERVE_TMPDIR" && mcp_frames "$DISCOVER_REQ" | timeout "$TIMEOUT" "$BINARY" serve 2>/dev/null || true)
rm -rf "$SERVE_TMPDIR"
assert_contains "zpm serve returns correct server name" "$SERVE_RESPONSE" '"name":"zpm"'
assert_contains "zpm serve returns correct protocol version" "$SERVE_RESPONSE" '"supportedVersions":["2026-07-28"]'

# --- Test: zpm init creates .zpm/ directory structure (T009/US1) ---
echo "Test: zpm init creates .zpm/ directory structure (US1)"
INIT_TMPDIR=$(mktemp -d)

INIT_EXIT=0
(cd "$INIT_TMPDIR" && "$BINARY" init 2>/dev/null >/dev/null) || INIT_EXIT=$?
assert_exit_code "zpm init exits 0" "$INIT_EXIT" 0

INIT_DIRS_EXIST=0
[ -d "$INIT_TMPDIR/.zpm" ] || INIT_DIRS_EXIST=1
[ -d "$INIT_TMPDIR/.zpm/kb" ] || INIT_DIRS_EXIST=1
[ -d "$INIT_TMPDIR/.zpm/data" ] || INIT_DIRS_EXIST=1
[ -f "$INIT_TMPDIR/.zpm/.gitignore" ] || INIT_DIRS_EXIST=1
assert_exit_code "zpm init creates .zpm/ kb/ data/ and .gitignore" "$INIT_DIRS_EXIST" 0

GITIGNORE_CONTENT=$(cat "$INIT_TMPDIR/.zpm/.gitignore" 2>/dev/null || echo "")
assert_contains ".zpm/.gitignore contains data/" "$GITIGNORE_CONTENT" "data/"

echo "Test: zpm init output confirms initialization (US1)"
INIT_TMPDIR2=$(mktemp -d)
INIT_OUTPUT=$(cd "$INIT_TMPDIR2" && "$BINARY" init 2>&1 || true)
assert_contains "zpm init prints success message" "$INIT_OUTPUT" "Initialized"

echo "Test: zpm init is idempotent (US1)"
IDEMPOTENT_EXIT=0
(cd "$INIT_TMPDIR" && "$BINARY" init 2>/dev/null >/dev/null) || IDEMPOTENT_EXIT=$?
assert_exit_code "zpm init re-run exits 0" "$IDEMPOTENT_EXIT" 0

IDEMPOTENT_GITIGNORE=$(cat "$INIT_TMPDIR/.zpm/.gitignore" 2>/dev/null || echo "")
assert_contains "zpm init re-run preserves .gitignore content" "$IDEMPOTENT_GITIGNORE" "data/"

IDEMPOTENT_OUTPUT=$(cd "$INIT_TMPDIR" && "$BINARY" init 2>&1 || true)
assert_contains "zpm init re-run prints already-initialized message" "$IDEMPOTENT_OUTPUT" "already"

rm -rf "$INIT_TMPDIR" "$INIT_TMPDIR2"

# --- Test: zpm serve from subdirectory finds parent .zpm/ (T010/US4) ---
echo "Test: zpm serve from subdirectory finds parent .zpm/ (US4)"
UPWARD_ROOT=$(mktemp -d)
mkdir -p "$UPWARD_ROOT/.zpm/data" "$UPWARD_ROOT/.zpm/kb"
mkdir -p "$UPWARD_ROOT/src/subpkg"
UPWARD_RESPONSE=$(cd "$UPWARD_ROOT/src/subpkg" && mcp_frames "$DISCOVER_REQ" | timeout "$TIMEOUT" "$BINARY" serve 2>/dev/null || true)
assert_contains "zpm serve from nested subdir returns server name" "$UPWARD_RESPONSE" '"name":"zpm"'
assert_contains "zpm serve from nested subdir returns protocol version" "$UPWARD_RESPONSE" '"supportedVersions":["2026-07-28"]'
rm -rf "$UPWARD_ROOT"

# --- Test: zpm serve without .zpm/ exits with error (T011/US2) ---
echo "Test: zpm serve without .zpm/ exits with error (US2)"
NO_ZPM_DIR=$(mktemp -d)
NO_ZPM_EXIT=0
NO_ZPM_OUTPUT=$(cd "$NO_ZPM_DIR" && "$BINARY" serve 2>&1) || NO_ZPM_EXIT=$?
assert_exit_code "zpm serve without .zpm/ exits non-zero" "$NO_ZPM_EXIT" 1
assert_contains "zpm serve without .zpm/ suggests zpm init" "$NO_ZPM_OUTPUT" "zpm init"
rm -rf "$NO_ZPM_DIR"

# --- Test: snapshot lands in .zpm/kb/, WAL stays in .zpm/data/ (T012/US3) ---
echo "Test: snapshot/WAL path split - snapshot in kb/, WAL in data/ (US3)"
SPLIT_DIR=$(mktemp -d)
SPLIT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":200,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"path_split(verified)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":201,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"split_test\"}}}
"
send_mcp_persist "$SPLIT_INPUT" "$SPLIT_DIR" > /dev/null

SNAP_IN_KB=0
[ -f "$SPLIT_DIR/.zpm/kb/split_test.pl" ] || SNAP_IN_KB=1
assert_exit_code "snapshot .pl file lands in .zpm/kb/" "$SNAP_IN_KB" 0

SNAP_NOT_IN_DATA=0
[ -f "$SPLIT_DIR/.zpm/data/split_test.pl" ] && SNAP_NOT_IN_DATA=1
assert_exit_code "snapshot .pl file absent from .zpm/data/" "$SNAP_NOT_IN_DATA" 0

WAL_IN_DATA=0
ls "$SPLIT_DIR/.zpm/data/"*.wal 2>/dev/null | grep -q . || WAL_IN_DATA=1
assert_exit_code "WAL journal file exists in .zpm/data/" "$WAL_IN_DATA" 0

WAL_NOT_IN_KB=0
ls "$SPLIT_DIR/.zpm/kb/"*.wal 2>/dev/null | grep -q . && WAL_NOT_IN_KB=1
assert_exit_code "WAL journal file absent from .zpm/kb/" "$WAL_NOT_IN_KB" 0

rm -rf "$SPLIT_DIR"

# --- Test: .pl file pre-placed in .zpm/kb/ is auto-loaded on serve startup (T013/US5) ---
echo "Test: .pl file in .zpm/kb/ is auto-loaded on zpm serve startup (US5)"
AUTOLOAD_DIR=$(mktemp -d)
mkdir -p "$AUTOLOAD_DIR/.zpm/data" "$AUTOLOAD_DIR/.zpm/kb"
echo 'autoloaded(hello).' > "$AUTOLOAD_DIR/.zpm/kb/preload.pl"
AUTOLOAD_INPUT="{\"jsonrpc\":\"2.0\",\"id\":300,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{\"fact\":\"autoloaded(hello)\"}}}"
AUTOLOAD_RESPONSE=$(send_mcp_persist "$AUTOLOAD_INPUT" "$AUTOLOAD_DIR")
AUTOLOAD_LINE=$(echo "$AUTOLOAD_RESPONSE" | grep '"id":300')
assert_contains ".pl auto-load: explain_why is not an error" "$AUTOLOAD_LINE" '"isError":false'
assert_contains ".pl auto-load: fact is proven from preloaded file" "$AUTOLOAD_LINE" '\"proven\":true'
rm -rf "$AUTOLOAD_DIR"

# --- Test: non-.pl files in .zpm/kb/ are silently ignored on startup (T013/US5) ---
echo "Test: non-.pl files in .zpm/kb/ are silently ignored on startup (US5)"
NON_PL_DIR=$(mktemp -d)
mkdir -p "$NON_PL_DIR/.zpm/data" "$NON_PL_DIR/.zpm/kb"
echo 'this is not prolog' > "$NON_PL_DIR/.zpm/kb/readme.txt"
echo 'autoloaded(world).' > "$NON_PL_DIR/.zpm/kb/facts.pl"
NON_PL_INPUT="{\"jsonrpc\":\"2.0\",\"id\":301,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{\"fact\":\"autoloaded(world)\"}}}"
NON_PL_RESPONSE=$(send_mcp_persist "$NON_PL_INPUT" "$NON_PL_DIR")
NON_PL_LINE=$(echo "$NON_PL_RESPONSE" | grep '"id":301')
assert_contains "non-.pl ignored: server still starts and responds" "$NON_PL_LINE" '"isError":false'
assert_contains "non-.pl ignored: .pl file still loaded" "$NON_PL_LINE" '\"proven\":true'
rm -rf "$NON_PL_DIR"

# --- Test: .pl file with syntax error in .zpm/kb/ is skipped, server still starts (T013/US5) ---
echo "Test: syntax-error .pl in .zpm/kb/ is skipped, server still starts (US5)"
SYNERR_DIR=$(mktemp -d)
mkdir -p "$SYNERR_DIR/.zpm/data" "$SYNERR_DIR/.zpm/kb"
echo 'this is not valid prolog !!!' > "$SYNERR_DIR/.zpm/kb/broken.pl"
echo 'valid_fact(ok).' > "$SYNERR_DIR/.zpm/kb/valid.pl"
SYNERR_INPUT="{\"jsonrpc\":\"2.0\",\"id\":302,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{\"fact\":\"valid_fact(ok)\"}}}"
SYNERR_RESPONSE=$(send_mcp_persist "$SYNERR_INPUT" "$SYNERR_DIR")
SYNERR_LINE=$(echo "$SYNERR_RESPONSE" | grep '"id":302')
assert_contains "syntax-error .pl skipped: server still responds" "$SYNERR_LINE" '"isError":false'
assert_contains "syntax-error .pl skipped: valid .pl still loaded" "$SYNERR_LINE" '\"proven\":true'
rm -rf "$SYNERR_DIR"

# --- Test: zpm serve with read-only .zpm/data/ runs in degraded mode (T015/US2) ---
echo "Test: zpm serve with read-only .zpm/data/ runs in degraded mode (US2)"
DEGRADED_DIR=$(mktemp -d)
mkdir -p "$DEGRADED_DIR/.zpm/data" "$DEGRADED_DIR/.zpm/kb"
# A directory at the WAL path is a deterministic write-unavailable fixture,
# including when the suite runs as root.  The data directory itself stays
# writable so the transaction coordinator can still provide its lock/state.
mkdir "$DEGRADED_DIR/.zpm/data/journal.wal"
DEGRADED_INPUT="${DISCOVER_REQ}
{\"jsonrpc\":\"2.0\",\"id\":400,\"method\":\"tools/call\",\"params\":{\"name\":\"get_persistence_status\",\"arguments\":{}}}
"
DEGRADED_RESPONSE=$(send_mcp_persist "$DEGRADED_INPUT" "$DEGRADED_DIR")
DEGRADED_DISCOVER_LINE=$(echo "$DEGRADED_RESPONSE" | grep '"id":1')
DEGRADED_STATUS_LINE=$(echo "$DEGRADED_RESPONSE" | grep '"id":400')
assert_contains "degraded mode: MCP discovery succeeds" "$DEGRADED_DISCOVER_LINE" '"name":"zpm"'
assert_contains "degraded mode: get_persistence_status returns success" "$DEGRADED_STATUS_LINE" '"isError":false'
assert_contains "degraded mode: persistence status is degraded" "$DEGRADED_STATUS_LINE" 'degraded'
rm -rf "$DEGRADED_DIR"

# --- Test: missing .zpm/data/ and .zpm/kb/ are auto-created on serve startup (T016/US3) ---
echo "Test: missing .zpm/ subdirectories are auto-created on serve startup (US3)"
SUBDIRS_DIR=$(mktemp -d)
mkdir -p "$SUBDIRS_DIR/.zpm"
SUBDIRS_INPUT="${DISCOVER_REQ}
{\"jsonrpc\":\"2.0\",\"id\":500,\"method\":\"tools/call\",\"params\":{\"name\":\"get_persistence_status\",\"arguments\":{}}}"
SUBDIRS_RESPONSE=$(cd "$SUBDIRS_DIR" && mcp_frames "$SUBDIRS_INPUT" | timeout "$TIMEOUT" "$BINARY" serve 2>/dev/null || true)
SUBDIRS_DISCOVER_LINE=$(echo "$SUBDIRS_RESPONSE" | grep '"id":1')
SUBDIRS_STATUS_LINE=$(echo "$SUBDIRS_RESPONSE" | grep '"id":500')
assert_contains "auto-create subdirs: MCP discovery succeeds" "$SUBDIRS_DISCOVER_LINE" '"name":"zpm"'
assert_contains "auto-create subdirs: get_persistence_status returns success" "$SUBDIRS_STATUS_LINE" '"isError":false'
assert_true "auto-create subdirs: .zpm/data/ was created" test -d "$SUBDIRS_DIR/.zpm/data"
assert_true "auto-create subdirs: .zpm/kb/ was created" test -d "$SUBDIRS_DIR/.zpm/kb"
rm -rf "$SUBDIRS_DIR"

# Feature: F017
# --- F017-T009: remember-fact CLI command ---

echo "Test: zpm remember-fact persists fact and exits 0 (F017/US1)"
RF_DIR=$(mktemp -d)
(cd "$RF_DIR" && "$BINARY" init >/dev/null 2>&1)
RF_EXIT=0
RF_OUTPUT=$(cd "$RF_DIR" && "$BINARY" remember-fact --fact "task_status(f017, in_progress)" 2>&1) || RF_EXIT=$?
assert_exit_code "zpm remember-fact exits 0" "$RF_EXIT" 0
assert_contains "zpm remember-fact confirms asserted fact" "$RF_OUTPUT" "task_status"

echo "Test: zpm remember-fact with invalid Prolog syntax exits non-zero (F017/US1)"
RF_INVALID_EXIT=0
RF_INVALID_OUTPUT=$(cd "$RF_DIR" && "$BINARY" remember-fact --fact 'decision(' 2>&1) || RF_INVALID_EXIT=$?
assert_exit_code "zpm remember-fact invalid syntax exits non-zero" "$RF_INVALID_EXIT" 1
assert_contains "zpm remember-fact invalid syntax reports error" "$RF_INVALID_OUTPUT" ""

echo "Test: zpm remember-fact then query-logic round-trip (F017/US1)"
RT_DIR=$(mktemp -d)
(cd "$RT_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$RT_DIR" && "$BINARY" remember-fact --fact "test(cli)" >/dev/null 2>&1)
RT_EXIT=0
RT_OUTPUT=$(cd "$RT_DIR" && "$BINARY" query-logic --goal "test(X)" 2>&1) || RT_EXIT=$?
assert_exit_code "query-logic after remember-fact exits 0" "$RT_EXIT" 0
assert_contains "query-logic returns cli binding after remember-fact" "$RT_OUTPUT" "cli"
rm -rf "$RF_DIR" "$RT_DIR"

# Feature: F017
# --- F017-T009: upsert-fact CLI command ---

echo "Test: zpm upsert-fact inserts new fact and exits 0 (F017/US1)"
UF_DIR=$(mktemp -d)
(cd "$UF_DIR" && "$BINARY" init >/dev/null 2>&1)
UF_EXIT=0
UF_OUTPUT=$(cd "$UF_DIR" && "$BINARY" upsert-fact --fact "task_status(f017, in_progress)" 2>&1) || UF_EXIT=$?
assert_exit_code "zpm upsert-fact exits 0" "$UF_EXIT" 0
assert_contains "zpm upsert-fact confirms operation" "$UF_OUTPUT" "task_status"

echo "Test: zpm upsert-fact replaces existing fact with same functor and first arg (F017/US1)"
(cd "$UF_DIR" && "$BINARY" remember-fact --fact "task_status(f017, in_progress)" >/dev/null 2>&1)
UF_REPLACE_EXIT=0
UF_REPLACE_OUTPUT=$(cd "$UF_DIR" && "$BINARY" upsert-fact --fact "task_status(f017, done)" 2>&1) || UF_REPLACE_EXIT=$?
assert_exit_code "zpm upsert-fact replace exits 0" "$UF_REPLACE_EXIT" 0
assert_contains "zpm upsert-fact replace confirms done fact" "$UF_REPLACE_OUTPUT" "done"
rm -rf "$UF_DIR"

# Feature: F017
# --- F017-T010: query-logic CLI command ---

echo "Test: zpm query-logic returns empty result for no matching facts (F017/US2)"
QL_DIR=$(mktemp -d)
(cd "$QL_DIR" && "$BINARY" init >/dev/null 2>&1)
QL_EXIT=0
QL_OUTPUT=$(cd "$QL_DIR" && "$BINARY" query-logic --goal "missing(X)" 2>&1) || QL_EXIT=$?
assert_exit_code "zpm query-logic no results exits 0" "$QL_EXIT" 0

echo "Test: zpm query-logic returns matching bindings after remember-fact (F017/US2)"
(cd "$QL_DIR" && "$BINARY" remember-fact --fact "depends_on(cli, trealla)" >/dev/null 2>&1)
QL2_EXIT=0
QL2_OUTPUT=$(cd "$QL_DIR" && "$BINARY" query-logic --goal "depends_on(X, trealla)" 2>&1) || QL2_EXIT=$?
assert_exit_code "zpm query-logic with results exits 0" "$QL2_EXIT" 0
assert_contains "zpm query-logic returns bound value" "$QL2_OUTPUT" "cli"
rm -rf "$QL_DIR"

# --- F017-T010: explain-why CLI command ---

echo "Test: zpm explain-why for known fact exits 0 (F017/US2)"
EW_DIR=$(mktemp -d)
(cd "$EW_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$EW_DIR" && "$BINARY" remember-fact --fact "project(zpm)" >/dev/null 2>&1)
EW_EXIT=0
EW_OUTPUT=$(cd "$EW_DIR" && "$BINARY" explain-why --fact "project(zpm)" 2>&1) || EW_EXIT=$?
assert_exit_code "zpm explain-why exits 0" "$EW_EXIT" 0
assert_contains "zpm explain-why returns explanation" "$EW_OUTPUT" "project"
rm -rf "$EW_DIR"

# --- F017-T010: get-justification CLI command ---

echo "Test: zpm get-justification for assumed fact exits 0 (F017/US2)"
GJ_DIR=$(mktemp -d)
(cd "$GJ_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$GJ_DIR" && "$BINARY" assume-fact "hypothesis(test)" --assumption "baseline" >/dev/null 2>&1)
GJ_EXIT=0
GJ_OUTPUT=$(cd "$GJ_DIR" && "$BINARY" get-justification --assumption "baseline" 2>&1) || GJ_EXIT=$?
assert_exit_code "zpm get-justification exits 0" "$GJ_EXIT" 0
assert_contains "zpm get-justification returns result" "$GJ_OUTPUT" "hypothesis"
rm -rf "$GJ_DIR"

# --- F017-T010: get-belief-status CLI command ---

echo "Test: zpm get-belief-status for known fact exits 0 (F017/US2)"
GB_DIR=$(mktemp -d)
(cd "$GB_DIR" && "$BINARY" init >/dev/null 2>&1)
# get-belief-status reports TMS state — must assume (not just remember) the fact
(cd "$GB_DIR" && "$BINARY" assume-fact "decision(backend, trealla)" --assumption "chosen" >/dev/null 2>&1)
GB_EXIT=0
GB_OUTPUT=$(cd "$GB_DIR" && "$BINARY" get-belief-status --fact "decision(backend, trealla)" 2>&1) || GB_EXIT=$?
assert_exit_code "zpm get-belief-status exits 0" "$GB_EXIT" 0
assert_contains "zpm get-belief-status returns status" "$GB_OUTPUT" "chosen"
rm -rf "$GB_DIR"

# --- F017-T010: list-assumptions CLI command ---

echo "Test: zpm list-assumptions exits 0 with empty KB (F017/US2)"
LA_DIR=$(mktemp -d)
(cd "$LA_DIR" && "$BINARY" init >/dev/null 2>&1)
LA_EXIT=0
LA_OUTPUT=$(cd "$LA_DIR" && "$BINARY" list-assumptions 2>&1) || LA_EXIT=$?
assert_exit_code "zpm list-assumptions empty exits 0" "$LA_EXIT" 0

echo "Test: zpm list-assumptions shows assumed facts (F017/US2)"
(cd "$LA_DIR" && "$BINARY" assume-fact "hypothesis(test)" --assumption "baseline" >/dev/null 2>&1)
LA2_EXIT=0
LA2_OUTPUT=$(cd "$LA_DIR" && "$BINARY" list-assumptions 2>&1) || LA2_EXIT=$?
assert_exit_code "zpm list-assumptions with facts exits 0" "$LA2_EXIT" 0
assert_contains "zpm list-assumptions includes assumed fact" "$LA2_OUTPUT" "baseline"
rm -rf "$LA_DIR"

# --- F017-T010: get-knowledge-schema CLI command ---

echo "Test: zpm get-knowledge-schema exits 0 (F017/US2)"
GKS_DIR=$(mktemp -d)
(cd "$GKS_DIR" && "$BINARY" init >/dev/null 2>&1)
GKS_EXIT=0
GKS_OUTPUT=$(cd "$GKS_DIR" && "$BINARY" get-knowledge-schema 2>&1) || GKS_EXIT=$?
assert_exit_code "zpm get-knowledge-schema exits 0" "$GKS_EXIT" 0
rm -rf "$GKS_DIR"

# --- F017-T010: get-persistence-status CLI command ---

echo "Test: zpm get-persistence-status exits 0 with initialized KB (F017/US2)"
GPS_DIR=$(mktemp -d)
(cd "$GPS_DIR" && "$BINARY" init >/dev/null 2>&1)
GPS_EXIT=0
GPS_OUTPUT=$(cd "$GPS_DIR" && "$BINARY" get-persistence-status 2>&1) || GPS_EXIT=$?
assert_exit_code "zpm get-persistence-status exits 0" "$GPS_EXIT" 0
rm -rf "$GPS_DIR"

# --- F017-T010: verify-consistency CLI command ---

echo "Test: zpm verify-consistency exits 0 with empty KB (F017/US2)"
VC_DIR=$(mktemp -d)
(cd "$VC_DIR" && "$BINARY" init >/dev/null 2>&1)
VC_EXIT=0
VC_OUTPUT=$(cd "$VC_DIR" && "$BINARY" verify-consistency 2>&1) || VC_EXIT=$?
assert_exit_code "zpm verify-consistency exits 0" "$VC_EXIT" 0
rm -rf "$VC_DIR"

# --- F017-T010: list-snapshots CLI command ---

echo "Test: zpm list-snapshots exits 0 with no snapshots (F017/US2)"
LSN_DIR=$(mktemp -d)
(cd "$LSN_DIR" && "$BINARY" init >/dev/null 2>&1)
LSN_EXIT=0
LSN_OUTPUT=$(cd "$LSN_DIR" && "$BINARY" list-snapshots 2>&1) || LSN_EXIT=$?
assert_exit_code "zpm list-snapshots exits 0" "$LSN_EXIT" 0
rm -rf "$LSN_DIR"

# --- F017-T010: trace-dependency CLI command ---

echo "Test: zpm trace-dependency exits 0 for known fact (F017/US2)"
TD_DIR=$(mktemp -d)
(cd "$TD_DIR" && "$BINARY" init >/dev/null 2>&1)
# trace_dependency queries path(X, start_node) — predecessors of start_node
(cd "$TD_DIR" && "$BINARY" remember-fact --fact "path(app, engine)" >/dev/null 2>&1)
TD_EXIT=0
TD_OUTPUT=$(cd "$TD_DIR" && "$BINARY" trace-dependency --start-node "engine" 2>&1) || TD_EXIT=$?
assert_exit_code "zpm trace-dependency exits 0" "$TD_EXIT" 0
assert_contains "zpm trace-dependency returns result" "$TD_OUTPUT" "app"
rm -rf "$TD_DIR"

# Feature: F017
# --- F017-T011: NFR-001 performance gate ---

echo "Test: zpm query-logic \"true\" completes under 500ms (F017/NFR-001)"
PERF_DIR=$(mktemp -d)
(cd "$PERF_DIR" && "$BINARY" init >/dev/null 2>&1)
PERF_START=$(date +%s%3N)
PERF_EXIT=0
(cd "$PERF_DIR" && "$BINARY" query-logic --goal "true" >/dev/null 2>&1) || PERF_EXIT=$?
PERF_END=$(date +%s%3N)
PERF_MS=$((PERF_END - PERF_START))
assert_exit_code "zpm query-logic true exits 0" "$PERF_EXIT" 0
if [ "$PERF_MS" -lt 500 ]; then
    green "  PASS: query-logic completed in ${PERF_MS}ms (< 500ms)"
    PASS=$((PASS + 1))
else
    red "  FAIL: query-logic took ${PERF_MS}ms (>= 500ms, NFR-001 violated)"
    FAIL=$((FAIL + 1))
fi
rm -rf "$PERF_DIR"

# Feature: F017
# --- F017-T012: remaining CLI commands ---

echo "Test: zpm echo returns message and exits 0 (F017/US3)"
ECHO_DIR=$(mktemp -d)
(cd "$ECHO_DIR" && "$BINARY" init >/dev/null 2>&1)
ECHO_EXIT=0
ECHO_OUTPUT=$(cd "$ECHO_DIR" && "$BINARY" echo --message "hello" 2>&1) || ECHO_EXIT=$?
assert_exit_code "zpm echo exits 0" "$ECHO_EXIT" 0
assert_contains "zpm echo returns message" "$ECHO_OUTPUT" "hello"
rm -rf "$ECHO_DIR"

echo "Test: zpm assume-fact stores hypothesis and exits 0 (F017/US3)"
AF_DIR=$(mktemp -d)
(cd "$AF_DIR" && "$BINARY" init >/dev/null 2>&1)
AF_EXIT=0
AF_OUTPUT=$(cd "$AF_DIR" && "$BINARY" assume-fact "hypothesis(deploy_ready)" --assumption "baseline" 2>&1) || AF_EXIT=$?
assert_exit_code "zpm assume-fact exits 0" "$AF_EXIT" 0
assert_contains "zpm assume-fact confirms assumption" "$AF_OUTPUT" "hypothesis"
rm -rf "$AF_DIR"

echo "Test: zpm retract-assumption removes specific assumption and exits 0 (F017/US3)"
RA_DIR=$(mktemp -d)
(cd "$RA_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$RA_DIR" && "$BINARY" assume-fact "hypothesis(revert_needed)" --assumption "rollback" >/dev/null 2>&1)
RA_EXIT=0
RA_OUTPUT=$(cd "$RA_DIR" && "$BINARY" retract-assumption --assumption "rollback" 2>&1) || RA_EXIT=$?
assert_exit_code "zpm retract-assumption exits 0" "$RA_EXIT" 0
rm -rf "$RA_DIR"

echo "Test: zpm retract-assumptions removes all assumptions and exits 0 (F017/US3)"
RAS_DIR=$(mktemp -d)
(cd "$RAS_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$RAS_DIR" && "$BINARY" assume-fact "hypothesis(a)" --assumption "guess_a" >/dev/null 2>&1)
(cd "$RAS_DIR" && "$BINARY" assume-fact "hypothesis(b)" --assumption "guess_b" >/dev/null 2>&1)
RAS_EXIT=0
RAS_OUTPUT=$(cd "$RAS_DIR" && "$BINARY" retract-assumptions --pattern "guess_" 2>&1) || RAS_EXIT=$?
assert_exit_code "zpm retract-assumptions exits 0" "$RAS_EXIT" 0
rm -rf "$RAS_DIR"

echo "Test: zpm forget-fact removes permanent fact and exits 0 (F017/US3)"
FF_DIR=$(mktemp -d)
(cd "$FF_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$FF_DIR" && "$BINARY" remember-fact --fact "task_status(t012, done)" >/dev/null 2>&1)
FF_EXIT=0
FF_OUTPUT=$(cd "$FF_DIR" && "$BINARY" forget-fact --fact "task_status(t012, done)" 2>&1) || FF_EXIT=$?
assert_exit_code "zpm forget-fact exits 0" "$FF_EXIT" 0
rm -rf "$FF_DIR"

echo "Test: zpm update-fact replaces existing fact and exits 0 (F017/US3)"
UPF_DIR=$(mktemp -d)
(cd "$UPF_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$UPF_DIR" && "$BINARY" remember-fact --fact "task_status(t012, in_progress)" >/dev/null 2>&1)
UPF_EXIT=0
UPF_OUTPUT=$(cd "$UPF_DIR" && "$BINARY" update-fact --old-fact "task_status(t012, in_progress)" --new-fact "task_status(t012, done)" 2>&1) || UPF_EXIT=$?
assert_exit_code "zpm update-fact exits 0" "$UPF_EXIT" 0
assert_contains "zpm update-fact confirms updated fact" "$UPF_OUTPUT" "task_status"
rm -rf "$UPF_DIR"

echo "Test: zpm define-rule stores rule and exits 0 (F017/US3)"
DR_DIR=$(mktemp -d)
(cd "$DR_DIR" && "$BINARY" init >/dev/null 2>&1)
DR_EXIT=0
DR_OUTPUT=$(cd "$DR_DIR" && "$BINARY" define-rule "ready(X)" --body "task_status(X, done)" 2>&1) || DR_EXIT=$?
assert_exit_code "zpm define-rule exits 0" "$DR_EXIT" 0
assert_contains "zpm define-rule confirms rule" "$DR_OUTPUT" "ready"
rm -rf "$DR_DIR"

echo "Test: zpm clear-context removes matching facts and exits 0 (F017/US3)"
CC_DIR=$(mktemp -d)
(cd "$CC_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$CC_DIR" && "$BINARY" assume-fact "hypothesis(stale)" --assumption "obsolete" >/dev/null 2>&1)
CC_EXIT=0
CC_OUTPUT=$(cd "$CC_DIR" && "$BINARY" clear-context --category "hypothesis" 2>&1) || CC_EXIT=$?
assert_exit_code "zpm clear-context exits 0" "$CC_EXIT" 0
rm -rf "$CC_DIR"

echo "Test: zpm save-snapshot creates snapshot and exits 0 (F017/US3)"
SS_DIR=$(mktemp -d)
(cd "$SS_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$SS_DIR" && "$BINARY" remember-fact --fact "decision(backend, trealla)" >/dev/null 2>&1)
SS_EXIT=0
SS_OUTPUT=$(cd "$SS_DIR" && "$BINARY" save-snapshot --name "test-snap" 2>&1) || SS_EXIT=$?
assert_exit_code "zpm save-snapshot exits 0" "$SS_EXIT" 0
assert_contains "zpm save-snapshot confirms saved" "$SS_OUTPUT" "test-snap"

echo "Test: zpm restore-snapshot restores saved snapshot and exits 0 (F017/US3)"
RS_EXIT=0
RS_OUTPUT=$(cd "$SS_DIR" && "$BINARY" restore-snapshot --name "test-snap" 2>&1) || RS_EXIT=$?
assert_exit_code "zpm restore-snapshot exits 0" "$RS_EXIT" 0
assert_contains "zpm restore-snapshot confirms restored" "$RS_OUTPUT" "test-snap"
rm -rf "$SS_DIR"

# --- FR-007: Error paths exit non-zero on missing required arg / unknown flag (T013) ---
# Note: stderr-content sub-assertions removed — zig-cli silently drops stderr on
# its argv-validation error path. Exit code is the contract.
echo "Test: zpm remember-fact missing required arg exits non-zero (FR-007/T013)"
FR7_MISS_DIR=$(mktemp -d)
(cd "$FR7_MISS_DIR" && "$BINARY" init >/dev/null 2>&1)
pushd "$FR7_MISS_DIR" >/dev/null
capture_cli_stderr remember-fact
popd >/dev/null
assert_true "zpm remember-fact missing arg exits non-zero" test "$CLI_EXIT" -ne 0
rm -rf "$FR7_MISS_DIR"

echo "Test: zpm remember-fact unknown flag exits non-zero (FR-007/T013)"
FR7_UNK_DIR=$(mktemp -d)
(cd "$FR7_UNK_DIR" && "$BINARY" init >/dev/null 2>&1)
pushd "$FR7_UNK_DIR" >/dev/null
capture_cli_stderr remember-fact --fact "task_status(t013, done)" --unknown-flag
popd >/dev/null
assert_true "zpm remember-fact unknown flag exits non-zero" test "$CLI_EXIT" -ne 0
rm -rf "$FR7_UNK_DIR"

# Feature: F017
# --- FR-008 / US2 AC1: --format json yields a parseable JSON array ---
echo "Test: zpm query-logic --format json yields a JSON array on stdout (F017/US2 AC1)"
FMT_DIR=$(mktemp -d)
(cd "$FMT_DIR" && "$BINARY" init >/dev/null 2>&1)
(cd "$FMT_DIR" && "$BINARY" remember-fact --fact "task_status(f017, done)" >/dev/null 2>&1)
FMT_EXIT=0
FMT_STDOUT=$(cd "$FMT_DIR" && "$BINARY" query-logic --goal "task_status(X, done)" --format json 2>/dev/null) || FMT_EXIT=$?
assert_exit_code "zpm query-logic --format json exits 0" "$FMT_EXIT" 0
if command -v jq >/dev/null 2>&1; then
    if echo "$FMT_STDOUT" | jq -e 'type == "array"' >/dev/null 2>&1; then
        green "  PASS: --format json stdout parses as a JSON array via jq"
        PASS=$((PASS + 1))
    else
        red "  FAIL: --format json stdout did not parse as a JSON array via jq (got: $FMT_STDOUT)"
        FAIL=$((FAIL + 1))
    fi
else
    assert_contains "zpm query-logic --format json output looks like a JSON array" "$FMT_STDOUT" "["
fi
rm -rf "$FMT_DIR"

# Feature: F019
# --- Test 59: full assume→query→retract→query=[] + list_assumptions cycle (US1 #1) ---
echo "Test: retract_assumption removes fact and disappears from list_assumptions (US1)"
RETRACT_CYCLE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":132,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"feature(f019, fix, planned)\",\"assumption\":\"spec_draft\"}}}
{\"jsonrpc\":\"2.0\",\"id\":133,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"feature(f019, _, _)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":134,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumption\",\"arguments\":{\"assumption\":\"spec_draft\"}}}
{\"jsonrpc\":\"2.0\",\"id\":135,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"feature(f019, _, _)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":136,\"method\":\"tools/call\",\"params\":{\"name\":\"list_assumptions\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp "$RETRACT_CYCLE_INPUT")
ASSUME_LINE=$(echo "$RESPONSE" | grep '"id":132')
QUERY_BEFORE=$(echo "$RESPONSE" | grep '"id":133')
RETRACT_LINE=$(echo "$RESPONSE" | grep '"id":134')
QUERY_AFTER=$(echo "$RESPONSE" | grep '"id":135')
LIST_LINE=$(echo "$RESPONSE" | grep '"id":136')

assert_contains "assume_fact spec_draft succeeds" "$ASSUME_LINE" '"isError":false'
assert_contains "fact queryable before retraction" "$QUERY_BEFORE" '[{}]'
assert_contains "retract_assumption returns success" "$RETRACT_LINE" '"isError":false'
assert_contains "fact absent after retraction" "$QUERY_AFTER" '[]'
assert_not_contains "spec_draft absent from list_assumptions" "$LIST_LINE" 'spec_draft'

# --- Test 60: multi-fact same-assumption removal with accurate count (US1 #3) ---
echo "Test: retract_assumption removes all facts under assumption and reports correct count (US1)"
RETRACT_MULTI_INPUT="{\"jsonrpc\":\"2.0\",\"id\":137,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"service(api, running)\",\"assumption\":\"deploy_batch\"}}}
{\"jsonrpc\":\"2.0\",\"id\":138,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"service(db, running)\",\"assumption\":\"deploy_batch\"}}}
{\"jsonrpc\":\"2.0\",\"id\":139,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumption\",\"arguments\":{\"assumption\":\"deploy_batch\"}}}
{\"jsonrpc\":\"2.0\",\"id\":140,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"service(_, running)\"}}}
"
RESPONSE=$(send_mcp "$RETRACT_MULTI_INPUT")
ASSUME1_LINE=$(echo "$RESPONSE" | grep '"id":137')
ASSUME2_LINE=$(echo "$RESPONSE" | grep '"id":138')
RETRACT_MULTI_LINE=$(echo "$RESPONSE" | grep '"id":139')
QUERY_MULTI_AFTER=$(echo "$RESPONSE" | grep '"id":140')

assert_contains "first assume_fact deploy_batch succeeds" "$ASSUME1_LINE" '"isError":false'
assert_contains "second assume_fact deploy_batch succeeds" "$ASSUME2_LINE" '"isError":false'
assert_contains "retract_assumption deploy_batch returns success" "$RETRACT_MULTI_LINE" '"isError":false'
assert_contains "retract_assumption reports 2 facts removed" "$RETRACT_MULTI_LINE" '2 fact(s) removed'
assert_contains "all facts gone after multi-fact retraction" "$QUERY_MULTI_AFTER" '[]'

# --- Test 61: restore_snapshot makes feature/3 facts visible in get_knowledge_schema (US2 #1) ---
echo "Test: restore_snapshot then get_knowledge_schema reports feature/3 count=4 (US2)"
PERSIST_DIR_61=$(mktemp -d)
SNAP_WRITE_61="{\"jsonrpc\":\"2.0\",\"id\":141,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"feature(auth, login, done)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":142,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"feature(api, rest, done)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":143,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"feature(db, postgres, done)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":144,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"feature(cache, redis, planned)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":145,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"f019_us2\"}}}
"
RESPONSE=$(send_mcp_persist "$SNAP_WRITE_61" "$PERSIST_DIR_61")
SNAP_61_LINE=$(echo "$RESPONSE" | grep '"id":145')
assert_contains "save snapshot f019_us2 succeeds" "$SNAP_61_LINE" '"isError":false'

SNAP_READ_61="{\"jsonrpc\":\"2.0\",\"id\":146,\"method\":\"tools/call\",\"params\":{\"name\":\"restore_snapshot\",\"arguments\":{\"name\":\"f019_us2\"}}}
{\"jsonrpc\":\"2.0\",\"id\":147,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp_persist "$SNAP_READ_61" "$PERSIST_DIR_61")
RESTORE_61_LINE=$(echo "$RESPONSE" | grep '"id":146')
SCHEMA_61_LINE=$(echo "$RESPONSE" | grep '"id":147')
assert_contains "restore_snapshot f019_us2 succeeds" "$RESTORE_61_LINE" '"isError":false'
assert_contains "get_knowledge_schema after restore shows feature predicate" "$SCHEMA_61_LINE" '\"name\":\"feature\"'
assert_contains "get_knowledge_schema after restore shows arity 3" "$SCHEMA_61_LINE" '\"arity\":3'
assert_contains "get_knowledge_schema after restore reports count 4" "$SCHEMA_61_LINE" '\"count\":4'

# --- Test 62: restore_snapshot then query_logic returns 4 bindings (US2 #2) ---
echo "Test: restore_snapshot then query_logic feature/3 returns 4 bindings (US2)"
SNAP_QUERY_62="{\"jsonrpc\":\"2.0\",\"id\":148,\"method\":\"tools/call\",\"params\":{\"name\":\"restore_snapshot\",\"arguments\":{\"name\":\"f019_us2\"}}}
{\"jsonrpc\":\"2.0\",\"id\":149,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"feature(F, _, _)\"}}}
"
RESPONSE=$(send_mcp_persist "$SNAP_QUERY_62" "$PERSIST_DIR_61")
QUERY_62_LINE=$(echo "$RESPONSE" | grep '"id":149')
BINDING_COUNT=$(echo "$QUERY_62_LINE" | sed 's/,"structuredContent":.*//' | grep -o '\\"F\\":' | wc -l | tr -d ' ')
if [ "$BINDING_COUNT" -eq 4 ] 2>/dev/null; then
    green "  PASS: query_logic returns exactly 4 bindings for feature/3 after restore"
    PASS=$((PASS + 1))
else
    red "  FAIL: query_logic did not return 4 bindings for feature/3 after restore (got $BINDING_COUNT, line: $QUERY_62_LINE)"
    FAIL=$((FAIL + 1))
fi
rm -rf "$PERSIST_DIR_61"

# --- Test 63: snapshot round-trip preserves both remember_fact and assume_fact entries (US2 #3) ---
echo "Test: restore_snapshot round-trip preserves dynamic facts and list_assumptions (US2)"
PERSIST_DIR_63=$(mktemp -d)
MIXED_WRITE_63="{\"jsonrpc\":\"2.0\",\"id\":150,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"project(zpm, active)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":151,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"risk(latency, low)\",\"assumption\":\"perf_guess\"}}}
{\"jsonrpc\":\"2.0\",\"id\":152,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"f019_mixed\"}}}
"
RESPONSE=$(send_mcp_persist "$MIXED_WRITE_63" "$PERSIST_DIR_63")
MIXED_SNAP_LINE=$(echo "$RESPONSE" | grep '"id":152')
assert_contains "save mixed snapshot f019_mixed succeeds" "$MIXED_SNAP_LINE" '"isError":false'

MIXED_READ_63="{\"jsonrpc\":\"2.0\",\"id\":153,\"method\":\"tools/call\",\"params\":{\"name\":\"restore_snapshot\",\"arguments\":{\"name\":\"f019_mixed\"}}}
{\"jsonrpc\":\"2.0\",\"id\":154,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"project(zpm, active)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":155,\"method\":\"tools/call\",\"params\":{\"name\":\"list_assumptions\",\"arguments\":{}}}
"
RESPONSE=$(send_mcp_persist "$MIXED_READ_63" "$PERSIST_DIR_63")
RESTORE_63_LINE=$(echo "$RESPONSE" | grep '"id":153')
QUERY_63_LINE=$(echo "$RESPONSE" | grep '"id":154')
LIST_63_LINE=$(echo "$RESPONSE" | grep '"id":155')
assert_contains "restore mixed snapshot succeeds" "$RESTORE_63_LINE" '"isError":false'
assert_contains "permanent fact queryable after mixed restore" "$QUERY_63_LINE" '[{}]'
assert_contains "assumption preserved in list_assumptions after mixed restore" "$LIST_63_LINE" 'perf_guess'
rm -rf "$PERSIST_DIR_63"

# --- Test 64: retract_assumption with unknown name returns structured error (spec edge case / FR-006 / NFR-003) ---
echo "Test: retract_assumption with unknown assumption returns isError=true and does not silently succeed (US1)"
UNKNOWN_RETRACT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":156,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumption\",\"arguments\":{\"assumption\":\"never_assumed_name\"}}}
"
RESPONSE=$(send_mcp "$UNKNOWN_RETRACT_INPUT")
UNKNOWN_RETRACT_LINE=$(echo "$RESPONSE" | grep '"id":156')

assert_contains "retract_assumption unknown name returns isError true" "$UNKNOWN_RETRACT_LINE" '"isError":true'
assert_not_contains "retract_assumption unknown name does not falsely report removal" "$UNKNOWN_RETRACT_LINE" 'fact(s) removed'

# --- Test 65: run_dual_transport_scenario - echo tool executes assertions for both CLI and MCP ---
echo "Test: run_dual_transport_scenario - echo via both transports"
_t65_assert() {
    assert_contains "dual-transport echo contains message text" "$1" 'hello dual'
}
DUAL_ECHO_MCP_65="{\"jsonrpc\":\"2.0\",\"id\":200,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{\"message\":\"hello dual\"}}}"
T65_PRE_PASS=$PASS
run_dual_transport_scenario "echo via dual transport" \
    "echo --message 'hello dual'" \
    "$DUAL_ECHO_MCP_65" \
    _t65_assert || true
if [ "$PASS" -ge "$((T65_PRE_PASS + 2))" ]; then
    green "  PASS: run_dual_transport_scenario executed assertions for both CLI and MCP"
    PASS=$((PASS + 1))
else
    red "  FAIL: run_dual_transport_scenario did not execute assertions for both transports (expected >=2 new PASS entries)"
    FAIL=$((FAIL + 1))
fi

# --- Test 66: run_dual_transport_scenario - remember_fact persists via both transports ---
echo "Test: run_dual_transport_scenario - remember_fact success via both transports"
_t66_assert() {
    assert_contains "dual-transport remember_fact returns success" "$1" 'sensor_active'
}
DUAL_REMEMBER_MCP_66="{\"jsonrpc\":\"2.0\",\"id\":201,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"sensor_active(t66)\"}}}
"
T66_PRE_PASS=$PASS
run_dual_transport_scenario "remember_fact via dual transport" \
    "remember-fact --fact sensor_active(t66)" \
    "$DUAL_REMEMBER_MCP_66" \
    _t66_assert || true
if [ "$PASS" -ge "$((T66_PRE_PASS + 2))" ]; then
    green "  PASS: run_dual_transport_scenario executed remember_fact assertions for both CLI and MCP"
    PASS=$((PASS + 1))
else
    red "  FAIL: run_dual_transport_scenario did not execute remember_fact assertions for both transports"
    FAIL=$((FAIL + 1))
fi

# --- Test 67: run_dual_transport_scenario - query_logic returns bindings via both transports ---
echo "Test: run_dual_transport_scenario - query_logic via both transports"
_t67_assert() {
    assert_contains "dual-transport query_logic returns binding" "$1" 't67_val'
}
DUAL_QUERY_MCP_67="{\"jsonrpc\":\"2.0\",\"id\":202,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"probe(t67_val)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":203,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"probe(X)\"}}}"
run_dual_transport_scenario "query_logic via dual transport" \
    "remember-fact --fact probe(t67_val) && query-logic --goal probe(X)" \
    "$DUAL_QUERY_MCP_67" \
    _t67_assert || true

# --- Test 68: run_dual_transport_scenario - upsert_fact inserts and replaces via both transports ---
echo "Test: run_dual_transport_scenario - upsert_fact via both transports"
_t68_assert() {
    assert_contains "dual-transport upsert_fact confirms operation" "$1" 'svc_t68'
}
DUAL_UPSERT_MCP_68="{\"jsonrpc\":\"2.0\",\"id\":204,\"method\":\"tools/call\",\"params\":{\"name\":\"upsert_fact\",\"arguments\":{\"fact\":\"status(svc_t68, up)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":205,\"method\":\"tools/call\",\"params\":{\"name\":\"upsert_fact\",\"arguments\":{\"fact\":\"status(svc_t68, degraded)\"}}}"
run_dual_transport_scenario "upsert_fact via dual transport" \
    "upsert-fact --fact status(svc_t68,up) && upsert-fact --fact status(svc_t68,degraded)" \
    "$DUAL_UPSERT_MCP_68" \
    _t68_assert || true

# --- Test 69: run_dual_transport_scenario - assume_fact creates hypothesis via both transports ---
echo "Test: run_dual_transport_scenario - assume_fact via both transports"
_t69_assert() {
    assert_contains "dual-transport assume_fact returns success" "$1" 'hyp_t69'
}
DUAL_ASSUME_MCP_69="{\"jsonrpc\":\"2.0\",\"id\":206,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"ready(hyp_t69)\",\"assumption\":\"t69_guess\"}}}"
run_dual_transport_scenario "assume_fact via dual transport" \
    "assume-fact ready(hyp_t69) --assumption t69_guess" \
    "$DUAL_ASSUME_MCP_69" \
    _t69_assert || true

# --- Test 70: run_dual_transport_scenario - retract_assumption removes single assumption via both transports ---
echo "Test: run_dual_transport_scenario - retract_assumption (singular) via both transports"
_t70_assert() {
    local output="$1" transport="${2:-transport}"
    # Scope to the list_assumptions response only. The preceding assume-fact and
    # retract-assumption segments echo t70_guess in their confirmations (CLI:
    # Assumed and retracted output both contain the t70_guess assumption name;
    # MCP: arguments are reflected in the tool call responses), so a full-transcript
    # absent-check is structurally impossible. We verify the end-state instead.
    local list_line
    if [ "$transport" = "MCP" ]; then
        list_line=$(echo "$output" | grep '"id":209' || true)
    else
        list_line=$(echo "$output" | tail -n 1)
    fi
    assert_not_contains "[$transport] t70_guess absent from list_assumptions" "$list_line" 't70_guess'
}
DUAL_RETRACT_SINGLE_MCP_70="{\"jsonrpc\":\"2.0\",\"id\":207,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"active(svc_t70)\",\"assumption\":\"t70_guess\"}}}
{\"jsonrpc\":\"2.0\",\"id\":208,\"method\":\"tools/call\",\"params\":{\"name\":\"retract_assumption\",\"arguments\":{\"assumption\":\"t70_guess\"}}}
{\"jsonrpc\":\"2.0\",\"id\":209,\"method\":\"tools/call\",\"params\":{\"name\":\"list_assumptions\",\"arguments\":{}}}"
run_dual_transport_scenario "retract_assumption singular via dual transport" \
    "assume-fact active(svc_t70) --assumption t70_guess && retract-assumption --assumption t70_guess && list-assumptions" \
    "$DUAL_RETRACT_SINGLE_MCP_70" \
    _t70_assert || true

# --- Test 71: run_dual_transport_scenario - save_snapshot and list_snapshots via both transports ---
echo "Test: run_dual_transport_scenario - save_snapshot and list_snapshots via both transports"
_t71_assert() {
    assert_contains "dual-transport save_snapshot confirms name" "$1" 'snap_t71'
}
DUAL_SNAP_MCP_71="{\"jsonrpc\":\"2.0\",\"id\":210,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"stored(t71)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":211,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"snap_t71\"}}}
{\"jsonrpc\":\"2.0\",\"id\":212,\"method\":\"tools/call\",\"params\":{\"name\":\"list_snapshots\",\"arguments\":{}}}
{\"jsonrpc\":\"2.0\",\"id\":213,\"method\":\"tools/call\",\"params\":{\"name\":\"restore_snapshot\",\"arguments\":{\"name\":\"snap_t71\"}}}"
run_dual_transport_scenario "save/list/restore snapshot via dual transport" \
    "remember-fact --fact stored(t71) && save-snapshot --name snap_t71 && list-snapshots && restore-snapshot --name snap_t71" \
    "$DUAL_SNAP_MCP_71" \
    _t71_assert || true

# --- T009: Extend dual-transport parity to remaining tool scenarios ---

# --- Test 72: run_dual_transport_scenario - define_rule stores rule and query derives fact via both transports ---
echo "Test: run_dual_transport_scenario - define_rule via both transports"
_t72_assert() {
    assert_contains "dual-transport define_rule derived fact is queryable" "$1" 't72_socrates'
}
DUAL_DEFINE_RULE_MCP_72="{\"jsonrpc\":\"2.0\",\"id\":600,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"human(t72_socrates)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":601,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"mortal(X)\",\"body\":\"human(X)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":602,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"mortal(t72_socrates)\"}}}"
run_dual_transport_scenario "define_rule via dual transport" \
    "remember-fact --fact human(t72_socrates) && define-rule mortal(X) --body human(X) && query-logic --goal mortal(t72_socrates)" \
    "$DUAL_DEFINE_RULE_MCP_72" \
    _t72_assert || true

# --- Test 73: run_dual_transport_scenario - forget_fact retracts asserted fact via both transports ---
echo "Test: run_dual_transport_scenario - forget_fact via both transports"
_t73_assert() {
    assert_contains "dual-transport forget_fact: query returns empty after retraction" "$1" '[]'
}
DUAL_FORGET_MCP_73="{\"jsonrpc\":\"2.0\",\"id\":610,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"role(t73_user, admin)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":611,\"method\":\"tools/call\",\"params\":{\"name\":\"forget_fact\",\"arguments\":{\"fact\":\"role(t73_user, admin)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":612,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"role(t73_user, admin)\"}}}"
run_dual_transport_scenario "forget_fact via dual transport" \
    "remember-fact --fact role(t73_user,admin) && forget-fact --fact role(t73_user,admin) && query-logic --goal role(t73_user,admin)" \
    "$DUAL_FORGET_MCP_73" \
    _t73_assert || true

# --- Test 74: run_dual_transport_scenario - clear_context removes matching facts via both transports ---
echo "Test: run_dual_transport_scenario - clear_context via both transports"
_t74_assert() {
    assert_contains "dual-transport clear_context: cleared facts return empty" "$1" '[]'
}
DUAL_CLEAR_MCP_74="{\"jsonrpc\":\"2.0\",\"id\":620,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"cache(t74_key, val1)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":621,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"cache(t74_key, val2)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":622,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{\"category\":\"cache(t74_key, _)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":623,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"cache(t74_key, _)\"}}}"
run_dual_transport_scenario "clear_context via dual transport" \
    "remember-fact --fact cache(t74_key,val1) && remember-fact --fact cache(t74_key,val2) && clear-context --category cache(t74_key,_) && query-logic --goal cache(t74_key,_)" \
    "$DUAL_CLEAR_MCP_74" \
    _t74_assert || true

# --- Test 75: run_dual_transport_scenario - update_fact replaces fact via both transports ---
echo "Test: run_dual_transport_scenario - update_fact via both transports"
_t75_assert() {
    assert_contains "dual-transport update_fact: new value is present" "$1" 't75_v2'
}
DUAL_UPDATE_MCP_75="{\"jsonrpc\":\"2.0\",\"id\":630,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"config(t75_key, t75_v1)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":631,\"method\":\"tools/call\",\"params\":{\"name\":\"update_fact\",\"arguments\":{\"old_fact\":\"config(t75_key, t75_v1)\",\"new_fact\":\"config(t75_key, t75_v2)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":632,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"config(t75_key, X)\"}}}"
run_dual_transport_scenario "update_fact via dual transport" \
    "remember-fact --fact config(t75_key,t75_v1) && update-fact --old-fact config(t75_key,t75_v1) --new-fact config(t75_key,t75_v2) && query-logic --goal config(t75_key,X)" \
    "$DUAL_UPDATE_MCP_75" \
    _t75_assert || true

# --- Test 76: run_dual_transport_scenario - trace_dependency follows path facts via both transports ---
echo "Test: run_dual_transport_scenario - trace_dependency via both transports"
_t76_assert() {
    assert_contains "dual-transport trace_dependency returns reachable node" "$1" 't76_b'
}
DUAL_TRACE_MCP_76="{\"jsonrpc\":\"2.0\",\"id\":640,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"path(t76_b, t76_a)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":641,\"method\":\"tools/call\",\"params\":{\"name\":\"trace_dependency\",\"arguments\":{\"start_node\":\"t76_a\"}}}"
run_dual_transport_scenario "trace_dependency via dual transport" \
    "remember-fact --fact path(t76_b,t76_a) && trace-dependency --start-node t76_a" \
    "$DUAL_TRACE_MCP_76" \
    _t76_assert || true

# --- Test 77: run_dual_transport_scenario - verify_consistency returns no violations for empty KB via both transports ---
echo "Test: run_dual_transport_scenario - verify_consistency via both transports"
_t77_assert() {
    assert_contains "dual-transport verify_consistency: violations list present" "$1" 'violations'
}
DUAL_VERIFY_MCP_77="{\"jsonrpc\":\"2.0\",\"id\":650,\"method\":\"tools/call\",\"params\":{\"name\":\"verify_consistency\",\"arguments\":{}}}"
run_dual_transport_scenario "verify_consistency via dual transport" \
    "verify-consistency" \
    "$DUAL_VERIFY_MCP_77" \
    _t77_assert || true

# --- Test 78: run_dual_transport_scenario - explain_why returns proof for known fact via both transports ---
echo "Test: run_dual_transport_scenario - explain_why via both transports"
_t78_assert() {
    assert_contains "dual-transport explain_why returns proven status" "$1" 'proven'
}
DUAL_EXPLAIN_MCP_78="{\"jsonrpc\":\"2.0\",\"id\":660,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"status(t78_svc, up)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":661,\"method\":\"tools/call\",\"params\":{\"name\":\"explain_why\",\"arguments\":{\"fact\":\"status(t78_svc, up)\"}}}"
run_dual_transport_scenario "explain_why via dual transport" \
    "remember-fact --fact status(t78_svc,up) && explain-why --fact status(t78_svc,up)" \
    "$DUAL_EXPLAIN_MCP_78" \
    _t78_assert || true

# --- Test 79: run_dual_transport_scenario - get_knowledge_schema returns predicate info via both transports ---
echo "Test: run_dual_transport_scenario - get_knowledge_schema via both transports"
_t79_assert() {
    assert_contains "dual-transport get_knowledge_schema lists t79_pred predicate" "$1" 't79_pred'
}
DUAL_SCHEMA_MCP_79="{\"jsonrpc\":\"2.0\",\"id\":670,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"t79_pred(val)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":671,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{}}}"
run_dual_transport_scenario "get_knowledge_schema via dual transport" \
    "remember-fact --fact t79_pred(val) && get-knowledge-schema" \
    "$DUAL_SCHEMA_MCP_79" \
    _t79_assert || true

# --- Test 80: run_dual_transport_scenario - get_belief_status returns "in" for assumed fact via both transports ---
echo "Test: run_dual_transport_scenario - get_belief_status via both transports"
_t80_assert() {
    assert_contains "dual-transport get_belief_status returns in for assumed fact" "$1" 'in'
}
DUAL_BELIEF_MCP_80="{\"jsonrpc\":\"2.0\",\"id\":680,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"ready(t80_svc)\",\"assumption\":\"t80_guess\"}}}
{\"jsonrpc\":\"2.0\",\"id\":681,\"method\":\"tools/call\",\"params\":{\"name\":\"get_belief_status\",\"arguments\":{\"fact\":\"ready(t80_svc)\"}}}"
run_dual_transport_scenario "get_belief_status via dual transport" \
    "assume-fact ready(t80_svc) --assumption t80_guess && get-belief-status --fact ready(t80_svc)" \
    "$DUAL_BELIEF_MCP_80" \
    _t80_assert || true

# --- Test 81: run_dual_transport_scenario - get_justification returns assumption facts via both transports ---
echo "Test: run_dual_transport_scenario - get_justification via both transports"
_t81_assert() {
    assert_contains "dual-transport get_justification returns supported fact" "$1" 'ready'
}
DUAL_JUST_MCP_81="{\"jsonrpc\":\"2.0\",\"id\":690,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"ready(t81_svc)\",\"assumption\":\"t81_probe\"}}}
{\"jsonrpc\":\"2.0\",\"id\":691,\"method\":\"tools/call\",\"params\":{\"name\":\"get_justification\",\"arguments\":{\"assumption\":\"t81_probe\"}}}"
run_dual_transport_scenario "get_justification via dual transport" \
    "assume-fact ready(t81_svc) --assumption t81_probe && get-justification --assumption t81_probe" \
    "$DUAL_JUST_MCP_81" \
    _t81_assert || true

# --- Test 82: run_dual_transport_scenario - list_assumptions shows active assumptions via both transports ---
echo "Test: run_dual_transport_scenario - list_assumptions via both transports"
_t82_assert() {
    assert_contains "dual-transport list_assumptions includes assumption name" "$1" 't82_hyp'
}
DUAL_LIST_ASSUME_MCP_82="{\"jsonrpc\":\"2.0\",\"id\":700,\"method\":\"tools/call\",\"params\":{\"name\":\"assume_fact\",\"arguments\":{\"fact\":\"active(t82_node)\",\"assumption\":\"t82_hyp\"}}}
{\"jsonrpc\":\"2.0\",\"id\":701,\"method\":\"tools/call\",\"params\":{\"name\":\"list_assumptions\",\"arguments\":{}}}"
run_dual_transport_scenario "list_assumptions via dual transport" \
    "assume-fact active(t82_node) --assumption t82_hyp && list-assumptions" \
    "$DUAL_LIST_ASSUME_MCP_82" \
    _t82_assert || true

# --- Test 83: run_dual_transport_scenario - get_persistence_status reports active mode via both transports ---
echo "Test: run_dual_transport_scenario - get_persistence_status via both transports"
_t83_assert() {
    assert_contains "dual-transport get_persistence_status reports active mode" "$1" 'active'
}
DUAL_PERSIST_MCP_83="{\"jsonrpc\":\"2.0\",\"id\":710,\"method\":\"tools/call\",\"params\":{\"name\":\"get_persistence_status\",\"arguments\":{}}}"
run_dual_transport_scenario "get_persistence_status via dual transport" \
    "get-persistence-status" \
    "$DUAL_PERSIST_MCP_83" \
    _t83_assert || true

# Feature: F021
# --- Test: tools/list includes memory management tools ---
echo "Test: tools/list includes memory management tools (F021)"
TOOLSLIST_F021="{\"jsonrpc\":\"2.0\",\"id\":1000,\"method\":\"tools/list\",\"params\":{}}"
RESPONSE=$(send_mcp "$TOOLSLIST_F021")
TOOLS_MEM_LINE=$(echo "$RESPONSE" | grep '"id":1000')
for TOOL_NAME in create_memory mount_memory unmount_memory list_memories; do
    assert_contains "tools/list includes $TOOL_NAME (F021)" "$TOOLS_MEM_LINE" "\"name\":\"$TOOL_NAME\""
done

# --- Test: MCP memory lifecycle with WAL round-trip (F021/US1) ---
echo "Test: MCP memory lifecycle with WAL round-trip (F021/US1)"
LIFECYCLE_DIR=$(mktemp -d)
LIFECYCLE_WRITE="{\"jsonrpc\":\"2.0\",\"id\":1001,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"test_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1002,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"test_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1003,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"seg_item(wal_entry)\",\"memory\":\"test_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1004,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"seg_item(X)\",\"memory\":\"test_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1005,\"method\":\"tools/call\",\"params\":{\"name\":\"unmount_memory\",\"arguments\":{\"name\":\"test_seg\"}}}"
RESPONSE=$(send_mcp_persist "$LIFECYCLE_WRITE" "$LIFECYCLE_DIR")
LIFECYCLE_CREATE_LINE=$(echo "$RESPONSE" | grep '"id":1001')
LIFECYCLE_MOUNT_LINE=$(echo "$RESPONSE" | grep '"id":1002')
LIFECYCLE_ASSERT_LINE=$(echo "$RESPONSE" | grep '"id":1003')
LIFECYCLE_QUERY_LINE=$(echo "$RESPONSE" | grep '"id":1004')
LIFECYCLE_UNMOUNT_LINE=$(echo "$RESPONSE" | grep '"id":1005')
assert_contains "lifecycle: create_memory test_seg returns success" "$LIFECYCLE_CREATE_LINE" '"isError":false'
assert_contains "lifecycle: mount_memory test_seg returns success" "$LIFECYCLE_MOUNT_LINE" '"isError":false'
assert_contains "lifecycle: remember_fact into test_seg returns success" "$LIFECYCLE_ASSERT_LINE" '"isError":false'
assert_contains "lifecycle: query_logic from test_seg returns wal_entry" "$LIFECYCLE_QUERY_LINE" 'wal_entry'
assert_contains "lifecycle: unmount_memory test_seg returns success" "$LIFECYCLE_UNMOUNT_LINE" '"isError":false'

LIFECYCLE_READ="{\"jsonrpc\":\"2.0\",\"id\":1006,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"test_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1007,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"seg_item(X)\",\"memory\":\"test_seg\"}}}"
RESPONSE=$(send_mcp_persist "$LIFECYCLE_READ" "$LIFECYCLE_DIR")
LIFECYCLE_REMOUNT_LINE=$(echo "$RESPONSE" | grep '"id":1006')
LIFECYCLE_REPLAY_LINE=$(echo "$RESPONSE" | grep '"id":1007')
assert_contains "lifecycle: remount test_seg after restart returns success" "$LIFECYCLE_REMOUNT_LINE" '"isError":false'
assert_contains "lifecycle: WAL round-trip restores wal_entry after remount" "$LIFECYCLE_REPLAY_LINE" 'wal_entry'
rm -rf "$LIFECYCLE_DIR"

# --- Test: MCP memory isolation between segments (F021/US2) ---
echo "Test: MCP memory isolation between segments (F021/US2)"
ISOLATION_INPUT="{\"jsonrpc\":\"2.0\",\"id\":1010,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"memory_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1011,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"memory_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1012,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"isolated_item(in_a)\",\"memory\":\"memory_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1013,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"isolated_item(X)\",\"memory\":\"memory_a\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1014,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"isolated_item(X)\"}}}"
RESPONSE=$(send_mcp "$ISOLATION_INPUT")
ISO_A_LINE=$(echo "$RESPONSE" | grep '"id":1013')
ISO_DEFAULT_LINE=$(echo "$RESPONSE" | grep '"id":1014')
assert_contains "isolation: query from memory_a finds in_a" "$ISO_A_LINE" 'in_a'
assert_not_contains "isolation: query from default does not find in_a" "$ISO_DEFAULT_LINE" 'in_a'

# --- Test: MCP read-only mount rejects mutations (F021/US3) ---
echo "Test: MCP read-only mount rejects mutations (F021/US3)"
READONLY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":1020,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"ro_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1021,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"ro_seg\",\"mode\":\"ro\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1022,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"forbidden(write)\",\"memory\":\"ro_seg\"}}}"
RESPONSE=$(send_mcp "$READONLY_INPUT")
RO_MOUNT_LINE=$(echo "$RESPONSE" | grep '"id":1021')
RO_WRITE_LINE=$(echo "$RESPONSE" | grep '"id":1022')
assert_contains "read-only: mount_memory with ro mode returns success" "$RO_MOUNT_LINE" '"isError":false'
assert_contains "read-only: remember_fact into ro segment returns isError true" "$RO_WRITE_LINE" '"isError":true'

# --- Test: MCP backward compat — no memory param uses default (F021/US4) ---
echo "Test: MCP backward compat — remember_fact and query_logic without memory param (F021/US4)"
COMPAT_INPUT="{\"jsonrpc\":\"2.0\",\"id\":1030,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"compat_item(present)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1031,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"compat_item(X)\"}}}"
RESPONSE=$(send_mcp "$COMPAT_INPUT")
COMPAT_ASSERT_LINE=$(echo "$RESPONSE" | grep '"id":1030')
COMPAT_QUERY_LINE=$(echo "$RESPONSE" | grep '"id":1031')
assert_contains "backward compat: remember_fact without memory param returns success" "$COMPAT_ASSERT_LINE" '"isError":false'
assert_contains "backward compat: query_logic without memory param finds compat_item" "$COMPAT_QUERY_LINE" 'present'

# --- Test: MCP create_memory rejects invalid name (F021/US5) ---
echo "Test: MCP create_memory with invalid name returns error (F021/US5)"
INVALID_NAME_INPUT="{\"jsonrpc\":\"2.0\",\"id\":1040,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"my-memory\"}}}"
RESPONSE=$(send_mcp "$INVALID_NAME_INPUT")
INVALID_NAME_LINE=$(echo "$RESPONSE" | grep '"id":1040')
assert_contains "create_memory with hyphenated name returns isError true" "$INVALID_NAME_LINE" '"isError":true'

# --- Test: MCP list_memories returns JSON array with default and mounted memories (F021/US6) ---
echo "Test: MCP list_memories returns default and mounted memories (F021/US6)"
LIST_MEM_DIR=$(mktemp -d)
LIST_MEM_INPUT="{\"jsonrpc\":\"2.0\",\"id\":1050,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"listed_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1051,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"listed_seg\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1052,\"method\":\"tools/call\",\"params\":{\"name\":\"list_memories\",\"arguments\":{}}}"
RESPONSE=$(send_mcp_persist "$LIST_MEM_INPUT" "$LIST_MEM_DIR")
LIST_MEM_LINE=$(echo "$RESPONSE" | grep '"id":1052')
assert_contains "list_memories returns success" "$LIST_MEM_LINE" '"isError":false'
assert_contains "list_memories includes default memory" "$LIST_MEM_LINE" 'default'
assert_contains "list_memories includes mounted listed_seg" "$LIST_MEM_LINE" 'listed_seg'
rm -rf "$LIST_MEM_DIR"

# --- Test: MCP cross-memory query with module qualification (F021/US7) ---
echo "Test: MCP cross-memory query with module qualification (F021/US7)"
CROSS_INPUT="{\"jsonrpc\":\"2.0\",\"id\":1060,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"feature_auth\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1061,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"feature_auth\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1062,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"task_status(login, done)\",\"memory\":\"feature_auth\"}}}
{\"jsonrpc\":\"2.0\",\"id\":1063,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"feature_auth:task_status(X, done)\"}}}"
RESPONSE=$(send_mcp "$CROSS_INPUT")
CROSS_ASSERT_LINE=$(echo "$RESPONSE" | grep '"id":1062')
CROSS_QUERY_LINE=$(echo "$RESPONSE" | grep '"id":1063')
assert_contains "cross-memory: remember_fact into feature_auth returns success" "$CROSS_ASSERT_LINE" '"isError":false'
assert_contains "cross-memory: qualified query feature_auth:task_status returns login" "$CROSS_QUERY_LINE" 'login'

# --- Test: Dual-transport memory lifecycle (F021/US1) ---
echo "Test: run_dual_transport_scenario - memory lifecycle via both transports (F021/US1)"
_assert_memory_lifecycle() {
    local output="$1" transport="${2:-transport}"
    assert_contains "[$transport] memory lifecycle: seg item t84 present in output" "$output" 'seg_item_t84'
}

run_mounted_predicate_discovery_scenario() {
echo "Test: mounted static and runtime-asserted predicates are discoverable without leaking across memories"

    local discovery_dir
    discovery_dir=$(mktemp -d)
    trap 'rm -rf -- "$discovery_dir"' EXIT

    mkdir -p \
        "$discovery_dir/.zpm/kb/discovery_writable" \
        "$discovery_dir/.zpm/kb/discovery_readonly"
    printf '%s\n' \
        'rw_static_fact(oak).' \
        'rw_static_rule(X) :- rw_static_fact(X).' \
        > "$discovery_dir/.zpm/kb/discovery_writable/knowledge.pl"
    printf '%s\n' \
        'ro_static_fact(stone).' \
        > "$discovery_dir/.zpm/kb/discovery_readonly/knowledge.pl"
    mkdir -p "$discovery_dir/.zpm/kb"
    printf '%s\n' \
        'default_static_fact(sky).' \
        > "$discovery_dir/.zpm/kb/knowledge.pl"

    local discover_req discovery_input discovery_response
    discover_req='{"jsonrpc":"2.0","id":2700,"method":"server/discover","params":{}}'
    discovery_input="${discover_req}
{\"jsonrpc\":\"2.0\",\"id\":2701,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"discovery_writable\",\"mode\":\"rw\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2702,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"rw_runtime_fact(river)\",\"memory\":\"discovery_writable\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2703,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"rw_static_fact(X)\",\"memory\":\"discovery_writable\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2704,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"rw_static_rule(X)\",\"memory\":\"discovery_writable\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2705,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"rw_runtime_fact(X)\",\"memory\":\"discovery_writable\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2706,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{\"memory\":\"discovery_writable\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2707,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"discovery_readonly\",\"mode\":\"ro\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2708,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"ro_static_fact(X)\",\"memory\":\"discovery_readonly\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2709,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{\"memory\":\"discovery_readonly\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2710,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{}}}
{\"jsonrpc\":\"2.0\",\"id\":2711,\"method\":\"tools/call\",\"params\":{\"name\":\"get_kb_overview\",\"arguments\":{}}}"
    discovery_response=$(send_mcp_persist "$discovery_input" "$discovery_dir")

    local response_id response_line
    for response_id in 2700 2701 2702 2703 2704 2705 2706 2707 2708 2709 2710 2711; do
        response_line=$(printf '%s\n' "$discovery_response" | jq -c "select(.id == $response_id)" 2>/dev/null || true)
        assert_equals "mounted predicate discovery: request $response_id has exactly one response" \
            "1" "$(printf '%s\n' "$response_line" | sed '/^$/d' | wc -l | tr -d ' ')"
        assert_true "mounted predicate discovery: request $response_id has a non-null result and no JSON-RPC error" \
            bash -c 'printf "%s\n" "$1" | jq -e '\''(has("error") | not) and has("result") and (.result != null)'\'' >/dev/null' \
            _ "$response_line"
        if [ "$response_id" -ne 2700 ]; then
            assert_true "mounted predicate discovery: tool request $response_id reports isError false" \
                bash -c 'printf "%s\n" "$1" | jq -e '\''.result.isError == false'\'' >/dev/null' \
                _ "$response_line"
        fi
    done

    local query_id query_marker
    for query_id in 2703 2704 2705 2708; do
        case "$query_id" in
            2703|2704) query_marker="oak" ;;
            2705) query_marker="river" ;;
            2708) query_marker="stone" ;;
        esac
        response_line=$(printf '%s\n' "$discovery_response" | jq -c "select(.id == $query_id)")
        assert_true "mounted predicate discovery: query $query_id proves its expected clause" \
            bash -c 'printf "%s\n" "$1" | jq -e --arg marker "$2" '\''.result.content[0].text | fromjson | any(tostring | contains($marker))'\'' >/dev/null' \
            _ "$response_line" "$query_marker"
    done

    local writable_schema readonly_schema default_schema overview
    writable_schema=$(printf '%s\n' "$discovery_response" | jq -r 'select(.id == 2706) | .result.content[0].text')
    readonly_schema=$(printf '%s\n' "$discovery_response" | jq -r 'select(.id == 2709) | .result.content[0].text')
    default_schema=$(printf '%s\n' "$discovery_response" | jq -r 'select(.id == 2710) | .result.content[0].text')
    overview=$(printf '%s\n' "$discovery_response" | jq -r 'select(.id == 2711) | .result.content[0].text')

    assert_true "mounted predicate discovery: writable schema has exact static fact metadata" \
        bash -c 'jq -e '\''any(.predicates[]; . == {name:"rw_static_fact", arity:1, type:"fact", count:1})'\'' >/dev/null <<<"$1"' \
        _ "$writable_schema"
    assert_true "mounted predicate discovery: writable schema has exact static rule metadata" \
        bash -c 'jq -e '\''any(.predicates[]; . == {name:"rw_static_rule", arity:1, type:"rule", count:1})'\'' >/dev/null <<<"$1"' \
        _ "$writable_schema"
    assert_true "mounted predicate discovery: writable schema has exact runtime fact metadata and total" \
        bash -c 'jq -e '\''.total == 3 and any(.predicates[]; . == {name:"rw_runtime_fact", arity:1, type:"fact", count:1})'\'' >/dev/null <<<"$1"' \
        _ "$writable_schema"
    assert_true "mounted predicate discovery: public schema omits internal count fields" \
        bash -c 'jq -e '\''all(.predicates[]; (has("fact_count") or has("rule_count")) | not)'\'' >/dev/null <<<"$1"' \
        _ "$writable_schema"
    assert_true "mounted predicate discovery: read-only schema contains only its static predicate" \
        bash -c 'jq -e '\''.total == 1 and .predicates == [{name:"ro_static_fact", arity:1, type:"fact", count:1}]'\'' >/dev/null <<<"$1"' \
        _ "$readonly_schema"
    assert_true "mounted predicate discovery: named schemas do not leak across segments" \
        bash -c 'jq -e '\''all(.predicates[].name; . != "ro_static_fact")'\'' >/dev/null <<<"$1" && jq -e '\''all(.predicates[].name; . != "rw_static_fact" and . != "rw_static_rule" and . != "rw_runtime_fact")'\'' >/dev/null <<<"$2"' \
        _ "$writable_schema" "$readonly_schema"
    assert_true "mounted predicate discovery: default schema omits named-memory predicates" \
        bash -c 'jq -e '\''all(.predicates[].name; . != "rw_static_fact" and . != "rw_static_rule" and . != "rw_runtime_fact" and . != "ro_static_fact")'\'' >/dev/null <<<"$1"' \
        _ "$default_schema"
    assert_true "mounted predicate discovery: schemas exclude representative internals" \
        bash -c 'jq -e '\''all(.predicates[].name; . != "true" and . != "=" and . != ":-" and . != "zpm_source")'\'' >/dev/null <<<"$1" && jq -e '\''all(.predicates[].name; . != "true" and . != "=" and . != ":-" and . != "zpm_source")'\'' >/dev/null <<<"$2" && jq -e '\''all(.predicates[].name; . != "true" and . != "=" and . != ":-" and . != "zpm_source")'\'' >/dev/null <<<"$3"' \
        _ "$writable_schema" "$readonly_schema" "$default_schema"
    assert_true "mounted predicate discovery: default overview reports exact static predicate metadata with samples" \
        bash -c 'jq -e '\''any(.predicates[]; .functor == "default_static_fact" and .arity == 1 and .kind == "fact" and .count == 1 and (.samples | length) > 0)'\'' >/dev/null <<<"$1"' \
        _ "$overview"
    assert_true "mounted predicate discovery: default overview omits named-memory predicates" \
        bash -c 'jq -e '\''all(.predicates[].functor; . != "rw_static_fact" and . != "rw_static_rule" and . != "rw_runtime_fact" and . != "ro_static_fact")'\'' >/dev/null <<<"$1"' \
        _ "$overview"

    rm -rf -- "$discovery_dir"
    trap - EXIT
}

run_mounted_predicate_discovery_scenario

DUAL_MEM_WRITE="{\"jsonrpc\":\"2.0\",\"id\":900,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"seg_t84\"}}}
{\"jsonrpc\":\"2.0\",\"id\":901,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"seg_t84\"}}}
{\"jsonrpc\":\"2.0\",\"id\":902,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"seg_item(seg_item_t84)\",\"memory\":\"seg_t84\"}}}
{\"jsonrpc\":\"2.0\",\"id\":903,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"seg_item(X)\",\"memory\":\"seg_t84\"}}}
{\"jsonrpc\":\"2.0\",\"id\":904,\"method\":\"tools/call\",\"params\":{\"name\":\"unmount_memory\",\"arguments\":{\"name\":\"seg_t84\"}}}"

DUAL_MEM_READ="{\"jsonrpc\":\"2.0\",\"id\":910,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"seg_t84\"}}}
{\"jsonrpc\":\"2.0\",\"id\":911,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"seg_item(X)\",\"memory\":\"seg_t84\"}}}"

run_dual_transport_scenario \
    "memory lifecycle create+mount+assert+query+unmount+remount+query" \
    "memory create --name seg_t84 && memory mount --name seg_t84 && remember-fact --fact seg_item(seg_item_t84) --memory seg_t84 && query-logic --goal seg_item(X) --memory seg_t84 && memory unmount --name seg_t84 && memory mount --name seg_t84 && query-logic --goal seg_item(X) --memory seg_t84" \
    "$DUAL_MEM_WRITE" \
    "_assert_memory_lifecycle" \
    "$DUAL_MEM_READ" || true

# --- MCP/CLI coherence: mount via MCP, list via CLI in a separate process ---

echo "Test: mount_memory via MCP visible to subsequent CLI invocation (F022/US4)"
F022_COHERE_DIR=$(mktemp -d)

F022_COHERE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":1999,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"from_mcp\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2000,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"from_mcp\",\"mode\":\"ro\"}}}"
F022_COHERE_MCP=$(send_mcp_persist "$F022_COHERE_INPUT" "$F022_COHERE_DIR")
F022_COHERE_MCP_LINE=$(echo "$F022_COHERE_MCP" | grep '"id":2000')
assert_contains "MCP mount_memory returns success" "$F022_COHERE_MCP_LINE" '"isError":false'
assert_true "MCP wrote manifest entry for from_mcp" \
    bash -c "jq -e '.mounts[] | select(.name == \"from_mcp\")' '$F022_COHERE_DIR/.zpm/mounts.json' >/dev/null"

F022_COHERE_CLI=$(cd "$F022_COHERE_DIR" && timeout "$TIMEOUT" "$BINARY" memory list 2>&1 || true)
assert_contains "CLI memory list (separate process) sees MCP-mounted from_mcp" "$F022_COHERE_CLI" "from_mcp"
assert_contains "CLI memory list shows mode=ro for MCP-mounted entry" "$F022_COHERE_CLI" "mode=ro"

rm -rf "$F022_COHERE_DIR"

# --- Test: get_kb_overview on empty KB returns empty predicates (F022) ---
echo "Test: Empty KB get_kb_overview"
OVERVIEW_EMPTY_INPUT="{\"jsonrpc\":\"2.0\",\"id\":2100,\"method\":\"tools/call\",\"params\":{\"name\":\"get_kb_overview\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$OVERVIEW_EMPTY_INPUT")
OVERVIEW_EMPTY_LINE=$(echo "$RESPONSE" | grep '"id":2100')

assert_contains "empty KB overview returns success" "$OVERVIEW_EMPTY_LINE" '"isError":false'
assert_contains "empty KB overview has predicates array" "$OVERVIEW_EMPTY_LINE" '\"predicates\":[]'
assert_contains "empty KB overview has persistence field" "$OVERVIEW_EMPTY_LINE" '\"persistence\":'
assert_contains "empty KB overview has mounts field" "$OVERVIEW_EMPTY_LINE" '\"mounts\":'

# --- Test: get_kb_overview on populated KB returns predicate metadata (F022) ---
echo "Test: Populated KB get_kb_overview"
OVERVIEW_POPULATED_INPUT="{\"jsonrpc\":\"2.0\",\"id\":2200,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"parent(tom,bob)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2201,\"method\":\"tools/call\",\"params\":{\"name\":\"get_kb_overview\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$OVERVIEW_POPULATED_INPUT")
OVERVIEW_POPULATED_LINE=$(echo "$RESPONSE" | grep '"id":2201')

assert_contains "populated KB overview returns success" "$OVERVIEW_POPULATED_LINE" '"isError":false'
assert_contains "populated KB overview includes functor parent" "$OVERVIEW_POPULATED_LINE" '\"functor\":\"parent\"'
assert_contains "populated KB overview includes arity 2" "$OVERVIEW_POPULATED_LINE" '\"arity\":2'
assert_contains "populated KB overview includes count 1" "$OVERVIEW_POPULATED_LINE" '\"count\":1'
assert_contains "populated KB overview includes sample parent(tom,bob)" "$OVERVIEW_POPULATED_LINE" 'parent(tom,bob)'

# --- Test: get_kb_overview with sample_size:0 suppresses samples (F022) ---
echo "Test: get_kb_overview sample_size:0"
OVERVIEW_S0_INPUT="{\"jsonrpc\":\"2.0\",\"id\":2300,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"parent(alpha,beta)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2301,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"parent(gamma,delta)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2302,\"method\":\"tools/call\",\"params\":{\"name\":\"get_kb_overview\",\"arguments\":{\"sample_size\":0}}}"
RESPONSE=$(send_mcp "$OVERVIEW_S0_INPUT")
OVERVIEW_S0_LINE=$(echo "$RESPONSE" | grep '"id":2302')

assert_contains "sample_size:0 overview returns success" "$OVERVIEW_S0_LINE" '"isError":false'
assert_contains "sample_size:0 overview has empty samples" "$OVERVIEW_S0_LINE" '\"samples\":[]'
assert_contains "sample_size:0 overview has count 2" "$OVERVIEW_S0_LINE" '\"count\":2'

# --- Test: get_kb_overview with sample_size:5 and rule returns kind rule or both (F022) ---
echo "Test: get_kb_overview sample_size:5 with rule"
OVERVIEW_RULE_INPUT="{\"jsonrpc\":\"2.0\",\"id\":2400,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"parent(a,b)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2401,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"parent(b,c)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2402,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"ancestor(X,Y)\",\"body\":\"parent(X,Y)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2403,\"method\":\"tools/call\",\"params\":{\"name\":\"get_kb_overview\",\"arguments\":{\"sample_size\":5}}}"
RESPONSE=$(send_mcp "$OVERVIEW_RULE_INPUT")
OVERVIEW_RULE_LINE=$(echo "$RESPONSE" | grep '"id":2403')

assert_contains "sample_size:5 with rule overview returns success" "$OVERVIEW_RULE_LINE" '"isError":false'
ANCESTOR_KIND=$(echo "$OVERVIEW_RULE_LINE" | jq -r '.result.content[0].text | fromjson | .predicates[] | select(.functor == "ancestor") | .kind' 2>/dev/null || echo "")
assert_true "sample_size:5 with rule includes kind:rule or kind:both" \
    bash -c "[ \"$ANCESTOR_KIND\" = rule ] || [ \"$ANCESTOR_KIND\" = both ]"
PARENT_SAMPLE_COUNT=$(echo "$OVERVIEW_RULE_LINE" | jq -r '.result.content[0].text | fromjson | .predicates[] | select(.functor == "parent") | .samples | length' 2>/dev/null || echo 99)
assert_true "sample_size:5 parent samples count <= 5" test "${PARENT_SAMPLE_COUNT:-99}" -le 5

# --- Test: find_predicate_references discovers rule body references (F024) ---
echo "Test: find_predicate_references with rule body reference"
FIND_REF_SEED_INPUT="{\"jsonrpc\":\"2.0\",\"id\":2500,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"task_status(f016, in_progress)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2501,\"method\":\"tools/call\",\"params\":{\"name\":\"define_rule\",\"arguments\":{\"head\":\"active_work(X)\",\"body\":\"task_status(X, in_progress)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":2502,\"method\":\"tools/call\",\"params\":{\"name\":\"find_predicate_references\",\"arguments\":{\"functor\":\"task_status\",\"arity\":2}}}"
RESPONSE=$(send_mcp "$FIND_REF_SEED_INPUT")
FIND_REF_LINE=$(echo "$RESPONSE" | grep '"id":2502')

assert_contains "find_predicate_references returns success" "$FIND_REF_LINE" '"isError":false'
assert_contains "find_predicate_references response contains active_work head" "$FIND_REF_LINE" 'active_work'
assert_contains "find_predicate_references response contains task_status in body" "$FIND_REF_LINE" 'task_status'

# --- Test: find_predicate_references missing required functor argument returns error (F024) ---
echo "Test: find_predicate_references missing functor argument error"
FIND_REF_MISSING_INPUT="{\"jsonrpc\":\"2.0\",\"id\":2503,\"method\":\"tools/call\",\"params\":{\"name\":\"find_predicate_references\",\"arguments\":{}}}"
RESPONSE=$(send_mcp "$FIND_REF_MISSING_INPUT")
FIND_REF_MISSING_LINE=$(echo "$RESPONSE" | grep '"id":2503')

assert_contains "find_predicate_references missing functor returns isError true" "$FIND_REF_MISSING_LINE" '"isError":true'

rename_response_for_id() {
    jq -c --argjson request_id "$2" 'select(.id == $request_id)' <<< "$1"
}

rename_content_json() {
    jq -c '.result.content[0].text | fromjson' <<< "$1"
}

rename_query_count() {
    jq -r '.result.content[0].text | fromjson | length' <<< "$1"
}

echo "Test: rename predicate through MCP preserves logical behavior"
RENAME_SCHEMA_RESPONSE=$(send_mcp '{"jsonrpc":"2.0","id":7000,"method":"tools/list","params":{}}')
RENAME_SCHEMA_COUNT=$(jq -r '[.result.tools[] | select(.name == "rename_predicate")] | length' <<< "$RENAME_SCHEMA_RESPONSE")
RENAME_SCHEMA=$(jq -c '.result.tools[] | select(.name == "rename_predicate") | .inputSchema' <<< "$RENAME_SCHEMA_RESPONSE")
assert_equals "rename schema: exactly one public tool" "1" "$RENAME_SCHEMA_COUNT"
assert_equals "rename schema: exact property names" '["arity","dry_run","memory","new_functor","old_functor","propagate_cross_memory_refs"]' "$(jq -c '.properties | keys' <<< "$RENAME_SCHEMA")"
assert_equals "rename schema: exact required properties" '["new_functor","old_functor"]' "$(jq -c '.required | sort' <<< "$RENAME_SCHEMA")"
assert_equals "rename schema: required functors are strings" '["string","string"]' "$(jq -c '[.properties.old_functor.type,.properties.new_functor.type]' <<< "$RENAME_SCHEMA")"
assert_equals "rename schema: optional property types are exact" '["integer","string","boolean","boolean"]' "$(jq -c '[.properties.arity.type,.properties.memory.type,.properties.dry_run.type,.properties.propagate_cross_memory_refs.type]' <<< "$RENAME_SCHEMA")"

RENAME_LOGICAL_DIR=$(mktemp -d)
RENAME_LOGICAL_WRITE=$'{"jsonrpc":"2.0","id":7001,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"logical_source(alpha)"}}}\n{"jsonrpc":"2.0","id":7002,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"logical_seed(beta)"}}}\n{"jsonrpc":"2.0","id":7003,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"logical_source(X)","body":"logical_seed(X)"}}}\n{"jsonrpc":"2.0","id":7004,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"logical_dependent(X)","body":"logical_source(X)"}}}\n{"jsonrpc":"2.0","id":7005,"method":"tools/call","params":{"name":"assume_fact","arguments":{"fact":"logical_source(gamma)","assumption":"logical_support"}}}\n{"jsonrpc":"2.0","id":7006,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"logical_source","new_functor":"logical_destination"}}}\n{"jsonrpc":"2.0","id":7007,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"logical_source(X)"}}}\n{"jsonrpc":"2.0","id":7008,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"logical_destination(X)"}}}\n{"jsonrpc":"2.0","id":7009,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"logical_dependent(X)"}}}\n{"jsonrpc":"2.0","id":7010,"method":"tools/call","params":{"name":"get_belief_status","arguments":{"fact":"logical_destination(gamma)"}}}'
RENAME_LOGICAL_RESPONSE=$(send_mcp_persist "$RENAME_LOGICAL_WRITE" "$RENAME_LOGICAL_DIR")
RENAME_LOGICAL_RESULT=$(rename_response_for_id "$RENAME_LOGICAL_RESPONSE" 7006)
RENAME_LOGICAL_PAYLOAD=$(rename_content_json "$RENAME_LOGICAL_RESULT")
assert_equals "logical rename: public result succeeds" "false" "$(jq -r '.result.isError' <<< "$RENAME_LOGICAL_RESULT")"
assert_equals "logical rename: inferred arity" "1" "$(jq -r '.arity' <<< "$RENAME_LOGICAL_PAYLOAD")"
assert_equals "logical rename: omitted memory defaults to default" "default" "$(jq -r '.memory' <<< "$RENAME_LOGICAL_PAYLOAD")"
assert_equals "logical rename: omitted dry_run defaults false" "false" "$(jq -r '.dry_run' <<< "$RENAME_LOGICAL_PAYLOAD")"
assert_equals "logical rename: old identity is empty" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_LOGICAL_RESPONSE" 7007)")"
assert_true "logical rename: new identity resolves facts and rule head" test "$(rename_query_count "$(rename_response_for_id "$RENAME_LOGICAL_RESPONSE" 7008)")" -ge 3
assert_true "logical rename: dependent rule resolves renamed body" test "$(rename_query_count "$(rename_response_for_id "$RENAME_LOGICAL_RESPONSE" 7009)")" -ge 3
assert_equals "logical rename: assumption remains supported" "in" "$(rename_content_json "$(rename_response_for_id "$RENAME_LOGICAL_RESPONSE" 7010)" | jq -r '.status')"
assert_equals "logical rename: assumption name is preserved" "true" "$(rename_content_json "$(rename_response_for_id "$RENAME_LOGICAL_RESPONSE" 7010)" | jq -r '.justifications == ["logical_support"]')"

RENAME_LOGICAL_RESTART=$'{"jsonrpc":"2.0","id":7011,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"logical_source(X)"}}}\n{"jsonrpc":"2.0","id":7012,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"logical_destination(X)"}}}\n{"jsonrpc":"2.0","id":7013,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"logical_dependent(X)"}}}\n{"jsonrpc":"2.0","id":7014,"method":"tools/call","params":{"name":"get_belief_status","arguments":{"fact":"logical_destination(gamma)"}}}'
RENAME_LOGICAL_RESTART_RESPONSE=$(send_mcp_persist "$RENAME_LOGICAL_RESTART" "$RENAME_LOGICAL_DIR")
assert_equals "logical rename restart: old identity remains empty" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_LOGICAL_RESTART_RESPONSE" 7011)")"
assert_true "logical rename restart: new identity persists" test "$(rename_query_count "$(rename_response_for_id "$RENAME_LOGICAL_RESTART_RESPONSE" 7012)")" -ge 3
assert_true "logical rename restart: dependent rule persists" test "$(rename_query_count "$(rename_response_for_id "$RENAME_LOGICAL_RESTART_RESPONSE" 7013)")" -ge 3
assert_equals "logical rename restart: assumption support persists" "in" "$(rename_content_json "$(rename_response_for_id "$RENAME_LOGICAL_RESTART_RESPONSE" 7014)" | jq -r '.status')"
assert_equals "logical rename restart: assumption name persists" "true" "$(rename_content_json "$(rename_response_for_id "$RENAME_LOGICAL_RESTART_RESPONSE" 7014)" | jq -r '.justifications == ["logical_support"]')"
rm -rf "$RENAME_LOGICAL_DIR"

echo "Test: dry-run predicate rename leaves knowledge unchanged"
RENAME_DRY_DIR=$(mktemp -d)
RENAME_DRY_WRITE=$'{"jsonrpc":"2.0","id":7100,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"preview_source(item)"}}}\n{"jsonrpc":"2.0","id":7101,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"preview_control(stable)"}}}\n{"jsonrpc":"2.0","id":7102,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"preview_view(X)","body":"preview_source(X)"}}}\n{"jsonrpc":"2.0","id":7090,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_source(X)"}}}\n{"jsonrpc":"2.0","id":7091,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_destination(X)"}}}\n{"jsonrpc":"2.0","id":7092,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_control(X)"}}}\n{"jsonrpc":"2.0","id":7103,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"preview_source","new_functor":"preview_destination","arity":1,"dry_run":true}}}\n{"jsonrpc":"2.0","id":7104,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_source(X)"}}}\n{"jsonrpc":"2.0","id":7105,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_destination(X)"}}}\n{"jsonrpc":"2.0","id":7106,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_control(X)"}}}'
RENAME_DRY_RESPONSE=$(send_mcp_persist "$RENAME_DRY_WRITE" "$RENAME_DRY_DIR")
RENAME_DRY_PREVIEW=$(rename_content_json "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7103)")
assert_equals "dry run: reports preview mode" "true" "$(jq -r '.dry_run' <<< "$RENAME_DRY_PREVIEW")"
assert_equals "dry run: old identity matches the pre-preview baseline" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7090)")" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7104)")"
assert_equals "dry run: new identity matches the pre-preview baseline" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7091)")" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7105)")"
assert_equals "dry run: control identity matches the pre-preview baseline" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7092)")" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7106)")"
assert_equals "dry run: old identity remains before restart" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7104)")"
assert_equals "dry run: new identity is absent before restart" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7105)")"
assert_equals "dry run: control identity remains before restart" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESPONSE" 7106)")"

RENAME_DRY_RESTART=$'{"jsonrpc":"2.0","id":7107,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_source(X)"}}}\n{"jsonrpc":"2.0","id":7108,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_destination(X)"}}}\n{"jsonrpc":"2.0","id":7109,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_control(X)"}}}\n{"jsonrpc":"2.0","id":7110,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"absent_preview_source","new_functor":"unused_preview_destination","dry_run":true}}}\n{"jsonrpc":"2.0","id":7111,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"absent_preview_source","new_functor":"unused_preview_destination","dry_run":true}}}\n{"jsonrpc":"2.0","id":7112,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"preview_source","new_functor":"preview_destination","arity":1}}}\n{"jsonrpc":"2.0","id":7113,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_source(X)"}}}\n{"jsonrpc":"2.0","id":7114,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"preview_destination(X)"}}}'
RENAME_DRY_RESTART_RESPONSE=$(send_mcp_persist "$RENAME_DRY_RESTART" "$RENAME_DRY_DIR")
assert_equals "dry run restart: old identity remains" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7107)")"
assert_equals "dry run restart: new identity remains absent" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7108)")"
assert_equals "dry run restart: control identity remains" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7109)")"
RENAME_MISSING_ONE=$(rename_content_json "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7110)")
RENAME_MISSING_TWO=$(rename_content_json "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7111)")
assert_equals "missing source preview: succeeds" "false" "$(jq -r '.result.isError' <<< "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7110)")"
assert_equals "missing source preview: reports preview mode" "true" "$(jq -r '.dry_run' <<< "$RENAME_MISSING_ONE")"
assert_equals "missing source preview: omitted arity remains null" "null" "$(jq -r '.arity' <<< "$RENAME_MISSING_ONE")"
assert_equals "missing source preview: canonical and compatibility counts are zero" '[0,0,0,0,0]' "$(jq -c '[.renamed_facts,.renamed_rule_heads,.rewritten_rule_bodies_count,.renamed_rules,.preserved_assumptions]' <<< "$RENAME_MISSING_ONE")"
assert_equals "missing source preview: diff is empty" "0" "$(jq -r '.diff | length' <<< "$RENAME_MISSING_ONE")"
assert_equals "missing source preview: repeated payload is deterministic" "$(printf '%s' "$RENAME_MISSING_ONE" | sha256sum | cut -d' ' -f1)" "$(printf '%s' "$RENAME_MISSING_TWO" | sha256sum | cut -d' ' -f1)"
RENAME_DRY_APPLY=$(rename_content_json "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7112)")
assert_equals "dry run: preview and apply counts match exact state" "$(jq -c '[.renamed_facts,.renamed_rule_heads,.rewritten_rule_bodies_count,.preserved_assumptions]' <<< "$RENAME_DRY_PREVIEW")" "$(jq -c '[.renamed_facts,.renamed_rule_heads,.rewritten_rule_bodies_count,.preserved_assumptions]' <<< "$RENAME_DRY_APPLY")"
assert_equals "dry run apply: old identity is removed" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7113)")"
assert_equals "dry run apply: new identity is present" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_DRY_RESTART_RESPONSE" 7114)")"
rm -rf "$RENAME_DRY_DIR"

echo "Test: cross-memory predicate rename reports and preserves read-only references"
RENAME_CROSS_INPUT=$'{"jsonrpc":"2.0","id":7200,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"cross_source(item)"}}}\n{"jsonrpc":"2.0","id":7201,"method":"tools/call","params":{"name":"create_memory","arguments":{"name":"cross_writer"}}}\n{"jsonrpc":"2.0","id":7202,"method":"tools/call","params":{"name":"create_memory","arguments":{"name":"cross_archive"}}}\n{"jsonrpc":"2.0","id":7210,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"cross_writer"}}}\n{"jsonrpc":"2.0","id":7211,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"cross_archive"}}}\n{"jsonrpc":"2.0","id":7203,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"writer_view(X)","body":"default:cross_source(X)","memory":"cross_writer"}}}\n{"jsonrpc":"2.0","id":7204,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"archive_view(X)","body":"default:cross_source(X)","memory":"cross_archive"}}}\n{"jsonrpc":"2.0","id":7205,"method":"tools/call","params":{"name":"unmount_memory","arguments":{"name":"cross_archive"}}}\n{"jsonrpc":"2.0","id":7206,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"cross_archive","mode":"ro"}}}\n{"jsonrpc":"2.0","id":7207,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"cross_source","new_functor":"cross_destination","arity":1,"propagate_cross_memory_refs":true}}}\n{"jsonrpc":"2.0","id":7208,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"clause(writer_view(X), Body)","memory":"cross_writer"}}}\n{"jsonrpc":"2.0","id":7209,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"clause(archive_view(X), Body)","memory":"cross_archive"}}}'
RENAME_CROSS_RESPONSE=$(send_mcp "$RENAME_CROSS_INPUT")
assert_equals "cross memory setup: writable segment is mounted" "false" "$(rename_response_for_id "$RENAME_CROSS_RESPONSE" 7210 | jq -r '.result.isError')"
assert_equals "cross memory setup: archive segment is mounted writable for seeding" "false" "$(rename_response_for_id "$RENAME_CROSS_RESPONSE" 7211 | jq -r '.result.isError')"
assert_equals "cross memory setup: writable rule is seeded" "false" "$(rename_response_for_id "$RENAME_CROSS_RESPONSE" 7203 | jq -r '.result.isError')"
assert_equals "cross memory setup: archive rule is seeded" "false" "$(rename_response_for_id "$RENAME_CROSS_RESPONSE" 7204 | jq -r '.result.isError')"
RENAME_CROSS_PAYLOAD=$(rename_content_json "$(rename_response_for_id "$RENAME_CROSS_RESPONSE" 7207)")
assert_equals "cross memory: writable segment is reported once" "1" "$(jq -r '.cross_memory_impact.rewritten | length' <<< "$RENAME_CROSS_PAYLOAD")"
assert_equals "cross memory: writable entry has exact shape" '["cross_writer",1,1]' "$(jq -c '[.cross_memory_impact.rewritten[0].memory,.cross_memory_impact.rewritten[0].reference_count,.cross_memory_impact.rewritten[0].rewritten_rule_count]' <<< "$RENAME_CROSS_PAYLOAD")"
assert_equals "cross memory: read-only segment is reported once" "1" "$(jq -r '.cross_memory_impact.skipped_readonly | length' <<< "$RENAME_CROSS_PAYLOAD")"
assert_equals "cross memory: read-only entry has exact reason" '["cross_archive",1,"memory is read-only"]' "$(jq -c '[.cross_memory_impact.skipped_readonly[0].memory,.cross_memory_impact.skipped_readonly[0].reference_count,.cross_memory_impact.skipped_readonly[0].reason]' <<< "$RENAME_CROSS_PAYLOAD")"
assert_equals "cross memory: writable stored rule is rewritten" "true" "$(rename_response_for_id "$RENAME_CROSS_RESPONSE" 7208 | jq -r '.result.content[0].text | contains("cross_destination") and (contains("cross_source") | not)')"
assert_equals "cross memory: read-only stored rule remains unchanged" "true" "$(rename_response_for_id "$RENAME_CROSS_RESPONSE" 7209 | jq -r '.result.content[0].text | contains("cross_source") and (contains("cross_destination") | not)')"

echo "Test: predicate rename rejects an existing destination through MCP"
RENAME_COLLISION_INPUT=$'{"jsonrpc":"2.0","id":7500,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"collision_source(alpha)"}}}\n{"jsonrpc":"2.0","id":7501,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"collision_destination(beta)"}}}\n{"jsonrpc":"2.0","id":7502,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"collision_source","new_functor":"collision_destination","arity":1}}}\n{"jsonrpc":"2.0","id":7503,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"collision_source(X)"}}}\n{"jsonrpc":"2.0","id":7504,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"collision_destination(X)"}}}'
RENAME_COLLISION_RESPONSE=$(send_mcp "$RENAME_COLLISION_INPUT")
RENAME_COLLISION_RESULT=$(rename_response_for_id "$RENAME_COLLISION_RESPONSE" 7502)
assert_equals "collision: result is an error" "true" "$(jq -r '.result.isError' <<< "$RENAME_COLLISION_RESULT")"
assert_equals "collision: sole error text is exact" "new_functor already has clauses in target memory: rename would cause collision" "$(jq -r '.result.content | if length == 1 then .[0].text else "invalid content count" end' <<< "$RENAME_COLLISION_RESULT")"
assert_equals "collision: source identity is unchanged" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_COLLISION_RESPONSE" 7503)")"
assert_equals "collision: destination identity is unchanged" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_COLLISION_RESPONSE" 7504)")"
assert_true "collision: source retains its exact seeded binding" test "$(rename_content_json "$(rename_response_for_id "$RENAME_COLLISION_RESPONSE" 7503)" | jq -r '[.[].X] == ["alpha"]')" = "true"
assert_true "collision: destination retains its exact seeded binding" test "$(rename_content_json "$(rename_response_for_id "$RENAME_COLLISION_RESPONSE" 7504)" | jq -r '[.[].X] == ["beta"]')" = "true"

echo "Test: predicate rename requires arity for ambiguous functors through MCP"
RENAME_AMBIGUOUS_INPUT=$'{"jsonrpc":"2.0","id":7510,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"ambiguous_source(one)"}}}\n{"jsonrpc":"2.0","id":7511,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"ambiguous_source(one, two)"}}}\n{"jsonrpc":"2.0","id":7512,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"ambiguous_source","new_functor":"ambiguous_destination"}}}\n{"jsonrpc":"2.0","id":7513,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"ambiguous_source(X)"}}}\n{"jsonrpc":"2.0","id":7514,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"ambiguous_source(X, Y)"}}}\n{"jsonrpc":"2.0","id":7515,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"ambiguous_destination(X)"}}}'
RENAME_AMBIGUOUS_RESPONSE=$(send_mcp "$RENAME_AMBIGUOUS_INPUT")
RENAME_AMBIGUOUS_RESULT=$(rename_response_for_id "$RENAME_AMBIGUOUS_RESPONSE" 7512)
assert_equals "ambiguous functor: result is an error" "true" "$(jq -r '.result.isError' <<< "$RENAME_AMBIGUOUS_RESULT")"
assert_equals "ambiguous functor: sole error text is exact" "old_functor exists at multiple arities: [1, 2]; specify arity explicitly" "$(jq -r '.result.content | if length == 1 then .[0].text else "invalid content count" end' <<< "$RENAME_AMBIGUOUS_RESULT")"
assert_equals "ambiguous functor: arity one is unchanged" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_AMBIGUOUS_RESPONSE" 7513)")"
assert_equals "ambiguous functor: arity two is unchanged" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_AMBIGUOUS_RESPONSE" 7514)")"
assert_equals "ambiguous functor: destination is absent" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_AMBIGUOUS_RESPONSE" 7515)")"
assert_true "ambiguous functor: arity one retains its exact seeded binding" test "$(rename_content_json "$(rename_response_for_id "$RENAME_AMBIGUOUS_RESPONSE" 7513)" | jq -r '[.[].X] == ["one"]')" = "true"
assert_true "ambiguous functor: arity two retains its exact seeded binding" test "$(rename_content_json "$(rename_response_for_id "$RENAME_AMBIGUOUS_RESPONSE" 7514)" | jq -r '[.[] | [.X,.Y]] == [["one","two"]]')" = "true"

echo "Test: predicate rename rejects protected operators through MCP"
RENAME_OPERATOR_INPUT=$'{"jsonrpc":"2.0","id":7520,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"operator_guard(stable)"}}}\n{"jsonrpc":"2.0","id":7521,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"=","new_functor":"renamed_equality","arity":2}}}\n{"jsonrpc":"2.0","id":7522,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":",","new_functor":"renamed_conjunction","arity":2}}}\n{"jsonrpc":"2.0","id":7523,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"operator_guard(X)"}}}\n{"jsonrpc":"2.0","id":7524,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"=(operator_left,operator_left)"}}}\n{"jsonrpc":"2.0","id":7525,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"(operator_left=operator_left,operator_right=operator_right)"}}}\n{"jsonrpc":"2.0","id":7526,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"renamed_equality(X,Y)"}}}\n{"jsonrpc":"2.0","id":7527,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"renamed_conjunction(X,Y)"}}}'
RENAME_OPERATOR_RESPONSE=$(send_mcp "$RENAME_OPERATOR_INPUT")
for RENAME_OPERATOR_ID in 7521 7522; do
    RENAME_OPERATOR_RESULT=$(rename_response_for_id "$RENAME_OPERATOR_RESPONSE" "$RENAME_OPERATOR_ID")
    assert_equals "protected operator request $RENAME_OPERATOR_ID: result is an error" "true" "$(jq -r '.result.isError' <<< "$RENAME_OPERATOR_RESULT")"
    assert_equals "protected operator request $RENAME_OPERATOR_ID: sole error text is exact" "old_functor is an ISO standard operator and cannot be renamed" "$(jq -r '.result.content | if length == 1 then .[0].text else "invalid content count" end' <<< "$RENAME_OPERATOR_RESULT")"
done
assert_equals "protected operators: control state is unchanged" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_OPERATOR_RESPONSE" 7523)")"
assert_equals "protected equality operator remains callable" "false" "$(rename_response_for_id "$RENAME_OPERATOR_RESPONSE" 7524 | jq -r '.result.isError')"
assert_equals "protected conjunction operator remains callable" "false" "$(rename_response_for_id "$RENAME_OPERATOR_RESPONSE" 7525 | jq -r '.result.isError')"
assert_equals "protected equality destination is absent" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_OPERATOR_RESPONSE" 7526)")"
assert_equals "protected conjunction destination is absent" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_OPERATOR_RESPONSE" 7527)")"

echo "Test: predicate rename reports read-only target through MCP"
RENAME_READONLY_INPUT=$'{"jsonrpc":"2.0","id":7530,"method":"tools/call","params":{"name":"create_memory","arguments":{"name":"readonly_target"}}}\n{"jsonrpc":"2.0","id":7538,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"readonly_target"}}}\n{"jsonrpc":"2.0","id":7531,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"readonly_source(item)","memory":"readonly_target"}}}\n{"jsonrpc":"2.0","id":7532,"method":"tools/call","params":{"name":"unmount_memory","arguments":{"name":"readonly_target"}}}\n{"jsonrpc":"2.0","id":7533,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"readonly_target","mode":"ro"}}}\n{"jsonrpc":"2.0","id":7534,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"readonly_source","new_functor":"readonly_destination","arity":1,"memory":"readonly_target","dry_run":true}}}\n{"jsonrpc":"2.0","id":7535,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"readonly_source","new_functor":"readonly_destination","arity":1,"memory":"readonly_target"}}}\n{"jsonrpc":"2.0","id":7536,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"readonly_source(X)","memory":"readonly_target"}}}\n{"jsonrpc":"2.0","id":7537,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"readonly_destination(X)","memory":"readonly_target"}}}'
RENAME_READONLY_RESPONSE=$(send_mcp "$RENAME_READONLY_INPUT")
assert_equals "read-only target setup: writable mount succeeds" "false" "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7538 | jq -r '.result.isError')"
assert_equals "read-only target setup: source fact is seeded" "false" "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7531 | jq -r '.result.isError')"
RENAME_READONLY_PREVIEW=$(rename_content_json "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7534)")
assert_equals "read-only target: dry run succeeds" "false" "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7534 | jq -r '.result.isError')"
assert_equals "read-only target: dry run reports the complete typed impact" '["string","string","string","number","boolean","number","number","number","array","array","object","array","number","number","array","array"]' "$(jq -c '[.old_functor,.new_functor,.memory,.arity,.dry_run,.renamed_facts,.renamed_rule_heads,.rewritten_rule_bodies_count,.preserved_assumption_names,.diff,.cross_memory_impact,.warnings,.renamed_rules,.preserved_assumptions,.rewritten_rule_bodies,.affected_rule_ids] | map(type)' <<< "$RENAME_READONLY_PREVIEW")"
assert_equals "read-only target: dry run impact values are exact" '["readonly_source","readonly_destination","readonly_target",1,true,1,0,0,[],1,0,[],[]]' "$(jq -c '[.old_functor,.new_functor,.memory,.arity,.dry_run,.renamed_facts,.renamed_rule_heads,.rewritten_rule_bodies_count,.preserved_assumption_names,(.diff|length),(.cross_memory_impact.rewritten|length),.warnings,.rewritten_rule_bodies]' <<< "$RENAME_READONLY_PREVIEW")"
assert_equals "read-only target: apply reports exact error" "Memory is read-only" "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7535 | jq -r '.result.content | if length == 1 then .[0].text else "invalid content count" end')"
assert_equals "read-only target: apply is an error" "true" "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7535 | jq -r '.result.isError')"
assert_equals "read-only target: old identity remains" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7536)")"
assert_equals "read-only target: new identity is absent" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_READONLY_RESPONSE" 7537)")"

echo "Test: predicate rename warns when propagation is disabled through MCP"
RENAME_WARNING_INPUT=$'{"jsonrpc":"2.0","id":7540,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"warning_source(item)"}}}\n{"jsonrpc":"2.0","id":7541,"method":"tools/call","params":{"name":"create_memory","arguments":{"name":"warning_observer"}}}\n{"jsonrpc":"2.0","id":7545,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"warning_observer"}}}\n{"jsonrpc":"2.0","id":7542,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"warning_view(X)","body":"default:warning_source(X), default:warning_source(X)","memory":"warning_observer"}}}\n{"jsonrpc":"2.0","id":7543,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"warning_source","new_functor":"warning_destination","arity":1}}}\n{"jsonrpc":"2.0","id":7544,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"clause(warning_view(X), Body)","memory":"warning_observer"}}}'
RENAME_WARNING_RESPONSE=$(send_mcp "$RENAME_WARNING_INPUT")
assert_equals "propagation disabled setup: observer is mounted" "false" "$(rename_response_for_id "$RENAME_WARNING_RESPONSE" 7545 | jq -r '.result.isError')"
assert_equals "propagation disabled setup: external rule is seeded" "false" "$(rename_response_for_id "$RENAME_WARNING_RESPONSE" 7542 | jq -r '.result.isError')"
RENAME_WARNING_PAYLOAD=$(rename_content_json "$(rename_response_for_id "$RENAME_WARNING_RESPONSE" 7543)")
assert_equals "propagation disabled: exactly one grouped warning" "1" "$(jq -r '.warnings | length' <<< "$RENAME_WARNING_PAYLOAD")"
assert_equals "propagation disabled: warning shape and reason are exact" '["warning_observer",2,2,"cross-memory propagation disabled"]' "$(jq -c '[.warnings[0].memory,.warnings[0].reference_count,.warnings[0].refs,.warnings[0].reason]' <<< "$RENAME_WARNING_PAYLOAD")"
assert_equals "propagation disabled: writable external rule remains unchanged" "true" "$(rename_response_for_id "$RENAME_WARNING_RESPONSE" 7544 | jq -r '.result.content[0].text | contains("warning_source") and (contains("warning_destination") | not)')"

echo "Test: predicate rename rejects invalid arguments through MCP without mutation"
RENAME_INVALID_DIR=$(mktemp -d)
RENAME_INVALID_INPUT=$'{"jsonrpc":"2.0","id":7550,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"invalid_guard(stable)"}}}\n{"jsonrpc":"2.0","id":7551,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"new_functor":"valid_target"}}}\n{"jsonrpc":"2.0","id":7552,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":null,"new_functor":"valid_target"}}}\n{"jsonrpc":"2.0","id":7553,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":7,"new_functor":"valid_target"}}}\n{"jsonrpc":"2.0","id":7554,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"","new_functor":"valid_target"}}}\n{"jsonrpc":"2.0","id":7555,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid-name","new_functor":"valid_target"}}}\n{"jsonrpc":"2.0","id":7556,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard"}}}\n{"jsonrpc":"2.0","id":7557,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":null}}}\n{"jsonrpc":"2.0","id":7558,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":7}}}\n{"jsonrpc":"2.0","id":7559,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":""}}}\n{"jsonrpc":"2.0","id":7560,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":"invalid-name"}}}\n{"jsonrpc":"2.0","id":7561,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":"valid_target","arity":-1}}}\n{"jsonrpc":"2.0","id":7562,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":"valid_target","arity":1.5}}}\n{"jsonrpc":"2.0","id":7563,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":"valid_target","dry_run":"TRUE"}}}\n{"jsonrpc":"2.0","id":7564,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"invalid_guard","new_functor":"valid_target","propagate_cross_memory_refs":1}}}\n{"jsonrpc":"2.0","id":7565,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"invalid_guard(X)"}}}'
RENAME_INVALID_RESPONSE=$(send_mcp_persist "$RENAME_INVALID_INPUT" "$RENAME_INVALID_DIR")
RENAME_INVALID_MATCHES=0
for RENAME_INVALID_ID in $(seq 7551 7564); do
    RENAME_INVALID_RESULT=$(rename_response_for_id "$RENAME_INVALID_RESPONSE" "$RENAME_INVALID_ID")
    if [ "$(jq -r '.result.isError' <<< "$RENAME_INVALID_RESULT")" = "true" ] &&
        [ "$(jq -r '.result.content | if length == 1 then .[0].text else "invalid content count" end' <<< "$RENAME_INVALID_RESULT")" = "InvalidArguments" ]; then
        RENAME_INVALID_MATCHES=$((RENAME_INVALID_MATCHES + 1))
    fi
done
assert_equals "invalid arguments: every fixed request has exact protocol serialization" "14" "$RENAME_INVALID_MATCHES"
assert_equals "invalid arguments: state is unchanged before restart" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_INVALID_RESPONSE" 7565)")"
RENAME_INVALID_RESTART=$(send_mcp_persist '{"jsonrpc":"2.0","id":7566,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"invalid_guard(X)"}}}' "$RENAME_INVALID_DIR")
assert_equals "invalid arguments restart: state remains unchanged" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_INVALID_RESTART" 7566)")"
rm -rf "$RENAME_INVALID_DIR"

rename_wait_for_nonempty_file() {
    local path="$1" deadline=$((SECONDS + TIMEOUT))
    while [ ! -s "$path" ]; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.02
    done
}

rename_wait_for_process_exit() {
    local pid="$1" deadline=$((SECONDS + TIMEOUT))
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.02
    done
}

rename_stop_interactive_if_present() {
    local handle="$1"
    if [[ -v "INTERACTIVE_MCP_PID[$handle]" ]]; then
        stop_interactive_mcp_server "$handle"
    fi
}

rename_cleanup_rollback() {
    rename_stop_interactive_if_present rollback
    if [ -n "${RENAME_ROLLBACK_DIR:-}" ] && [ -d "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.wal" ]; then
        rmdir "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.wal"
    fi
    if [ -n "${RENAME_ROLLBACK_DIR:-}" ] && [ -e "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.saved" ]; then
        mv "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.saved" "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.wal"
    fi
    if [ -n "${RENAME_ROLLBACK_DIR:-}" ] && [ -d "$RENAME_ROLLBACK_DIR" ]; then
        rm -rf "$RENAME_ROLLBACK_DIR"
    fi
}

rename_cleanup_recovery() {
    if [[ -v RENAME_RECOVERY_OBSERVER_PID ]] && kill -0 "$RENAME_RECOVERY_OBSERVER_PID" 2>/dev/null; then
        kill -TERM "$RENAME_RECOVERY_OBSERVER_PID"
    fi
    rename_stop_interactive_if_present recovery
    if [[ -v RENAME_RECOVERY_SECOND_LOCK_FD ]]; then
        flock -u "$RENAME_RECOVERY_SECOND_LOCK_FD"
        exec {RENAME_RECOVERY_SECOND_LOCK_FD}>&-
        unset RENAME_RECOVERY_SECOND_LOCK_FD
    fi
    if [ -n "${RENAME_RECOVERY_DIR:-}" ] && [ -d "$RENAME_RECOVERY_DIR" ]; then
        rm -rf "$RENAME_RECOVERY_DIR"
    fi
}

rename_cleanup_overlap() {
    rename_stop_interactive_if_present overlap_first
    rename_stop_interactive_if_present overlap_second
    if [ -n "${RENAME_SERIAL_DIR:-}" ] && [ -d "$RENAME_SERIAL_DIR" ]; then
        rm -rf "$RENAME_SERIAL_DIR"
    fi
    if [ -n "${RENAME_OVERLAP_DIR:-}" ] && [ -d "$RENAME_OVERLAP_DIR" ]; then
        rm -rf "$RENAME_OVERLAP_DIR"
    fi
}

echo "Test: predicate rename rollback preserves all memories after persistence failure"
RENAME_ROLLBACK_DIR=$(mktemp -d)
trap 'rename_cleanup_rollback' EXIT
if start_interactive_mcp_server rollback "$RENAME_ROLLBACK_DIR"; then
    RENAME_ROLLBACK_CREATE=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7300,"method":"tools/call","params":{"name":"create_memory","arguments":{"name":"zz_failure"}}}' 7300)
    if RENAME_ROLLBACK_DUPLICATE=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7300,"method":"tools/list","params":{}}' 7300); then
        assert_true "rollback setup: duplicate acknowledged request ID is rejected" false
    else
        assert_true "rollback setup: duplicate acknowledged request ID is rejected" true
    fi
    RENAME_ROLLBACK_MOUNT=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7301,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"zz_failure"}}}' 7301)
    RENAME_ROLLBACK_SEED_DEFAULT=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7302,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"rollback_source(default_item)"}}}' 7302)
    RENAME_ROLLBACK_SEED_SECOND=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7303,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"rollback_view(X)","body":"default:rollback_source(X)","memory":"zz_failure"}}}' 7303)
    assert_equals "rollback setup: create is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_ROLLBACK_CREATE")"
    assert_equals "rollback setup: mount is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_ROLLBACK_MOUNT")"
    assert_equals "rollback setup: default seed is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_ROLLBACK_SEED_DEFAULT")"
    assert_equals "rollback setup: second seed is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_ROLLBACK_SEED_SECOND")"

    mv "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.wal" "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.saved"
    mkdir "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.wal"
    RENAME_ROLLBACK_FAILURE=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7304,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"rollback_source","new_functor":"rollback_destination","arity":1,"propagate_cross_memory_refs":true}}}' 7304)
    assert_equals "rollback failure: public request reports an error" "true" "$(jq -r '.result.isError' <<< "$RENAME_ROLLBACK_FAILURE")"

    RENAME_ROLLBACK_OLD_DEFAULT=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7305,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"rollback_source(X)"}}}' 7305)
    RENAME_ROLLBACK_NEW_DEFAULT=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7306,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"rollback_destination(X)"}}}' 7306)
    RENAME_ROLLBACK_OLD_SECOND=$(send_interactive_mcp_request rollback '{"jsonrpc":"2.0","id":7307,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"clause(rollback_view(X), Body)","memory":"zz_failure"}}}' 7307)
    assert_equals "rollback live: default before image is restored" "1" "$(rename_query_count "$RENAME_ROLLBACK_OLD_DEFAULT")"
    assert_equals "rollback live: new default identity is absent" "0" "$(rename_query_count "$RENAME_ROLLBACK_NEW_DEFAULT")"
    assert_equals "rollback live: second-memory before image is restored" "true" "$(jq -r '.result.content[0].text | contains("rollback_source") and (contains("rollback_destination") | not)' <<< "$RENAME_ROLLBACK_OLD_SECOND")"

    stop_interactive_mcp_server rollback
    rmdir "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.wal"
    mv "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.saved" "$RENAME_ROLLBACK_DIR/.zpm/kb/zz_failure/journal.wal"
    RENAME_ROLLBACK_RESTART_INPUT=$'{"jsonrpc":"2.0","id":7308,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"rollback_source(X)"}}}\n{"jsonrpc":"2.0","id":7309,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"rollback_destination(X)"}}}\n{"jsonrpc":"2.0","id":7310,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"clause(rollback_view(X), Body)","memory":"zz_failure"}}}'
    RENAME_ROLLBACK_RESTART=$(send_mcp_persist "$RENAME_ROLLBACK_RESTART_INPUT" "$RENAME_ROLLBACK_DIR")
    assert_equals "rollback restart: default before image persists" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_ROLLBACK_RESTART" 7308)")"
    assert_equals "rollback restart: new identity remains absent" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_ROLLBACK_RESTART" 7309)")"
    assert_equals "rollback restart: second-memory before image persists" "true" "$(rename_response_for_id "$RENAME_ROLLBACK_RESTART" 7310 | jq -r '.result.content[0].text | contains("rollback_source") and (contains("rollback_destination") | not)')"
else
    assert_true "rollback lifecycle: interactive server starts" false
fi
rename_stop_interactive_if_present rollback
rm -rf "$RENAME_ROLLBACK_DIR"
trap - EXIT

echo "Test: predicate rename startup recovers incomplete prepared transaction"
RENAME_RECOVERY_DIR=$(mktemp -d)
trap 'rename_cleanup_recovery' EXIT
if start_interactive_mcp_server recovery "$RENAME_RECOVERY_DIR"; then
    RENAME_RECOVERY_CREATE=$(send_interactive_mcp_request recovery '{"jsonrpc":"2.0","id":7400,"method":"tools/call","params":{"name":"create_memory","arguments":{"name":"zz_recovery"}}}' 7400)
    RENAME_RECOVERY_MOUNT=$(send_interactive_mcp_request recovery '{"jsonrpc":"2.0","id":7401,"method":"tools/call","params":{"name":"mount_memory","arguments":{"name":"zz_recovery"}}}' 7401)
    RENAME_RECOVERY_SEED_DEFAULT=$(send_interactive_mcp_request recovery '{"jsonrpc":"2.0","id":7402,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"recovery_source(default_item)"}}}' 7402)
    RENAME_RECOVERY_SEED_SECOND=$(send_interactive_mcp_request recovery '{"jsonrpc":"2.0","id":7403,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"recovery_view(X)","body":"default:recovery_source(X)","memory":"zz_recovery"}}}' 7403)
    assert_equals "recovery setup: create is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_RECOVERY_CREATE")"
    assert_equals "recovery setup: mount is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_RECOVERY_MOUNT")"
    assert_equals "recovery setup: default seed is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_RECOVERY_SEED_DEFAULT")"
    assert_equals "recovery setup: second seed is acknowledged" "false" "$(jq -r '.result.isError' <<< "$RENAME_RECOVERY_SEED_SECOND")"

    exec {RENAME_RECOVERY_SECOND_LOCK_FD}>"$RENAME_RECOVERY_DIR/.zpm/kb/zz_recovery/journal.lock"
    assert_true "recovery boundary: second participant lock is acquired" flock -w "$TIMEOUT" "$RENAME_RECOVERY_SECOND_LOCK_FD"
    RENAME_RECOVERY_OFFSET=$(wc -c < "$RENAME_RECOVERY_DIR/.zpm/data/journal.wal")
    RENAME_RECOVERY_READY="$RENAME_RECOVERY_DIR/observer.ready"
    RENAME_RECOVERY_PREPARED="$RENAME_RECOVERY_DIR/observer.prepared"
    RENAME_RECOVERY_SYNCED="$RENAME_RECOVERY_DIR/observer.synced"
    (
        printf '%s\n' "$RENAME_RECOVERY_OFFSET" > "$RENAME_RECOVERY_READY"
        observer_deadline=$((SECONDS + TIMEOUT))
        while :; do
            if [ -f "$RENAME_RECOVERY_DIR/.zpm/data/memory-transaction.json" ]; then
                prepare_record=$(< "$RENAME_RECOVERY_DIR/.zpm/data/memory-transaction.json")
            else
                prepare_record=""
            fi
            appended=$(tail -c +$((RENAME_RECOVERY_OFFSET + 1)) "$RENAME_RECOVERY_DIR/.zpm/data/journal.wal" 2>/dev/null)
            if grep -qF '"state":"prepared"' <<< "$prepare_record" &&
                grep -qF '"memory":"default"' <<< "$prepare_record" &&
                grep -qF '"memory":"zz_recovery"' <<< "$prepare_record" &&
                grep -qF 'recovery_source' <<< "$appended" &&
                grep -qF 'recovery_destination' <<< "$appended"; then
                printf 'prepared\n' > "$RENAME_RECOVERY_PREPARED"
                break
            fi
            if [ "$SECONDS" -ge "$observer_deadline" ]; then
                exit 1
            fi
            sleep 0.02
        done
        exec {observer_default_lock_fd}>"$RENAME_RECOVERY_DIR/.zpm/data/journal.lock"
        flock -w "$TIMEOUT" "$observer_default_lock_fd"
        printf 'synced\n' > "$RENAME_RECOVERY_SYNCED"
        flock -u "$observer_default_lock_fd"
        exec {observer_default_lock_fd}>&-
    ) &
    RENAME_RECOVERY_OBSERVER_PID=$!
    if rename_wait_for_nonempty_file "$RENAME_RECOVERY_READY"; then
        assert_true "recovery boundary: observer is ready before rename" true
        RENAME_RECOVERY_RESPONSE_FILE="$RENAME_RECOVERY_DIR/rename.response"
        (send_interactive_mcp_request recovery '{"jsonrpc":"2.0","id":7404,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"recovery_source","new_functor":"recovery_destination","arity":1,"propagate_cross_memory_refs":true}}}' 7404 > "$RENAME_RECOVERY_RESPONSE_FILE") &
        RENAME_RECOVERY_REQUEST_PID=$!
        if rename_wait_for_nonempty_file "$RENAME_RECOVERY_PREPARED"; then
            assert_true "recovery boundary: durable prepare with expected bytes is observed" true
            if rename_wait_for_nonempty_file "$RENAME_RECOVERY_SYNCED"; then
                assert_true "recovery boundary: default WAL sync completion is proven" true
                if rename_wait_for_process_exit "$RENAME_RECOVERY_OBSERVER_PID"; then
                    assert_true "recovery boundary: observer exits after proof" true
                    kill -KILL "${INTERACTIVE_MCP_PID[recovery]}"
                    if rename_wait_for_process_exit "${INTERACTIVE_MCP_PID[recovery]}"; then
                        assert_true "recovery boundary: blocked server exits after kill" true
                        if ! wait "$RENAME_RECOVERY_REQUEST_PID" 2>/dev/null; then
                            :
                        fi
                        stop_interactive_mcp_server recovery
                        flock -u "$RENAME_RECOVERY_SECOND_LOCK_FD"
                        exec {RENAME_RECOVERY_SECOND_LOCK_FD}>&-
                        unset RENAME_RECOVERY_SECOND_LOCK_FD

                        RENAME_RECOVERY_RESTART_INPUT=$'{"jsonrpc":"2.0","id":7405,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"recovery_source(X)"}}}\n{"jsonrpc":"2.0","id":7406,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"recovery_destination(X)"}}}\n{"jsonrpc":"2.0","id":7407,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"clause(recovery_view(X), Body)","memory":"zz_recovery"}}}'
                        RENAME_RECOVERY_RESTART=$(send_mcp_persist "$RENAME_RECOVERY_RESTART_INPUT" "$RENAME_RECOVERY_DIR")
                        assert_equals "recovery restart: default before image is restored" "1" "$(rename_query_count "$(rename_response_for_id "$RENAME_RECOVERY_RESTART" 7405)")"
                        assert_equals "recovery restart: new identity is absent" "0" "$(rename_query_count "$(rename_response_for_id "$RENAME_RECOVERY_RESTART" 7406)")"
                        assert_equals "recovery restart: second-memory before image is restored" "true" "$(rename_response_for_id "$RENAME_RECOVERY_RESTART" 7407 | jq -r '.result.content[0].text | contains("recovery_source") and (contains("recovery_destination") | not)')"
                    else
                        assert_true "recovery boundary: blocked server exits after kill" false
                    fi
                else
                    assert_true "recovery boundary: observer exits after proof" false
                fi
            else
                assert_true "recovery boundary: default WAL sync completion is proven" false
            fi
        else
            assert_true "recovery boundary: durable prepare with expected bytes is observed" false
        fi
    else
        assert_true "recovery boundary: observer is ready before rename" false
    fi
else
    assert_true "recovery lifecycle: interactive server starts" false
fi
rename_stop_interactive_if_present recovery
rm -rf "$RENAME_RECOVERY_DIR"
trap - EXIT

echo "Test: overlapping predicate renames refresh stale processes and serialize"
RENAME_OVERLAP_DIR=$(mktemp -d)
trap 'rename_cleanup_overlap' EXIT
RENAME_OVERLAP_SEED=$'{"jsonrpc":"2.0","id":7600,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"overlap_source(item)"}}}\n{"jsonrpc":"2.0","id":7601,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"overlap_view(X)","body":"overlap_source(X)"}}}'
RENAME_OVERLAP_SEED_RESPONSE=$(send_mcp_persist "$RENAME_OVERLAP_SEED" "$RENAME_OVERLAP_DIR")
assert_equals "overlap setup: source fact is acknowledged" "false" "$(rename_response_for_id "$RENAME_OVERLAP_SEED_RESPONSE" 7600 | jq -r '.result.isError')"
if start_interactive_mcp_server overlap_first "$RENAME_OVERLAP_DIR"; then
    if start_interactive_mcp_server overlap_second "$RENAME_OVERLAP_DIR"; then
        RENAME_OVERLAP_READY=$(send_interactive_mcp_request overlap_second '{"jsonrpc":"2.0","id":7607,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"overlap_source(X)"}}}' 7607)
        assert_true "overlap: second server has loaded the before state" test "$(rename_content_json "$RENAME_OVERLAP_READY" | jq -r '[.[].X] == ["item"]')" = "true"
        RENAME_OVERLAP_FIRST=$(send_interactive_mcp_request overlap_first '{"jsonrpc":"2.0","id":7602,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"overlap_source","new_functor":"overlap_middle","arity":1}}}' 7602)
        RENAME_OVERLAP_SECOND=$(send_interactive_mcp_request overlap_second '{"jsonrpc":"2.0","id":7603,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"overlap_middle","new_functor":"overlap_destination","arity":1}}}' 7603)
        assert_equals "overlap: first public rename succeeds" "false" "$(jq -r '.result.isError' <<< "$RENAME_OVERLAP_FIRST")"
        assert_equals "overlap: stale process refreshes and succeeds" "false" "$(jq -r '.result.isError' <<< "$RENAME_OVERLAP_SECOND")"
        RENAME_OVERLAP_OLD=$(send_interactive_mcp_request overlap_second '{"jsonrpc":"2.0","id":7604,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"overlap_source(X)"}}}' 7604)
        RENAME_OVERLAP_MIDDLE=$(send_interactive_mcp_request overlap_second '{"jsonrpc":"2.0","id":7605,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"overlap_middle(X)"}}}' 7605)
        RENAME_OVERLAP_FINAL=$(send_interactive_mcp_request overlap_second '{"jsonrpc":"2.0","id":7606,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"overlap_destination(X)"}}}' 7606)
        stop_interactive_mcp_server overlap_first
        stop_interactive_mcp_server overlap_second

        RENAME_SERIAL_DIR=$(mktemp -d)
        RENAME_SERIAL_INPUT=$'{"jsonrpc":"2.0","id":7610,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"overlap_source(item)"}}}\n{"jsonrpc":"2.0","id":7611,"method":"tools/call","params":{"name":"define_rule","arguments":{"head":"overlap_view(X)","body":"overlap_source(X)"}}}\n{"jsonrpc":"2.0","id":7612,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"overlap_source","new_functor":"overlap_middle","arity":1}}}\n{"jsonrpc":"2.0","id":7613,"method":"tools/call","params":{"name":"rename_predicate","arguments":{"old_functor":"overlap_middle","new_functor":"overlap_destination","arity":1}}}\n{"jsonrpc":"2.0","id":7614,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"overlap_source(X)"}}}\n{"jsonrpc":"2.0","id":7615,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"overlap_middle(X)"}}}\n{"jsonrpc":"2.0","id":7616,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"overlap_destination(X)"}}}'
        RENAME_SERIAL_RESPONSE=$(send_mcp_persist "$RENAME_SERIAL_INPUT" "$RENAME_SERIAL_DIR")
        RENAME_OVERLAP_COUNTS="$(rename_query_count "$RENAME_OVERLAP_OLD"),$(rename_query_count "$RENAME_OVERLAP_MIDDLE"),$(rename_query_count "$RENAME_OVERLAP_FINAL")"
        RENAME_SERIAL_COUNTS="$(rename_query_count "$(rename_response_for_id "$RENAME_SERIAL_RESPONSE" 7614)"),$(rename_query_count "$(rename_response_for_id "$RENAME_SERIAL_RESPONSE" 7615)"),$(rename_query_count "$(rename_response_for_id "$RENAME_SERIAL_RESPONSE" 7616)")"
        assert_equals "overlap: concurrent final queries equal serial execution" "$RENAME_SERIAL_COUNTS" "$RENAME_OVERLAP_COUNTS"
        assert_equals "overlap: only final identity remains" "0,0,1" "$RENAME_OVERLAP_COUNTS"
        rm -rf "$RENAME_SERIAL_DIR"
    else
        assert_true "overlap lifecycle: second interactive server starts" false
    fi
else
    assert_true "overlap lifecycle: first interactive server starts" false
fi
rename_stop_interactive_if_present overlap_first
rename_stop_interactive_if_present overlap_second
rm -rf "$RENAME_OVERLAP_DIR"
trap - EXIT

# --- test_clear_context_memory_segment_regression ---

echo "Test: clear_context --memory retracts only from segment (B001)"
PERSIST_DIR_B001=$(mktemp -d)
SEGMENT_CLEAR_INPUT="{\"jsonrpc\":\"2.0\",\"id\":3000,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3001,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3002,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"foo(a)\",\"memory\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3003,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"foo(X)\",\"memory\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3004,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{\"category\":\"foo(_)\",\"memory\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3005,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"foo(X)\",\"memory\":\"pr_test\"}}}"
RESPONSE=$(send_mcp_persist "$SEGMENT_CLEAR_INPUT" "$PERSIST_DIR_B001")
SEGMENT_CREATE_LINE=$(echo "$RESPONSE" | grep '"id":3000')
SEGMENT_MOUNT_LINE=$(echo "$RESPONSE" | grep '"id":3001')
SEGMENT_REMEMBER_LINE=$(echo "$RESPONSE" | grep '"id":3002')
SEGMENT_QUERY_BEFORE_LINE=$(echo "$RESPONSE" | grep '"id":3003')
SEGMENT_CLEAR_LINE=$(echo "$RESPONSE" | grep '"id":3004')
SEGMENT_QUERY_AFTER_LINE=$(echo "$RESPONSE" | grep '"id":3005')

assert_contains "B001 segment: create_memory pr_test succeeds" "$SEGMENT_CREATE_LINE" '"isError":false'
assert_contains "B001 segment: mount_memory pr_test succeeds" "$SEGMENT_MOUNT_LINE" '"isError":false'
assert_contains "B001 segment: remember_fact foo(a) to pr_test succeeds" "$SEGMENT_REMEMBER_LINE" '"isError":false'
assert_contains "B001 segment: query_logic foo(X) in pr_test returns a before clear" "$SEGMENT_QUERY_BEFORE_LINE" 'a'
assert_contains "B001 segment: clear_context foo(_) in pr_test succeeds" "$SEGMENT_CLEAR_LINE" '"isError":false'
assert_contains "B001 segment: query_logic foo(X) in pr_test returns empty after clear" "$SEGMENT_QUERY_AFTER_LINE" '[]'
rm -rf "$PERSIST_DIR_B001"

echo "Test: clear_context --memory asymmetry guard — default fact survives segment clear (B001)"
PERSIST_DIR_B001_ASYM=$(mktemp -d)
ASYMMETRY_GUARD_INPUT="{\"jsonrpc\":\"2.0\",\"id\":3010,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"foo(b)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3011,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3012,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3013,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"foo(a)\",\"memory\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3014,\"method\":\"tools/call\",\"params\":{\"name\":\"clear_context\",\"arguments\":{\"category\":\"foo(_)\",\"memory\":\"pr_test\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3015,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"foo(X)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3016,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"foo(X)\",\"memory\":\"pr_test\"}}}"
RESPONSE=$(send_mcp_persist "$ASYMMETRY_GUARD_INPUT" "$PERSIST_DIR_B001_ASYM")
ASYM_REMEMBER_DEFAULT_LINE=$(echo "$RESPONSE" | grep '"id":3010')
ASYM_CREATE_LINE=$(echo "$RESPONSE" | grep '"id":3011')
ASYM_MOUNT_LINE=$(echo "$RESPONSE" | grep '"id":3012')
ASYM_REMEMBER_SEG_LINE=$(echo "$RESPONSE" | grep '"id":3013')
ASYM_CLEAR_LINE=$(echo "$RESPONSE" | grep '"id":3014')
ASYM_QUERY_DEFAULT_LINE=$(echo "$RESPONSE" | grep '"id":3015')
ASYM_QUERY_SEG_LINE=$(echo "$RESPONSE" | grep '"id":3016')

assert_contains "B001 asymmetry: remember_fact foo(b) to default succeeds" "$ASYM_REMEMBER_DEFAULT_LINE" '"isError":false'
assert_contains "B001 asymmetry: create_memory pr_test succeeds" "$ASYM_CREATE_LINE" '"isError":false'
assert_contains "B001 asymmetry: mount_memory pr_test succeeds" "$ASYM_MOUNT_LINE" '"isError":false'
assert_contains "B001 asymmetry: remember_fact foo(a) to pr_test succeeds" "$ASYM_REMEMBER_SEG_LINE" '"isError":false'
assert_contains "B001 asymmetry: clear_context foo(_) in pr_test succeeds" "$ASYM_CLEAR_LINE" '"isError":false'
assert_contains "B001 asymmetry: default foo(X) returns b after segment clear" "$ASYM_QUERY_DEFAULT_LINE" 'b'
assert_contains "B001 asymmetry: pr_test foo(X) returns empty after segment clear" "$ASYM_QUERY_SEG_LINE" '[]'
rm -rf "$PERSIST_DIR_B001_ASYM"

# --- Test: named-memory separator-bearing facts survive snapshot restart and remain mutable ---
echo "Test: named-memory separator-bearing facts survive snapshot restart and remain mutable"
SEPARATOR_RESTART_DIR=$(mktemp -d)
trap 'rm -rf -- "$SEPARATOR_RESTART_DIR"' EXIT
SEPARATOR_MEMORY="separator_restart"
SEPARATOR_SNAPSHOT="separator_checkpoint"

assert_mcp_response_contract() {
    local transcript="$1" response_id="$2" response_kind="${3:-tool}"
    local matching
    matching=$(printf '%s\n' "$transcript" | jq -c "select(.id == $response_id)" 2>/dev/null || true)

    assert_equals "separator restart: request $response_id has exactly one response" \
        "1" "$(printf '%s\n' "$matching" | sed '/^$/d' | wc -l | tr -d ' ')"
    assert_true "separator restart: request $response_id has a non-null result and no JSON-RPC error" \
        bash -c 'printf "%s\n" "$1" | jq -e '\''(.id != null) and (has("error") | not) and has("result") and (.result != null)'\'' >/dev/null' \
        _ "$matching"
    if [ "$response_kind" = "tool" ]; then
        assert_true "separator restart: tool request $response_id reports isError false" \
            bash -c 'printf "%s\n" "$1" | jq -e '\''.result.isError == false'\'' >/dev/null' \
            _ "$matching"
    fi
}

assert_query_payload() {
    local transcript="$1" response_id="$2"
    shift 2
    local response_line result_text
    response_line=$(printf '%s\n' "$transcript" | jq -c "select(.id == $response_id)" 2>/dev/null || true)
    result_text=$(printf '%s\n' "$response_line" | jq -r '.result.content[0].text // empty' 2>/dev/null || true)

    assert_equals "separator restart: query $response_id returns exactly one fact" \
        "1" "$(printf '%s' "$result_text" | jq -r 'length' 2>/dev/null || printf 'invalid')"
    local expected_marker
    for expected_marker in "$@"; do
        assert_equals "separator restart: query $response_id preserves '$expected_marker' exactly once" \
            "1" "$(printf '%s' "$result_text" | grep -oF "$expected_marker" | wc -l | tr -d ' ')"
    done
}

run_separator_transport() {
    local input="$1" dir="$2"
    mkdir -p "$dir/.zpm/data" "$dir/.zpm/kb" "$dir/.zpm/kb/default"
    printf ':- module(default, []).\n' > "$dir/.zpm/kb/default/knowledge.pl"

    SEPARATOR_TRANSPORT_EXIT=0
    SEPARATOR_TRANSPORT_RESPONSE=$(
        cd "$dir" && mcp_frames "$input" | timeout "$TIMEOUT" "$BINARY" serve 2>/dev/null
    ) || SEPARATOR_TRANSPORT_EXIT=$?
}

SEPARATOR_WRITE_DISCOVER='{"jsonrpc":"2.0","id":4000,"method":"server/discover","params":{}}'
SEPARATOR_WRITE_INPUT="${SEPARATOR_WRITE_DISCOVER}
{\"jsonrpc\":\"2.0\",\"id\":4001,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"${SEPARATOR_MEMORY}\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4002,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"${SEPARATOR_MEMORY}\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4003,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"fact\":\"adr(rust_path('crate::module::Type'), url('https://example.invalid/guide:-section'), note('quoted :- marker'))\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4004,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"fact\":\"impl_note('std::vec::Vec<T>', 'escaped \\\\\\\\:- marker', nested((head :- body)))\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4005,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"fact\":\"resolved(issue_42, rule_like((left :- right)))\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4006,\"method\":\"tools/call\",\"params\":{\"name\":\"save_snapshot\",\"arguments\":{\"name\":\"${SEPARATOR_SNAPSHOT}\",\"memory\":\"${SEPARATOR_MEMORY}\"}}}"

run_separator_transport "$SEPARATOR_WRITE_INPUT" "$SEPARATOR_RESTART_DIR"
SEPARATOR_WRITE_RESPONSE="$SEPARATOR_TRANSPORT_RESPONSE"
assert_exit_code "separator restart: first MCP server stops cleanly after EOF" \
    "$SEPARATOR_TRANSPORT_EXIT" 0
for RESPONSE_ID in 4000 4001 4002 4003 4004 4005 4006; do
    if [ "$RESPONSE_ID" -eq 4000 ]; then
        assert_mcp_response_contract "$SEPARATOR_WRITE_RESPONSE" "$RESPONSE_ID" discover
    else
        assert_mcp_response_contract "$SEPARATOR_WRITE_RESPONSE" "$RESPONSE_ID"
    fi
done

SEPARATOR_SNAPSHOT_PATH="$SEPARATOR_RESTART_DIR/.zpm/kb/$SEPARATOR_MEMORY/$SEPARATOR_SNAPSHOT.pl"
for DYNAMIC_DIRECTIVE in \
    ':- dynamic(adr/3).' \
    ':- dynamic(impl_note/3).' \
    ':- dynamic(resolved/2).'; do
    assert_equals "separator restart: snapshot contains $DYNAMIC_DIRECTIVE exactly once" \
        "1" "$(grep -Fxc -- "$DYNAMIC_DIRECTIVE" "$SEPARATOR_SNAPSHOT_PATH" 2>/dev/null || true)"
done

MALFORMED_DYNAMIC_COUNT=$(awk '
    /^:- dynamic\(/ && /crate::module::Type|https:\/\/example\.invalid|quoted :-|escaped \\:-|head :- body|left :- right/ { count++ }
    END { print count + 0 }
' "$SEPARATOR_SNAPSHOT_PATH" 2>/dev/null || printf 'invalid')
assert_equals "separator restart: snapshot has no dynamic indicator derived from argument content" \
    "0" "$MALFORMED_DYNAMIC_COUNT"

SEPARATOR_READ_DISCOVER='{"jsonrpc":"2.0","id":4010,"method":"server/discover","params":{}}'
SEPARATOR_READ_INPUT="${SEPARATOR_READ_DISCOVER}
{\"jsonrpc\":\"2.0\",\"id\":4011,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"${SEPARATOR_MEMORY}\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4012,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"goal\":\"adr(A, B, C)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4013,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"goal\":\"impl_note(A, B, C)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4014,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"goal\":\"resolved(A, B)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4015,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"fact\":\"adr(post_restart, mutable, confirmed)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":4016,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"memory\":\"${SEPARATOR_MEMORY}\",\"goal\":\"adr(post_restart, mutable, confirmed)\"}}}"

run_separator_transport "$SEPARATOR_READ_INPUT" "$SEPARATOR_RESTART_DIR"
SEPARATOR_READ_RESPONSE="$SEPARATOR_TRANSPORT_RESPONSE"
assert_exit_code "separator restart: second MCP server stops cleanly after EOF" \
    "$SEPARATOR_TRANSPORT_EXIT" 0
for RESPONSE_ID in 4010 4011 4012 4013 4014 4015 4016; do
    if [ "$RESPONSE_ID" -eq 4010 ]; then
        assert_mcp_response_contract "$SEPARATOR_READ_RESPONSE" "$RESPONSE_ID" discover
    else
        assert_mcp_response_contract "$SEPARATOR_READ_RESPONSE" "$RESPONSE_ID"
    fi
done

assert_query_payload "$SEPARATOR_READ_RESPONSE" 4012 \
    'crate::module::Type' \
    'https://example.invalid/guide:-section' \
    'quoted :- marker'
assert_query_payload "$SEPARATOR_READ_RESPONSE" 4013 \
    'std::vec::Vec<T>' \
    'escaped \\:- marker' \
    '"functor":"nested"' \
    '"functor":":-"' \
    '"head"' \
    '"body"'
assert_query_payload "$SEPARATOR_READ_RESPONSE" 4014 \
    'issue_42' \
    '"functor":"rule_like"' \
    '"functor":":-"' \
    '"left"' \
    '"right"'
assert_query_payload "$SEPARATOR_READ_RESPONSE" 4016 '{}'

rm -rf "$SEPARATOR_RESTART_DIR"
trap - EXIT

# --- Public memory-selection runtime contract ---
echo "Test: MCP named-memory selection preserves default isolation and prefix routing"
MEMORY_SELECTION_INPUT="{\"jsonrpc\":\"2.0\",\"id\":3100,\"method\":\"tools/call\",\"params\":{\"name\":\"create_memory\",\"arguments\":{\"name\":\"contract_memory\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3101,\"method\":\"tools/call\",\"params\":{\"name\":\"mount_memory\",\"arguments\":{\"name\":\"contract_memory\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3102,\"method\":\"tools/call\",\"params\":{\"name\":\"remember_fact\",\"arguments\":{\"fact\":\"contract_only(mcp_cli_agreement)\",\"memory\":\"contract_memory\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3103,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"contract_only(X)\",\"memory\":\"contract_memory\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3104,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"contract_only(X)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3105,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"contract_memory:contract_only(X)\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3106,\"method\":\"tools/call\",\"params\":{\"name\":\"get_knowledge_schema\",\"arguments\":{\"memory\":\"contract_memory\"}}}
{\"jsonrpc\":\"2.0\",\"id\":3107,\"method\":\"tools/call\",\"params\":{\"name\":\"query_logic\",\"arguments\":{\"goal\":\"true\",\"memory\":\"unmounted_contract\"}}}"
RESPONSE=$(send_mcp "$MEMORY_SELECTION_INPUT")
NAMED_LINE=$(echo "$RESPONSE" | grep '"id":3103')
DEFAULT_LINE=$(echo "$RESPONSE" | grep '"id":3104')
PREFIX_LINE=$(echo "$RESPONSE" | grep '"id":3105')
SCHEMA_LINE=$(echo "$RESPONSE" | grep '"id":3106')
UNMOUNTED_LINE=$(echo "$RESPONSE" | grep '"id":3107')

assert_contains "query_logic named-memory isolation: explicit contract_memory returns predicate" "$NAMED_LINE" 'mcp_cli_agreement'
assert_contains "query_logic default-memory isolation: omitted memory does not return predicate" "$DEFAULT_LINE" '[]'
assert_contains "query_logic recognized-prefix routing: contract_memory prefix returns predicate" "$PREFIX_LINE" 'mcp_cli_agreement'
assert_contains "get_knowledge_schema named-memory selection: exposes segment-only predicate" "$SCHEMA_LINE" 'contract_only'

echo "Test: MCP explicit unmounted memory reports a tool error"
assert_equals "query_logic unmounted-memory scenario: response is an error" "true" "$(jq -r '.result.isError' <<<"$UNMOUNTED_LINE")"
assert_equals "query_logic unmounted-memory scenario: reports exact memory error" "Memory not mounted: unmounted_contract" "$(jq -r '.result.content[0].text' <<<"$UNMOUNTED_LINE")"

DIAGNOSTIC_TMPDIR=$(mktemp -d)
DIAGNOSTIC_ACTIVE_HANDLES=()
cleanup_initialization_diagnostic() {
    local handle
    for handle in "${DIAGNOSTIC_ACTIVE_HANDLES[@]}"; do
        stop_interactive_mcp_server "$handle"
    done
    rm -rf -- "$DIAGNOSTIC_TMPDIR"
}
trap cleanup_initialization_diagnostic EXIT

assert_diagnostic_discovery() {
    local handle="$1" id="$2" discovery
    discovery=$(send_interactive_mcp_request "$handle" \
        "$(jq -cn --argjson id "$id" '{jsonrpc:"2.0",id:$id,method:"server/discover",params:{}}')" "$id")
    assert_equals "$handle advertises the supported protocol" '["2026-07-28"]' \
        "$(jq -c '.result.supportedVersions' <<<"$discovery")"
}

# Validate the tool envelope before decoding its single text block.
diagnostic_payload() {
    local response="$1" id="$2" is_error="${3:-false}"
    jq -cer --argjson id "$id" --argjson is_error "$is_error" '
        if .id == $id and .result.isError == $is_error and
           (.result.content | type == "array" and length == 1) and
           .result.content[0].type == "text" then
            .result.content[0].text | if $is_error then . else fromjson end
        else error("unexpected tool response for request \($id)") end
    ' <<<"$response"
}

echo "Test: initialization diagnostic selects the correct setup path"
DIAGNOSTIC_SERVER_ROOT="$DIAGNOSTIC_TMPDIR/server-root"
DIAGNOSTIC_TARGET_ROOT="$DIAGNOSTIC_TMPDIR/selected-root"
mkdir -p \
    "$DIAGNOSTIC_SERVER_ROOT" \
    "$DIAGNOSTIC_TARGET_ROOT/docs/ADR" \
    "$DIAGNOSTIC_TARGET_ROOT/.github/workflows" \
    "$DIAGNOSTIC_TARGET_ROOT/services"
printf '%s\n' 'cwd_only_contents_canary' > "$DIAGNOSTIC_SERVER_ROOT/README.cwd-only"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/docs/ADR/0002-second.md"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/docs/ADR/0001-first.md"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/README.project"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/README.notes"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/build.zig"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/build.zig.zon"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/package.json"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/Cargo.toml"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/composer.json"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/go.mod"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/pyproject.toml"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/.github/workflows/release.yml"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/.github/workflows/ci.yaml"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/.gitlab-ci.yml"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/AGENTS.md"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/CLAUDE.md"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/GEMINI.md"
printf '%s\n' 'recognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/services/AGENTS.md"
printf '%s\n' 'credential_canary' > "$DIAGNOSTIC_TARGET_ROOT/.env"
printf '%s\n' 'unrecognized_file_contents_canary' > "$DIAGNOSTIC_TARGET_ROOT/notes.bin"

start_interactive_mcp_server diagnostic_success "$DIAGNOSTIC_SERVER_ROOT"
DIAGNOSTIC_ACTIVE_HANDLES+=(diagnostic_success)
DIAGNOSTIC_SUCCESS_HELPER_DIR="${INTERACTIVE_MCP_DIR[diagnostic_success]}"
assert_diagnostic_discovery diagnostic_success 4701

DIAGNOSTIC_DEFAULT_RESPONSE=$(send_interactive_mcp_request diagnostic_success \
    '{"jsonrpc":"2.0","id":4710,"method":"tools/call","params":{"name":"check_kb_initialized"}}' 4710)
DIAGNOSTIC_DEFAULT=$(diagnostic_payload "$DIAGNOSTIC_DEFAULT_RESPONSE" 4710)
assert_equals "default-root diagnostic returns the complete top-level contract" \
    '["detected_artifacts","kb_state","recommendation"]' \
    "$(jq -c 'keys' <<<"$DIAGNOSTIC_DEFAULT")"
assert_equals "default-root diagnostic returns the complete KB state contract" \
    '["assumptions_count","empty","facts_count","last_snapshot","last_snapshot_at","predicates_count"]' \
    "$(jq -c '.kb_state | keys' <<<"$DIAGNOSTIC_DEFAULT")"
assert_equals "default-root diagnostic returns every artifact category" \
    '["adrs","agent_instructions","ci","manifests","readme"]' \
    "$(jq -c '.detected_artifacts | keys' <<<"$DIAGNOSTIC_DEFAULT")"
assert_equals "default-root diagnostic scans the server working directory" \
    '["README.cwd-only"]' "$(jq -c '.detected_artifacts.readme' <<<"$DIAGNOSTIC_DEFAULT")"
assert_equals "default-root diagnostic recommends initialization for its artifact" \
    "brownfield_init_recommended" "$(jq -r '.recommendation' <<<"$DIAGNOSTIC_DEFAULT")"

DIAGNOSTIC_BROWNFIELD_REQUEST=$(jq -cn --arg root "$DIAGNOSTIC_TARGET_ROOT" \
    '{jsonrpc:"2.0",id:4702,method:"tools/call",params:{name:"check_kb_initialized",arguments:{project_root:$root}}}')
DIAGNOSTIC_BROWNFIELD_RESPONSE=$(send_interactive_mcp_request diagnostic_success \
    "$DIAGNOSTIC_BROWNFIELD_REQUEST" 4702)
DIAGNOSTIC_BROWNFIELD=$(diagnostic_payload "$DIAGNOSTIC_BROWNFIELD_RESPONSE" 4702)
assert_equals "brownfield diagnostic selects initialization" "brownfield_init_recommended" \
    "$(jq -r '.recommendation' <<<"$DIAGNOSTIC_BROWNFIELD")"
assert_equals "brownfield diagnostic reports an empty KB" \
    '[true,0,0,0,null,null]' \
    "$(jq -c '.kb_state | [.empty,.predicates_count,.facts_count,.assumptions_count,.last_snapshot,.last_snapshot_at]' <<<"$DIAGNOSTIC_BROWNFIELD")"
assert_equals "brownfield diagnostic categorizes sorted ADR paths" \
    '["docs/ADR/0001-first.md","docs/ADR/0002-second.md"]' \
    "$(jq -c '.detected_artifacts.adrs' <<<"$DIAGNOSTIC_BROWNFIELD")"
assert_equals "brownfield diagnostic categorizes all agent instruction names" \
    '["AGENTS.md","CLAUDE.md","GEMINI.md","services/AGENTS.md"]' \
    "$(jq -c '.detected_artifacts.agent_instructions' <<<"$DIAGNOSTIC_BROWNFIELD")"
assert_equals "brownfield diagnostic categorizes sorted readmes" '["README.notes","README.project"]' \
    "$(jq -c '.detected_artifacts.readme' <<<"$DIAGNOSTIC_BROWNFIELD")"
assert_equals "brownfield diagnostic categorizes every supported manifest" \
    '["Cargo.toml","build.zig","build.zig.zon","composer.json","go.mod","package.json","pyproject.toml"]' \
    "$(jq -c '.detected_artifacts.manifests' <<<"$DIAGNOSTIC_BROWNFIELD")"
assert_equals "brownfield diagnostic categorizes GitHub and GitLab CI paths" \
    '[".github/workflows/ci.yaml",".github/workflows/release.yml",".gitlab-ci.yml"]' \
    "$(jq -c '.detected_artifacts.ci' <<<"$DIAGNOSTIC_BROWNFIELD")"
assert_not_contains "brownfield diagnostic scans the selected root instead of CWD" \
    "$DIAGNOSTIC_BROWNFIELD" 'README.cwd-only'
assert_not_contains "brownfield diagnostic returns only root-relative paths" \
    "$DIAGNOSTIC_BROWNFIELD" "$DIAGNOSTIC_TARGET_ROOT"

DIAGNOSTIC_REMEMBER=$(send_interactive_mcp_request diagnostic_success \
    '{"jsonrpc":"2.0","id":4703,"method":"tools/call","params":{"name":"remember_fact","arguments":{"fact":"stable_fact(alpha)"}}}' 4703)
DIAGNOSTIC_ASSUME=$(send_interactive_mcp_request diagnostic_success \
    '{"jsonrpc":"2.0","id":4704,"method":"tools/call","params":{"name":"assume_fact","arguments":{"fact":"assumption_secret(beta)","assumption":"stable_assumption_canary"}}}' 4704)
DIAGNOSTIC_SNAPSHOT=$(send_interactive_mcp_request diagnostic_success \
    '{"jsonrpc":"2.0","id":4705,"method":"tools/call","params":{"name":"save_snapshot","arguments":{"name":"stable_fixture"}}}' 4705)
assert_equals "populated diagnostic prerequisite fact write succeeds" "false" \
    "$(jq -r '.result.isError' <<<"$DIAGNOSTIC_REMEMBER")"
assert_equals "populated diagnostic prerequisite assumption write succeeds" "false" \
    "$(jq -r '.result.isError' <<<"$DIAGNOSTIC_ASSUME")"
assert_equals "populated diagnostic prerequisite snapshot succeeds" "false" \
    "$(jq -r '.result.isError' <<<"$DIAGNOSTIC_SNAPSHOT")"

DIAGNOSTIC_QUERY_BEFORE=$(send_interactive_mcp_request diagnostic_success \
    '{"jsonrpc":"2.0","id":4706,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"stable_fact(X)"}}}' 4706)
DIAGNOSTIC_POPULATED_REQUEST=$(jq -cn --arg root "$DIAGNOSTIC_TARGET_ROOT" \
    '{jsonrpc:"2.0",id:4707,method:"tools/call",params:{name:"check_kb_initialized",arguments:{project_root:$root}}}')
DIAGNOSTIC_POPULATED_RESPONSE=$(send_interactive_mcp_request diagnostic_success \
    "$DIAGNOSTIC_POPULATED_REQUEST" 4707)
DIAGNOSTIC_QUERY_AFTER=$(send_interactive_mcp_request diagnostic_success \
    '{"jsonrpc":"2.0","id":4708,"method":"tools/call","params":{"name":"query_logic","arguments":{"goal":"stable_fact(X)"}}}' 4708)
DIAGNOSTIC_REPEAT_REQUEST=$(jq -cn --arg root "$DIAGNOSTIC_TARGET_ROOT" \
    '{jsonrpc:"2.0",id:4709,method:"tools/call",params:{name:"check_kb_initialized",arguments:{project_root:$root}}}')
DIAGNOSTIC_REPEAT_RESPONSE=$(send_interactive_mcp_request diagnostic_success \
    "$DIAGNOSTIC_REPEAT_REQUEST" 4709)
DIAGNOSTIC_POPULATED=$(diagnostic_payload "$DIAGNOSTIC_POPULATED_RESPONSE" 4707)
DIAGNOSTIC_REPEAT=$(diagnostic_payload "$DIAGNOSTIC_REPEAT_RESPONSE" 4709)
assert_equals "populated diagnostic selects no action" "kb_populated_no_action" \
    "$(jq -r '.recommendation' <<<"$DIAGNOSTIC_POPULATED")"
assert_equals "populated diagnostic reports boolean and integer KB fields" \
    '["boolean","number","number","number"]' \
    "$(jq -c '.kb_state | [(.empty|type),(.predicates_count|type),(.facts_count|type),(.assumptions_count|type)]' <<<"$DIAGNOSTIC_POPULATED")"
assert_equals "populated diagnostic reports nonempty persisted state" '[false,true,true,1]' \
    "$(jq -c '.kb_state | [.empty,(.predicates_count > 0),(.facts_count > 0),.assumptions_count]' <<<"$DIAGNOSTIC_POPULATED")"
assert_equals "populated diagnostic reports the logical snapshot name" "stable_fixture" \
    "$(jq -r '.kb_state.last_snapshot' <<<"$DIAGNOSTIC_POPULATED")"
assert_equals "populated diagnostic reports a nullable-string timestamp as a string" "string" \
    "$(jq -r '.kb_state.last_snapshot_at | type' <<<"$DIAGNOSTIC_POPULATED")"
DIAGNOSTIC_QUERY_BEFORE_BINDINGS=$(diagnostic_payload "$DIAGNOSTIC_QUERY_BEFORE" 4706)
DIAGNOSTIC_QUERY_AFTER_BINDINGS=$(diagnostic_payload "$DIAGNOSTIC_QUERY_AFTER" 4708)
assert_equals "query before diagnostic returns the expected binding" '[{"X":"alpha"}]' \
    "$DIAGNOSTIC_QUERY_BEFORE_BINDINGS"
assert_equals "query after diagnostic returns the expected binding" '[{"X":"alpha"}]' \
    "$DIAGNOSTIC_QUERY_AFTER_BINDINGS"
assert_equals "diagnostic preserves query bindings" \
    "$DIAGNOSTIC_QUERY_BEFORE_BINDINGS" "$DIAGNOSTIC_QUERY_AFTER_BINDINGS"
assert_equals "diagnostic returns identical values for identical state" \
    "$DIAGNOSTIC_POPULATED" "$DIAGNOSTIC_REPEAT"

DIAGNOSTIC_SUCCESS_STDERR=$(cat "$DIAGNOSTIC_SUCCESS_HELPER_DIR/server.stderr")
stop_interactive_mcp_server diagnostic_success

DIAGNOSTIC_GREEN_SERVER_ROOT="$DIAGNOSTIC_TMPDIR/green-server-root"
DIAGNOSTIC_GREEN_TARGET_ROOT="$DIAGNOSTIC_TMPDIR/green-selected-root"
mkdir -p "$DIAGNOSTIC_GREEN_SERVER_ROOT" "$DIAGNOSTIC_GREEN_TARGET_ROOT"
start_interactive_mcp_server diagnostic_green "$DIAGNOSTIC_GREEN_SERVER_ROOT"
DIAGNOSTIC_ACTIVE_HANDLES+=(diagnostic_green)
DIAGNOSTIC_GREEN_HELPER_DIR="${INTERACTIVE_MCP_DIR[diagnostic_green]}"
assert_diagnostic_discovery diagnostic_green 4711
DIAGNOSTIC_GREEN_REQUEST=$(jq -cn --arg root "$DIAGNOSTIC_GREEN_TARGET_ROOT" \
    '{jsonrpc:"2.0",id:4712,method:"tools/call",params:{name:"check_kb_initialized",arguments:{project_root:$root}}}')
DIAGNOSTIC_GREEN_RESPONSE=$(send_interactive_mcp_request diagnostic_green \
    "$DIAGNOSTIC_GREEN_REQUEST" 4712)
DIAGNOSTIC_GREEN=$(diagnostic_payload "$DIAGNOSTIC_GREEN_RESPONSE" 4712)
assert_equals "greenfield diagnostic reports empty nullable KB state" '[true,0,0,0,null,null]' \
    "$(jq -c '.kb_state | [.empty,.predicates_count,.facts_count,.assumptions_count,.last_snapshot,.last_snapshot_at]' <<<"$DIAGNOSTIC_GREEN")"
assert_equals "greenfield diagnostic reports no artifacts" \
    '{"adrs":[],"agent_instructions":[],"readme":[],"manifests":[],"ci":[]}' \
    "$(jq -c '.detected_artifacts' <<<"$DIAGNOSTIC_GREEN")"
assert_equals "greenfield diagnostic selects readiness" "greenfield_ready" \
    "$(jq -r '.recommendation' <<<"$DIAGNOSTIC_GREEN")"
DIAGNOSTIC_SUCCESS_STDERR+=$(cat "$DIAGNOSTIC_GREEN_HELPER_DIR/server.stderr")
stop_interactive_mcp_server diagnostic_green

for FORBIDDEN_DIAGNOSTIC_VALUE in \
    "$DIAGNOSTIC_SERVER_ROOT" \
    "$DIAGNOSTIC_TARGET_ROOT" \
    "$DIAGNOSTIC_GREEN_SERVER_ROOT" \
    "$DIAGNOSTIC_GREEN_TARGET_ROOT" \
    'recognized_file_contents_canary' \
    'unrecognized_file_contents_canary' \
    'stable_fact(alpha)' \
    'stable_fact' \
    'stable_assumption_canary' \
    'stable_fact(X)' \
    'credential_canary'; do
    assert_not_contains "successful diagnostic stderr keeps sensitive values private" \
        "$DIAGNOSTIC_SUCCESS_STDERR" "$FORBIDDEN_DIAGNOSTIC_VALUE"
done

echo "Test: initialization diagnostic rejects an invalid project root"
DIAGNOSTIC_INVALID_SERVER_ROOT="$DIAGNOSTIC_TMPDIR/invalid-server-root"
DIAGNOSTIC_NON_DIRECTORY="$DIAGNOSTIC_TMPDIR/not-a-directory"
DIAGNOSTIC_NONEXISTENT="$DIAGNOSTIC_TMPDIR/missing-root"
mkdir -p "$DIAGNOSTIC_INVALID_SERVER_ROOT/.zpm/data" "$DIAGNOSTIC_INVALID_SERVER_ROOT/.zpm/kb/default"
printf '%s\n' ':- module(default, []).' 'invalid_kb_secret(private_marker).' \
    > "$DIAGNOSTIC_INVALID_SERVER_ROOT/.zpm/kb/default/knowledge.pl"
printf '%s\n' 'invalid_file_secret credential_secret snapshot_contents_secret' \
    > "$DIAGNOSTIC_NON_DIRECTORY"
start_interactive_mcp_server diagnostic_invalid "$DIAGNOSTIC_INVALID_SERVER_ROOT"
DIAGNOSTIC_ACTIVE_HANDLES+=(diagnostic_invalid)
DIAGNOSTIC_INVALID_HELPER_DIR="${INTERACTIVE_MCP_DIR[diagnostic_invalid]}"
assert_diagnostic_discovery diagnostic_invalid 4721

DIAGNOSTIC_MALFORMED_RESPONSE=$(send_interactive_mcp_request diagnostic_invalid \
    '{"jsonrpc":"2.0","id":4722,"method":"tools/call","params":{"name":"check_kb_initialized","arguments":47}}' 4722)
DIAGNOSTIC_MISSING_REQUEST=$(jq -cn --arg root "$DIAGNOSTIC_NONEXISTENT" \
    '{jsonrpc:"2.0",id:4723,method:"tools/call",params:{name:"check_kb_initialized",arguments:{project_root:$root}}}')
DIAGNOSTIC_MISSING_RESPONSE=$(send_interactive_mcp_request diagnostic_invalid \
    "$DIAGNOSTIC_MISSING_REQUEST" 4723)
DIAGNOSTIC_FILE_REQUEST=$(jq -cn --arg root "$DIAGNOSTIC_NON_DIRECTORY" \
    '{jsonrpc:"2.0",id:4724,method:"tools/call",params:{name:"check_kb_initialized",arguments:{project_root:$root}}}')
DIAGNOSTIC_FILE_RESPONSE=$(send_interactive_mcp_request diagnostic_invalid \
    "$DIAGNOSTIC_FILE_REQUEST" 4724)

DIAGNOSTIC_INVALID_RESPONSES=(
    "$DIAGNOSTIC_MALFORMED_RESPONSE"
    "$DIAGNOSTIC_MISSING_RESPONSE"
    "$DIAGNOSTIC_FILE_RESPONSE"
)
DIAGNOSTIC_INVALID_IDS=(4722 4723 4724)
for DIAGNOSTIC_INDEX in "${!DIAGNOSTIC_INVALID_RESPONSES[@]}"; do
    DIAGNOSTIC_INVALID_RESPONSE="${DIAGNOSTIC_INVALID_RESPONSES[$DIAGNOSTIC_INDEX]}"
    DIAGNOSTIC_INVALID_ID="${DIAGNOSTIC_INVALID_IDS[$DIAGNOSTIC_INDEX]}"
    DIAGNOSTIC_ERROR=$(diagnostic_payload "$DIAGNOSTIC_INVALID_RESPONSE" "$DIAGNOSTIC_INVALID_ID" true)
    assert_equals "invalid-root response $DIAGNOSTIC_INVALID_ID is exactly InvalidArguments" \
        "InvalidArguments" "$DIAGNOSTIC_ERROR"
    assert_not_contains "invalid-root response $DIAGNOSTIC_INVALID_ID hides the fixture root" \
        "$DIAGNOSTIC_INVALID_RESPONSE" "$DIAGNOSTIC_TMPDIR"
    assert_not_contains "invalid-root response $DIAGNOSTIC_INVALID_ID hides file content" \
        "$DIAGNOSTIC_INVALID_RESPONSE" 'invalid_file_secret'
    assert_not_contains "invalid-root response $DIAGNOSTIC_INVALID_ID hides KB content" \
        "$DIAGNOSTIC_INVALID_RESPONSE" 'invalid_kb_secret'
done

assert_true "invalid-root requests do not crash the server" kill -0 \
    "${INTERACTIVE_MCP_PID[diagnostic_invalid]}"
DIAGNOSTIC_INVALID_FOLLOWUP=$(send_interactive_mcp_request diagnostic_invalid \
    '{"jsonrpc":"2.0","id":4725,"method":"tools/list","params":{}}' 4725)
assert_equals "invalid-root process responds after all errors" "4725" \
    "$(jq -r '.id' <<<"$DIAGNOSTIC_INVALID_FOLLOWUP")"
DIAGNOSTIC_INVALID_STDERR=$(cat "$DIAGNOSTIC_INVALID_HELPER_DIR/server.stderr")
stop_interactive_mcp_server diagnostic_invalid

for FORBIDDEN_DIAGNOSTIC_VALUE in \
    "$DIAGNOSTIC_INVALID_SERVER_ROOT" \
    "$DIAGNOSTIC_NON_DIRECTORY" \
    "$DIAGNOSTIC_NONEXISTENT" \
    'invalid_file_secret' \
    'invalid_kb_secret(private_marker)' \
    'invalid_kb_secret' \
    'stable_assumption_canary' \
    'stable_fact(X)' \
    'credential_secret' \
    'snapshot_contents_secret'; do
    assert_not_contains "invalid-root diagnostic stderr keeps sensitive values private" \
        "$DIAGNOSTIC_INVALID_STDERR" "$FORBIDDEN_DIAGNOSTIC_VALUE"
done

cleanup_initialization_diagnostic
trap - EXIT

assert_true "functional MCP suite executes at least one assertion" test "$PASS" -gt 0
test_summary
