#!/bin/bash
# test-phase-46-bundle-install.sh — Integration smoke test for phase-46 bundle install
# Verifies that setup.sh --project installs the two new phase-46 project hooks
# (grep-cmm-gate.sh, ctx-execute-cmm-nudge.sh) into .claude/hooks/, registers
# both in .claude/settings.json under hooks.PreToolUse, and is idempotent on
# re-run. Also verifies the retired ctx-execute-enforcer.sh is not installed,
# and that a re-run purges an old copy and its settings.json entry.
# Usage: bash tests/test-phase-46-bundle-install.sh
# Exit: 0 = all pass, 1 = any failure

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

PASS=0; FAIL=0

_assert() {
    local label="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "PASS: $label"
        PASS=$((PASS+1))
    else
        echo "FAIL: $label"
        FAIL=$((FAIL+1))
    fi
}

# Create scratch project dir (temp dir cleaned on exit).
SCRATCH=$(mktemp -d -t cmm-phase46-XXXXXX)
trap 'rm -rf "$SCRATCH"' EXIT

cd "$SCRATCH"

# Hermetic config dir: real global registrations of cmm-grep-nudge.sh would make
# setup.sh --project (correctly) skip the duplicate project registration.
export CLAUDE_CONFIG_DIR="$SCRATCH/.cfg"

# Minimal git repo so setup.sh --project has a project root to anchor to.
git init -q
git commit --allow-empty -q -m "init"

# Run install (non-interactive, skip MCP availability check).
echo "n" | bash "$REPO_ROOT/setup.sh" --project --yes --skip-mcp-check >/dev/null 2>&1 || {
    echo "FAIL: setup.sh --project first run exited non-zero"
    exit 1
}

# --- Artifacts exist and are executable ---
_assert "grep-cmm-gate.sh installed" test -f ".claude/hooks/grep-cmm-gate.sh"
_assert "grep-cmm-gate.sh is executable" test -x ".claude/hooks/grep-cmm-gate.sh"
_assert "ctx-execute-cmm-nudge.sh installed" test -f ".claude/hooks/ctx-execute-cmm-nudge.sh"
_assert "ctx-execute-cmm-nudge.sh is executable" test -x ".claude/hooks/ctx-execute-cmm-nudge.sh"
# Retired 2026-12-17 (docs/retired-hooks.md).
_assert "retired ctx-execute-enforcer.sh not installed" test ! -e ".claude/hooks/ctx-execute-enforcer.sh"
_assert "retired ctx-execute-enforcer.sh not registered" \
    python3 -c "import sys; sys.exit('ctx-execute-enforcer' in open('.claude/settings.json').read())"

# --- settings.json is valid JSON ---
_assert "settings.json is valid JSON" python3 -m json.tool .claude/settings.json

# --- Hook registrations present in settings.json ---
_assert "grep-cmm-gate registered under PreToolUse with matcher Grep" \
    python3 -c "
import json, sys
with open('.claude/settings.json') as f:
    data = json.load(f)
entries = data.get('hooks', {}).get('PreToolUse', [])
found = any(
    entry.get('matcher', '') == 'Grep' and
    any('grep-cmm-gate.sh' in h.get('command', '') for h in entry.get('hooks', []))
    for entry in entries
)
sys.exit(0 if found else 1)
"

# Both install-form tool names must be matched. The plugin form is what Claude Code
# actually emits once context-mode is installed as a plugin; a legacy-only matcher
# leaves this hard-block hook dark for every real install.
_assert "ctx-execute-cmm-nudge registered under PreToolUse for plugin form AND legacy form" \
    python3 -c "
import json, sys
with open('.claude/settings.json') as f:
    data = json.load(f)
entries = data.get('hooks', {}).get('PreToolUse', [])
required = {
    'mcp__plugin_context-mode_context-mode__ctx_execute',
    'mcp__context-mode__ctx_execute',
}
found = any(
    required <= set(entry.get('matcher', '').split('|')) and
    any('ctx-execute-cmm-nudge.sh' in h.get('command', '') for h in entry.get('hooks', []))
    for entry in entries
)
sys.exit(0 if found else 1)
"

_assert "ctx-default-intent.sh installed" test -x ".claude/hooks/ctx-default-intent.sh"
_assert "ctx-default-intent registered under PreToolUse for plugin form AND legacy form" \
    python3 -c "
import json, sys
entries = json.load(open('.claude/settings.json')).get('hooks', {}).get('PreToolUse', [])
required = {'mcp__plugin_context-mode_context-mode__ctx_execute', 'mcp__context-mode__ctx_execute'}
sys.exit(0 if any(
    required <= set(e.get('matcher', '').split('|')) and
    any('ctx-default-intent.sh' in h.get('command', '') for h in e.get('hooks', []))
    for e in entries) else 1)
"

# --- Existing soft-advisory cmm-grep-nudge must still be registered (coexistence) ---
_assert "cmm-grep-nudge.sh still registered (coexists with grep-cmm-gate)" \
    python3 -c "
import json, sys
with open('.claude/settings.json') as f:
    data = json.load(f)
entries = data.get('hooks', {}).get('PreToolUse', [])
found = any(
    any('cmm-grep-nudge.sh' in h.get('command', '') for h in entry.get('hooks', []))
    for entry in entries
)
sys.exit(0 if found else 1)
"

# --- No duplicate matcher-command pairs ---
_assert "no duplicate grep-cmm-gate entries" \
    python3 -c "
