#!/usr/bin/env bash

# Feature: zig-cli reclaim refactor (refactor/reclaim-zig-cli)
# End-to-end CLI tests covering help, version, error paths, and tool dispatch.
. "$(dirname "$0")/test_helpers.sh"

BINARY="$(cd "$(dirname "${1:-zig-out/bin/zpm}")" && pwd)/$(basename "${1:-zig-out/bin/zpm}")"
TIMEOUT=5

assert_scenario_discovered "$0" "zpm version writes the canonical version to stdout"
assert_scenario_discovered "$0" "zpm version help describes the command"
assert_scenario_discovered "$0" "init publishes complete MCP guidance without changing existing knowledge"

# Track every temp dir so a Ctrl-C or set -e abort doesn't leak them.
TEMP_DIRS=()
cleanup_temp_dirs() {
    for d in "${TEMP_DIRS[@]}"; do
        rm -rf "$d"
    done
}
trap cleanup_temp_dirs EXIT

# Each tool subcommand needs a .zpm/ in $PWD or it bootstrap-fails. Use a
# fresh temp dir as PWD per tool invocation. We use pushd/popd (not a subshell)
# so $CLI_EXIT and $CLI_OUTPUT set by capture_cli propagate back to
# the parent shell where assertions run.
make_zpm_dir() {
    local d
    d=$(mktemp -d)
    mkdir -p "$d/.zpm/data" "$d/.zpm/kb"
    TEMP_DIRS+=("$d")
    echo "$d"
}

# Run capture_cli inside a fresh .zpm/-bootstrapped dir.
# Uses pushd/popd so CLI_EXIT and CLI_OUTPUT remain visible to the caller.
# Cleanup is handled by the EXIT trap on TEMP_DIRS.
capture_cli_in_zpm_dir() {
    local dir
    dir=$(make_zpm_dir)
    pushd "$dir" >/dev/null
    capture_cli "$@"
    popd >/dev/null
}

instruction_file_metadata() {
    if stat -c '%d:%i:%a' "$1" >/dev/null 2>&1; then
        stat -c '%d:%i:%a' "$1"
    else
        stat -f '%d:%i:%Lp' "$1"
    fi
}

files_differ() {
    ! cmp -s "$1" "$2"
}

seed_initialized_project() {
    local dir="$1"
    mkdir -p "$dir/.zpm/data" "$dir/.zpm/kb/default"
    printf '%s\n' ':- module(default, []).' 'guidance_knowledge_sentinel(preserved).' \
        >"$dir/.zpm/kb/default/knowledge.pl"
}

run_guidance_init() {
    local dir="$1" label="$2"
    pushd "$dir" >/dev/null
    capture_cli init
    popd >/dev/null
    assert_exit_code "$label exits 0" "$CLI_EXIT" 0
    GUIDANCE_OUTPUTS+="$CLI_OUTPUT"
}

extract_guidance_block() {
    awk '
        /^<!-- zpm:mcp:start -->$/ { inside = 1 }
        inside { print }
        /^<!-- zpm:mcp:end -->$/ { exit }
    ' "$1" >"$2"
}

assert_guidance_matches_tools_list() {
    local instruction_path="$1" label="$2" work_dir="$3"
    local block_path="$work_dir/guidance-block" names_path="$work_dir/guidance-names"
    local expected_count actual_count

    extract_guidance_block "$instruction_path" "$block_path"
    sed -n 's/^| .* | \([a-z0-9_][a-z0-9_]*\) |$/\1/p' "$block_path" | sort >"$names_path"
    expected_count=$(wc -l <"$GUIDANCE_TOOL_NAMES" | tr -d '[:space:]')
    actual_count=$(wc -l <"$names_path" | tr -d '[:space:]')

    assert_equals "$label has one start marker" "1" "$(grep -cF '<!-- zpm:mcp:start -->' "$instruction_path")"
    assert_equals "$label has one end marker" "1" "$(grep -cF '<!-- zpm:mcp:end -->' "$instruction_path")"
    assert_equals "$label has the usage heading" "## ZPM MCP Usage" "$(sed -n '2p' "$block_path")"
    assert_equals "$label separates the heading" "" "$(sed -n '3p' "$block_path")"
    assert_equals "$label explains when to use ZPM" \
        "Use ZPM's Prolog-backed memory to retain project knowledge, query relationships, and reason about dependencies." \
        "$(sed -n '4p' "$block_path")"
    assert_equals "$label separates the table" "" "$(sed -n '5p' "$block_path")"
    assert_equals "$label has the exact table header" "| Intent | ZPM MCP |" "$(sed -n '6p' "$block_path")"
    assert_equals "$label has the exact table separator" "| --- | --- |" "$(sed -n '7p' "$block_path")"
    assert_equals "$label row count matches tools/list" "$expected_count" "$actual_count"
    assert_true "$label names equal the live tools/list set" cmp -s "$GUIDANCE_TOOL_NAMES" "$names_path"
    assert_equals "$label contains no extra block lines" "$((expected_count + 8))" "$(wc -l <"$block_path" | tr -d '[:space:]')"
    assert_true "$label has no client prefix" sh -c '! grep -qF "mcp__" "$1"' _ "$block_path"
    assert_true "$label has no call example" sh -c '! grep -qF "tools/call" "$1"' _ "$block_path"
    assert_true "$label has no JSON or schema content" sh -c '! grep -Eq "inputSchema|[{}]" "$1"' _ "$block_path"

    uniq -d "$names_path" >"$work_dir/duplicate-guidance-names"
    assert_true "$label has no obsolete or duplicate row" test ! -s "$work_dir/duplicate-guidance-names"
}

