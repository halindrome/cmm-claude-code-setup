#!/bin/bash
# test-cmm-agent-preamble.sh — Tests for the reusable CMM/ctx subagent preamble asset,
# the agent-cmm-gate DRY emission + inline fallback, the strengthened SubagentStart
# injection, and the docs that explain why the preamble is needed despite hooks
# reaching subagents (reach is solved; adoption is not — measured 2026-09-03).
# Usage: bash tests/test-cmm-agent-preamble.sh
# Exit: 0 = all pass, 1 = any failure
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
ASSET="$ROOT/skills/cmm-agent-preamble/SKILL.md"
GATE="$ROOT/hooks/project/agent-cmm-gate.sh"
STARTUP="$ROOT/hooks/project/subagent-cmm-startup.sh"

PASS=0; FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
_has() { # _has <label> <file> <substring>
  if grep -qF -- "$3" "$2"; then pass "$1"; else fail "$1 (missing: $3)"; fi
}
_lacks() { # _lacks <label> <file> <substring>
  if grep -qF -- "$3" "$2"; then fail "$1 (still present: $3)"; else pass "$1"; fi
}

echo "--- Asset exists and is well-formed ---"
if [ -f "$ASSET" ]; then pass "asset present: skills/cmm-agent-preamble/SKILL.md"; else fail "asset missing"; fi
_has "asset has 'copy from here' marker"  "$ASSET" "--- copy from here ---"
_has "asset has 'copy to here' marker"    "$ASSET" "--- copy to here ---"

echo "--- Asset copy-region carries the required tool vocabulary ---"
# Extract only the pasteable region and assert the key tool names are inside it.
REGION="$(awk '/^--- copy from here ---$/{f=1;next} /^--- copy to here ---$/{f=0} f' "$ASSET")"
for tok in search_graph get_code_snippet trace_path get_architecture query_graph search_code \
           ctx_execute ctx_batch_execute ctx_search; do
  if printf '%s' "$REGION" | grep -qF "$tok"; then
    pass "copy-region contains $tok"
  else
    fail "copy-region missing $tok"
  fi
done

echo "--- Gate emits the asset copy-region (installed layout) and blocks (exit 2) ---"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/hooks" "$TMP/skills/cmm-agent-preamble"
cp "$GATE" "$TMP/hooks/agent-cmm-gate.sh"
cp "$ASSET" "$TMP/skills/cmm-agent-preamble/SKILL.md"
NOKW='{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"refactor the function in this file and the class method to fix a debug issue in the module"}}'
rc=0
# Empty config dir: the asset must come from the installed layout, not a real
# global install on the machine running the test.
OUT="$(echo "$NOKW" | CLAUDE_CONFIG_DIR="$TMP/nocfg" bash "$TMP/hooks/agent-cmm-gate.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 2 ]; then pass "gate blocks missing-keyword prompt (exit 2)"; else fail "gate exit expected 2, got $rc"; fi
if printf '%s' "$OUT" | grep -qF "search_graph" && printf '%s' "$OUT" | grep -qF "ctx_execute"; then
  pass "gate emitted preamble tool vocabulary from asset"
else
  fail "gate did not emit preamble tool vocabulary"
fi
# A line only the asset carries (the inline fallback lacks it) proves the asset was read.
if printf '%s' "$OUT" | grep -qF 'REQUIRED `project=`'; then pass "gate read the installed skills/ asset"; else fail "gate did not read skills/cmm-agent-preamble/SKILL.md"; fi
if printf '%s' "$OUT" | grep -qiF "bypass this gate" || printf '%s' "$OUT" | grep -qiF "bypass"; then
  pass "gate warns Workflow agent() prompts bypass it"
else
  fail "gate missing Workflow-bypass warning"
fi
# Measured 2026-09-03: hooks DO fire inside subagents; the message must not say otherwise.
if printf '%s' "$OUT" | grep -qiF "reach inside"; then
  fail "gate repeats disproven 'hooks do not reach inside a subagent' claim"
