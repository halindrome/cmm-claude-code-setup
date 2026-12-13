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

# Tracked files are never touched.
cp "$REPO_ROOT/rules/ctx-rules.md" .claude/rules/
git add -f .claude/rules/ctx-rules.md
dedupe
_assert "git-tracked identical rule kept" test -f .claude/rules/ctx-rules.md

# Full --project install with a global rule present does not create the copy.
export CLAUDE_CONFIG_DIR="$CFG"
P2="$T/proj2"; mkdir -p "$P2" && cd "$P2" && git init -q
echo n | bash "$SETUP" --project --yes --skip-mcp-check --skip-statusline --no-migrate >/dev/null 2>&1
_assert "--project skips rule shipped identically by global" test ! -e .claude/rules/ctx-rules.md
_assert "--project still installs hook file agents call"     test -f .claude/hooks/cmm-nudge.sh
_assert "--project unregisters the globally covered Read nudge" _not reg PreToolUse Read cmm-nudge.sh

echo ""; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