# --- Help and version ---

echo "Test: zpm with no args prints help (zig-cli exits 1)"
capture_cli
assert_exit_code "exit 1" "$CLI_EXIT" 1
assert_contains "shows COMMANDS section" "$CLI_OUTPUT" "COMMANDS"

echo "Test: zpm --help prints help"
capture_cli --help
assert_exit_code "exit 0" "$CLI_EXIT" 0
assert_contains "shows COMMANDS section" "$CLI_OUTPUT" "COMMANDS"
assert_true "command list includes version" grep -Eq '^[[:space:]]+version[[:space:]]' <<<"$CLI_OUTPUT"

echo "Test: zpm version writes the canonical version to stdout"
VERSION_DIR=$(mktemp -d)
TEMP_DIRS+=("$VERSION_DIR")
VERSION_STDOUT="$VERSION_DIR/stdout"
VERSION_STDERR="$VERSION_DIR/stderr"
VERSION_EXPECTED="$VERSION_DIR/expected"
printf 'zpm %s\n' "$ZPM_VERSION" >"$VERSION_EXPECTED"
pushd "$VERSION_DIR" >/dev/null
capture_cli_streams "$VERSION_STDOUT" "$VERSION_STDERR" version
popd >/dev/null
assert_exit_code "version exits 0" "$CLI_EXIT" 0
assert_true "version stdout is the exact canonical line" cmp -s "$VERSION_EXPECTED" "$VERSION_STDOUT"
assert_true "version stderr is empty" test ! -s "$VERSION_STDERR"

echo "Test: zpm version help describes the command"
pushd "$VERSION_DIR" >/dev/null
capture_cli_streams "$VERSION_STDOUT" "$VERSION_STDERR" version --help
popd >/dev/null
assert_exit_code "version help exits 0" "$CLI_EXIT" 0
assert_true "version help shows usage" grep -qF "USAGE:" "$VERSION_STDOUT"
assert_true "version help shows the command" grep -Eq '^[[:space:]]+zpm version([[:space:]]|$)' "$VERSION_STDOUT"
assert_true "version help shows the description" grep -qF "Print zpm version and exit" "$VERSION_STDOUT"
assert_true "version help stderr is empty" test ! -s "$VERSION_STDERR"

echo "Test: init publishes complete MCP guidance without changing existing knowledge"
GUIDANCE_OUTPUTS=""
GUIDANCE_ROOT=$(mktemp -d)
TEMP_DIRS+=("$GUIDANCE_ROOT")
GUIDANCE_TOOL_NAMES="$GUIDANCE_ROOT/advertised-tool-names"
TOOLS_LIST_RESPONSE=$(send_mcp '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')
jq -er '.result.tools[].name' <<<"$TOOLS_LIST_RESPONSE" | sort >"$GUIDANCE_TOOL_NAMES"
assert_true "live tools/list advertises at least one tool" test -s "$GUIDANCE_TOOL_NAMES"

