#!/bin/bash
# test-dedupe-global.sh — project install must not duplicate what the global install loads
# Covers dedupe_project_against_global (via --dedupe-global and --project):
# identical rules removed, drifted/tracked kept; global-hook registrations dropped
# only when the global one matches event+matcher and its script is byte-identical
# to the project copy — with CLAUDE_CONFIG_DIR unset in the installer's shell.
# Usage: bash tests/test-dedupe-global.sh    Exit: 0 = all pass, 1 = any failure

set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SETUP="$REPO_ROOT/setup.sh"
PASS=0; FAIL=0
_assert() { local l="$1"; shift; if "$@" >/dev/null 2>&1; then echo "PASS: $l"; PASS=$((PASS+1)); else echo "FAIL: $l"; FAIL=$((FAIL+1)); fi; }
_not() { ! "$@"; }

T=$(mktemp -d -t cmm-dedupe-XXXXXX); trap 'rm -rf "$T"' EXIT
# Fake HOME, no CLAUDE_CONFIG_DIR: detect_config_dir falls back to $HOME/.claude,
# and the global registrations' literal ${CLAUDE_CONFIG_DIR} must still resolve.
H="$T/home"; CFG="$H/.claude"; P="$T/proj"
mkdir -p "$CFG/rules" "$CFG/hooks" "$P/.claude/rules" "$P/.claude/hooks"
dedupe() { env -u CLAUDE_CONFIG_DIR HOME="$H" bash "$SETUP" --dedupe-global "$@" >/dev/null 2>&1; }

cp "$REPO_ROOT/rules/ctx-rules.md" "$REPO_ROOT/rules/cmm-rules.md" "$CFG/rules/"
cp "$REPO_ROOT/hooks/global/cmm-nudge.sh" "$REPO_ROOT/hooks/global/user-prompt-submit-skill-nudge.sh" "$CFG/hooks/"
# cmm-grep-nudge.sh deliberately absent from the global hooks dir.
cat > "$CFG/settings.json" <<'EOF'
{"hooks": {
  "PreToolUse": [
    {"matcher": "Read", "hooks": [{"type": "command", "command": "bash \"${CLAUDE_CONFIG_DIR}/hooks/cmm-nudge.sh\""}]},
    {"matcher": "Grep", "hooks": [{"type": "command", "command": "bash \"${CLAUDE_CONFIG_DIR}/hooks/cmm-grep-nudge.sh\""}]}
  ],
  "UserPromptSubmit": [
    {"matcher": "*", "hooks": [{"type": "command", "command": "bash \"${CLAUDE_CONFIG_DIR}/hooks/user-prompt-submit-skill-nudge.sh\""}]}
  ]}}
EOF

cd "$P" && git init -q
cp "$REPO_ROOT/rules/ctx-rules.md" .claude/rules/                 # identical → removed
{ cat "$REPO_ROOT/rules/cmm-rules.md"; echo "local edit"; } > .claude/rules/cmm-rules.md   # drifted → kept
cp "$REPO_ROOT/hooks/global/cmm-nudge.sh" "$REPO_ROOT/hooks/global/cmm-grep-nudge.sh" .claude/hooks/
{ cat "$REPO_ROOT/hooks/global/user-prompt-submit-skill-nudge.sh"; echo "# local edit"; } > .claude/hooks/user-prompt-submit-skill-nudge.sh
cat > .claude/settings.json <<EOF
{"hooks": {
  "PreToolUse": [
    {"matcher": "Read", "hooks": [{"type": "command", "command": "bash $P/.claude/hooks/cmm-nudge.sh"}]},
    {"matcher": "Glob", "hooks": [{"type": "command", "command": "bash $P/.claude/hooks/cmm-nudge.sh"}]},
    {"matcher": "Grep", "hooks": [{"type": "command", "command": "bash $P/.claude/hooks/cmm-grep-nudge.sh"}]},
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "bash $P/.claude/hooks/session-gate.sh"}]}
  ],
  "PostToolUse": [
    {"matcher": "Read", "hooks": [{"type": "command", "command": "bash $P/.claude/hooks/cmm-nudge.sh"}]}
  ],
  "UserPromptSubmit": [
    {"matcher": "*", "hooks": [{"type": "command", "command": "bash $P/.claude/hooks/user-prompt-submit-skill-nudge.sh"}]}
  ]}}
