#!/bin/bash
# test-ctx-execute-cmm-nudge.sh — Tests for ctx-execute-cmm-nudge.sh (source-code search laundering gate on mcp__context-mode__ctx_execute)
# Usage: bash tests/test-ctx-execute-cmm-nudge.sh
# Exit: 0 = all pass, 1 = any failure

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOOK="$SCRIPT_DIR/../hooks/project/ctx-execute-cmm-nudge.sh"

PASS=0; FAIL=0

_assert_exit() {
    local label="$1" expected="$2" json="$3"
    local actual=0
    echo "$json" | bash "$HOOK" >/dev/null 2>&1 || actual=$?
    if [ "$actual" -eq "$expected" ]; then
        echo "PASS: $label"
        PASS=$((PASS+1))
    else
        echo "FAIL: $label (expected exit $expected, got $actual)"
        FAIL=$((FAIL+1))
    fi
}

_assert_stderr_contains() {
    local label="$1" json="$2" needle="$3"
    local out
    out=$(echo "$json" | bash "$HOOK" 2>&1)
    if echo "$out" | grep -qF "$needle"; then
        echo "PASS: $label"
        PASS=$((PASS+1))
    else
        echo "FAIL: $label (stderr missing '$needle')"
        echo "  stderr: $out"
        FAIL=$((FAIL+1))
    fi
}

if [ ! -f "$HOOK" ]; then
    echo "FATAL: $HOOK not found"
    exit 1
fi

# --- Indexed-repo fixture setup ---
# Create a tempdir, seed .mcp.json with codebase-memory-mcp, and drop the
# /tmp/cmm-session-ready-<hash> sentinel so the hook treats it as an indexed repo.
# Important: macOS mktemp returns /var/... but the hook will resolve to /private/var/...
# via `pwd -P`. We normalize with `pwd -P` before computing the hash.
FIX_RAW="$(mktemp -d)"
FIX="$(cd "$FIX_RAW" && pwd -P)"
mkdir -p "$FIX/src"
mkdir -p "$FIX/node_modules/lib"
touch "$FIX/src/a.ts"
cat > "$FIX/.mcp.json" <<EOF
{"mcpServers":{"codebase-memory-mcp":{"command":"x"}}}
EOF
git -C "$FIX" init -q >/dev/null 2>&1 || true

# Indexed repo whose own checkout directory is named like an excluded dir.
BUILD_RAW="$(mktemp -d)"
BUILDREPO="$(cd "$BUILD_RAW" && pwd -P)/build"
mkdir -p "$BUILDREPO/src"
cp "$FIX/.mcp.json" "$BUILDREPO/.mcp.json"
git -C "$BUILDREPO" init -q >/dev/null 2>&1 || true
# ...and one that lives UNDER an excluded dir (e.g. a CI workspace at /build/<project>).
UNDERREPO="$(cd "$BUILD_RAW" && pwd -P)/target/app"
mkdir -p "$UNDERREPO/src"
cp "$FIX/.mcp.json" "$UNDERREPO/.mcp.json"
git -C "$UNDERREPO" init -q >/dev/null 2>&1 || true

# Non-indexed sibling fixture (no .mcp.json, no sentinel)
NONIDX_RAW="$(mktemp -d)"
NONIDX="$(cd "$NONIDX_RAW" && pwd -P)"
mkdir -p "$NONIDX/src"
git -C "$NONIDX" init -q >/dev/null 2>&1 || true

if command -v md5 >/dev/null 2>&1; then
    PROJECT_HASH="$(echo "$FIX" | md5 -q)"
else
    PROJECT_HASH="$(echo "$FIX" | md5sum | awk '{print $1}')"
fi
CMM_SENTINEL="/tmp/cmm-session-ready-${PROJECT_HASH}"
touch "$CMM_SENTINEL"
if command -v md5 >/dev/null 2>&1; then
    BUILD_HASH="$(echo "$BUILDREPO" | md5 -q)"
else
    BUILD_HASH="$(echo "$BUILDREPO" | md5sum | awk '{print $1}')"
fi
BUILD_SENTINEL="/tmp/cmm-session-ready-${BUILD_HASH}"
touch "$BUILD_SENTINEL"
if command -v md5 >/dev/null 2>&1; then
    UNDER_HASH="$(echo "$UNDERREPO" | md5 -q)"
