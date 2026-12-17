#!/bin/bash
# test-ctx-execute-enforcer.sh — Tests for ctx-execute-enforcer.sh (pipes blocked, everything else allowed)
# Usage: bash tests/test-ctx-execute-enforcer.sh
# Exit: 0 = all pass, 1 = any failure
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SRC_HOOK="$SCRIPT_DIR/../hooks/project/ctx-execute-enforcer.sh"

PASS=0; FAIL=0
_assert_exit() {
    local label="$1" expected="$2" json="$3"
    local actual=0
    # cwd must be the isolated fake repo: the hook derives PROJECT_ROOT from
    # `git rev-parse --show-toplevel` at the cwd, and that is what keeps this
    # suite off the real session's sentinel. See the setup block below.
    echo "$json" | (cd "$FAKE_PROJ" && bash "$HOOK") >/dev/null 2>&1 || actual=$?
    if [ "$actual" -eq "$expected" ]; then
        echo "PASS: $label"
        PASS=$((PASS+1))
    else
        echo "FAIL: $label (expected exit $expected, got $actual)"
        FAIL=$((FAIL+1))
    fi
}

# --- Sentinel simulation setup (isolated fake repo) ---
# This suite USED TO drive the hook against the REAL project hash, so $CM_CACHE
# and $CM_SENTINEL were the same files a live Claude Code session in this repo
# is using. That was a race, not just an inconvenience: the four assertions
# below that require the sentinel absent / "ready" / empty / stale are destroyed
# whenever context-mode-sentinel-writer.sh refreshes it to "live" mid-run (it
# fires on every ctx_* PostToolUse). The suite then reported a pass or a failure
# depending on timing, so a green run proved nothing.
#
# Fix: give the hook its own git repo to resolve. The hook takes PROJECT_ROOT
# from `git rev-parse --show-toplevel` at the cwd and checks it against its own
# location (path-integrity check), so the hook is copied into the fake repo at
# the same relative layout — the pattern tests/test-agent-hook-enforcement.sh
# already uses. Nothing here touches the real session's sentinel.
if [ ! -f "$SRC_HOOK" ]; then
    echo ""
    echo "NOTE: $SRC_HOOK does not exist yet."
    echo "This test suite is complete but requires Plan 32-01 to be merged first."
    echo "Run again after hooks/project/ctx-execute-enforcer.sh is created."
    echo ""
    echo "Results: $PASS passed, $FAIL failed (hook not yet available)"
    exit 0
fi

FAKE_ROOT="$(mktemp -d)"
FAKE_PROJ="$(cd "$FAKE_ROOT" && pwd -P)/proj"
mkdir -p "$FAKE_PROJ/hooks/project" "$FAKE_PROJ/hooks/lib"
git -C "$FAKE_PROJ" init -q
cp "$SRC_HOOK" "$FAKE_PROJ/hooks/project/ctx-execute-enforcer.sh"
cp "$SCRIPT_DIR/../hooks/lib/"*.sh "$FAKE_PROJ/hooks/lib/" 2>/dev/null || true
HOOK="$FAKE_PROJ/hooks/project/ctx-execute-enforcer.sh"

# Parse the hook before asserting anything about its behaviour. A bash syntax
# error exits 2 -- which is this hook's BLOCK code -- so a malformed hook keeps
# every "expect exit 2" assertion green and only breaks the exemptions after the
# bad line. Observed 2026-09-04: an unescaped `>` in a case pattern (it is a
# metacharacter there) took out 18 exemptions while the suite still reported 97
# passes. Fail loudly and first instead.
if bash -n "$HOOK" 2>/dev/null; then
    echo "PASS: hook parses (bash -n)"
    PASS=$((PASS+1))
else
    echo "FAIL: hook has a SYNTAX ERROR — every exit-2 assertion below is meaningless"
    bash -n "$HOOK" 2>&1 | sed 's/^/    /'
    FAIL=$((FAIL+1))
fi

# Resolve the hash the same way the hook will, from inside the fake repo.
FAKE_ROOT_CANON="$(cd "$FAKE_PROJ" && git rev-parse --show-toplevel 2>/dev/null || echo "$FAKE_PROJ")"
if command -v md5 >/dev/null 2>&1; then
    PROJECT_HASH="$(echo "$FAKE_ROOT_CANON" | md5 -q)"
else
    PROJECT_HASH="$(echo "$FAKE_ROOT_CANON" | md5sum | awk '{print $1}')"
fi

CM_CACHE="/tmp/ctx-enforcer-${PROJECT_HASH}"
CM_SENTINEL="/tmp/context-mode-ready-${PROJECT_HASH}"

_cleanup_fake() {
    rm -rf "$FAKE_ROOT"
    rm -f "$CM_CACHE" "$CM_SENTINEL"
    rm -f "/tmp/cmm-project-root-$(echo "$FAKE_PROJ" | md5 -q 2>/dev/null || echo "$FAKE_PROJ" | md5sum | awk '{print $1}')"
}
trap _cleanup_fake EXIT

