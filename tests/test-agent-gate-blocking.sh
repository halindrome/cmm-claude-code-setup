#!/bin/bash
# test-agent-gate-blocking.sh — Tests for agent-cmm-gate.sh keyword enforcement
# Usage: bash tests/test-agent-gate-blocking.sh
# Exit: 0 = all pass, 1 = any failure
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HOOK="$SCRIPT_DIR/../hooks/project/agent-cmm-gate.sh"

# Hermetic: the gate now looks up agent definitions in the config dir, and a real
# agents/dev.md there would decide Test 1.
SCRATCH=$(mktemp -d -t cmm-agent-gate-XXXXXX)
trap 'rm -rf "$SCRATCH"' EXIT
export CLAUDE_CONFIG_DIR="$SCRATCH/cfg"
mkdir -p "$CLAUDE_CONFIG_DIR"
export CMM_AGENT_GATE_WAIT_SECS=0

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

# Note: the gate exempts prompts <300 chars with no code signals.
# Blocked tests use prompts with code signals (file/function/class/etc.) but no CMM keywords.

echo "--- Test 1: Prompt with code signals but no CMM keywords -> blocked (exit 2) ---"
_assert_exit "Test 1: code signals, no CMM keywords blocked" 2 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"Please review the function in this file and refactor the class method to fix the debug issue in the module"}}'

echo "--- Test 2: search_graph keyword -> allowed (exit 0) ---"
_assert_exit "Test 2: search_graph allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"Use search_graph to find the Handler class in the codebase"}}'

echo "--- Test 3: trace_path keyword -> allowed (exit 0) ---"
_assert_exit "Test 3: trace_path allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"scout","prompt":"Run trace_path on the main function to see callers"}}'

echo "--- Test 4: get_code_snippet keyword -> allowed (exit 0) ---"
_assert_exit "Test 4: get_code_snippet allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"qa","prompt":"Use get_code_snippet to read the SessionGate function source"}}'

echo "--- Test 5: index_repository keyword -> allowed (exit 0) ---"
_assert_exit "Test 5: index_repository allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"Call index_repository first to ensure the graph is current for this file"}}'

echo "--- Test 6: get_architecture keyword -> allowed (exit 0) ---"
_assert_exit "Test 6: get_architecture allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"Start by calling get_architecture to orient yourself in the codebase"}}'

echo "--- Test 7: detect_changes keyword -> allowed (exit 0) ---"
_assert_exit "Test 7: detect_changes allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"Run detect_changes to see the blast radius before modifying the function"}}'

echo "--- Test 8: Explore with code signals but no CMM keywords -> blocked (exit 2) ---"
_assert_exit "Test 8: Explore blocked without CMM keywords" 2 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"Look at the function in this file and refactor the class method"}}'

echo "--- Test 9: Plan with code signals but no CMM keywords -> blocked (exit 2) ---"
_assert_exit "Test 9: Plan blocked without CMM keywords" 2 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"Plan","prompt":"Plan the refactor of the function and class in this module"}}'

echo "--- Test 10: Explore with CMM keywords -> allowed (exit 0) ---"
_assert_exit "Test 10: Explore with get_architecture allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"Explore","prompt":"Use get_architecture to understand the codebase structure and search_graph to find the function"}}'

echo "--- Test 11: Plan with CMM keywords -> allowed (exit 0) ---"
_assert_exit "Test 11: Plan with trace_path allowed" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"Plan","prompt":"Use trace_path and get_architecture to analyze dependencies before planning the refactor"}}'

echo "--- Test 12: VBW agent type NO LONGER built-in exempt -> blocked (exit 2) ---"
# vbw:* was removed from the built-in exemption list; a project that still uses VBW
# must opt it back in via .claude/cmm-agent-passthrough.txt (see test-cmm-agent-passthrough.sh).
_assert_exit "Test 12: vbw:vbw-dev no longer exempt (blocked)" 2 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"vbw:vbw-dev","prompt":"Look at the function in this file and refactor the class method"}}'