else
    UNDER_HASH="$(echo "$UNDERREPO" | md5sum | awk '{print $1}')"
fi
UNDER_SENTINEL="/tmp/cmm-session-ready-${UNDER_HASH}"
touch "$UNDER_SENTINEL"

cleanup() {
    rm -rf "$FIX_RAW" "$NONIDX_RAW" "$BUILD_RAW" "$CMM_SENTINEL" "$BUILD_SENTINEL" "$UNDER_SENTINEL" 2>/dev/null || true
}
trap cleanup EXIT

echo "--- Fail-open basics (expect exit 0) ---"
_assert_exit "empty stdin"                  0 ''
_assert_exit "empty JSON"                   0 '{}'
_assert_exit "malformed JSON"               0 'not-json'
_assert_exit "wrong tool_name (Bash)"       0 '{"tool_name":"Bash","tool_input":{"command":"grep foo src/"}}'
_assert_exit "wrong tool_name (Grep)"       0 '{"tool_name":"Grep","tool_input":{"pattern":"foo"}}'
_assert_exit "empty code field"             0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"\"},\"cwd\":\"$FIX\"}"

echo ""
echo "--- Blocked code-search cases (indexed repo, expect exit 2) ---"
_assert_exit "grep bare identifier"         2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -rn 'MyFunc' src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "grep double-quoted identifier" 2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -rn \\\"MyFunc\\\" src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "grep unquoted identifier"     2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -rn MyFunc src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "rg regex alternation"         2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"rg 'password|PASSWORD' src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "ack foo src/"                 2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"ack foo src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "ag foo src/"                  2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"ag foo src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "ugrep foo src/"               2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"ugrep foo src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "find src -name *.go"          2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"find src -name '*.go'\"},\"cwd\":\"$FIX\"}"

echo ""
echo "--- Allowed non-code-search commands (expect exit 0) ---"
_assert_exit "git log --oneline"            0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git log --oneline\"},\"cwd\":\"$FIX\"}"
_assert_exit "git log --grep=foo (first token is git)" 0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git log --grep=foo\"},\"cwd\":\"$FIX\"}"
_assert_exit "npm test"                     0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"npm test\"},\"cwd\":\"$FIX\"}"
_assert_exit "pytest tests/"                0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"pytest tests/\"},\"cwd\":\"$FIX\"}"
_assert_exit "curl https"                   0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"curl https://example.com\"},\"cwd\":\"$FIX\"}"
_assert_exit "jq .foo file.json"            0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"jq .foo file.json\"},\"cwd\":\"$FIX\"}"
_assert_exit "cargo test"                   0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"cargo test\"},\"cwd\":\"$FIX\"}"
_assert_exit "go test ./..."                0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"go test ./...\"},\"cwd\":\"$FIX\"}"
_assert_exit "find src -name *.log (non-code ext)" 0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"find src -name '*.log'\"},\"cwd\":\"$FIX\"}"

echo ""
echo "--- Conservative parser: ambiguous commands fail open (expect exit 0) ---"
_assert_exit "multi-statement with semicolon" 0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"echo x; grep y src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "piped cat | grep"             0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"cat foo | grep bar\"},\"cwd\":\"$FIX\"}"
_assert_exit "&& chained"                   0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"cd src && grep foo .\"},\"cwd\":\"$FIX\"}"
_assert_exit "|| chained"                   0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo src/ || true\"},\"cwd\":\"$FIX\"}"
_assert_exit "heredoc containing grep"      0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"cat <<EOF\\ngrep foo bar\\nEOF\"},\"cwd\":\"$FIX\"}"
_assert_exit "for-loop"                     0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"for f in src/*; do grep foo \\\"\\$f\\\"; done\"},\"cwd\":\"$FIX\"}"
_assert_exit "backtick subshell"            0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"echo \\\`grep foo src/\\\`\"},\"cwd\":\"$FIX\"}"
_assert_exit "\$(...) subshell"             0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"echo \$(grep foo src/)\"},\"cwd\":\"$FIX\"}"

echo ""
echo "--- Exempt marker (expect exit 0) ---"
_assert_exit "# cmm-exempt bypasses grep"   0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo src/ # cmm-exempt\"},\"cwd\":\"$FIX\"}"
_assert_exit "# cmm-exempt bypasses find"   0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"find src -name '*.go' # cmm-exempt\"},\"cwd\":\"$FIX\"}"