AGENTS_ONLY_DIR="$GUIDANCE_ROOT/agents-only"
seed_initialized_project "$AGENTS_ONLY_DIR"
printf '%s\n' 'agents-prefix-sentinel' >"$AGENTS_ONLY_DIR/prefix.expected"
printf '%s' $'\nagents-suffix-sentinel' >"$AGENTS_ONLY_DIR/suffix.expected"
{
    printf '%s\n' 'agents-prefix-sentinel'
    printf '%s\n' '<!-- zpm:mcp:start -->' '| Intent | ZPM MCP |' '| --- | --- |' '| obsolete intent | obsolete_tool |'
    printf '%s' '<!-- zpm:mcp:end -->'
    printf '%s' $'\nagents-suffix-sentinel'
} >"$AGENTS_ONLY_DIR/AGENTS.md"
cp "$AGENTS_ONLY_DIR/AGENTS.md" "$AGENTS_ONLY_DIR/agents.before"
cp "$AGENTS_ONLY_DIR/.zpm/kb/default/knowledge.pl" "$AGENTS_ONLY_DIR/knowledge.before"
run_guidance_init "$AGENTS_ONLY_DIR" "AGENTS-only already-initialized workflow"
assert_contains "AGENTS-only workflow reports already initialized" "$CLI_OUTPUT" "already initialized"
assert_true "AGENTS-only selected file is refreshed" files_differ "$AGENTS_ONLY_DIR/agents.before" "$AGENTS_ONLY_DIR/AGENTS.md"
assert_true "AGENTS-only does not create CLAUDE.md" test ! -e "$AGENTS_ONLY_DIR/CLAUDE.md"
assert_true "AGENTS-only preserves exact prefix bytes" sh -c 'head -c "$(wc -c <"$2")" "$1" | cmp -s - "$2"' _ "$AGENTS_ONLY_DIR/AGENTS.md" "$AGENTS_ONLY_DIR/prefix.expected"
assert_true "AGENTS-only preserves exact suffix bytes" sh -c 'tail -c "$(wc -c <"$2")" "$1" | cmp -s - "$2"' _ "$AGENTS_ONLY_DIR/AGENTS.md" "$AGENTS_ONLY_DIR/suffix.expected"
assert_true "changed init preserves knowledge bytes" cmp -s "$AGENTS_ONLY_DIR/knowledge.before" "$AGENTS_ONLY_DIR/.zpm/kb/default/knowledge.pl"
assert_guidance_matches_tools_list "$AGENTS_ONLY_DIR/AGENTS.md" "AGENTS-only guidance" "$AGENTS_ONLY_DIR"

cp "$AGENTS_ONLY_DIR/AGENTS.md" "$AGENTS_ONLY_DIR/agents.current"
cp "$AGENTS_ONLY_DIR/.zpm/kb/default/knowledge.pl" "$AGENTS_ONLY_DIR/knowledge.current"
AGENTS_METADATA_BEFORE=$(instruction_file_metadata "$AGENTS_ONLY_DIR/AGENTS.md")
run_guidance_init "$AGENTS_ONLY_DIR" "current-guidance rerun"
AGENTS_METADATA_AFTER=$(instruction_file_metadata "$AGENTS_ONLY_DIR/AGENTS.md")
assert_true "current-guidance rerun preserves exact instruction bytes" cmp -s "$AGENTS_ONLY_DIR/agents.current" "$AGENTS_ONLY_DIR/AGENTS.md"
assert_equals "current-guidance rerun preserves device inode and permissions" "$AGENTS_METADATA_BEFORE" "$AGENTS_METADATA_AFTER"
assert_true "current-guidance rerun preserves knowledge bytes" cmp -s "$AGENTS_ONLY_DIR/knowledge.current" "$AGENTS_ONLY_DIR/.zpm/kb/default/knowledge.pl"
assert_equals "current-guidance rerun keeps one block" "1" "$(grep -cF '<!-- zpm:mcp:start -->' "$AGENTS_ONLY_DIR/AGENTS.md")"

CLAUDE_ONLY_DIR="$GUIDANCE_ROOT/claude-only"
seed_initialized_project "$CLAUDE_ONLY_DIR"
printf '%s' 'claude-only instructions' >"$CLAUDE_ONLY_DIR/CLAUDE.md"
cp "$CLAUDE_ONLY_DIR/CLAUDE.md" "$CLAUDE_ONLY_DIR/claude.before"
run_guidance_init "$CLAUDE_ONLY_DIR" "CLAUDE-only already-initialized workflow"
assert_true "CLAUDE-only selected file is refreshed" files_differ "$CLAUDE_ONLY_DIR/claude.before" "$CLAUDE_ONLY_DIR/CLAUDE.md"
assert_true "CLAUDE-only does not create AGENTS.md" test ! -e "$CLAUDE_ONLY_DIR/AGENTS.md"
assert_guidance_matches_tools_list "$CLAUDE_ONLY_DIR/CLAUDE.md" "CLAUDE-only guidance" "$CLAUDE_ONLY_DIR"

