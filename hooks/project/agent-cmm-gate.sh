#!/bin/bash
# agent-cmm-gate.sh — PreToolUse:Agent hook (ensures agents use CMM tools)
# BLOCKING: exits 2 if the agent prompt, and any brief it says to read, lacks CMM keywords; 0 if present or exempt.
# Also holds the spawn (up to 45 s) while the session-start background index runs.
#
# Install: cp hooks/project/agent-cmm-gate.sh .claude/hooks/ && chmod +x .claude/hooks/agent-cmm-gate.sh
# Register in .claude/settings.json:
#   "hooks": { "PreToolUse": [{ "matcher": "Agent", "hooks": [{"type": "command", "command": "bash .claude/hooks/agent-cmm-gate.sh"}] }] }
# Matcher: PreToolUse:Agent

# --- Input Parsing ---
INPUT=$(cat)
SUBAGENT_TYPE=$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('tool_input',{}).get('subagent_type',''))" 2>/dev/null || echo "")
PROMPT=$(echo "$INPUT" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('tool_input',{}).get('prompt',''))" 2>/dev/null || echo "")

# --- Subagent Type Exemption (built-in) ---
# Claude Code's own utility agents never need the CMM keyword gate.
case "$SUBAGENT_TYPE" in
  claude-code-guide|statusline-setup)
    echo "CMM note: agent type '$SUBAGENT_TYPE' exempted from keyword gate."
    exit 0
    ;;
esac

# --- Hold the spawn until the session-start index refresh finishes ---
# cmm-session-start.sh refreshes the index in the background and records the
# indexer's PID. While that process is alive, wait for it (silently — a wait the
# model never sees teaches it nothing) so the subagent starts against a current
# graph. Waits only on a live indexer: no PID file, or a dead PID, falls straight
# through. The bound is a safety valve kept under the old 60 s hook default;
# CMM_AGENT_GATE_WAIT_SECS overrides it (tests set 0).
_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" 2>/dev/null && pwd -P)"
[ -f "$_LIB_DIR/project-root.sh" ] && source "$_LIB_DIR/project-root.sh"
_PIDFILE="/tmp/cmm-indexer-${PROJECT_HASH}.pid"
if [ -n "${PROJECT_HASH:-}" ] && [ -f "$_PIDFILE" ]; then
  _PID="$(cat "$_PIDFILE" 2>/dev/null)"
  _DEADLINE=$(( $(date +%s) + ${CMM_AGENT_GATE_WAIT_SECS:-45} ))
  while [ -n "$_PID" ] && kill -0 "$_PID" 2>/dev/null && [ "$(date +%s)" -lt "$_DEADLINE" ]; do
    sleep 0.5
  done
fi

# --- Per-project pass-through allow-list ---
# A project may exempt purpose-built agent types (e.g. a review panel's reviewer
# or manager) from the keyword gate WITHOUT forcing CMM/ctx keywords into their
# prompts, by listing them in .claude/cmm-agent-passthrough.txt (sibling of the
# installed hooks dir). This drops ONLY the prompt-nag: the inside-child PreToolUse
# hooks still redirect an exempted agent's Read/Grep/Bash toward CMM/ctx where CMM
# is installed, so behavioural enforcement is preserved. Format: one agent-type
# per line; '#' comments and blank lines ignored; shell glob patterns allowed
# (e.g. 'mr-qa-*', or 'vbw:*' for a project that still uses VBW agents).
if [ -n "$SUBAGENT_TYPE" ]; then
  _GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)"
  _PASSTHROUGH="$_GATE_DIR/../cmm-agent-passthrough.txt"
  if [ -f "$_PASSTHROUGH" ]; then
    while IFS= read -r _line || [ -n "$_line" ]; do
      _pat="${_line%%#*}"                                   # strip trailing comment
      _pat="$(printf '%s' "$_pat" | tr -d '[:space:]')"     # drop surrounding whitespace
      [ -z "$_pat" ] && continue
      # Glob match against the pattern is intentional.
      # shellcheck disable=SC2254
      case "$SUBAGENT_TYPE" in
        $_pat)
          echo "CMM note: agent type '$SUBAGENT_TYPE' exempted via .claude/cmm-agent-passthrough.txt."
          exit 0
          ;;
      esac
    done < "$_PASSTHROUGH"
  fi
fi

KEYWORDS="search_graph|trace_path|get_code_snippet|index_repository|detect_changes|get_architecture|query_graph|ctx_execute|ctx_search|ctx_index|ctx_fetch_and_index|ctx_batch_execute"