echo ""
echo "--- Path exemptions (expect exit 0) ---"
_assert_exit "node_modules path exempt"     0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo node_modules/lib/\"},\"cwd\":\"$FIX\"}"
_assert_exit "dist path exempt"             0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo dist/\"},\"cwd\":\"$FIX\"}"
_assert_exit "build path exempt"            0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo build/\"},\"cwd\":\"$FIX\"}"
_assert_exit "vendor path exempt"           0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo vendor/\"},\"cwd\":\"$FIX\"}"
_assert_exit "target path exempt"           0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo target/\"},\"cwd\":\"$FIX\"}"

echo ""
echo "--- Non-indexed repo (expect exit 0) ---"
_assert_exit "non-indexed cwd (no .mcp.json / no sentinel)" 0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo src/\"},\"cwd\":\"$NONIDX\"}"

# Temporarily remove sentinel and verify indexed fixture falls open too
rm -f "$CMM_SENTINEL"
_assert_exit "indexed repo, sentinel missing (fail open)" 0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo src/\"},\"cwd\":\"$FIX\"}"
touch "$CMM_SENTINEL"

echo ""
echo "--- REPLACE WITH ordering (stderr content checks) ---"
_assert_stderr_contains "bare identifier -> search_graph first" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -rn 'MyFunc' src/\"},\"cwd\":\"$FIX\"}" \
    'REPLACE WITH: mcp__codebase-memory-mcp__search_graph(name_pattern="MyFunc", project="'
_assert_stderr_contains "bare identifier -> search_code second" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -rn 'MyFunc' src/\"},\"cwd\":\"$FIX\"}" \
    'OR:           mcp__codebase-memory-mcp__search_code(pattern="MyFunc", project="'
_assert_stderr_contains "regex alternation -> search_code first" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep 'password|PASSWORD' src/\"},\"cwd\":\"$FIX\"}" \
    'REPLACE WITH: mcp__codebase-memory-mcp__search_code(pattern="password|PASSWORD", project="'
_assert_stderr_contains "regex alternation -> search_graph second" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep 'password|PASSWORD' src/\"},\"cwd\":\"$FIX\"}" \
    'OR:           mcp__codebase-memory-mcp__search_graph(name_pattern="password|PASSWORD", project="'
_assert_stderr_contains "find -name *.go -> search_code first (no bare id)" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"find src -name '*.go'\"},\"cwd\":\"$FIX\"}" \
    'REPLACE WITH: mcp__codebase-memory-mcp__search_code(pattern='
_assert_stderr_contains "block message prefix" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -rn 'MyFunc' src/\"},\"cwd\":\"$FIX\"}" \
    '[ctx-execute-cmm-nudge] BLOCKED'

echo ""
echo "--- QA round 1 regressions (M1, M2, M3, m1) ---"
# M1: -r / -o are boolean in grep, must not consume the next token.
_assert_exit "grep -r <pat> <target> blocks (not swallow)" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -r MyFunc src/\"},\"cwd\":\"$FIX\"}"
_assert_stderr_contains "grep -r keeps pattern, not target" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -r MyFunc src/\"},\"cwd\":\"$FIX\"}" \
    'name_pattern="MyFunc"'
_assert_exit "grep -r <pat> (no target) still blocks" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -r foo\"},\"cwd\":\"$FIX\"}"
_assert_exit "grep -o <pat> <target> blocks" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -o foo src/\"},\"cwd\":\"$FIX\"}"
_assert_stderr_contains "grep -o keeps pattern, not target" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -o foo src/\"},\"cwd\":\"$FIX\"}" \
    'pattern="foo"'
# rg -r IS value-taking (--replace), so next token is consumed.
_assert_exit "rg -r <repl> <pat> <target> blocks on pat" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"rg -r REPLACED MyFunc src/\"},\"cwd\":\"$FIX\"}"
_assert_stderr_contains "rg -r uses pattern after consumed replacement" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"rg -r REPLACED MyFunc src/\"},\"cwd\":\"$FIX\"}" \
    'name_pattern="MyFunc"'