EOF
reg() { python3 -c "import json,sys; d=json.load(open('.claude/settings.json')); sys.exit(0 if any(g.get('matcher')==sys.argv[2] and any(sys.argv[3] in h['command'] for h in g['hooks']) for g in d['hooks'].get(sys.argv[1],[])) else 1)" "$@"; }

dedupe --dry-run
_assert "dry run changes nothing" test -f .claude/rules/ctx-rules.md
_assert "dry run keeps registrations" reg PreToolUse Read cmm-nudge.sh

dedupe
_assert "identical rule removed"                            test ! -e .claude/rules/ctx-rules.md
_assert "drifted rule kept"                                 test -f .claude/rules/cmm-rules.md
_assert "Read cmm-nudge unregistered (global covers, CLAUDE_CONFIG_DIR unset)" _not reg PreToolUse Read cmm-nudge.sh
_assert "Glob cmm-nudge kept (matcher differs)"             reg PreToolUse Glob cmm-nudge.sh
_assert "Grep cmm-grep-nudge kept (global script missing)"  reg PreToolUse Grep cmm-grep-nudge.sh
_assert "skill-nudge kept (project copy hand-edited)"       reg UserPromptSubmit '*' user-prompt-submit-skill-nudge.sh
_assert "project-only hook kept"                            reg PreToolUse Bash session-gate.sh
_assert "hook file kept (agents call it directly)"          test -f .claude/hooks/cmm-nudge.sh
_assert "same matcher, other event kept (PostToolUse Read)" reg PostToolUse Read cmm-nudge.sh
_assert "--dedupe-global installs nothing (.mcp.json)"      test ! -e .mcp.json
_assert "--dedupe-global installs nothing (project hooks)"  test ! -e .claude/hooks/session-gate.sh

# Tracked files are never touched.
cp "$REPO_ROOT/rules/ctx-rules.md" .claude/rules/
git add -f .claude/rules/ctx-rules.md
python3 - <<EOF
import json
d = json.load(open(".claude/settings.json"))
d["hooks"]["PreToolUse"].append({"matcher": "Read", "hooks": [{"type": "command", "command": "bash $P/.claude/hooks/cmm-nudge.sh"}]})
json.dump(d, open(".claude/settings.json", "w"), indent=2)
EOF
git add -f .claude/settings.json
dedupe
_assert "git-tracked identical rule kept"           test -f .claude/rules/ctx-rules.md
_assert "git-tracked settings.json not modified"    reg PreToolUse Read cmm-nudge.sh

# Full --project install with a global rule present does not create the copy.
export CLAUDE_CONFIG_DIR="$CFG"
P2="$T/proj2"; mkdir -p "$P2" && cd "$P2" && git init -q
echo n | bash "$SETUP" --project --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "--project skips rule shipped identically by global" test ! -e .claude/rules/ctx-rules.md
_assert "--project still installs hook file agents call"     test -f .claude/hooks/cmm-nudge.sh
_assert "--project unregisters the globally covered Read nudge" _not reg PreToolUse Read cmm-nudge.sh

# A stale project copy (older content) must still be refreshed by --force rather than
# skipped because the global copy is current — then deduped, not left beside it.
echo "stale rule from an older install" > .claude/rules/ctx-rules.md
echo n | bash "$SETUP" --project --force --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "--project --force refreshes then dedupes a stale rule copy" test ! -e .claude/rules/ctx-rules.md