else
  pass "gate does not claim hooks miss subagents"
fi

echo "--- Gate inline fallback fires when the asset is absent ---"
mkdir -p "$TMP/bare/hooks"
cp "$GATE" "$TMP/bare/hooks/agent-cmm-gate.sh"   # no sibling ../skills asset
rc=0
OUT2="$(echo "$NOKW" | CLAUDE_CONFIG_DIR="$TMP/nocfg" bash "$TMP/bare/hooks/agent-cmm-gate.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 2 ]; then pass "fallback blocks (exit 2)"; else fail "fallback exit expected 2, got $rc"; fi
if printf '%s' "$OUT2" | grep -qF "Copy-paste" && printf '%s' "$OUT2" | grep -qF "search_graph"; then
  pass "fallback emits inline copy-paste block"
else
  fail "fallback missing inline block"
fi
# The asset-only marker must be absent, or the "fallback" run actually found an asset.
if printf '%s' "$OUT2" | grep -qF 'REQUIRED `project=`'; then fail "fallback run found an asset (layout not isolated)"; else pass "fallback run used the inline block, not an asset"; fi

echo "--- Gate reads the preamble skill from the global config when no sibling asset exists ---"
# Project installs skip a skill the global install already provides, so this is
# the path most project-installed gates take.
mkdir -p "$TMP/cfg/skills/cmm-agent-preamble"
cp "$ASSET" "$TMP/cfg/skills/cmm-agent-preamble/SKILL.md"
rc=0
OUT3="$(echo "$NOKW" | CLAUDE_CONFIG_DIR="$TMP/cfg" bash "$TMP/bare/hooks/agent-cmm-gate.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 2 ]; then pass "global-skill gate blocks (exit 2)"; else fail "global-skill gate exit expected 2, got $rc"; fi
if printf '%s' "$OUT3" | grep -qF 'REQUIRED `project=`'; then pass "gate read \$CLAUDE_CONFIG_DIR/skills/cmm-agent-preamble/SKILL.md"; else fail "gate did not read the global preamble skill"; fi

echo "--- Gate still ALLOWS a prompt that already references CMM tools (exit 0) ---"
rc=0
echo '{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"Use search_graph to find the Handler class"}}' \
  | bash "$TMP/hooks/agent-cmm-gate.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "CMM-referencing prompt allowed (exit 0)"; else fail "expected exit 0, got $rc"; fi

echo "--- SubagentStart injection strengthened but preserves Skill activations ---"
_has "startup: adds concrete CMM tool mandate"   "$STARTUP" "use it for all code navigation"
_has "startup: adds ctx routing mandate"         "$STARTUP" "ctx_batch_execute"
_has "startup: preserves cmm-rules Skill call"   "$STARTUP" "Invoke Skill('cmm-rules')"
_has "startup: preserves ctx-rules Skill call"   "$STARTUP" "Invoke Skill('ctx-rules')"

