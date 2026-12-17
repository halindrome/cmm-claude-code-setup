#!/bin/bash
# ctx-execute-enforcer.sh — PreToolUse:Bash hook: block piped shell commands, redirecting them to ctx_execute.
# BLOCKING: exits 2 only when a command pipes its output (`cmd | head`, `| grep`, …). Everything
# else, sequencing (`&&`, `;`, newlines) included, is allowed (see "Pipe check" below for why).
# No-op when Context Mode is not installed (neither plugin-form NOR MCP-server-form detected)
# or not yet initialized for this session.
# Phase 57 G3: availability probe checks both install forms — ${CLAUDE_PLUGIN_ROOT} and
# ${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/cache/<marketplace>/context-mode/.claude-plugin/plugin.json (plugin form)
# as a fast-path before falling through to the legacy .mcp.json probe.
#
# Install: cp hooks/project/ctx-execute-enforcer.sh .claude/hooks/ && chmod +x .claude/hooks/ctx-execute-enforcer.sh
# Register in .claude/settings.json:
#   "hooks": { "PreToolUse": [{ "matcher": "Bash", "hooks": [{"type": "command", "command": "bash .claude/hooks/ctx-execute-enforcer.sh"}] }] }
# Matcher: PreToolUse:Bash

# --- Project root detection (shared library with /tmp cache) ---
_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" 2>/dev/null && pwd -P)"
if [ -f "$_LIB_DIR/project-root.sh" ]; then
  source "$_LIB_DIR/project-root.sh"
else
  # Fallback: inline detection (pre-optimization installs)
  PROJECT_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"
  if [ -n "$PROJECT_ROOT" ]; then
      _WALK="$PROJECT_ROOT"
      while true; do
          _PARENT="$(git -C "$_WALK" rev-parse --show-superproject-working-tree 2>/dev/null)"
          [ -z "$_PARENT" ] && break
          _WALK="$_PARENT"
      done
      PROJECT_ROOT="$_WALK"
  fi
  if [ -z "$PROJECT_ROOT" ]; then
      SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
      PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
  fi
  if [ -n "$PROJECT_ROOT" ]; then
      _GIT_DIR="$(git -C "$PROJECT_ROOT" rev-parse --git-dir 2>/dev/null)"
      _GIT_COMMON="$(git -C "$PROJECT_ROOT" rev-parse --git-common-dir 2>/dev/null)"
      [ "${_GIT_DIR:0:1}" != "/" ]    && _GIT_DIR="$PROJECT_ROOT/$_GIT_DIR"
      [ "${_GIT_COMMON:0:1}" != "/" ] && _GIT_COMMON="$PROJECT_ROOT/$_GIT_COMMON"
      if [ "$_GIT_DIR" != "$_GIT_COMMON" ]; then
          _MAIN_ROOT="$(cd "$_GIT_COMMON/.." 2>/dev/null && pwd -P)"
          [ -n "$_MAIN_ROOT" ] && PROJECT_ROOT="$_MAIN_ROOT"
      fi
  fi
  PROJECT_HASH=$(echo "$PROJECT_ROOT" | md5 -q 2>/dev/null || echo "$PROJECT_ROOT" | md5sum | awk '{print $1}')
fi

# --- Path Integrity Check ---
# Hooks are registered with absolute paths by setup.sh. If the project was moved or
# cloned without re-running setup.sh, BASH_SOURCE points to the old location while
# git resolves the actual current root — catch this mismatch early.
_SCRIPT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P 2>/dev/null)"
# A worktree outside its main checkout maps PROJECT_ROOT to that checkout (stable sentinel
# hash) but may carry its own install, so also accept the checkout's own root. Computed
# only on mismatch; a real move/clone still differs from both.
_SELF_ROOT=""
if [ -n "$_SCRIPT_ROOT" ] && [ "$_SCRIPT_ROOT" != "$PROJECT_ROOT" ]; then
    _SELF_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"
    while [ -n "$_SELF_ROOT" ]; do
        _PARENT="$(git -C "$_SELF_ROOT" rev-parse --show-superproject-working-tree 2>/dev/null)"
        [ -z "$_PARENT" ] && break
        _SELF_ROOT="$_PARENT"
    done
