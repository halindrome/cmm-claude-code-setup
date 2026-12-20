#!/bin/bash
# test-user-prompt-submit-skill-nudge.sh — Tests for user-prompt-submit-skill-nudge.sh
# Usage: bash tests/test-user-prompt-submit-skill-nudge.sh
# Exit: 0 = all pass, 1 = any failure
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOOK="$SCRIPT_DIR/../hooks/global/user-prompt-submit-skill-nudge.sh"

PASS=0; FAIL=0

# _assert LABEL EXPECTED_EXIT EXPECTED_STDOUT_CONTAINS EXPECT_STDOUT_EMPTY JSON
_assert() {
    local label="$1" expected_exit="$2" expected_contains="$3" expect_empty="$4" json="$5"
    local actual_exit=0 stdout_out=""
    stdout_out=$(echo "$json" | bash "$HOOK" 2>/dev/null) || actual_exit=$?
    if [ "$actual_exit" -ne "$expected_exit" ]; then
        echo "FAIL: $label — exit $actual_exit (expected $expected_exit)"
        FAIL=$((FAIL+1))
        return
    fi
    if [ "$expect_empty" = "1" ]; then
        if [ -n "$stdout_out" ]; then
            echo "FAIL: $label — expected empty stdout, got: $stdout_out"
            FAIL=$((FAIL+1))
        else
            echo "PASS: $label"
            PASS=$((PASS+1))
        fi
    else
        if echo "$stdout_out" | grep -qF "$expected_contains"; then
            echo "PASS: $label"
            PASS=$((PASS+1))
        else
            echo "FAIL: $label — expected stdout to contain '$expected_contains', got: $stdout_out"
            FAIL=$((FAIL+1))
        fi
    fi
}

# Bail out early if hook is missing
if [ ! -f "$HOOK" ]; then
    echo "ERROR: Hook not found: $HOOK"
    exit 1
fi

echo "--- Test a: code-navigation prompt 'find the function' -> emits Invoke Skill ---"
_assert "a) 'find the function' -> stdout contains Invoke Skill" \
    0 "Invoke Skill" 0 \
    '{"prompt":"find the function that parses tokens"}'

echo "--- Test b: code-navigation prompt 'what calls parse' -> emits Invoke Skill ---"
_assert "b) 'what calls parse' -> stdout contains Invoke Skill" \
    0 "Invoke Skill" 0 \
    '{"prompt":"what calls parse in this codebase"}'

echo "--- Test c: non-navigation prompt 'update the README' -> stdout empty ---"
_assert "c) 'update the README' -> stdout empty" \
    0 "" 1 \
    '{"prompt":"update the README with the new install steps"}'

echo "--- Test d: empty stdin -> exit 0, no output ---"
_assert "d) empty stdin -> silent exit 0" \
    0 "" 1 \
    ""

echo "--- Test e: malformed JSON -> exit 0, no output ---"
_assert "e) malformed JSON -> silent exit 0" \
    0 "" 1 \
    "not json at all"

echo "--- Test f: once per session_id ---"
export TMPDIR; TMPDIR=$(mktemp -d); trap 'rm -rf "$TMPDIR"' EXIT
_assert "f1) first prompt in session s1 -> nudge" \
    0 "Invoke Skill" 0 \
    '{"session_id":"s1","prompt":"find the parser"}'
_assert "f2) task-notification wake-up in s1 -> silent (already nudged)" \
    0 "" 1 \
    '{"session_id":"s1","prompt":"<task-notification>search finished</task-notification>"}'
_assert "f3) a different session s2 -> nudge" \
    0 "Invoke Skill" 0 \
    '{"session_id":"s2","prompt":"trace the call chain"}'
_assert "f4) non-navigation prompt does not use up s3's nudge" \
    0 "" 1 \
    '{"session_id":"s3","prompt":"update the README"}'
_assert "f5) ...so s3's first navigation prompt still nudges" \
    0 "Invoke Skill" 0 \
    '{"session_id":"s3","prompt":"where is the parser"}'
_assert "f6) path-like session_id is not used as a file name" \
    0 "Invoke Skill" 0 \
    '{"session_id":"../../x","prompt":"find it"}'

echo ""
echo "=============================================="
echo "Results: $PASS passed, $FAIL failed"
echo "=============================================="
[ "$FAIL" -eq 0 ]