# M2: egrep / fgrep / ripgrep (full binary name) must block.
_assert_exit "egrep foo src/ blocks"       2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"egrep foo src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "fgrep foo src/ blocks"       2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"fgrep foo src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "ripgrep foo src/ blocks"     2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"ripgrep foo src/\"},\"cwd\":\"$FIX\"}"

# M3: git grep <pat> <target> must block.
_assert_exit "git grep MyFunc src/ blocks" 2 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git grep MyFunc src/\"},\"cwd\":\"$FIX\"}"
_assert_stderr_contains "git grep uses pattern after unwrap" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git grep MyFunc src/\"},\"cwd\":\"$FIX\"}" \
    'name_pattern="MyFunc"'
_assert_exit "git log stays allowed"        0 "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git log --oneline\"},\"cwd\":\"$FIX\"}"

# m1: absolute target that doesn't exist must not attribute to cwd's indexed repo.
_assert_exit "grep foo /tmp/nonexistent-xyz/ fails open" 0 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep foo /tmp/nonexistent-cmm-qa-xyz/\"},\"cwd\":\"$FIX\"}"

# QA round 2 N1: git-level options before grep must still unwrap.
_assert_exit "git -c foo=bar grep blocks" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git -c foo.bar=baz grep MyFunc src/\"},\"cwd\":\"$FIX\"}"
_assert_stderr_contains "git -c ... grep uses pattern" \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git -c foo.bar=baz grep MyFunc src/\"},\"cwd\":\"$FIX\"}" \
    'name_pattern="MyFunc"'
_assert_exit "git -C path grep blocks" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git -C /tmp grep MyFunc src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "git --no-pager grep blocks" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git --no-pager grep MyFunc src/\"},\"cwd\":\"$FIX\"}"
_assert_exit "git --git-dir=... grep blocks" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git --git-dir=/tmp/.git grep MyFunc src/\"},\"cwd\":\"$FIX\"}"
# git with leading opts whose subcommand is not grep stays allowed.
_assert_exit "git -c foo=bar log still allowed" 0 \
    "{\"tool_name\":\"mcp__context-mode__ctx_execute\",\"tool_input\":{\"code\":\"git -c foo.bar=baz log --oneline\"},\"cwd\":\"$FIX\"}"

# --- Registration-gap regression (2026-09-04) ---
# ctx-execute-cmm-nudge was registered for ctx_execute ONLY, so a blocked Bash
# grep re-issued as ctx_batch_execute(grep ...) bypassed the gate entirely --
# reported by a live session as "the two hooks compose into a hole rather than a
# fence". Three layers must agree: the setup.sh matcher, the python _ACCEPTED
# set, and the shell TOOL_NAME case. These pin all three.
echo ""
echo "--- Registration gap: all three ctx tools must gate a source search ---"

_assert_exit "ctx_execute gates a source grep" 2 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_execute\",\"tool_input\":{\"code\":\"grep -rn MyFunc src/\"},\"cwd\":\"$FIX\"}"

_assert_exit "ctx_execute_file gates a source grep" 2 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_execute_file\",\"tool_input\":{\"path\":\"src/a.ts\",\"code\":\"grep -rn MyFunc src/\"},\"cwd\":\"$FIX\"}"

_assert_exit "ctx_batch_execute gates a source grep (THE hole)" 2 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"f\",\"command\":\"grep -rn MyFunc src/\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}"

_assert_exit "legacy-form ctx_batch_execute gates too" 2 \
    "{\"tool_name\":\"mcp__context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"f\",\"command\":\"grep -rn MyFunc src/\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}"

# One grep hidden among innocuous commands must still be caught -- otherwise the
# bypass is just "put git status first".
_assert_exit "grep buried mid-batch still caught" 2 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"a\",\"command\":\"git status\"},{\"label\":\"b\",\"command\":\"grep -rn MyFunc src/\"},{\"label\":\"c\",\"command\":\"date\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}"

_assert_exit "batch with no code search passes" 0 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"a\",\"command\":\"git status\"},{\"label\":\"b\",\"command\":\"date\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}"

_assert_exit "cmm-exempt honoured inside a batch" 0 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"a\",\"command\":\"grep -rn MyFunc src/  # cmm-exempt\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}"

_assert_exit "non-code dir in a batch still passes" 0 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"a\",\"command\":\"grep -rn MyFunc node_modules/lib/\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}"