BOTH_DIR="$GUIDANCE_ROOT/both"
seed_initialized_project "$BOTH_DIR"
printf '%s' 'both-agents instructions' >"$BOTH_DIR/AGENTS.md"
printf '%s' 'both-claude instructions' >"$BOTH_DIR/CLAUDE.md"
cp "$BOTH_DIR/AGENTS.md" "$BOTH_DIR/agents.before"
cp "$BOTH_DIR/CLAUDE.md" "$BOTH_DIR/claude.before"
run_guidance_init "$BOTH_DIR" "both-files already-initialized workflow"
assert_true "both-files refreshes AGENTS.md" files_differ "$BOTH_DIR/agents.before" "$BOTH_DIR/AGENTS.md"
assert_true "both-files preserves CLAUDE.md byte-for-byte" cmp -s "$BOTH_DIR/claude.before" "$BOTH_DIR/CLAUDE.md"
assert_guidance_matches_tools_list "$BOTH_DIR/AGENTS.md" "both-files guidance" "$BOTH_DIR"

NEITHER_DIR="$GUIDANCE_ROOT/neither"
mkdir -p "$NEITHER_DIR"
run_guidance_init "$NEITHER_DIR" "neither-file fresh workflow"
assert_contains "neither-file workflow reports fresh initialization" "$CLI_OUTPUT" "Initialized .zpm/ project directory"
assert_true "neither-file workflow creates AGENTS.md" test -f "$NEITHER_DIR/AGENTS.md"
assert_true "neither-file workflow does not create CLAUDE.md" test ! -e "$NEITHER_DIR/CLAUDE.md"
assert_guidance_matches_tools_list "$NEITHER_DIR/AGENTS.md" "neither-file guidance" "$NEITHER_DIR"

assert_not_contains "CLI output excludes instruction prefix bytes" "$GUIDANCE_OUTPUTS" "agents-prefix-sentinel"
assert_not_contains "CLI output excludes instruction suffix bytes" "$GUIDANCE_OUTPUTS" "agents-suffix-sentinel"
assert_not_contains "CLI output excludes knowledge bytes" "$GUIDANCE_OUTPUTS" "guidance_knowledge_sentinel"

# --- Subcommand error paths (zig-cli driven; stderr is silently dropped by a
#     known zig-cli flush bug, so we only assert exit codes here, not text). ---

echo "Test: unknown subcommand"
capture_cli_streams /dev/null /dev/null bogus
assert_exit_code "exit 1" "$CLI_EXIT" 1

echo "Test: tool with missing required arg"
capture_cli_in_zpm_dir remember-fact
assert_exit_code "exit 1" "$CLI_EXIT" 1

echo "Test: tool with unknown flag"
capture_cli_in_zpm_dir remember-fact --fact 'foo(bar)' --bogus baz
assert_exit_code "exit 1" "$CLI_EXIT" 1

echo "Test: tool with invalid integer value"
capture_cli_in_zpm_dir explain-why --fact 'parent(tom, bob)' --max-depth abc
assert_exit_code "exit 1" "$CLI_EXIT" 1

# --- Upgrade flag parsing ---

echo "Test: upgrade --channel nightly is rejected (enum parser)"
capture_cli upgrade --channel nightly --dry-run
assert_exit_code "exit 1" "$CLI_EXIT" 1

# --- Tool happy path with positional + flag ---

echo "Test: define-rule with positional head + --body"
capture_cli_in_zpm_dir define-rule 'grandparent(X,Z)' --body 'parent(X,Y), parent(Y,Z)'
assert_exit_code "exit 0" "$CLI_EXIT" 0

echo "Test: assume-fact with positional fact + --assumption"
capture_cli_in_zpm_dir assume-fact 'hyp_test' --assumption a
assert_exit_code "exit 0" "$CLI_EXIT" 0