# Create sentinels to simulate Context Mode installed and PROVEN LIVE.
# "live" (not a bare touch) is required: the enforcer arms only on a sentinel
# whose content is "live" — written by context-mode-sentinel-writer.sh after a
# real ctx_* call — and only while that file is fresh.
echo "1" > "$CM_CACHE"
echo "live" > "$CM_SENTINEL"

# --- Default allow (expect exit 0) ---
# Until 2026-12-17 every one of these was blocked and sent to ctx_execute. The
# 30-day audit in the hook's "Pipe check" comment is why they are allowed now:
# the block's retry cost ~6x what the redirect saved.
echo "--- Unpiped commands allowed (expect exit 0) ---"

for _c in "npm test" "npx jest" "pip install requests" "pytest tests/ -v" "make test" \
          "cat src/big.c" "git log" "git diff" "git show HEAD" "curl https://example.com" \
          "echo hi" "docker logs web" "kubectl get pods" "ls -la" "git status"; do
    _assert_exit "allowed: $_c" 0 \
        "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"$_c\"}}"
done

# --- Sequencing is allowed (expect exit 0) ---
# 66% of the old "Compound shell command" blocks were plain sequencing of
# commands that were each allowed on their own.
echo ""
echo "--- Sequencing allowed (expect exit 0) ---"

_assert_exit "cd && make" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"cd apps/rest-api && make test"}}'
_assert_exit "a; b" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"cat MEMORY.md 2>/dev/null; cat other/MEMORY.md 2>/dev/null"}}'
_assert_exit "newline-separated" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"git fetch -q origin\ngit status"}}'
_assert_exit "VAR=x; git -C \$VAR merge" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"M=/Users/x/apps/mobile; git -C $M merge origin/patches"}}'
_assert_exit "a || b" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"docker network inspect n >/dev/null 2>&1 || docker network create n"}}'
_assert_exit "2>&1 is not backgrounding" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"git push -q -u origin feature/x 2>&1"}}'
_assert_exit "\$(...) substitution" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"GITLAB_TOKEN=$(cat ~/.pat) glab mr view 49"}}'
_assert_exit "for loop" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"for f in a b; do wc -l $f; done"}}'
_assert_exit "redirect to file" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"jq .name pkg.json > /tmp/n.txt"}}'

# --- Pipes are blocked (expect exit 2) ---
echo ""
echo "--- Pipes blocked (expect exit 2) ---"

_assert_exit "| head" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"orb list 2>&1 | head -20"}}'
_assert_exit "| tail" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"make test | tail -5"}}'
_assert_exit "| grep" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"git log --oneline | grep fix"}}'
_assert_exit "| tee in foreground" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"cd apps/rest-api && make test 2>&1 | tee run.log"}}'
_assert_exit "|& pipe" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"make test |& tee run.log"}}'
_assert_exit "pipe inside \$(...)" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"p=$(kubectl get pods -o name | grep api); echo $p"}}'
_assert_exit "pipe after || is still a pipe" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"a || b | head -1"}}'
_assert_exit "pipe on a later line" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"cd x\nps aux | grep node"}}'

# --- Quoted pipes are not pipes (expect exit 0) ---
echo ""
echo "--- Quoted pipes allowed (expect exit 0) ---"

_assert_exit "pipe inside double quotes" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"git commit -m \"wip | cleanup\""}}'
_assert_exit "pipe inside single quotes" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"sed -i '"'"'s/a|b/x/'"'"' f.txt"}}'
_assert_exit "quoted heredoc body with a pipe" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"git commit -F - <<'"'"'EOF'"'"'\nfix: a subject\n\nbody with ; and && and | inside\nEOF"}}'
_assert_exit "double-quoted heredoc terminator" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"cat > f.md <<\"EOF\"\na | b\nEOF"}}'
_assert_exit "<<- dash form" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"git commit -F - <<-'"'"'EOF'"'"'\nx | y\nEOF"}}'
# An UNQUOTED heredoc expands $(...), so its body is live code: fail-closed.
_assert_exit "UNQUOTED heredoc body with a pipe still blocked" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"cat > f <<EOF\n$(ps aux | grep x)\nEOF"}}'
# Only the body is blanked; a pipe after the terminator is still seen.
_assert_exit "pipe after a quoted heredoc still blocked" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"cat > f <<'"'"'EOF'"'"'\nbody\nEOF\ncat f | head -1"}}'

# --- run_in_background and Monitor (expect exit 0) ---
# Output goes to a task file or an event stream, never into the conversation.
echo ""
echo "--- run_in_background / Monitor exempt (expect exit 0) ---"

_assert_exit "run_in_background pipe exempt" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"cd apps/rest-api && make test 2>&1 | tee run.log","run_in_background":true}}'
_assert_exit "Monitor pipe exempt" 0 \
    '{"tool_name":"Monitor","tool_input":{"command":"tail -f log | grep --line-buffered ERROR","description":"d","timeout_ms":300000}}'