import json, sys
with open('.claude/settings.json') as f:
    data = json.load(f)
entries = data.get('hooks', {}).get('PreToolUse', [])
count = sum(
    1 for entry in entries
    for h in entry.get('hooks', [])
    if 'grep-cmm-gate.sh' in h.get('command', '')
)
sys.exit(0 if count == 1 else 1)
"

_assert "no duplicate ctx-execute-cmm-nudge entries" \
    python3 -c "
import json, sys
with open('.claude/settings.json') as f:
    data = json.load(f)
entries = data.get('hooks', {}).get('PreToolUse', [])
count = sum(
    1 for entry in entries
    for h in entry.get('hooks', [])
    if 'ctx-execute-cmm-nudge.sh' in h.get('command', '')
)
sys.exit(0 if count == 1 else 1)
"

# --- Idempotency: snapshot settings.json, re-run setup, diff ---
cp .claude/settings.json .claude/settings.json.snap1
sha_before=$(shasum .claude/settings.json.snap1 | awk '{print $1}')

echo "n" | bash "$REPO_ROOT/setup.sh" --project --yes --skip-mcp-check >/dev/null 2>&1 || {
    echo "FAIL: setup.sh --project second run exited non-zero"
    FAIL=$((FAIL+1))
}
sha_after=$(shasum .claude/settings.json | awk '{print $1}')

if [ "$sha_before" = "$sha_after" ]; then
    echo "PASS: settings.json byte-identical after second run (idempotent)"
    PASS=$((PASS+1))
else
    echo "FAIL: settings.json changed on second run (not idempotent)"
    diff .claude/settings.json.snap1 .claude/settings.json || true
    FAIL=$((FAIL+1))
fi

# Both hook files should also be unchanged on second run.
for h in grep-cmm-gate.sh ctx-execute-cmm-nudge.sh; do
    if cmp -s "$REPO_ROOT/hooks/project/$h" ".claude/hooks/$h"; then
        echo "PASS: .claude/hooks/$h matches source"
        PASS=$((PASS+1))
    else
        echo "FAIL: .claude/hooks/$h differs from source"
        FAIL=$((FAIL+1))
    fi
done

# --- An install from before the retirement is purged on re-run ---
printf '#!/bin/bash\nexit 0\n' > .claude/hooks/ctx-execute-enforcer.sh
python3 -c "
import json
p = '.claude/settings.json'
d = json.load(open(p))
d['hooks']['PreToolUse'].append({'matcher': 'Bash', 'hooks': [{'type': 'command', 'command': 'bash .claude/hooks/ctx-execute-enforcer.sh'}]})
json.dump(d, open(p, 'w'), indent=2)
"
# An agent whose frontmatter still calls it (left behind when the VBW override
# generator cannot regenerate), next to a matcher that must survive.
mkdir -p .claude/agents
cat > .claude/agents/my-agent.md <<'AGENT'
---
name: my-agent
hooks:
  PreToolUse:
    - matcher: "Read"
      hooks:
        - type: command
          command: "bash .claude/hooks/cmm-nudge.sh"
    - matcher: "Bash"
      hooks:
        - type: command
          command: "bash .claude/hooks/ctx-execute-enforcer.sh"
    - matcher: "WebFetch"
      hooks:
        - type: command
          command: "bash .claude/hooks/ctx-execute-enforcer.sh"
        - type: command
          command: "bash .claude/hooks/webfetch-nudge.sh"
---
body mentions ctx-execute-enforcer.sh and stays
AGENT
# A registered hook whose description went stale.
python3 -c "
import json
p = '.claude/settings.json'
d = json.load(open(p))
n = 0
for groups in d['hooks'].values():
    for g in groups:
        for h in g.get('hooks', []):
            if '_comment' in h: h['_comment'] = 'STALE-COMMENT'; n += 1
assert n, 'no _comment in installed settings to go stale'
json.dump(d, open(p, 'w'), indent=2)
"
echo "n" | bash "$REPO_ROOT/setup.sh" --project --yes --skip-mcp-check >/dev/null 2>&1 || {
    echo "FAIL: setup.sh --project purge run exited non-zero"
    FAIL=$((FAIL+1))
}
_assert "re-run deletes an old ctx-execute-enforcer.sh" test ! -e ".claude/hooks/ctx-execute-enforcer.sh"
_assert "re-run prunes its settings.json entry" \
    python3 -c "import sys; sys.exit('ctx-execute-enforcer' in open('.claude/settings.json').read())"
_assert "settings.json still valid JSON after purge" python3 -m json.tool .claude/settings.json
_assert "re-run refreshes a stale _comment on a registered hook" \
    python3 -c "import sys; sys.exit('STALE-COMMENT' in open('.claude/settings.json').read())"
_agent_fm() { python3 -c "import sys; t=open('.claude/agents/my-agent.md').read().split('---'); sys.exit(0 if eval(sys.argv[1]) else 1)" "$1"; }
_assert "agent frontmatter no longer calls the retired hook" _agent_fm "'ctx-execute-enforcer' not in t[1]"
_assert "agent matcher left empty is removed" _agent_fm "'\"Bash\"' not in t[1]"
_assert "agent's other matchers and hooks survive" \
    _agent_fm "'cmm-nudge.sh' in t[1] and '\"WebFetch\"' in t[1] and 'webfetch-nudge.sh' in t[1]"
_assert "agent body is untouched" _agent_fm "'ctx-execute-enforcer.sh and stays' in t[2]"

echo ""
echo "Results: $PASS passed, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