# A skill the project's repo commits is never overwritten, even with --force;
# the same edit left untracked is refreshed as before.
echo "repo's own skill" > .claude/skills/cmm-rules/SKILL.md
git add -f .claude/skills/cmm-rules/SKILL.md
echo "untracked local edit" > .claude/skills/ctx-rules/SKILL.md
echo n | bash "$SETUP" --project --force --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "--project --force keeps a git-tracked skill"      grep -qx "repo's own skill" .claude/skills/cmm-rules/SKILL.md
_assert "--project --force refreshes an untracked skill"   cmp -s "$REPO_ROOT/skills/ctx-rules/SKILL.md" .claude/skills/ctx-rules/SKILL.md

# A retired rule (the preamble moved to a skill) is removed from the project copy,
# unless the repo tracks it. The preamble skill is installed in its place.
echo "old preamble rule" > .claude/rules/cmm-agent-preamble.md
echo n | bash "$SETUP" --project --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "--project removes a retired rule copy"          test ! -e .claude/rules/cmm-agent-preamble.md
_assert "--project installs the preamble skill"          test -f .claude/skills/cmm-agent-preamble/SKILL.md
echo "old preamble rule" > .claude/rules/cmm-agent-preamble.md
git add -f .claude/rules/cmm-agent-preamble.md
echo n | bash "$SETUP" --project --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "--project keeps a git-tracked retired rule"     test -f .claude/rules/cmm-agent-preamble.md
# Global: the retired rule is removed from the config dir's rules/.
echo "old preamble rule" > "$CFG/rules/cmm-agent-preamble.md"
(cd "$T" && echo n | bash "$SETUP" --global --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1)
_assert "--global removes a retired rule copy"           test ! -e "$CFG/rules/cmm-agent-preamble.md"
_assert "--global installs the preamble skill"           test -f "$CFG/skills/cmm-agent-preamble/SKILL.md"

# Positive control: with no global install the same --project run registers the
# Read nudge, so its absence above is the dedupe's doing.
P3="$T/proj3"; mkdir -p "$P3" && cd "$P3" && git init -q
echo n | CLAUDE_CONFIG_DIR="$T/empty-cfg" bash "$SETUP" --project --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "control: without global, --project registers the Read nudge" reg PreToolUse Read cmm-nudge.sh
_assert "control: without global, --project copies the rules"         test -f .claude/rules/ctx-rules.md

# Run from $HOME with the stock ~/.claude layout: .claude IS the global config dir.
# The dedupe must not compare the global install with itself and delete it.
H2="$T/home2"; mkdir -p "$H2/.claude/rules" "$H2/.claude/hooks" && cd "$H2" || exit 1
cp "$REPO_ROOT/rules/ctx-rules.md" "$H2/.claude/rules/"
cp "$REPO_ROOT/hooks/global/cmm-nudge.sh" "$H2/.claude/hooks/"
cat > "$H2/.claude/settings.json" <<'EOF'
{"hooks": {"PreToolUse": [{"matcher": "Read", "hooks": [{"type": "command", "command": "bash \"${CLAUDE_CONFIG_DIR}/hooks/cmm-nudge.sh\""}]}]}}
EOF
env -u CLAUDE_CONFIG_DIR HOME="$H2" bash "$SETUP" --dedupe-global >/dev/null 2>&1
_assert "\$HOME/.claude == global: global rule not deleted"         test -f .claude/rules/ctx-rules.md
_assert "\$HOME/.claude == global: global registration not removed" reg PreToolUse Read cmm-nudge.sh

# A malformed global settings.json (hooks not an object) must not abort the run.
# Needs an UNTRACKED project settings.json ($P's is tracked by now and returns early).
cd "$P3" || exit 1
echo '{"hooks": ["not", "an", "object"]}' > "$CFG/settings.json"
_assert "malformed global settings.json does not abort --dedupe-global" \
    env CLAUDE_CONFIG_DIR="$CFG" bash "$SETUP" --dedupe-global
# A list-valued matcher in the project settings is unhashable in the covered lookup.
echo '{"hooks": {}}' > "$CFG/settings.json"
echo '{"hooks": {"PreToolUse": [{"matcher": ["Read"], "hooks": [{"type": "command", "command": "x"}]}]}}' > "$P3/.claude/settings.json"
_assert "non-string matcher does not abort --dedupe-global" \
    env CLAUDE_CONFIG_DIR="$CFG" bash "$SETUP" --dedupe-global