# Only a JSON boolean true exempts; truthy look-alikes must not.
_assert_exit "run_in_background=\"true\" (string) still blocks a pipe" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"make test | tee run.log","run_in_background":"true"}}'
_assert_exit "run_in_background=1 (number) still blocks a pipe" 2 \
    '{"tool_name":"Bash","tool_input":{"command":"make test | tee run.log","run_in_background":1}}'

# --- Bypass marker (expect exit 0) ---
echo ""
echo "--- Bypass marker (expect exit 0) ---"
_assert_exit "ctx-exempt marker bypasses a pipe" 0 \
    '{"tool_name":"Bash","tool_input":{"command":"make test | tail -5 # ctx-exempt"}}'

# --- Arming: the hook must not mandate a tool it has never seen work ---
# 2026-08-05: the plugin cache was re-extracted while a session started, so
# installPath existed but no ctx_* tool registered. Enforce only on a fresh
# "live" sentinel, written after a real ctx_* call.
echo ""
echo "--- Sentinel liveness (expect exit 0 unless fresh 'live') ---"
_PIPE='{"tool_name":"Bash","tool_input":{"command":"make test | tail -5"}}'

rm -f "$CM_SENTINEL"
_assert_exit "missing sentinel allows a pipe" 0 "$_PIPE"
echo "ready" > "$CM_SENTINEL"
_assert_exit "unconfirmed 'ready' sentinel allows a pipe" 0 "$_PIPE"
: > "$CM_SENTINEL"
_assert_exit "empty sentinel allows a pipe" 0 "$_PIPE"
echo "live" > "$CM_SENTINEL"
touch -t "$(date -v-2H '+%Y%m%d%H%M' 2>/dev/null || date -d '2 hours ago' '+%Y%m%d%H%M')" "$CM_SENTINEL"
_assert_exit "stale 'live' sentinel allows a pipe" 0 "$_PIPE"
echo "live" > "$CM_SENTINEL"
_assert_exit "fresh 'live' sentinel blocks a pipe (positive control)" 2 "$_PIPE"

echo "0" > "$CM_CACHE"
_assert_exit "no Context Mode install allows a pipe" 0 "$_PIPE"
echo "1" > "$CM_CACHE"

# --- Fail-open (expect exit 0) ---
echo ""
echo "--- Fail-open (expect exit 0) ---"
_assert_exit "empty JSON fail-open" 0 '{}'
_assert_exit "malformed JSON fail-open" 0 'not-json'

# --- Block message ---
# Measured 2026-09-03: of 1,501 blocked Bash calls that escalated into a ctx_*
# call, 252 carried the identical `| head -N` into the sandbox. The suggestion
# must name the stripped command concretely, with intent=.
echo ""
echo "--- Block message ---"

_err_of() { echo "$1" | (cd "$FAKE_PROJ" && bash "$HOOK") 2>&1 >/dev/null || true; }
_check() {  # label, haystack, needle, want(1=present,0=absent)
    if printf '%s' "$2" | grep -qF -- "$3"; then _got=1; else _got=0; fi
    if [ "$_got" -eq "$4" ]; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1"; FAIL=$((FAIL+1)); fi
}

_OUT=$(_err_of '{"tool_name":"Bash","tool_input":{"command":"orb list 2>&1 | head -20"}}')
_check "message carries the STACK_FP fingerprint" "$_OUT" "BLOCKED: Piped shell command" 1
_check "suggestion names the stripped command" "$_OUT" 'code="orb list 2>&1"' 1
_check "suggestion offers intent=" "$_OUT" 'intent=' 1
_check "suggestion drops the truncating pipe" "$(printf '%s' "$_OUT" | grep -F 'ctx_execute(')" '| head' 0

# The hook must NOT strip stdout redirects: deciding whether one is objectionable
# needs ctx-payload-guard's authoring/read-back exemptions (tried in b9cc572 and
# reverted). Scope to the ctx_execute( line, since "Detected:" echoes the command.
_OUTR=$(_err_of '{"tool_name":"Bash","tool_input":{"command":"jq -r .name pkg.json > /tmp/n.txt && cat /tmp/n.txt | head -5"}}')
_LINE=$(printf '%s' "$_OUTR" | grep -F 'ctx_execute(')
_check "file write preserved in the suggestion" "$_LINE" '> /tmp/n.txt' 1
_check "truncating pipe still stripped alongside it" "$_LINE" '| head' 0

# A pipe that is not a truncation is echoed unchanged.
_OUT2=$(_err_of '{"tool_name":"Bash","tool_input":{"command":"git log --oneline | grep fix"}}')
_check "non-truncating pipe echoed unchanged" "$_OUT2" 'code="git log --oneline | grep fix"' 1

# --- Summary ---
echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