_assert_exit "non-indexed repo still fails open on batch" 0 \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"a\",\"command\":\"grep -rn MyFunc src/\"}],\"queries\":[\"q\"]},\"cwd\":\"$NONIDX\"}"

# --- Compound payloads WARN (2026-10-23) ---
# The single-statement parser saw ~1.4% of indexed-repo source searches in a
# 30-day replay; cd-prefixed and multi-line scripts were the rest. They now get
# an additionalContext advisory (exit 0), never a block.
echo ""
echo "--- Compound payloads: warn via additionalContext, exit 0 ---"
_ctx_of() { echo "$1" | bash "$HOOK" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["additionalContext"])' 2>/dev/null || true; }
_assert_warn() {
    local label="$1" json="$2" needle="$3" out
    out=$(_ctx_of "$json")
    if [ -n "$out" ] && echo "$out" | grep -qF "$needle"; then
        echo "PASS: $label"; PASS=$((PASS+1))
    else
        echo "FAIL: $label (advisory missing '$needle'): $out"; FAIL=$((FAIL+1))
    fi
}
_assert_silent() {
    local label="$1" json="$2" out
    out=$(echo "$json" | bash "$HOOK" 2>/dev/null)
    if [ -z "$out" ]; then
        echo "PASS: $label"; PASS=$((PASS+1))
    else
        echo "FAIL: $label (unexpected stdout: $out)"; FAIL=$((FAIL+1))
    fi
}
_CE='{"tool_name":"mcp__plugin_context-mode_context-mode__ctx_execute","tool_input":{"code":'
_cj() { printf '%s%s},"cwd":"%s"}' "$_CE" "$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$1")" "${2:-$FIX}"; }

_assert_exit "cd src && grep -rn exits 0 (warn, not block)" 0 "$(_cj 'cd src && grep -rn MyFunc .')"
_assert_warn "cd src && grep -rn -> search_graph advisory" "$(_cj 'cd src && grep -rn MyFunc .')" 'search_graph(name_pattern="MyFunc", project="'
_assert_warn "multi-line script with rg" "$(_cj $'echo start\nrg -n MyFunc src/ 2>/dev/null | head\necho done')" 'search_code(pattern="MyFunc"'
_assert_warn "absolute cd into repo" "$(_cj "cd $FIX && git grep -n MyFunc")" 'MyFunc'
_assert_warn "find -name code ext in compound" "$(_cj "cd $FIX && find src -name '*.go'")" 'search_code'
_assert_warn "advisory names unindexed-file escape" "$(_cj 'cd src && grep -rn MyFunc .')" 'Dockerfile-*'
_assert_warn "compound search buried in a batch" \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"a\",\"command\":\"git status\"},{\"label\":\"b\",\"command\":\"cd src && rg MyFunc\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}" 'MyFunc'

_assert_warn "|| chained search warns like &&" "$(_cj 'test -d build || grep -rn MyFunc src')" 'MyFunc'
_assert_warn "repo checkout named build still warns" "$(_cj 'cd src && grep -rn MyFunc .' "$BUILDREPO")" 'MyFunc'
_assert_warn "repo checkout named build, root search" "$(_cj "cd $BUILDREPO && grep -rn MyFunc ." "$BUILDREPO")" 'MyFunc'
_assert_warn "repo checkout under target/ still warns" "$(_cj 'cd src && grep -rn MyFunc .' "$UNDERREPO")" 'MyFunc'
_assert_exit "repo checkout under target/ still blocks" 2 "$(_cj 'grep -rn MyFunc src/' "$UNDERREPO")"
_assert_warn "if-guarded search warns"                  "$(_cj 'if grep -rqn MyFunc src; then echo y; fi')" 'MyFunc'
_assert_warn "while-guarded search warns"               "$(_cj 'while rg -q MyFunc src; do sleep 1; done')" 'MyFunc'

