#!/usr/bin/env bash
# Shared test harness for ZPM bash test suites.
# Source this file at the top of each test script:
#   . "$(dirname "$0")/test_helpers.sh"

set -euo pipefail

PASS=0
FAIL=0

# Read the canonical project version from build.zig.zon so tests track the
# single source of truth instead of hardcoding a literal.
ZPM_VERSION="$(awk -F '"' '/^[[:space:]]*\.version = /{print $2; exit}' "$(dirname "$0")/../build.zig.zon")"

red()   { printf '\033[31m%s\033[0m\n' "$1"; }
green() { printf '\033[32m%s\033[0m\n' "$1"; }

assert_true() {
    local label="$1"; shift
    if "$@" 2>/dev/null; then
        green "  PASS: $label"
        PASS=$((PASS + 1))
    else
        red "  FAIL: $label"
        FAIL=$((FAIL + 1))
    fi
}

assert_equals() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        green "  PASS: $label"
        PASS=$((PASS + 1))
    else
        red "  FAIL: $label — expected: '$expected', got: '$actual'"
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local label="$1" haystack="$2" needle="$3"
    if echo "$haystack" | grep -qF "$needle"; then
        green "  PASS: $label"
        PASS=$((PASS + 1))
    else
        red "  FAIL: $label — expected output to contain: '$needle'"
        FAIL=$((FAIL + 1))
    fi
}

assert_not_contains() {
    local label="$1" haystack="$2" needle="$3"
    if echo "$haystack" | grep -qF "$needle"; then
        red "  FAIL: $label — output contains forbidden string: $needle"
        FAIL=$((FAIL + 1))
    else
        green "  PASS: $label"
        PASS=$((PASS + 1))
    fi
}

assert_exit_code() {
    local label="$1" actual="$2" expected="$3"
    if [ "$actual" -eq "$expected" ]; then
        green "  PASS: $label"
        PASS=$((PASS + 1))
    else
        red "  FAIL: $label — expected exit code $expected, got $actual"
        FAIL=$((FAIL + 1))
    fi
}

DISCOVERED_SCENARIO_COUNT=0

assert_scenario_discovered() {
    local script_path="$1" label="$2" marker match_count
    marker=$(printf 'echo "Test: %s"' "$label")
    if ! match_count=$(grep -cFx -- "$marker" "$script_path"); then
        match_count=0
    fi
    assert_equals "scenario discovery: $label" "1" "$match_count"
    DISCOVERED_SCENARIO_COUNT=$((DISCOVERED_SCENARIO_COUNT + match_count))
}

test_summary() {
    echo ""
    TOTAL=$((PASS + FAIL))
    if [ "$FAIL" -eq 0 ]; then
        green "All $TOTAL assertions passed."
    else
        red "$FAIL of $TOTAL assertions failed."
        exit 1
    fi
}

# Transport helpers — require $BINARY and $TIMEOUT to be set by the sourcing script.

# Encode each request as one STDIO frame with the client's per-request metadata.
mcp_frames() {
    jq -c '.params._meta = ({
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientInfo": {"name":"zpm-tests","version":"1"},
        "io.modelcontextprotocol/clientCapabilities": {}
    } + (.params._meta // {}))' <<< "$1"
}

declare -A INTERACTIVE_MCP_PID=()
declare -A INTERACTIVE_MCP_DIR=()
declare -A INTERACTIVE_MCP_REQUEST_FD=()
declare -A INTERACTIVE_MCP_RESPONSE_FD=()

start_interactive_mcp_server() {
    local handle="$1" project_dir="$2" helper_dir request_fifo response_fifo request_fd response_fd pid

    if [[ -v "INTERACTIVE_MCP_PID[$handle]" ]]; then
        printf 'interactive MCP handle is already active: %s\n' "$handle" >&2
        return 1
    fi

    helper_dir=$(mktemp -d "${TMPDIR:-/tmp}/zpm-mcp-${handle}.XXXXXX")
    request_fifo="$helper_dir/request.fifo"
    response_fifo="$helper_dir/response.fifo"
    mkdir -p "$project_dir/.zpm/data" "$project_dir/.zpm/kb/default"
    if [ ! -e "$project_dir/.zpm/kb/default/knowledge.pl" ]; then
        printf ':- module(default, []).\n' > "$project_dir/.zpm/kb/default/knowledge.pl"
    fi
    mkfifo "$request_fifo" "$response_fifo"

    # Read/write opens keep both FIFOs available while the child opens its ends.
    exec {request_fd}<>"$request_fifo"
    exec {response_fd}<>"$response_fifo"
    (
        cd "$project_dir"
        exec "$BINARY" serve < "$request_fifo" > "$response_fifo" 2> "$helper_dir/server.stderr"
    ) &
    pid=$!

    INTERACTIVE_MCP_PID["$handle"]="$pid"
    INTERACTIVE_MCP_DIR["$handle"]="$helper_dir"
    INTERACTIVE_MCP_REQUEST_FD["$handle"]="$request_fd"
    INTERACTIVE_MCP_RESPONSE_FD["$handle"]="$response_fd"
}