echo "Test: --format json on list-assumptions"
capture_cli_in_zpm_dir list-assumptions --format json
assert_exit_code "exit 0" "$CLI_EXIT" 0
# JSON output should start with { or [
case "$CLI_OUTPUT" in
    \{*|\[*) green "  PASS: JSON output begins with { or ["; PASS=$((PASS+1)) ;;
    *) red "  FAIL: JSON output does not begin with { or [: '$CLI_OUTPUT'"; FAIL=$((FAIL+1)) ;;
esac

# --- Memory management CLI tests ---

echo "Test: zpm memory create --name creates a named memory module (F021/US1)"
MEM_LIFECYCLE_DIR=$(make_zpm_dir)
pushd "$MEM_LIFECYCLE_DIR" >/dev/null
capture_cli memory create --name feature_auth
popd >/dev/null
assert_exit_code "zpm memory create exits 0" "$CLI_EXIT" 0

echo "Test: zpm memory list shows created memory (F021/US1)"
pushd "$MEM_LIFECYCLE_DIR" >/dev/null
capture_cli memory list
popd >/dev/null
assert_exit_code "zpm memory list exits 0" "$CLI_EXIT" 0
assert_contains "zpm memory list contains feature_auth" "$CLI_OUTPUT" "feature_auth"

echo "Test: zpm memory mount --name mounts a named memory module (F021/US1)"
pushd "$MEM_LIFECYCLE_DIR" >/dev/null
capture_cli memory mount --name feature_auth
popd >/dev/null
assert_exit_code "zpm memory mount exits 0" "$CLI_EXIT" 0

echo "Test: zpm remember-fact --memory targets named segment (F021/US2)"
pushd "$MEM_LIFECYCLE_DIR" >/dev/null
capture_cli remember-fact --fact 'task_done(login)' --memory feature_auth
popd >/dev/null
assert_exit_code "zpm remember-fact --memory exits 0" "$CLI_EXIT" 0

echo "Test: zpm query-logic --memory queries named segment (F021/US2)"
pushd "$MEM_LIFECYCLE_DIR" >/dev/null
capture_cli query-logic --goal 'task_done(X)' --memory feature_auth
popd >/dev/null
assert_exit_code "zpm query-logic --memory exits 0" "$CLI_EXIT" 0
assert_contains "zpm query-logic --memory returns binding" "$CLI_OUTPUT" "login"

echo "Test: zpm memory unmount --name unmounts a named memory module (F021/US1)"
pushd "$MEM_LIFECYCLE_DIR" >/dev/null
capture_cli memory unmount --name feature_auth
popd >/dev/null
assert_exit_code "zpm memory unmount exits 0" "$CLI_EXIT" 0

# --- Persistent mount manifest (.zpm/mounts.json) ---

echo "Test: mount mode survives CLI restart (F022/US1)"
F022_MODE_DIR=$(make_zpm_dir)
pushd "$F022_MODE_DIR" >/dev/null
"$BINARY" memory create --name ref_kb >/dev/null 2>&1 || true
"$BINARY" memory unmount --name ref_kb >/dev/null 2>&1 || true
"$BINARY" memory mount --name ref_kb --mode ro >/dev/null 2>&1 || true
capture_cli memory list
popd >/dev/null
assert_exit_code "memory list exits 0 after restart" "$CLI_EXIT" 0
assert_contains "ref_kb appears in memory list after restart" "$CLI_OUTPUT" "ref_kb"
assert_contains "ref_kb mode=ro preserved after restart" "$CLI_OUTPUT" "mode=ro"
MANIFEST_MODE=$(jq -r --arg n ref_kb '.mounts[] | select(.name == $n) | .mode' "$F022_MODE_DIR/.zpm/mounts.json")
assert_equals "manifest persists ro mode for ref_kb" "ro" "$MANIFEST_MODE"

echo "Test: unmount survives CLI restart, disk directory preserved (F022/US1, SC-002)"
F022_UNMOUNT_DIR=$(make_zpm_dir)
pushd "$F022_UNMOUNT_DIR" >/dev/null
"$BINARY" memory create --name temp_work >/dev/null 2>&1 || true
"$BINARY" memory unmount --name temp_work >/dev/null 2>&1 || true
capture_cli memory list
popd >/dev/null
assert_exit_code "memory list exits 0" "$CLI_EXIT" 0
assert_not_contains "temp_work absent from memory list after restart" "$CLI_OUTPUT" "temp_work"
assert_true "temp_work kb directory preserved on disk" test -d "$F022_UNMOUNT_DIR/.zpm/kb/temp_work"
MANIFEST_ENTRY=$(jq -r --arg n temp_work '.mounts[] | select(.name == $n) | .name' "$F022_UNMOUNT_DIR/.zpm/mounts.json")
assert_equals "manifest excludes unmounted temp_work" "" "$MANIFEST_ENTRY"