# .claude/rules symlinked into the global rules dir: rm would delete the global copy.
P4="$T/p4"; mkdir -p "$P4/.claude" && cd "$P4" || exit 1
cp "$REPO_ROOT/rules/ctx-rules.md" "$CFG/rules/ctx-rules.md"
ln -s "$CFG/rules" "$P4/.claude/rules"
env CLAUDE_CONFIG_DIR="$CFG" bash "$SETUP" --dedupe-global >/dev/null 2>&1
_assert "symlinked .claude/rules: global rule not deleted" test -f "$CFG/rules/ctx-rules.md"

# context-mode plugin enabled with its own hooks: the project's dispatch registration
# for an event the plugin also registers runs the upstream hook twice → dropped.
C5="$T/cfg5"; P5="$T/p5"; PLUG="$T/plug"; MKT="$T/mkt"
mkdir -p "$C5/plugins" "$PLUG/hooks" "$MKT/.claude-plugin" "$MKT/cm/hooks" "$P5/.claude/hooks"
echo '{"hooks": {"PreToolUse": [], "SessionStart": []}}' > "$PLUG/hooks/hooks.json"
echo '{"hooks": {"UserPromptSubmit": []}}'               > "$MKT/cm/hooks/hooks.json"
echo '{"plugins": [{"name": "context-mode", "source": "./cm"}]}' > "$MKT/.claude-plugin/marketplace.json"
echo "{\"plugins\": {\"context-mode@cm\": [{\"installPath\": \"$PLUG\"}]}}" > "$C5/plugins/installed_plugins.json"
echo "{\"cm\": {\"installLocation\": \"$MKT\"}}" > "$C5/plugins/known_marketplaces.json"
dispatch_settings() {
  local cmd="bash $P5/.claude/hooks/context-mode-hook-dispatch.sh"
  cat > "$P5/.claude/settings.json" <<EOF
{"hooks": {
  "PreToolUse":       [{"matcher": "Read", "hooks": [{"type": "command", "command": "$cmd pretooluse"}]}],
  "SessionStart":     [{"matcher": "",     "hooks": [{"type": "command", "command": "$cmd sessionstart"}]}],
  "UserPromptSubmit": [{"matcher": "",     "hooks": [{"type": "command", "command": "$cmd userpromptsubmit"}]}],
  "PreCompact":       [{"matcher": "",     "hooks": [{"type": "command", "command": "$cmd precompact"}]}]
}}
EOF
}
cd "$P5" && git init -q || exit 1
dispatch_settings
echo '{"enabledPlugins": {"context-mode@cm": false}}' > "$C5/settings.json"
env CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --dedupe-global >/dev/null 2>&1
_assert "plugin disabled: dispatch registration kept" reg PreToolUse Read context-mode-hook-dispatch.sh
echo '{"enabledPlugins": {"context-mode@cm": true}}' > "$C5/settings.json"
env CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --dedupe-global --dry-run >/dev/null 2>&1
_assert "plugin enabled, dry run: dispatch kept" reg PreToolUse Read context-mode-hook-dispatch.sh
env CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --dedupe-global >/dev/null 2>&1
_assert "plugin registers PreToolUse (installPath): dispatch dropped"   _not reg PreToolUse Read context-mode-hook-dispatch.sh
_assert "plugin registers SessionStart: dispatch dropped"               _not reg SessionStart '' context-mode-hook-dispatch.sh
_assert "plugin registers UserPromptSubmit (marketplace source): dropped" _not reg UserPromptSubmit '' context-mode-hook-dispatch.sh
_assert "plugin does not register PreCompact: dispatch kept"            reg PreCompact '' context-mode-hook-dispatch.sh
# An enabled plugin with no hooks.json anywhere covers nothing.
dispatch_settings; rm "$PLUG/hooks/hooks.json" "$MKT/cm/hooks/hooks.json"
env CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --dedupe-global >/dev/null 2>&1
_assert "plugin without hooks.json: dispatch kept" reg PreToolUse Read context-mode-hook-dispatch.sh

