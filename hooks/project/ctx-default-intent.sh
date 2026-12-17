#!/bin/bash
# ctx-default-intent.sh — PreToolUse on ctx_execute: give a shell payload with no intent= a default one.
# NON-BLOCKING: always exits 0. Rewrites the call through hookSpecificOutput.updatedInput; never denies.
#
# Install: cp hooks/project/ctx-default-intent.sh .claude/hooks/ && chmod +x .claude/hooks/ctx-default-intent.sh
# Register in .claude/settings.json as its OWN matcher entry (merge_settings_json dedups on basename):
#   "hooks": { "PreToolUse": [{
#     "matcher": "mcp__plugin_context-mode_context-mode__ctx_execute|mcp__context-mode__ctx_execute",
#     "hooks": [{"type": "command", "command": "bash .claude/hooks/ctx-default-intent.sh"}] }] }
#
# WHY: ctx_execute only keeps a large output out of context when the call carries
#   intent=. Without it, the output comes back raw, the same bytes Bash would have
#   returned. Measured over 30 days (2026-12-17): 85% of ctx_execute calls had no
#   intent, and 2,597 no-intent shell calls returned more than 5KB raw. A default
#   intent switches exactly those to search mode, and costs nothing when the output
#   is small (under the 5KB threshold, intent= changes nothing). Blocking a call to
#   demand an intent would cost a turn each time; rewriting it costs none.
#
# SCOPE, deliberately narrow:
#   - language shell only. A python/js payload prints what its author wrote, so its
#     shape is known; flipping a deliberate 8KB report into search mode would force
#     a follow-up ctx_search turn to read it.
#   - ctx_execute only. ctx_batch_execute already requires queries; ctx_execute_file
#     runs author-written code over a file (same argument as python).
#   - skipped when permission_mode is "auto": auto mode reviews the input the model
#     wrote, and may deny a call whose input a hook changed afterwards (Bash, Monitor
#     and the edit tools are exempt from that, MCP tools are not). A denial is the
#     extra turn this hook exists to avoid.
#
# updatedInput REPLACES the whole input, so every original field is echoed back.
# No permissionDecision is set: the call still goes through normal permission rules.

INPUT=$(cat 2>/dev/null)
[ -z "$INPUT" ] && exit 0

OUT=$(printf '%s' "$INPUT" | python3 -c '
import json, sys
DEFAULT = "errors, failures, warnings, exit status, and the final result or summary"
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit
if not str(d.get("tool_name", "")).endswith("__ctx_execute"):
    raise SystemExit
if d.get("permission_mode") == "auto":
    raise SystemExit
ti = d.get("tool_input")
if not isinstance(ti, dict) or ti.get("language") not in ("shell", "bash", "sh", "zsh"):
    raise SystemExit
if str(ti.get("intent") or "").strip():
    raise SystemExit
new = dict(ti)
new["intent"] = DEFAULT
print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "updatedInput": new}}))
' 2>/dev/null)

if [ -n "$OUT" ]; then
    bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "ctx_intent_default" "shell" 2>/dev/null || true
    printf '%s\n' "$OUT"
fi
exit 0