# --- Agent definition already carries the guidance ---
# The definition's body becomes the subagent's system prompt, so a preamble
# there reaches it as surely as one in the spawn prompt. Resolve subagent_type
# to the .md Claude Code LOADS and apply the same keyword test. Other copies do
# not count: a stale cached version carrying the guidance used to exempt an agent
# whose loaded definition had none.
#   name        -> <project>/.claude/agents/name.md, else <config>/agents/name.md
#   plugin:name -> agents/name.md in the first of these that is that plugin:
#     1. a --plugin-dir passed to the running claude (read from the process tree:
#        hook input does not say which dirs were loaded)
#     2. the source dir of a directory marketplace, which Claude Code loads in
#        place; the installPath cache can be versions behind it
#     3. the installPath in installed_plugins.json
# If several installs of the plugin remain, each must carry the guidance, disabled
# ones included (enabledPlugins is not read).
# A plugin dir counts only if its .claude-plugin/plugin.json name is "plugin".
if [ -n "$SUBAGENT_TYPE" ]; then
  _GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)"
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then _cfg="$CLAUDE_CONFIG_DIR"
  elif [ -d "$HOME/.config/claude-code" ]; then _cfg="$HOME/.config/claude-code"
  else _cfg="$HOME/.claude"; fi
  _DEF=$(GATE_TYPE="$SUBAGENT_TYPE" GATE_PROJ_AGENTS="$_GATE_DIR/../agents" GATE_CFG="$_cfg" \
         GATE_KW="$KEYWORDS" python3 -c '
import json, os, re, shlex, subprocess
t, cfg = os.environ["GATE_TYPE"], os.environ["GATE_CFG"]
ns, _, name = t.rpartition(":")
if not name or "/" in name or ".." in name:
    raise SystemExit
def load(*p):
    try:
        d = json.load(open(os.path.join(*p)))
        return d if isinstance(d, dict) else {}
    except Exception:
        return {}
def is_plugin(r):
    return bool(r) and load(r, ".claude-plugin", "plugin.json").get("name") == ns
def source_dir(market):                     # directory marketplace -> plugin source dir
    m = load(cfg, "plugins", "known_marketplaces.json").get(market)
    src = m.get("source") if isinstance(m, dict) else None
    if not isinstance(src, dict) or src.get("source") != "directory":
        return ""
    base = m.get("installLocation") or src.get("path") or ""
    for p in load(base, ".claude-plugin", "marketplace.json").get("plugins") or []:
        if isinstance(p, dict) and p.get("name") == ns and isinstance(p.get("source"), str):
            return os.path.join(base, p["source"])
    return ""
cands = []
if not ns:
    cands = [p for p in (os.path.join(os.environ["GATE_PROJ_AGENTS"], name + ".md"),
                         os.path.join(cfg, "agents", name + ".md")) if os.path.isfile(p)][:1]
else:
    roots = []
    pid = os.getppid()
    for _ in range(8):                      # walk up: hook shell -> ... -> claude
        try:
            out = subprocess.run(["ps", "-o", "ppid=,command=", "-p", str(pid)],
                                 capture_output=True, text=True, timeout=2).stdout.strip()
        except Exception:
            break
        if not out:
            break
        ppid, _, cmd = out.partition(" ")
        try:
            argv = shlex.split(cmd)
        except ValueError:
            argv = cmd.split()
        for i, a in enumerate(argv):
            if a == "--plugin-dir" and i + 1 < len(argv):
                roots.append(os.path.expanduser(argv[i + 1]))
            elif a.startswith("--plugin-dir="):
                roots.append(os.path.expanduser(a.split("=", 1)[1]))
        if argv and os.path.basename(argv[0]) == "claude":
            break                           # an outer claude loaded its own dirs, not ours
        try:
            pid = int(ppid)
        except ValueError:
            break
        if pid <= 1:
            break
    roots = [r for r in roots if is_plugin(r)][:1]
    if not roots:
        proj = os.path.realpath(os.path.join(os.environ["GATE_PROJ_AGENTS"], "..", ".."))
        plugins = load(cfg, "plugins", "installed_plugins.json").get("plugins")
        for key, entries in (plugins.items() if isinstance(plugins, dict) else ()):
            plugin, _, market = key.partition("@")
            if plugin != ns or not isinstance(entries, list):
                continue
            src = source_dir(market)
            for e in entries:
                if not isinstance(e, dict):
                    continue
                at = e.get("projectPath")   # an install scoped to another project
                if at and os.path.realpath(at) != proj:
                    continue
                r = src if is_plugin(src) else e.get("installPath", "")
                if is_plugin(r):
                    roots.append(r)
    cands = [os.path.join(r, "agents", name + ".md") for r in roots]
kw = re.compile(os.environ["GATE_KW"], re.I)
def guided(c):
    try:
        t = open(c).read()
        # Body only: a CMM tool grant or hook matcher in the frontmatter is
        # access, not guidance.
        if t.startswith("---"):
            end = t.find("\n---", 3)
            if end != -1:
                t = t[end + 4:]
        return bool(kw.search(t))
    except OSError:
        return False
if cands and all(guided(c) for c in cands):
    print(cands[0])
' 2>/dev/null)
  if [ -n "$_DEF" ]; then
    echo "CMM note: agent type '$SUBAGENT_TYPE' carries the CMM guidance in its definition ($_DEF)."
    exit 0
  fi
fi

# --- Explicit bypass marker ---
# Add "# cmm-exempt" anywhere in the prompt to skip the gate for non-code tasks.
if echo "$PROMPT" | grep -q "cmm-exempt"; then
  exit 0
fi

# --- Non-code prompt heuristic ---
# Short prompts (<300 chars) with no code-exploration signals are exempt.
# Code signals: file/function/class/method/repo/codebase/import/hook/script/grep/refactor/debug
PROMPT_LEN=${#PROMPT}
CODE_SIGNALS="file|function|class|method|repo|codebase|import|hook|script|grep|refactor|debug|source|endpoint|schema|module|package|implement"
if [ "$PROMPT_LEN" -lt 300 ] && ! echo "$PROMPT" | grep -qiE "$CODE_SIGNALS"; then
  exit 0
fi

# --- Keyword Check: CMM tool function names ---
if echo "$PROMPT" | grep -qiE "$KEYWORDS"; then
  exit 0
fi

# --- Guidance in a brief the prompt tells the agent to read ---
# A coordinator writes the shared rules once ("Read /x/BRIEF.md first and follow
# it"). The agent gets them there, so apply the same test to that file. The path
# must come after "read" or "follow" in the same sentence, with no negation before
# it and no writing verb between. shortcut: word match, not a parser; an unusual
# phrasing is blocked and needs the preamble pasted.
_BRIEF=$(echo "$INPUT" | GATE_KW="$KEYWORDS" python3 -c '
import json, os, re, sys
d = json.load(sys.stdin)
prompt, cwd = d["tool_input"]["prompt"], d.get("cwd") or os.getcwd()
kw = re.compile(os.environ["GATE_KW"], re.I)
# A sentence ends at punctuation or a line break. It runs on over a break only if
# the next line starts with a path (a list of briefs) or a lowercase word (a wrap).
path = r"[\w~./@+-]+\.(?:md|txt)\b"
prompt = re.sub(r"(?m)^(\s*)\d+[.)]\s", r"\1- ", prompt)
end = re.compile(r"[.;!?]\**\s|\n(?!\s*(?:[-*+]\s+)?[^\w\s]*" + path + r"| *[a-z])")
ends = [0] + [e.end() for e in end.finditer(prompt)]
for m in re.finditer(path, prompt):
    before = prompt[max(e for e in ends if e <= m.start()):m.start()]
    if re.search(r"\b(?:not|never|cannot|already read|no need)\b|n[^\w\s]t\b", before, re.I):
        continue
    verb = re.search(r".*(?<![\w-])(?:read|follow)(?![\w/-])(.*)", before, re.I | re.S)
    if not verb or re.search(r"\b(?:write|save|append|put|add|update|edit|create|record)\b", verb[1], re.I):
        continue
    p = os.path.join(cwd, os.path.expanduser(m.group(0)))
    if os.path.isfile(p):
        with open(p, errors="ignore") as f:
            if kw.search(f.read(1 << 20)):
                print(p)
                sys.exit()
' 2>/dev/null)
if [ -n "$_BRIEF" ]; then
  echo "CMM note: the prompt sends the agent to a file that carries the CMM guidance ($_BRIEF)."
  exit 0
fi

# --- Keywords missing: block and provide full instructions ---
# Prefer the canonical, installed preamble asset (skills/cmm-agent-preamble/SKILL.md
# -> .claude/skills/…, or the global skills dir) as the single source of truth. It
# is a skill, not a rule, so it is not loaded into every session. Fall back to the
# inline block when neither is installed. Emit everything to stderr, exit 2.
_HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)"
_PREAMBLE="$_HOOK_DIR/../skills/cmm-agent-preamble/SKILL.md"
# Same lookup order as setup.sh detect_config_dir / lib _cmm_config_dir.
if [ ! -f "$_PREAMBLE" ]; then
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then _cfg="$CLAUDE_CONFIG_DIR"
  elif [ -d "$HOME/.config/claude-code" ]; then _cfg="$HOME/.config/claude-code"
  else _cfg="$HOME/.claude"; fi
  _PREAMBLE="$_cfg/skills/cmm-agent-preamble/SKILL.md"
fi
if [ -f "$_PREAMBLE" ]; then
  {
    echo "BLOCKED: Agent prompt does not reference codebase-memory-mcp tools."
    echo
    echo "Agents MUST use the codebase-memory-mcp (CMM) graph tools for code exploration"
    echo "instead of reading files directly. Paste the block below into your agent prompt."
    echo "NOTE: Workflow agent() prompts bypass this gate — paste it into every agent()"
    echo "call and every .claude/agents/*.md agentType definition. Hooks still gate a"
    echo "subagent's tool calls, but only the prompt sets its strategy."
    echo
    echo "--- Copy-paste the following into your agent prompt ---"
    # Extract only the region between the asset's copy markers (DRY).
    awk '/^--- copy from here ---$/{f=1;next} /^--- copy to here ---$/{f=0} f' "$_PREAMBLE"
    echo "--- End of copy-paste instructions ---"
  } >&2
  exit 2
fi

cat >&2 <<'BLOCKED'
BLOCKED: Agent prompt does not reference codebase-memory-mcp tools.

Agents MUST use the codebase-memory-mcp (CMM) graph tools for code exploration
instead of reading files directly. Add these instructions to your agent prompt.
NOTE: Workflow agent() prompts bypass THIS gate (a Workflow spawn is a Workflow
call, not an Agent call). Other PreToolUse gates still fire on the worker's own
tool calls — but nothing checks a Workflow prompt for you, and gates change which
tool is used, not which strategy. Paste the block into every agent() call and
.claude/agents/*.md definition.

--- Copy-paste the following into your agent prompt ---

Use codebase-memory-mcp (CMM) tools for code exploration. EVERY tool below
except index_repository takes a REQUIRED project= argument; a call without it
fails with "project is required". search_code takes `pattern`, NOT `query` —
there is no `query` parameter. Replace <PROJECT> below with the project name:
it is the repo's absolute path with the leading "/" removed and every "/"
replaced by "-" (/Users/me/src/app -> Users-me-src-app), and it is returned as
the "project" field by index_repository and listed by list_projects.

1. search_graph — Find functions/classes by name pattern, filter by degree
   Example: search_graph(name_pattern=".*Handler.*", label="Function", project="<PROJECT>")

2. get_code_snippet — Retrieve source code for a function/class by name
   Example: get_code_snippet(qualified_name="main.HandleRequest", project="<PROJECT>")

3. trace_path — Trace who calls a function and what it calls
   Example: trace_path(function_name="ProcessOrder", direction="both", project="<PROJECT>")

4. get_architecture — Get codebase architecture overview
   Example: get_architecture(aspects=["packages", "hotspots"], project="<PROJECT>")

5. query_graph — Execute Cypher-like graph queries
   Example: query_graph(query="MATCH (f:Function)-[:CALLS]->(g:Function) WHERE f.name = 'main' RETURN g.name LIMIT 20", project="<PROJECT>")

6. search_code — Graph-augmented text search (string literals, error messages)
   Example: search_code(pattern="connection refused", project="<PROJECT>")

7. detect_changes — Map uncommitted changes to affected graph symbols
   Example: detect_changes(scope="all", project="<PROJECT>")

8. index_repository — Index or refresh the code graph (takes repo_path, not project)
   Example: index_repository(repo_path="<monorepo root>")

Workflow: search_graph → trace_path → get_code_snippet
Prefer these over Read/Grep for understanding code structure and relationships.

If using Context Mode MCP: ctx_execute, ctx_search, ctx_index, ctx_fetch_and_index
also satisfy this requirement.

--- End of copy-paste instructions ---
BLOCKED
exit 2