echo "--- Test 13: claude-code-guide still exempt (exit 0) ---"
_assert_exit "Test 13: claude-code-guide exempt" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"claude-code-guide","prompt":"How do I configure hooks for this function in the file"}}'

echo "--- Test 14: cmm-exempt marker -> allowed regardless (exit 0) ---"
_assert_exit "Test 14: cmm-exempt marker bypasses gate" 0 \
    '{"tool_name":"Agent","tool_input":{"subagent_type":"dev","prompt":"Help me write a function to process the file class method # cmm-exempt"}}'

# --- Agent definition carries the preamble (the spawn prompt need not) ---
PROJ="$SCRATCH/proj"; mkdir -p "$PROJ/.claude/hooks" "$PROJ/.claude/agents" "$CLAUDE_CONFIG_DIR/agents"
cp "$HOOK" "$PROJ/.claude/hooks/agent-cmm-gate.sh"
cp -R "$SCRIPT_DIR/../hooks/project/lib" "$PROJ/.claude/hooks/lib" 2>/dev/null || true
PHOOK="$PROJ/.claude/hooks/agent-cmm-gate.sh"
GUIDED='---\nname: %s\n---\nUse search_graph and get_code_snippet, never grep.\n'
BARE='---\nname: %s\n---\nRead the files you need.\n'
printf -- "$GUIDED" impl > "$PROJ/.claude/agents/impl.md"
printf -- "$BARE" plain > "$PROJ/.claude/agents/plain.md"
printf -- "$GUIDED" gimpl > "$CLAUDE_CONFIG_DIR/agents/gimpl.md"
printf -- '---\nname: %s\ntools: Read, mcp__codebase-memory-mcp__search_graph\n---\nRead the files you need.\n' \
    granted > "$PROJ/.claude/agents/granted.md"
mkplugin() {  # dir, plugin name, agent name
    mkdir -p "$1/.claude-plugin" "$1/agents"
    printf '{"name":"%s"}' "$2" > "$1/.claude-plugin/plugin.json"
    printf -- "$GUIDED" "$3" > "$1/agents/$3.md"
}
mkplugin "$SCRATCH/inst" flowx impl
mkplugin "$SCRATCH/other" notflowy impl
mkplugin "$SCRATCH/dirplug" dirflow impl
mkdir -p "$CLAUDE_CONFIG_DIR/plugins"
printf '{"version":2,"plugins":{"flowx@mkt":[{"installPath":"%s"}],"flowy@mkt":[{"installPath":"%s"}]}}' \
    "$SCRATCH/inst" "$SCRATCH/other" > "$CLAUDE_CONFIG_DIR/plugins/installed_plugins.json"

CODE_PROMPT="Implement the fix in the function in this file and refactor the class method in the module"
_def() {  # label, expected, subagent_type
    local actual=0
    printf '{"tool_name":"Agent","tool_input":{"subagent_type":"%s","prompt":"%s"}}' "$3" "$CODE_PROMPT" \
        | bash "$PHOOK" >/dev/null 2>&1 || actual=$?
    if [ "$actual" -eq "$2" ]; then echo "PASS: $1"; PASS=$((PASS+1))
    else echo "FAIL: $1 (expected exit $2, got $actual)"; FAIL=$((FAIL+1)); fi
}
echo "--- Test 15-21: preamble in the agent definition ---"
_def "Test 15: project agent definition with CMM guidance allowed" 0 impl
_def "Test 16: project agent definition without guidance still blocked" 2 plain
_def "Test 17: global agent definition with CMM guidance allowed" 0 gimpl
_def "Test 18: installed plugin agent definition allowed" 0 flowx:impl
_def "Test 19: plugin.json name must match the prefix" 2 flowy:impl
_def "Test 20: unknown agent type still blocked" 2 nosuch:impl
_def "Test 21: path traversal in the type is not followed" 2 "flowx:../agents/impl"
_def "Test 21b: CMM tool grant in frontmatter only is not guidance" 2 granted