_assert_silent "pipe filter grep is not a search"      "$(_cj 'git log --oneline | grep -r fix')"
_assert_silent "|& pipe filter grep is not a search"   "$(_cj 'git log --oneline |& grep -r fix')"
_assert_silent "non-recursive grep on one file"         "$(_cj 'cd src && grep MyFunc a.ts')"
_assert_silent "non-recursive grep on a directory"      "$(_cj 'cd src && grep MyFunc .')"
_assert_silent "recursive rg on one file"              "$(_cj 'cd src && rg MyFunc a.ts')"
_assert_silent "grep -rn on one file"                   "$(_cj 'cd src && grep -rn MyFunc a.ts')"
_assert_silent "cmm-exempt on a non-first batch command" \
    "{\"tool_name\":\"mcp__plugin_context-mode_context-mode__ctx_batch_execute\",\"tool_input\":{\"commands\":[{\"label\":\"a\",\"command\":\"git status\"},{\"label\":\"b\",\"command\":\"cd src && rg MyFunc  # cmm-exempt\"}],\"queries\":[\"q\"]},\"cwd\":\"$FIX\"}"
_assert_silent "compound into node_modules"             "$(_cj 'cd node_modules/lib && grep -rn MyFunc .')"
_assert_silent "compound rooted at node_modules itself" "$(_cj 'cd node_modules && grep -rn MyFunc .')"
_assert_exit "grep into node_modules root (no slash) exempt" 0 "$(_cj 'grep -rn MyFunc node_modules')"
# Another git checkout: allowed, but named as its own CMM project (see test-other-checkout.sh).
_assert_warn "compound into another checkout names it"   "$(_cj "cd $NONIDX && grep -rn MyFunc .")" 'different checkout'
_assert_silent "compound in non-indexed repo"           "$(_cj 'cd src && grep -rn MyFunc .' "$NONIDX")"
_assert_silent "cmm-exempt silences compound"           "$(_cj 'cd src && grep -rn MyFunc .  # cmm-exempt')"
_assert_silent "quoted grep inside ssh is remote"       "$(_cj "cd src && ssh host 'cd /opt && grep -rn MyFunc .'")"
_assert_silent "simple block still writes no stdout"    "$(_cj 'grep -rn MyFunc src/')"

echo "--- Whole-disk scans ---"
# _lj <language> <code> [cwd] — any language; jq does the quoting.
_lj() { jq -cn --arg l "$1" --arg c "$2" --arg d "${3:-$NONIDX}" \
    '{tool_name:"mcp__plugin_context-mode_context-mode__ctx_execute",tool_input:{language:$l,code:$c},cwd:$d}'; }