echo "Test: global-scope memory writes absolute manifest entry reachable from another cwd (F022/US2, SC-003)"
F022_GLOBAL_DIR=$(make_zpm_dir)
F022_XDG=$(mktemp -d)
TEMP_DIRS+=("$F022_XDG")
export XDG_DATA_HOME="$F022_XDG"
pushd "$F022_GLOBAL_DIR" >/dev/null
"$BINARY" memory create --name shared_xx --scope global >/dev/null 2>&1 || true
popd >/dev/null
GLOBAL_SCOPE=$(jq -r --arg n shared_xx '.mounts[] | select(.name == $n) | .scope' "$F022_GLOBAL_DIR/.zpm/mounts.json")
assert_equals "manifest entry scope is global" "global" "$GLOBAL_SCOPE"
GLOBAL_PATH=$(jq -r --arg n shared_xx '.mounts[] | select(.name == $n) | .path' "$F022_GLOBAL_DIR/.zpm/mounts.json")
case "$GLOBAL_PATH" in
    /*) green "  PASS: manifest entry path is absolute"; PASS=$((PASS+1)) ;;
    *)  red "  FAIL: manifest path is not absolute: '$GLOBAL_PATH'"; FAIL=$((FAIL+1)) ;;
esac
assert_contains "absolute path lives under XDG_DATA_HOME" "$GLOBAL_PATH" "$F022_XDG"
assert_true "global memory directory exists at absolute path" test -d "$GLOBAL_PATH"
F022_GLOBAL_DIR_B=$(make_zpm_dir)
SHARED_ENTRY_JSON=$(jq -c --arg n shared_xx '.mounts[] | select(.name == $n)' "$F022_GLOBAL_DIR/.zpm/mounts.json")
cat > "$F022_GLOBAL_DIR_B/.zpm/mounts.json" <<JSON
{"version": 1, "mounts": [{"name":"default","path":".zpm/kb/default","scope":"project","mode":"rw"}, $SHARED_ENTRY_JSON]}
JSON
pushd "$F022_GLOBAL_DIR_B" >/dev/null
capture_cli memory list
popd >/dev/null
assert_exit_code "memory list in second cwd exits 0" "$CLI_EXIT" 0
assert_contains "shared_xx is mounted from absolute path in second cwd" "$CLI_OUTPUT" "shared_xx"
unset XDG_DATA_HOME

echo "Test: first boot with no mounts.json generates one from kb/ scan (F022/US3, SC-004)"
F022_MIGRATE_DIR=$(make_zpm_dir)
mkdir -p "$F022_MIGRATE_DIR/.zpm/kb/feature_alpha" "$F022_MIGRATE_DIR/.zpm/kb/feature_beta"
assert_true "no mounts.json pre-boot" test ! -e "$F022_MIGRATE_DIR/.zpm/mounts.json"
pushd "$F022_MIGRATE_DIR" >/dev/null
capture_cli memory list
popd >/dev/null
assert_exit_code "memory list exits 0 on first boot" "$CLI_EXIT" 0
assert_true "mounts.json was created by migration" test -f "$F022_MIGRATE_DIR/.zpm/mounts.json"
for NAME in default feature_alpha feature_beta; do
    FOUND=$(jq -r --arg n "$NAME" '.mounts[] | select(.name == $n) | .name' "$F022_MIGRATE_DIR/.zpm/mounts.json")
    assert_equals "migrated manifest includes $NAME" "$NAME" "$FOUND"
done

# --- get-kb-overview CLI subcommand

echo "Test: zpm get-kb-overview CLI subcommand responds with valid JSON over STDIO"
capture_cli_in_zpm_dir get-kb-overview
assert_exit_code "exit 0" "$CLI_EXIT" 0
case "$CLI_OUTPUT" in
    \{*) green "  PASS: get-kb-overview output begins with {"; PASS=$((PASS+1)) ;;
    *) red "  FAIL: get-kb-overview output does not begin with {: '$CLI_OUTPUT'"; FAIL=$((FAIL+1)) ;;
esac
assert_contains "JSON contains predicates field" "$CLI_OUTPUT" '"predicates"'
assert_contains "JSON contains assumptions field" "$CLI_OUTPUT" '"assumptions"'
assert_contains "JSON contains truncated field" "$CLI_OUTPUT" '"truncated"'
assert_contains "JSON contains mounts field" "$CLI_OUTPUT" '"mounts"'

# --- Public memory-selection contract ---
echo "Test: CLI help exposes memory selection for every affected memory-aware command"
MEMORY_AWARE_COMMANDS=(
    query-logic
    explain-why
    trace-dependency
    verify-consistency
    get-belief-status
    get-justification
    save-snapshot
    restore-snapshot
    list-assumptions
    get-knowledge-schema
    list-snapshots
)
for COMMAND in "${MEMORY_AWARE_COMMANDS[@]}"; do
    capture_cli "$COMMAND" --help
    assert_true "$COMMAND help: advertises --memory" grep -qF -- "--memory" <<<"$CLI_OUTPUT"
done

echo "Test: CLI knowledge-schema selection persists across invocations and preserves default isolation"
CONTRACT_DIR=$(make_zpm_dir)
TEMP_DIRS+=("$CONTRACT_DIR")
assert_equals "isolated project cleanup: directory is registered" "$CONTRACT_DIR" "${TEMP_DIRS[-1]:-}"
pushd "$CONTRACT_DIR" >/dev/null
capture_cli memory create --name contract_memory
assert_exit_code "memory create named-schema scenario: exits 0" "$CLI_EXIT" 0
capture_cli memory mount --name contract_memory
assert_exit_code "memory mount named-schema scenario: exits 0" "$CLI_EXIT" 0
capture_cli remember-fact --fact 'contract_only(mcp_cli_agreement)' --memory contract_memory
assert_exit_code "remember-fact named-schema scenario: persists predicate" "$CLI_EXIT" 0
capture_cli get-knowledge-schema --memory contract_memory
NAMED_SCHEMA_OUTPUT="$CLI_OUTPUT"
NAMED_SCHEMA_EXIT="$CLI_EXIT"
capture_cli get-knowledge-schema
DEFAULT_SCHEMA_OUTPUT="$CLI_OUTPUT"
DEFAULT_SCHEMA_EXIT="$CLI_EXIT"
popd >/dev/null

assert_exit_code "get-knowledge-schema named-memory scenario: exits 0" "$NAMED_SCHEMA_EXIT" 0
assert_contains "get-knowledge-schema named-memory scenario: exposes persisted predicate" "$NAMED_SCHEMA_OUTPUT" "contract_only"
assert_exit_code "get-knowledge-schema default-memory isolation: exits 0" "$DEFAULT_SCHEMA_EXIT" 0
assert_not_contains "get-knowledge-schema default-memory isolation: excludes named predicate" "$DEFAULT_SCHEMA_OUTPUT" "contract_only"

echo "Test: CLI explicit unmounted memory exits with an error"
pushd "$CONTRACT_DIR" >/dev/null
capture_cli memory list
assert_not_contains "query-logic unmounted-memory scenario: unmounted_contract is not mounted" "$CLI_OUTPUT" "unmounted_contract"
capture_cli query-logic --goal 'true' --memory unmounted_contract
popd >/dev/null
assert_exit_code "query-logic unmounted-memory scenario: exits 1" "$CLI_EXIT" 1
assert_equals "query-logic unmounted-memory scenario: reports exact memory error" "ERROR: Memory not mounted: unmounted_contract" "$CLI_OUTPUT"

echo "Test: zpm get-kb-overview --sample-size 0 returns predicates with empty samples arrays and truncated: false"
KBO_SAMPLE_DIR=$(make_zpm_dir)
pushd "$KBO_SAMPLE_DIR" >/dev/null
capture_cli remember-fact --fact 'kbo_test_pred(a,b)'
capture_cli remember-fact --fact 'kbo_test_pred(c,d)'
capture_cli get-kb-overview --sample-size 0
popd >/dev/null
assert_exit_code "get-kb-overview --sample-size 0 exits 0" "$CLI_EXIT" 0
assert_contains "predicates include kbo_test_pred" "$CLI_OUTPUT" "kbo_test_pred"
assert_contains "samples arrays are empty" "$CLI_OUTPUT" '"samples":[]'
assert_contains "truncated is false" "$CLI_OUTPUT" '"truncated":false'

assert_true "functional CLI suite executes at least one assertion" test "$PASS" -gt 0
test_summary