send_interactive_mcp_request() {
    local handle="$1" request_json="$2" expected_id="$3"
    local request_fd response_fd pid helper_dir response_id_path request_id frame response response_id deadline

    if [[ ! -v "INTERACTIVE_MCP_PID[$handle]" ]]; then
        printf 'interactive MCP handle is not active: %s\n' "$handle" >&2
        return 1
    fi
    if ! [[ "$expected_id" =~ ^[1-9][0-9]*$ ]]; then
        printf 'interactive MCP expected ID must be a positive integer: %s\n' "$expected_id" >&2
        return 1
    fi
    request_id=$(jq -er '.id | select(type == "number") | tostring' <<< "$request_json") || return 1
    if [ "$request_id" != "$expected_id" ]; then
        printf 'interactive MCP request ID does not match expected ID: %s\n' "$expected_id" >&2
        return 1
    fi
    request_fd="${INTERACTIVE_MCP_REQUEST_FD[$handle]}"
    response_fd="${INTERACTIVE_MCP_RESPONSE_FD[$handle]}"
    pid="${INTERACTIVE_MCP_PID[$handle]}"
    helper_dir="${INTERACTIVE_MCP_DIR[$handle]}"
    response_id_path="$helper_dir/response-id-$expected_id"
    # Command substitution runs this helper in a subshell, so the helper-owned
    # directory is the durable per-handle acknowledgement registry.
    if [ -e "$response_id_path" ]; then
        printf 'interactive MCP duplicate request ID: %s\n' "$expected_id" >&2
        return 1
    fi
    frame=$(mcp_frames "$request_json") || return 1
    printf '%s\n' "$frame" >&"$request_fd"

    deadline=$((SECONDS + TIMEOUT))
    while [ "$SECONDS" -lt "$deadline" ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            printf 'interactive MCP server exited before response ID %s\n' "$expected_id" >&2
            return 1
        fi
        if IFS= read -r -t 0.1 -u "$response_fd" response; then
            if ! jq -e . >/dev/null 2>&1 <<< "$response"; then
                printf 'interactive MCP received malformed response\n' >&2
                return 1
            fi
            response_id=$(jq -er '.id | select(. != null) | tostring' <<< "$response") || {
                printf 'interactive MCP received a null response ID\n' >&2
                return 1
            }
            if [ "$response_id" = "0" ]; then
                printf 'interactive MCP received zero response ID\n' >&2
                return 1
            fi
            if [ "$response_id" != "$expected_id" ]; then
                printf 'interactive MCP received mismatched response ID: %s\n' "$response_id" >&2
                return 1
            fi
            response_id_path="$helper_dir/response-id-$response_id"
            if ! mkdir "$response_id_path"; then
                if [ -e "$response_id_path" ]; then
                    printf 'interactive MCP received duplicate response ID: %s\n' "$response_id" >&2
                else
                    printf 'interactive MCP could not record response ID: %s\n' "$response_id" >&2
                fi
                return 1
            fi
            printf '%s\n' "$response"
            return 0
        fi
    done

    printf 'interactive MCP timed out waiting for response ID %s\n' "$expected_id" >&2
    return 1
}

stop_interactive_mcp_server() {
    local handle="$1" pid request_fd response_fd helper_dir deadline

    if [[ ! -v "INTERACTIVE_MCP_PID[$handle]" ]]; then
        return 0
    fi

    pid="${INTERACTIVE_MCP_PID[$handle]}"
    request_fd="${INTERACTIVE_MCP_REQUEST_FD[$handle]}"
    response_fd="${INTERACTIVE_MCP_RESPONSE_FD[$handle]}"
    helper_dir="${INTERACTIVE_MCP_DIR[$handle]}"
    exec {request_fd}>&-
    exec {response_fd}>&-

    deadline=$((SECONDS + TIMEOUT))
    while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
        sleep 0.02
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid"
        deadline=$((SECONDS + TIMEOUT))
        while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$deadline" ]; do
            sleep 0.02
        done
    fi
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid"
    fi
    if ! wait "$pid" 2>/dev/null; then
        :
    fi

    unset 'INTERACTIVE_MCP_PID[$handle]' 'INTERACTIVE_MCP_DIR[$handle]'
    unset 'INTERACTIVE_MCP_REQUEST_FD[$handle]' 'INTERACTIVE_MCP_RESPONSE_FD[$handle]'
    rm -rf -- "$helper_dir"
}

send_mcp_persist() {
    local input="$1" dir="$2"
    mkdir -p "$dir/.zpm/data" "$dir/.zpm/kb" "$dir/.zpm/kb/default"
    printf ':- module(default, []).\n' > "$dir/.zpm/kb/default/knowledge.pl"
    (cd "$dir" && mcp_frames "$input" | timeout "$TIMEOUT" "$BINARY" serve 2>/dev/null || true)
}

send_mcp() {
    local tmpdir
    tmpdir=$(mktemp -d)
    send_mcp_persist "$1" "$tmpdir"
    rm -rf "$tmpdir"
}

capture_cli_streams() {
    local stdout_path="$1" stderr_path="$2"
    shift 2

    CLI_EXIT=0
    "$BINARY" "$@" >"$stdout_path" 2>"$stderr_path" || CLI_EXIT=$?
}

# Run `$BINARY $@`, capture combined stdout+stderr into $CLI_OUTPUT, exit code into $CLI_EXIT.
capture_cli() {
    CLI_EXIT=0
    CLI_OUTPUT=$("$BINARY" "$@" 2>&1) || CLI_EXIT=$?
}

# Same as capture_cli, but captures only stderr into $CLI_STDERR; stdout is discarded.
capture_cli_stderr() {
    CLI_EXIT=0
    CLI_STDERR=$("$BINARY" "$@" 2>&1 >/dev/null) || CLI_EXIT=$?
}

# Run both CLI and MCP transports for a scenario and invoke shared assertions.
# Arguments:
#   $1 label          — scenario name, printed before assertions run.
#   $2 cli_chain      — a single string of `&&`-joined CLI tool invocations, each the
#                       argv *without* the $BINARY prefix. Example:
#                         "assume-fact 'x' --assumption a && list-assumptions"
#                       Each segment runs as a fresh $BINARY process in a shared temp dir,
#                       so every post-write invocation triggers WAL replay — this is how
#                       the CLI side exercises the write→restart→read cycle.
#   $3 mcp_input      — JSON-RPC frames piped into a single `$BINARY serve` spawn.
#   $4 assertion_fn   — name of a function called with (output, transport); transport is
#                       "CLI" or "MCP" so the assertion body can branch on transport-
#                       specific markers (e.g. `"isError":false` only exists in MCP).
#   $5 mcp_read       — optional second JSON-RPC batch piped into a *second* `serve`
#                       spawn against the same temp dir. Used for MCP replay round-trip
#                       (write → close → fresh server → read); has no CLI equivalent
#                       because CLI already multi-process-restarts on every invocation.
#
# Output from write + optional read phases is concatenated before assertions, so the
# assertion function sees the full end-to-end transcript for either transport.
run_dual_transport_scenario() {
    local label="${1:?label required}"
    local cli_chain="${2:?cli chain required}"
    local mcp_input="${3:?mcp input required}"
    local assertion_fn="${4:?assertion function required}"
    local mcp_read="${5:-}"

    echo "  → $label"

    local cli_dir cli_output
    cli_dir=$(mktemp -d)
    mkdir -p "$cli_dir/.zpm/data" "$cli_dir/.zpm/kb"
    # Prefix each &&-separated segment with $BINARY so the chain runs as a series of
    # fresh CLI processes sharing the temp $PWD/.zpm/ directory. The `\&\&` escapes
    # the `&` in the replacement — unescaped it would expand to the matched text.
    #
    # Escape unquoted parentheses in Prolog fact args (role(a,b), path(x,y), etc.)
    # so bash does not parse them as subshell syntax when re-evaluating the chain.
    # Single-quoted args (like 'hello dual' or 'sess1_*') retain their quoting
    # because the backslash inside single quotes is literal, and bash's quote state
    # tracking still handles them correctly after the substitution.
    local escaped="${cli_chain//(/\\(}"
    escaped="${escaped//)/\\)}"
    local cli_cmd="$BINARY ${escaped//&&/\&\& $BINARY}"
    cli_output=$(cd "$cli_dir" && timeout "$TIMEOUT" bash -c "$cli_cmd" 2>/dev/null) || true
    rm -rf "$cli_dir"

    local mcp_dir mcp_output
    mcp_dir=$(mktemp -d)
    mcp_output=$(send_mcp_persist "$mcp_input" "$mcp_dir")
    if [ -n "$mcp_read" ]; then
        mcp_output="${mcp_output}"$'\n'"$(send_mcp_persist "$mcp_read" "$mcp_dir")"
    fi
    rm -rf "$mcp_dir"

    "$assertion_fn" "$cli_output" "CLI"
    "$assertion_fn" "$mcp_output" "MCP"
}