_assert_exit "find / blocks, repo not indexed"      2 "$(_lj shell 'find / -name Foo.pm 2>/dev/null')"
_assert_exit "find ~ after another command blocks"  2 "$(_lj shell 'ls; find ~ -name x')"
_assert_exit "find \$HOME blocks"                   2 "$(_lj shell 'find $HOME -name x')"
_assert_exit "find / in \$( ) blocks"               2 "$(_lj shell 'f="$(find / -name x)"; echo $f')"
_assert_exit "find / in local sh -c blocks"         2 "$(_lj shell 'bash -c "find / -name x"')"
_assert_exit "local find / after an ssh blocks"     2 "$(_lj shell 'ssh host uptime; find / -name x')"
_assert_exit "python subprocess find / blocks"      2 "$(_lj python 'import subprocess
subprocess.run("find / -name x", shell=True)')"
_assert_exit "python os.walk(/) blocks"             2 "$(_lj python 'import os
for r in os.walk("/"): pass')"
_assert_exit "batch find / blocks" 2 "$(jq -cn '{tool_name:"mcp__plugin_context-mode_context-mode__ctx_batch_execute",tool_input:{commands:[{label:"a",command:"ls"},{label:"b",command:"find / -name x"}]},cwd:"/tmp"}')"
_assert_exit "find / inside ssh"                   0 "$(_lj shell "ssh host 'ls; find / -name x'")"
_assert_exit "find / inside docker exec"           0 "$(_lj shell 'docker exec c sh -c "find / -name x"')"
_assert_exit "find / behind a kubectl variable"    0 "$(_lj shell '$K exec p -- find / -name x')"
_assert_exit "find / in an ssh heredoc"            0 "$(_lj shell "ssh host bash <<'E'
find / -name x
E")"
_assert_exit "python find / over ssh"              0 "$(_lj python 'import subprocess
K=["ssh","h"]
subprocess.run([*K,"find / -name x"])')"
_assert_exit "find / only mentioned in text"       0 "$(_lj shell 'echo "never run find / here"')"
_assert_exit "find / in a comment"                 0 "$(_lj shell '# find / is slow
ls')"
_assert_exit "bounded find ~ -maxdepth 2"          0 "$(_lj shell 'find ~ -maxdepth 2 -name x')"
_assert_exit "find in a named directory"           0 "$(_lj shell 'find /etc -name x')"
_assert_exit "cmm-exempt allows a disk scan"       0 "$(_lj shell 'find / -name x  # cmm-exempt')"
# _scan <expected exit> <language> <code> — the code is its own label.
_scan() { _assert_exit "$2: ${3//$'\n'/ / }" "$1" "$(_lj "$2" "$3")"; }
# A remote scan, whatever the inner language.
_scan 0 shell "docker exec c python3 -c \"import os; print(list(os.walk('/')))\""
_scan 0 shell $'ssh h python3 - <<\'E\'\nimport os\nlist(os.walk("/"))\nE'
# Only mentioned.
_scan 0 python $'# never os.walk("/")\nprint(1)'
_scan 0 shell "git log -S \"os.walk('/')\" --oneline"
_scan 0 shell 'ls  # find / is slow'
_scan 0 shell $'cat <<\'E\'\nnever run\nfind / here\nE'
_scan 0 shell 'echo never run find / here'
_scan 0 shell "echo 'slow (find / -name x)'"
_scan 0 javascript $'// find / is slow\nconsole.log(1)'
_scan 0 python $'import subprocess\nsubprocess.run(["ls"])\nprint("avoid find / here")'
# Other spellings of the same scan.
_scan 2 python 'import subprocess; subprocess.run(["find","/","-name","x"])'
_scan 2 python 'import subprocess; c = "find / -name x"; subprocess.run(c, shell=True)'
_scan 2 python $'import subprocess\ndef sh(c):\n    return subprocess.run(c, shell=True)\nsh("find / -name x")'
_scan 0 python $'import subprocess\ndef sh(c):\n    return subprocess.run(["ssh","h",c])\nsh("find / -name x")'
_scan 2 python 'import os; list(os.walk(os.path.expanduser("~")))'
_scan 2 python 'from pathlib import Path; list(Path.home().rglob("x"))'
_scan 2 javascript "execFileSync('find',['/','-name','x'])"
_scan 2 javascript "exec('find / -name x')"
_scan 0 javascript "execFileSync('ssh',['h','find / -name x'])"
_scan 2 shell 'find "$HOME" -name x'
_scan 2 shell 'find "/" -name x'
_scan 2 shell 'find -x / -name x'
_scan 2 shell 'sudo find / -name x'
_scan 2 shell 'x=1 timeout 60 find / -name x'
_scan 2 shell $'python3 - <<\'E\'\nimport os\nlist(os.walk("/"))\nE'
_scan 2 shell $'bash <<\'E\'\nfind / -name x\nE'
# A glob that lists one directory is bounded; ** is not.
_scan 0 python 'from pathlib import Path; list(Path.home().glob(".config/*.json"))'
_scan 0 python 'from pathlib import Path; list(Path("/").glob("etc/*.conf"))'
_scan 2 python 'from pathlib import Path; list(Path("/").glob("**/*.conf"))'
# -maxdepth belongs to its own command.
_scan 2 shell 'find / -name x; find . -maxdepth 1'
_scan 0 shell $'find / \\\n  -maxdepth 2 -name x'
_scan 2 shell $'# don\'t be slow\nfind / -name x'
# A heredoc ends at its marker, and embedded code that does not parse hides nothing.
_scan 2 shell $'python3 - <<\'E\'\nprint(1)\nE\nfind / -name x'
_scan 2 shell $'python3 -c "def"; find / -name x'
# A long unclosed string must not make the check hang.
_assert_exit "unclosed string of backslashes" 0 "$(_lj javascript "exec('$(printf '\\a%.0s' {1..2000})")"
# A helper is judged by what it runs, not by its name.
_scan 0 python $'import subprocess\ndef run(c):\n    return subprocess.run(["ssh","h",c])\nrun("find / -name x")'
_scan 0 python $'import subprocess\ndef run(c):\n    c = ["ssh","h",c]\n    return subprocess.run(c)\nrun("find / -name x")'
_scan 2 python $'import subprocess\ndef run(c):\n    return subprocess.run(c, shell=True)\nrun("find / -name x")'
_scan 0 javascript "const exec=c=>execFileSync('ssh',['h',c]); exec('find / -name x')"
_scan 0 javascript "conn.exec('find / -name x', cb)"
_scan 2 javascript "const {exec}=require('child_process'); exec('find / -name x')"
_scan 2 javascript "require('child_process').exec('find / -name x')"
_scan 0 javascript $'// execSync(\'find / -name x\')\nls()'
_scan 0 perl $'# system(\'find / -name x\')\nprint 1'
# The home directory written out in full.
_scan 2 shell "find $HOME -name x"
_scan 2 python "import os; list(os.walk('$HOME/'))"
_scan 0 shell "find $HOME/Sources/app -name x"
_scan 0 shell $'export HOME=$(mktemp -d)\nfind "$HOME" -type f'
# Perl, Ruby and PHP command quotes.
_scan 2 perl 'my $x = `find / -name x`;'
_scan 2 perl 'my $x = qx(find / -name x);'
_scan 2 perl "system('find','/','-name','x')"
_scan 2 ruby 'puts `find / -name x`'
_scan 0 perl 'my $x = `ssh h find / -name x`;'
_scan 2 bash 'find / -name x'
# Python import forms, and names with more than one meaning.
_scan 2 python 'import subprocess as sp; sp.run("find / -name x", shell=True)'
_scan 2 python 'from os import walk; list(walk("/"))'
_scan 2 python 'import os; list(os.walk(top="/"))'
_scan 2 python 'import glob; glob.glob("/**/x", recursive=True)'
_scan 0 python $'import os\np = "/tmp/x"\ndef f():\n    p = "/"\nlist(os.walk(p))'
_scan 0 python $'import os\nroot = "/"\ndef f(root):\n    return list(os.walk(root))\nf("src")'
_scan 0 python 'import os; r, d, f = next(os.walk("/"))'
_scan 2 shell 'sudo -u root find / -name x'
_scan 2 shell $'IFS=$\'\\\'\' read a\nfind / -name x'
_scan 0 shell 'find / -maxdepth 3 -name x'
_scan 2 shell 'find / -maxdepth 4 -name x'
_scan 0 python "from pathlib import Path; list(Path('$HOME').glob('.claude/**/*.md'))"
_scan 2 python 'from pathlib import Path; list(Path("/").glob("*/**/x"))'
_scan 0 python 'import glob; glob.glob("/**/x")'
_scan 2 shell $'HOME=/tmp/x npm ci\nfind ~ -name x'
_scan 2 shell 'echo HOME=$HOME; find ~ -name x'
_scan 0 shell $'HOME=/tmp/x\nfind ~ -name x'
_scan 0 php "\$ssh->exec('find / -name x');"
_scan 2 javascript "[1].map(x=>exec('find / -name x'))"
_scan 2 javascript "childProcess.exec('find / -name x')"
_assert_exit "long whitespace after exec" 0 "$(_lj javascript "exec$(printf '%40000s' '')x")"
_assert_stderr_contains "disk-scan message names the scan"        "$(_lj shell 'find / -name x')" 'whole-disk scan (find /)'
_assert_stderr_contains "disk-scan message says what to use"      "$(_lj shell 'find / -name x')" 'scope it to a directory and pass timeout='

echo "--- Python source search warns ---"
_PYS="import glob,re
for f in glob.glob('$FIX/src/*.ts'):
    re.search('MyFunc', open(f).read())"
_assert_warn   "python glob + regex over source"    "$(_lj python "$_PYS" "$FIX")" 'MyFunc'
_assert_warn   "python Path(...).rglob() over source" "$(_lj python "from pathlib import Path; import re
for f in Path('$FIX/src').rglob('*.ts'): re.search('MyFunc', f.read_text())" "$FIX")" 'MyFunc'
_assert_warn   "python running a multi-line shell grep" "$(_lj python "import subprocess
subprocess.run('''
cd $FIX && grep -rn MyFunc src
''', shell=True)" "$FIX")" 'MyFunc'
_assert_warn   "python search after an unrelated path" "$(_lj python "log=open('/tmp/out.txt','w')
$_PYS" "$FIX")" 'MyFunc'
_assert_silent "python search over non-code files"  "$(_lj python "${_PYS/\*.ts/*.log}" "$FIX")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