# --plugin-dir is read from the process tree. The wrapping shell keeps it in its argv.
actual=0
printf '{"tool_name":"Agent","tool_input":{"subagent_type":"dirflow:impl","prompt":"%s"}}' "$CODE_PROMPT" \
    | bash -c 'bash "$0" >/dev/null 2>&1; exit $?' "$PHOOK" --plugin-dir "$SCRATCH/dirplug" || actual=$?
if [ "$actual" -eq 0 ]; then echo "PASS: Test 22: --plugin-dir agent definition allowed"; PASS=$((PASS+1))
else echo "FAIL: Test 22: --plugin-dir agent definition allowed (got $actual)"; FAIL=$((FAIL+1)); fi
actual=0
printf '{"tool_name":"Agent","tool_input":{"subagent_type":"dirflow:impl","prompt":"%s"}}' "$CODE_PROMPT" \
    | bash "$PHOOK" >/dev/null 2>&1 || actual=$?
if [ "$actual" -eq 2 ]; then echo "PASS: Test 23: same type without --plugin-dir blocked"; PASS=$((PASS+1))
else echo "FAIL: Test 23: same type without --plugin-dir blocked (got $actual)"; FAIL=$((FAIL+1)); fi

# --- Only the definition Claude Code loads counts (test 24-34) ---
# Observed 2026-12-30: a cached agent-flow 0.1.4 with guidance exempted spawns of
# the newer version that had none.
echo "--- Test 24-34: a copy that is not loaded does not count ---"
bareplugin() { mkplugin "$1" "$2" "$3"; printf -- "$BARE" "$3" > "$1/agents/$3.md"; }
_dirspawn() {  # label, expected, subagent_type, plugin dir
    local actual=0
    printf '{"tool_name":"Agent","tool_input":{"subagent_type":"%s","prompt":"%s"}}' "$3" "$CODE_PROMPT" \
        | bash -c 'bash "$0" >/dev/null 2>&1; exit $?' "$PHOOK" --plugin-dir "$4" || actual=$?
    if [ "$actual" -eq "$2" ]; then echo "PASS: $1"; PASS=$((PASS+1))
    else echo "FAIL: $1 (expected exit $2, got $actual)"; FAIL=$((FAIL+1)); fi
}
bareplugin "$SCRATCH/newflowx" flowx impl
_dirspawn "Test 24: unguided --plugin-dir beats guided install" 2 flowx:impl "$SCRATCH/newflowx"
_dirspawn "Test 25: --plugin-dir of another plugin leaves the install in force" 0 flowx:impl "$SCRATCH/dirplug"

# The nearest claude bounds the walk: an outer claude's --plugin-dir is not ours.
_actual=0
printf '{"tool_name":"Agent","tool_input":{"subagent_type":"flowx:impl","prompt":"%s"}}' "$CODE_PROMPT" \
    | bash -c '(exec -a claude bash -c '\''bash "$0" >/dev/null 2>&1; exit $?'\'' "$0"); exit $?' \
        "$PHOOK" --plugin-dir "$SCRATCH/newflowx" || _actual=$?
if [ "$_actual" -eq 0 ]; then echo "PASS: Test 32: --plugin-dir above the nearest claude is ignored"; PASS=$((PASS+1))
else echo "FAIL: Test 32: --plugin-dir above the nearest claude is ignored (expected exit 0, got $_actual)"; FAIL=$((FAIL+1)); fi

mkmarket() { mkdir -p "$1/.claude-plugin"  # market dir, plugin, source
    printf '{"plugins":[{"name":"%s","source":"%s"}]}' "$2" "$3" > "$1/.claude-plugin/marketplace.json"; }