fi
if [ -n "$_SCRIPT_ROOT" ] && [ -n "$PROJECT_ROOT" ] && [ "$_SCRIPT_ROOT" != "$PROJECT_ROOT" ] && [ "$_SCRIPT_ROOT" != "$_SELF_ROOT" ]; then
    echo "cmm-hooks: path mismatch — hooks registered for '$_SCRIPT_ROOT' but git root is '$PROJECT_ROOT'."
    echo "Project was moved or cloned. Re-run: bash setup.sh --project --force"
    exit 2
fi

# --- Input Parsing ---
INPUT=$(cat)
COMMAND=$(echo "$INPUT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('tool_input',{}).get('command',''))" 2>/dev/null || echo "")

# If parsing failed or command is empty, do not block — fail open to avoid spurious hook errors
[ -z "$COMMAND" ] && exit 0

# --- Context Mode Detection (shared library) ---
# The probe verifies context-mode is LOADABLE, not merely present on disk:
# a plugin whose registered installPath does not resolve here (the devcontainer
# bind-mount case) registers no ctx_* tools, and this hook must not mandate a
# tool that does not exist. See hooks/lib/context-mode-detect.sh.
_CM_LIB=""
for _d in "$(dirname "${BASH_SOURCE[0]}")/lib" "$(dirname "${BASH_SOURCE[0]}")/../lib"; do
    [ -f "$_d/context-mode-detect.sh" ] && { _CM_LIB="$_d/context-mode-detect.sh"; break; }
done
if [ -n "$_CM_LIB" ]; then
    source "$_CM_LIB"
    detect_context_mode "$PROJECT_ROOT" "/tmp/ctx-enforcer-${PROJECT_HASH}"
else
    # Partial install (lib missing) — fail open rather than enforce blindly.
    # Re-run: bash setup.sh --project --force
    exit 0
fi

# No-op if Context Mode is not installed
if [ "$CONTEXT_MODE_INSTALLED" -eq 0 ]; then
    exit 0
fi

# --- Context Mode Liveness Check (deadlock prevention + dead-server fail-open) ---
# The sentinel carries a VERDICT, not merely existence. Two writers, two meanings:
#
#   "ready" — cmm-session-start.sh, from detect_context_mode's on-disk check.
#             OPTIMISTIC. Presence on disk is NOT proof the MCP registered: while
#             Claude Code re-extracts the plugin cache, installPath exists but the
#             server never starts. Enforcing on "ready" is what wedged a session
#             for 24 minutes — every Bash call blocked, redirected to ctx_* tools
#             that were never registered, with no escape hatch.
#
#   "live"  — context-mode-sentinel-writer.sh, PostToolUse on a real ctx_* call.
#             The server answered, so the tools provably exist.
#
# Enforce only on "live", and only while it is fresh. Every ctx_* call rewrites
# the file, so a server that dies mid-session goes stale and enforcement lifts
# within the TTL instead of wedging the session until restart.
#
# Trade-off, stated plainly: enforcement does not arm until the first successful
# ctx_* call of a session. That is the point — a hook must not mandate a tool it
# has never seen work. Same rule as hooks/lib/context-mode-detect.sh.
#
# MEASUREMENT NOTE (2026-09-04): an unarmed exit 0 is indistinguishable in the
# transcript from an armed hook that chose to allow the command. Both leave no
# trace, so scripts/analyze-enforcement.py scores an unarmed window as "the hook
# did not fire" and its COVERAGE number silently mixes the two. Observed in a
# real session: 13 of 20 post-install Bash calls ran while unarmed, reported as
# 16.7% coverage. That is the exact failure analyze-antipatterns.py's own
# docstring warns about — a check that never ran, reporting clean. Record the
# reason so the two are separable after the fact. Counter only: emitting to
# stderr here would inject noise into every allowed Bash call.
_unarmed() {
    bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "bash_unarmed" "$1" 2>/dev/null || true
    exit 0
}
CONTEXT_MODE_SENTINEL="/tmp/context-mode-ready-${PROJECT_HASH}"
CONTEXT_MODE_TTL_MIN="${CTX_ENFORCER_TTL_MIN:-30}"
[ -f "$CONTEXT_MODE_SENTINEL" ] || _unarmed absent
grep -q '^live$' "$CONTEXT_MODE_SENTINEL" 2>/dev/null || _unarmed notlive
[ -n "$(find "$CONTEXT_MODE_SENTINEL" -mmin "-${CONTEXT_MODE_TTL_MIN}" 2>/dev/null)" ] || _unarmed stale