echo "--- Docs explain the real limitation and point at the asset ---"
# Measured 2026-09-03: PreToolUse hooks DO fire inside subagents on every CC version
# 2.1.175-2.1.260. The old assertions pinned the disproven #34692 claim; these pin the
# corrected wording so the rewrite cannot silently regress.
_has "cmm-rules: states hooks do fire in subagents" "$ROOT/skills/cmm-rules/SKILL.md" "**do** fire inside subagents"
_has "cmm-rules: scopes bypass to the spawn gate"   "$ROOT/skills/cmm-rules/SKILL.md" "agent-cmm-gate.sh"
_has "cmm-rules: justifies preamble on adoption"    "$ROOT/skills/cmm-rules/SKILL.md" "**zero** CMM calls"
_has "cmm-rules: points at preamble asset"       "$ROOT/skills/cmm-rules/SKILL.md" "skills/cmm-agent-preamble"
_has "ctx-rules: states hooks do fire in subagents" "$ROOT/skills/ctx-rules/SKILL.md" "**do** fire for tool calls"
_has "ctx-rules: points at preamble asset"       "$ROOT/skills/ctx-rules/SKILL.md" "skills/cmm-agent-preamble"
_has "preamble: states hooks do reach the agent"    "$ASSET" "Hooks **do** reach inside a running subagent"
_lacks "cmm-rules: stale #34692 claim removed"   "$ROOT/skills/cmm-rules/SKILL.md" "34692"
_lacks "ctx-rules: stale #34692 claim removed"   "$ROOT/skills/ctx-rules/SKILL.md" "34692"
_lacks "preamble: stale #34692 claim removed"    "$ASSET" "34692"
_has "README: references preamble asset"         "$ROOT/README.md" "skills/cmm-agent-preamble"
_has "README: notes Workflow bypass"             "$ROOT/README.md" "bypass"
# CONTRIBUTING carried the same stale claim ("SubagentStart hooks cannot
# intercept tool calls inside the subagent") and was corrected by WS3, but
# nothing pinned it — absence of a pin is how a correction silently regresses.
# Pin the POSITIVE claim, not the absence of a phrase. "cannot intercept tool
# calls" still appears there and is correct in its own sentence — SubagentStart
# is a startup hook and genuinely cannot; what was wrong was concluding that
# PreToolUse therefore does not reach the subagent either. Banning the phrase
# would forbid a true statement.
_lacks "CONTRIBUTING: stale #34692 claim removed" "$ROOT/CONTRIBUTING.md" "34692"
_has "CONTRIBUTING: states PreToolUse does fire in subagents" \
  "$ROOT/CONTRIBUTING.md" "**do** fire on tool calls made inside a subagent"
_has "CONTRIBUTING: scopes the bypass to the spawn gate" \
  "$ROOT/CONTRIBUTING.md" "agent-cmm-gate.sh"

echo "--- Always-loaded rules stay lean; detail lives in the skills ---"
for r in cmm-rules ctx-rules; do
  sz=$(wc -c < "$ROOT/rules/$r.md")
  if [ "$sz" -le 3072 ]; then pass "rules/$r.md is lean ($sz bytes)"; else fail "rules/$r.md is $sz bytes (> 3 KB) — move detail to skills/$r"; fi
  _has "rules/$r.md points at Skill('$r')" "$ROOT/rules/$r.md" "Skill('$r')"
done
_has "rules/cmm-rules.md points at Skill('cmm-agent-preamble')" "$ROOT/rules/cmm-rules.md" "Skill('cmm-agent-preamble')"
# The size cap invites trimming; these lines must survive it. Each prevents a
# call that otherwise fails, or a wrong conclusion drawn from a valid result.
_has "rules/cmm-rules.md keeps: project= required"     "$ROOT/rules/cmm-rules.md" '`project=` is required'
_has "rules/cmm-rules.md keeps: search_code pattern="  "$ROOT/rules/cmm-rules.md" '`search_code` takes `pattern=`'
_has "rules/cmm-rules.md keeps: trace_path direction"  "$ROOT/rules/cmm-rules.md" 'direction="inbound"'
_has "rules/cmm-rules.md keeps: empty result note"     "$ROOT/rules/cmm-rules.md" "empty result is not a missing index"
_has "rules/cmm-rules.md keeps: worktree note"         "$ROOT/rules/cmm-rules.md" "is its own project"
_has "rules/ctx-rules.md keeps: ctx_search first"      "$ROOT/rules/ctx-rules.md" "ctx_search(queries="
_has "rules/ctx-rules.md keeps: head/tail guidance"    "$ROOT/rules/ctx-rules.md" '`| head`'
_has "rules/ctx-rules.md keeps: guessed failure string" "$ROOT/rules/ctx-rules.md" "failure string you guessed"
_has "rules/ctx-rules.md keeps: zsh is not bash"       "$ROOT/rules/ctx-rules.md" "runs \`\$SHELL\` (zsh), not bash"
if [ -e "$ROOT/rules/cmm-agent-preamble.md" ]; then fail "preamble still ships as an always-loaded rule"; else pass "preamble no longer ships as a rule"; fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