mkplugin "$SCRATCH/cache-old" live impl;  bareplugin "$SCRATCH/mktlive" live impl;       mkmarket "$SCRATCH/mktlive" live ./
bareplugin "$SCRATCH/cache-bare" sub impl; mkplugin "$SCRATCH/mktsub/plugins/sub" sub impl; mkmarket "$SCRATCH/mktsub" sub ./plugins/sub
mkplugin "$SCRATCH/cache-gone" gone impl
mkplugin "$SCRATCH/cache-gh" gh impl;     bareplugin "$SCRATCH/mktgh" gh impl;           mkmarket "$SCRATCH/mktgh" gh ./
mkplugin "$SCRATCH/scoped" scoped impl;   mkplugin "$SCRATCH/ours" ours impl
mkplugin "$SCRATCH/dup1" dup impl;        bareplugin "$SCRATCH/dup2" dup impl
python3 - "$SCRATCH" "$CLAUDE_CONFIG_DIR/plugins" "$PROJ" <<'PY'
import json, sys
s, d, proj = sys.argv[1:]
inst = lambda p, **k: [dict(installPath=f"{s}/{p}", **k)]
json.dump({"version": 2, "plugins": {
    "live@mlive": inst("cache-old"), "sub@msub": inst("cache-bare"), "gone@mgone": inst("cache-gone"),
    "gh@mgh": inst("cache-gh"), "scoped@m": inst("scoped", scope="project", projectPath=f"{s}/elsewhere"),
    "ours@m": inst("ours", scope="project", projectPath=proj),
    "dup@m1": inst("dup1"), "dup@m2": inst("dup2"),
}}, open(f"{d}/installed_plugins.json", "w"))
mk = lambda kind, p: {"source": {"source": kind, "path": f"{s}/{p}"}, "installLocation": f"{s}/{p}"}
json.dump({"mlive": mk("directory", "mktlive"), "msub": mk("directory", "mktsub"),
           "mgone": mk("directory", "nosuchdir"), "mgh": mk("github", "mktgh")},
          open(f"{d}/known_marketplaces.json", "w"))
PY
_def "Test 26: unguided directory-marketplace source beats guided cache" 2 live:impl
_def "Test 27: guided directory-marketplace source (subdir) beats unguided cache" 0 sub:impl
_def "Test 28: missing directory-marketplace source falls back to installPath" 0 gone:impl
_def "Test 29: non-directory marketplace uses installPath" 0 gh:impl
_def "Test 30: install scoped to another project is ignored" 2 scoped:impl
_def "Test 33: install scoped to this project counts" 0 ours:impl
_def "Test 34: with two installs, both must carry the guidance" 2 dup:impl
printf -- "$GUIDED" plain > "$CLAUDE_CONFIG_DIR/agents/plain.md"
_def "Test 31: unguided project definition shadows a guided global one" 2 plain