# Only the context-mode plugin counts: another enabled plugin with the same hooks
# does not make the dispatch redundant.
dispatch_settings; echo '{"hooks": {"PreToolUse": []}}' > "$PLUG/hooks/hooks.json"
echo "{\"plugins\": {\"other-plugin@cm\": [{\"installPath\": \"$PLUG\"}]}}" > "$C5/plugins/installed_plugins.json"
echo '{"enabledPlugins": {"other-plugin@cm": true}}' > "$C5/settings.json"
env CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --dedupe-global >/dev/null 2>&1
_assert "non-context-mode plugin with hooks: dispatch kept" reg PreToolUse Read context-mode-hook-dispatch.sh

# A project (or local) settings override that disables the plugin wins over global.
echo "{\"plugins\": {\"context-mode@cm\": [{\"installPath\": \"$PLUG\"}]}}" > "$C5/plugins/installed_plugins.json"
echo '{"enabledPlugins": {"context-mode@cm": true}}' > "$C5/settings.json"
for f in settings.json settings.local.json; do
  dispatch_settings; rm -f .claude/settings.local.json
  python3 - "$f" <<'EOF'
import json, sys
p = ".claude/" + sys.argv[1]
d = json.load(open(p)) if sys.argv[1] == "settings.json" else {}
d["enabledPlugins"] = {"context-mode@cm": False}
json.dump(d, open(p, "w"))
EOF
  env CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --dedupe-global >/dev/null 2>&1
  _assert "plugin disabled in project $f: dispatch kept" reg PreToolUse Read context-mode-hook-dispatch.sh
done
rm -f .claude/settings.local.json

# Wrong-shape plugin metadata (valid JSON) must not abort the run.
echo '{"plugins": ["not-a-dict"]}' > "$C5/plugins/installed_plugins.json"
echo '{"cm": "not-a-dict"}'       > "$C5/plugins/known_marketplaces.json"
_assert "wrong-shape installed_plugins/known_marketplaces: no abort" \
    env CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --dedupe-global

# Full --project: merge_context_mode_hooks registers the dispatch entries, so the
# dedupe must run after it or the plugin-covered events are re-added.
has() { python3 -c "import json,sys; d=json.load(open('.claude/settings.json')); sys.exit(0 if any(sys.argv[2] in h.get('command','') for g in d.get('hooks',{}).get(sys.argv[1],[]) for h in g.get('hooks',[])) else 1)" "$@"; }
echo '{"hooks": {"PreToolUse": [], "SessionStart": [], "PostToolUse": [], "UserPromptSubmit": [], "PreCompact": []}}' > "$PLUG/hooks/hooks.json"
echo "{\"plugins\": {\"context-mode@cm\": [{\"installPath\": \"$PLUG\"}]}}" > "$C5/plugins/installed_plugins.json"
P6="$T/p6"; mkdir -p "$P6" && cd "$P6" && git init -q || exit 1
echo '{"enabledPlugins": {"context-mode@cm": false}}' > "$C5/settings.json"
echo n | CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --project --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "control: plugin disabled, --project registers dispatch" has PreToolUse context-mode-hook-dispatch.sh
echo '{"enabledPlugins": {"context-mode@cm": true}}' > "$C5/settings.json"
echo n | CLAUDE_CONFIG_DIR="$C5" bash "$SETUP" --project --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
for ev in PreToolUse SessionStart PostToolUse UserPromptSubmit PreCompact; do
  _assert "--project with plugin enabled: no $ev dispatch" _not has "$ev" context-mode-hook-dispatch.sh
done
# Only the dispatch goes: the stack's own hooks on plugin-covered events stay.
_assert "--project with plugin enabled: own PreToolUse hook kept" has PreToolUse session-gate.sh

echo ""; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
