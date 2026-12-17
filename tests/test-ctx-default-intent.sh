#!/bin/bash
# test-ctx-default-intent.sh — Tests for ctx-default-intent.sh (default intent= on shell ctx_execute)
# Usage: bash tests/test-ctx-default-intent.sh
# Exit: 0 = all pass, 1 = any failure
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SRC="$SCRIPT_DIR/../hooks/project"

# Run from a scratch dir holding a stub counter, so nothing lands in a real
# project's block counts.
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
cp "$SRC/ctx-default-intent.sh" "$T/"
printf '#!/bin/bash\necho "$@" >> "%s/counter.log"\n' "$T" > "$T/track-hook-blocks.sh"
HOOK="$T/ctx-default-intent.sh"

PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

# run JSON -> sets RC and OUT
run() { OUT=$(printf '%s' "$1" | bash "$HOOK" 2>/dev/null); RC=$?; }

P=mcp__plugin_context-mode_context-mode__ctx_execute

# Injected: verify the rewrite with a JSON parse, not a substring match.
expect_injected() {  # label json
    run "$2"
    if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | python3 -c '
import json, sys
o = json.load(sys.stdin)["hookSpecificOutput"]
assert o["hookEventName"] == "PreToolUse"
assert "permissionDecision" not in o, "must not auto-approve"
u = o["updatedInput"]
assert u["intent"].strip()
assert u["code"] == "make test" and u["language"] in ("shell", "bash")
assert u.get("timeout") == 600000, "other fields must be echoed back"
' 2>/dev/null; then ok "$1"; else bad "$1 (rc=$RC out=$OUT)"; fi
}
expect_untouched() {  # label json
    run "$2"
    if [ "$RC" -eq 0 ] && [ -z "$OUT" ]; then ok "$1"; else bad "$1 (rc=$RC out=$OUT)"; fi
}

echo "--- injected ---"
expect_injected "shell, no intent" \
    "{\"tool_name\":\"$P\",\"permission_mode\":\"bypassPermissions\",\"tool_input\":{\"language\":\"shell\",\"code\":\"make test\",\"timeout\":600000}}"
expect_injected "legacy MCP-server name" \
    '{"tool_name":"mcp__context-mode__ctx_execute","tool_input":{"language":"shell","code":"make test","timeout":600000}}'
expect_injected "language=bash counts as shell" \
    "{\"tool_name\":\"$P\",\"tool_input\":{\"language\":\"bash\",\"code\":\"make test\",\"timeout\":600000}}"
expect_injected "blank intent is no intent" \
    "{\"tool_name\":\"$P\",\"tool_input\":{\"language\":\"shell\",\"code\":\"make test\",\"timeout\":600000,\"intent\":\"  \"}}"
expect_injected "default permission mode" \
    "{\"tool_name\":\"$P\",\"permission_mode\":\"default\",\"tool_input\":{\"language\":\"shell\",\"code\":\"make test\",\"timeout\":600000}}"

echo ""
echo "--- left alone ---"
expect_untouched "intent already given" \
    "{\"tool_name\":\"$P\",\"tool_input\":{\"language\":\"shell\",\"code\":\"make test\",\"intent\":\"failing tests\"}}"
expect_untouched "python payload (author-shaped output)" \
    "{\"tool_name\":\"$P\",\"tool_input\":{\"language\":\"python\",\"code\":\"print(1)\"}}"
expect_untouched "auto mode (changed MCP input can be denied)" \
    "{\"tool_name\":\"$P\",\"permission_mode\":\"auto\",\"tool_input\":{\"language\":\"shell\",\"code\":\"make test\"}}"
expect_untouched "ctx_execute_file" \
    '{"tool_name":"mcp__plugin_context-mode_context-mode__ctx_execute_file","tool_input":{"path":"f","language":"shell","code":"cat"}}'
expect_untouched "ctx_batch_execute" \
    '{"tool_name":"mcp__plugin_context-mode_context-mode__ctx_batch_execute","tool_input":{"commands":[],"queries":["x"]}}'
expect_untouched "Bash" '{"tool_name":"Bash","tool_input":{"command":"make test"}}'
expect_untouched "empty input" ''
expect_untouched "malformed JSON" 'not-json'

echo ""
echo "--- counter ---"
# Five injections above; each must record exactly one ctx_intent_default allow.
_N=$(grep -c '^ctx_intent_default shell$' "$T/counter.log" 2>/dev/null || true)
if [ "${_N:-0}" -eq 5 ]; then ok "one counter entry per injection"; else bad "counter entries: ${_N:-0}, want 5"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