echo "--- Tests 35-78: guidance in a brief the prompt says to read ---"
mkdir -p "$SCRATCH/work"
echo "Use search_graph and trace_path." > "$SCRATCH/work/BRIEF.md"
echo "Be brief." > "$SCRATCH/work/plain.md"
_brief() { # <label> <exit> <prompt>
    _assert_exit "$1" "$2" "$(jq -cn --arg p "$3 Trace the function that computes this in the module." --arg d "$SCRATCH/work" \
        '{tool_name:"Agent",cwd:$d,tool_input:{subagent_type:"general-purpose",prompt:$p}}')"
}
_brief "Test 35: guided brief, absolute path" 0 "Read $SCRATCH/work/BRIEF.md first and follow it."
_brief "Test 36: guided brief, relative path in backticks" 0 'Follow the rules in `BRIEF.md`.'
_brief "Test 37: brief without guidance still blocked" 2 "Read $SCRATCH/work/plain.md first."
_brief "Test 38: missing brief still blocked" 2 "Read $SCRATCH/work/gone.md first."
_brief "Test 39: guided file only mentioned still blocked" 2 "Write your answers to $SCRATCH/work/BRIEF.md."
_brief "Test 40: told not to read it still blocked" 2 "Do not read BRIEF.md."
_brief "Test 41: second file named is the guided one" 0 "Read plain.md, then BRIEF.md."
_brief "Test 42: \$( ) in a path is not run" 2 "Read \$(touch $SCRATCH/pwned).md first."
[ ! -e "$SCRATCH/pwned" ] || { echo "FAIL: Test 42 executed prompt text"; FAIL=$((FAIL+1)); }
cp "$SCRATCH/work/BRIEF.md" "$SCRATCH/work/notes.txt"
_brief "Test 43: \"Don't read\" still blocked" 2 "Don't read BRIEF.md."
_brief "Test 44: curly apostrophe still blocked" 2 "Don’t read BRIEF.md."
_brief "Test 45: \"not read or follow\" still blocked" 2 "Do not read or follow BRIEF.md."
_brief "Test 46: \"not ever read\" still blocked" 2 "Do not ever read BRIEF.md."
_brief "Test 47: read-only is not an instruction to read" 2 "This read-only task has its answers in BRIEF.md."
_brief "Test 48: read in an earlier sentence does not count" 2 "Read the code. Your answers go in BRIEF.md."
_brief "Test 49: read one file, write to the guided one" 2 "Read src/a.py and write your answers to BRIEF.md."
_brief "Test 50: read/write is not an instruction to read" 2 "You have read/write access to BRIEF.md."
_brief "Test 51: a negation in an earlier sentence does not count" 0 "Do not edit code. Read BRIEF.md first."
_brief "Test 52: read a brief, write elsewhere" 0 "Read BRIEF.md and write your answers to out.md."
HOME="$SCRATCH/work" _brief "Test 53: ~ path" 0 "Read ~/BRIEF.md first."
_brief "Test 54: .txt brief" 0 "Read notes.txt first."
_brief "Test 55: bullet list of briefs" 0 $'Read these files first:\n\n- plain.md\n- `BRIEF.md`\n'
_brief "Test 56: numbered list of briefs" 0 $'Read these files first:\n1. plain.md\n2. BRIEF.md\n'
_brief "Test 57: sentence wrapped before the path" 0 $'Read the shared rules in\nBRIEF.md and follow them.'
_brief "Test 58: negation on an earlier line does not count" 0 $'Do not edit code\nRead BRIEF.md first.'
_brief "Test 59: wrapped negation still blocked" 2 $'Do not read\nBRIEF.md.'
_brief "Test 60: read in an earlier bullet does not count" 2 $'- Read the code\n- your answers go in BRIEF.md'
_brief "Test 61: read on an earlier line does not count" 2 $'Read the code\nYour answers go in BRIEF.md'
_brief "Test 62: read above a heading does not count" 2 $'Read the code\n\n## Output: BRIEF.md'
_brief "Test 63: \"never read\" still blocked" 2 "Never read BRIEF.md."
_brief "Test 64: \"cannot read\" still blocked" 2 "You cannot read BRIEF.md."
_brief "Test 65: \"no need to read\" still blocked" 2 "There is no need to read BRIEF.md."
_brief "Test 66: \"already read\" still blocked" 2 "I have already read BRIEF.md."
for _verb in write save append put add update edit create record; do
    _brief "Test 67: read, then $_verb to the guided file" 2 "Read the code and $_verb your answers in BRIEF.md."
done
_brief "Test 68: writing verb on a wrapped line still blocked" 2 $'Read the code and\nwrite your answers in BRIEF.md.'
_brief "Test 69: negation in an earlier bold bullet does not count" 0 $'- **Do not** edit code\n- **Read** BRIEF.md first'
_brief "Test 70: negation in an earlier bold line does not count" 0 $'**Do not edit any file.**\n**Read BRIEF.md first.**'
_brief "Test 71: negation in an earlier bold sentence does not count" 0 '**Do not edit any file.** **Read BRIEF.md first.**'
_brief "Test 72: negation above a blank line does not count" 0 $'Do not edit code\n\nread BRIEF.md'
_brief "Test 73: negation above a quoted line does not count" 0 $'Do not edit code\n> Read BRIEF.md'
_brief "Test 74: read in an earlier bullet, bold label" 2 $'- Read the code\n- **Output:** BRIEF.md'
_brief "Test 75: read above a blank line does not count" 2 $'Read the code\n\nanswers go in BRIEF.md'
_brief "Test 76: already, but not already read" 0 "The worktree is already set up, read BRIEF.md first."
_brief "Test 77: bold list of briefs" 0 $'Read these files first:\n* **plain.md**\n* **BRIEF.md**'
_brief "Test 78: wrapped inside an indented bullet" 0 $'- Read the shared\n  rules in BRIEF.md'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