# --- Bypass Marker ---
# Internal bypass marker — undocumented, for operator use only.
if echo "$COMMAND" | grep -q "ctx-exempt"; then
    exit 0
fi

# --- run_in_background (before the pipe check) ---
# Claude Code streams a background command's output to a task file, so it never
# enters the conversation. Sandboxing it buys nothing, and redirecting a
# long-running process (a dev server, a test suite) into ctx_execute fights the
# user's intent -- observed 2026-09-04: `ng serve` took five blocked calls to
# start, and the FIRST attempt already carried run_in_background=true.
#
# This must run BEFORE the pipe check. Background commands are often piped --
# `make … 2>&1 | tee run.log` -- and a pipe cannot cost context when no output
# reaches the conversation. When this exemption sat after the old compound
# check it was unreachable for them: replaying 45 days of transcripts, 502 of 1,254
# background calls were blocked as compound. A blocked full test suite was then
# re-run through ctx_execute with timeout=600000 and died at the 10-minute cap.
#
# Monitor (2026-11-25): Claude Code fires Bash-matcher hooks on Monitor calls too.
# A Monitor's stdout is an event stream that wakes the model per line -- ctx_execute
# cannot substitute for it, and its canonical shapes (`while true; ...; sleep`,
# `until ...`) are compound by design. Over 21 days 754 of 809 Monitor calls were
# blocked here with advice that could not be followed.
_BG=$(printf '%s' "$INPUT" | python3 -c 'import sys,json
try: d=json.load(sys.stdin)
except Exception: print(""); raise SystemExit
if d.get("tool_name") == "Monitor": print("monitor")
elif d.get("tool_input",{}).get("run_in_background") is True: print("background")' 2>/dev/null)
if [ -n "$_BG" ]; then
    bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "bash-exempt" "$_BG" 2>/dev/null || true
    exit 0
fi

# --- Pipe check: the one thing this hook still blocks ---
# Until 2026-12-17 this hook was an allowlist: every Bash command not on it was
# blocked and sent to ctx_execute, and every compound (`a && b`, `a; b`) was
# blocked before the allowlist could see it. Measured over 30 days (1,543
# transcripts, 142k calls) that cost more than it saved:
#   - 3,342 "route through ctx_execute" blocks. Of the 1,605 retried in
#     ctx_execute, 62 (4%) reached search mode; 758 still returned >5KB raw,
#     because the retry carried no intent=. Most of the rest were small outputs
#     Bash would have returned unchanged.
#   - 2,803 compound blocks, 66% of them plain sequencing (`&&`, `;`, newline)
#     of commands that were each allowed on their own, and some only because
#     `2>&1` contains a `&`.
#   - Per call, redirecting saved ~32k re-read tokens on average (capped at the
#     next compaction) against ~201k re-read by the blocked turn's retry.
# So Bash is allowed by default. What large output still needs, an intent=, is
# now supplied without a turn by ctx-default-intent.sh on ctx_execute.
#
# PIPES stay blocked, deliberately. `cmd | head`, `| tail`, `| grep` decide the
# output's shape before anyone has seen it; when the guess is wrong the agent
# re-runs the command. Whether that rule earns its turns is an open question
# with its own measurement -- this change does not touch it. ctx-payload-guard.sh
# applies the same rule inside ctx_execute payloads.
#
# Quote-awareness: quoted spans and QUOTED here-doc bodies are removed before the
# scan, so `git commit -m "a | b"` and `cat > f <<'EOF' … a | b … EOF` are not
# pipes. An UNQUOTED here-doc keeps its body (it expands `$(…)`), so a pipe in it
# still counts: fail-closed. Falls back to the raw command if python3 is absent.
_ORIG_COMMAND="$COMMAND"
_OPCHECK=$(COMMAND="$COMMAND" python3 <<'PY' 2>/dev/null
import os, re, sys
c = os.environ.get("COMMAND", "")

def strip_quoted_heredocs(text):
    lines = text.split("\n")
    out, i = [], 0
    while i < len(lines):
        m = re.search(r"""<<-?\s*(['"])(\w+)\1""", lines[i])
        if not m:
            out.append(lines[i]); i += 1; continue
        term = m.group(2)
        # Keep the line minus the heredoc operator; drop the body.
        out.append(lines[i][:m.start()] + lines[i][m.end():])
        i += 1
        # A terminator must be alone on its line; anything else continues the body.
        while i < len(lines) and lines[i].strip() != term:
            i += 1
        if i < len(lines):
            i += 1          # consume the terminator itself
    return "\n".join(out)

c = strip_quoted_heredocs(c)
c = re.sub(r"'[^']*'", "", c, flags=re.S)
c = re.sub(r'"[^"]*"', "", c, flags=re.S)
# `||` is sequencing, not a pipe.
c = c.replace("||", "  ")
sys.stdout.write(c)
PY
) || _OPCHECK="$COMMAND"

if [[ "$_OPCHECK" != *"|"* ]]; then
    bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "bash-exempt" "default" 2>/dev/null || true
    exit 0
fi

bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "bash-compound" 2>/dev/null || true
# A bare code="..." placeholder is where the laundering happens: the agent
# refills it with the original command, truncating pipe and all. Measured
# 2026-09-03: of 1,501 blocked Bash calls that escalated into a ctx_* call,
# 252 carried the identical `| head -N` into the sandbox. When the command
# carries a truncation, name the stripped replacement concretely instead.
# Truncating pipes only: stripping a stdout redirect needs ctx-payload-guard's
# authoring and read-back exemptions (tried in b9cc572, reverted), so a redirect
# is left for the guard's own message to fix.
_SUGGEST=$(printf '%s' "$_ORIG_COMMAND" | sed -E 's/[[:space:]]*\|[[:space:]]*(head|tail)[^|;&]*//g')
if [ "$_SUGGEST" != "$_ORIG_COMMAND" ]; then
    _OPT="  mcp__plugin_context-mode_context-mode__ctx_execute(language=\"shell\", code=\"$_SUGGEST\", intent=\"<what you are looking for>\")
The truncating pipe is dropped on purpose: ctx_execute indexes the FULL output
and returns only the sections matching intent=, so capping it first discards
data for no context saving. Re-adding it will be blocked by ctx-payload-guard."
else
    _OPT="  mcp__plugin_context-mode_context-mode__ctx_execute(language=\"shell\", code=\"$_ORIG_COMMAND\", intent=\"<what you are looking for>\")"
fi
cat >&2 <<PIPED
BLOCKED: Piped shell command -- run it through ctx_execute instead.

Detected:
  $_ORIG_COMMAND

A pipe into head/tail/grep/awk shapes the output before you have seen it; when
the guess is wrong the command has to run again. Run it once, unfiltered, and
ask questions of the indexed output instead:
$_OPT
Sequencing (\`&&\`, \`;\`, newlines) is allowed in Bash; only the pipe is not.
If this is a source-code search, prefer search_code / search_graph (CMM) over ctx_execute.
PIPED
exit 2
