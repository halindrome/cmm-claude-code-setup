#!/bin/bash
# cmm-grep-nudge.sh — PreToolUse:Grep+Bash hook (hard-blocking CMM navigation gate)
# BLOCKING: exits 2 for code-targeted Grep or Bash navigation commands when CMM is
# available, redirecting to graph tools. Honors # cmm-exempt override in Bash commands.
#
# Install: cp hooks/global/cmm-grep-nudge.sh ~/.claude/hooks/ && chmod +x ~/.claude/hooks/cmm-grep-nudge.sh
# Register in ~/.claude/settings.json under both Grep and Bash matchers:
#   "hooks": { "PreToolUse": [
#     { "matcher": "Grep", "hooks": [{"type": "command", "command": "bash ~/.claude/hooks/cmm-grep-nudge.sh"}] },
#     { "matcher": "Bash", "hooks": [{"type": "command", "command": "bash ~/.claude/hooks/cmm-grep-nudge.sh"}] }
#   ]}

# --- Shared registration probe ---
# Sourced ONCE here because this hook has TWO availability cascades (the Bash
# branch below and the Grep branch further down). They previously drifted: the
# Bash one never received a fix the Grep one got, leaving Bash navigation
# fail-open while Grep blocked — a half-armed gate.
_CMMREG_LIB=""
for _d in "$(dirname "${BASH_SOURCE[0]}")/lib" "$(dirname "${BASH_SOURCE[0]}")/../lib"; do
  [ -f "$_d/cmm-registered.sh" ] && { _CMMREG_LIB="$_d/cmm-registered.sh"; break; }
done
# Cannot determine availability -> fail open. Never block on our own absence.
[ -n "$_CMMREG_LIB" ] || exit 0
# shellcheck disable=SC1090
source "$_CMMREG_LIB"

# --- Input Parsing ---
INPUT=$(cat)
TOOL_NAME=$(echo "$INPUT" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('tool_name','') or '')
" 2>/dev/null)

# --- Bash navigation block ---
# When invoked for a Bash tool call: check for code-navigation commands against source paths.
# Only enforced when CMM sentinel is present (fail-open when CMM not indexed).
if [ "$TOOL_NAME" = "Bash" ]; then
  BASH_CMD=$(echo "$INPUT" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(d.get('tool_input',{}).get('command','') or '')
" 2>/dev/null)

  # # cmm-exempt in command string bypasses the block
  if echo "$BASH_CMD" | grep -q '# cmm-exempt'; then
    exit 0
  fi
fi

# --- Recovery-message helpers (shared by the Bash and Grep branches) ---
# The block message is the whole product of a gate. A gate that names the exact
# call to run converts far better than one that prints a "..." placeholder, so
# these substitute the real search term wherever it can be recovered.

# _extract_term <command-or-pattern> -> a best-effort search term, possibly empty.
# Prefers the first quoted string (grep -n "reqStatus" foo.pl), else the first
# non-flag, non-path token after the navigation verb.
# _narrow_to_search_segment <command> -> the sub-command that does the searching.
#
# Compound commands are routinely narrated with echo labels:
#   git -C apps/mobile status | head -20; echo "=== spec coverage ==="; \
#   grep -n "changeTarget" apps/mobile/src/.../comms.service.spec.ts
# _extract_term takes the FIRST quoted string in the command, which here is the
# echo label — so the block correctly fired and then suggested
#   search_code(pattern="=== spec: changeTarget/_fetch coverage ===")
# a call that runs and returns nothing. Observed live 2026-09-04.
#
# Same failure class the --include='*.pl' fix already addressed: a
# plausible-but-wrong term converts worse than a bare "..." placeholder, because
# it looks correct. Narrow to the segment owning the search verb first.
#
# Splits on ; && || and newlines only — NOT on a single `|`, because a grep and
# its pipe sink belong to the same segment (`grep foo src/ | head -40`).
_narrow_to_search_segment() {
  local s="$1" seg stripped
  local nl=$'\n'
  local tmp="${s//&&/$nl}"
  tmp="${tmp//||/$nl}"
  tmp="${tmp//;/$nl}"
  while IFS= read -r seg; do
    # Strip leading whitespace, env assignments and sudo before reading the verb.
    stripped=$(printf '%s' "$seg" | sed -E 's/^[[:space:]]+//; s/^([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)+//; s/^sudo[[:space:]]+//')
    case "$stripped" in
      grep\ *|egrep\ *|fgrep\ *|rg\ *|ack\ *|ag\ *|ugrep\ *|find\ *)
        printf '%s' "$seg"; return 0 ;;
    esac
    # `git grep` counts, but only when grep is the SUBCOMMAND. A bare `git -C dir
    # branch` must not win the segment: it owns no search term, so selecting it
    # yields the "..." placeholder and loses the real one further along. Peel the
    # repo/config-selection global flags, then require grep.
    if printf '%s' "$stripped" | grep -qE '^git([[:space:]]+(-C[[:space:]]+[^[:space:]]+|--git-dir=[^[:space:]]+|--work-tree=[^[:space:]]+|--no-pager|-c[[:space:]]+[^[:space:]]+))*[[:space:]]+grep([[:space:]]|$)'; then
        printf '%s' "$seg"; return 0
    fi
  done <<< "$tmp"
  # No segment clearly owns a search verb -> unchanged (previous behaviour).
  printf '%s' "$s"
}

_extract_term() {
  local s="$1" t=""
  # Narrow BEFORE the filter-flag strip below, so an echo label in a sibling
  # segment cannot supply the term.
  s="$(_narrow_to_search_segment "$s")"
  # Drop value-carrying filter flags BEFORE looking for a quoted term: their
  # argument is a glob or a file type, never the thing being searched for.
  # `grep -rn 'foo' src/ --include='*.pl'` must yield foo, not *.pl -- and a
  # plausible-but-wrong term is worse for conversion than the old "..."
  # placeholder, because search_graph(name_pattern="*.pl") looks correct and
  # returns nothing. That misfires hardest on the Perl case WS2 exists to fix.
  s=$(printf '%s' "$s" | sed -E "s/(--(include|exclude|exclude-dir|type|type-add|glob|iglob|file)|[[:space:]]-[tgf])(=|[[:space:]]+)('[^']*'|\"[^\"]*\"|[^[:space:]]+)/ /g")
  # `[^']*` anchors to the FIRST quoted string; a leading `.*` is greedy and
  # lands on the LAST one, which is the opposite of what the comment promises.
  t=$(printf '%s' "$s" | sed -nE "s/[^']*'([^']{2,64})'.*/\1/p" | head -1)
  [ -z "$t" ] && t=$(printf '%s' "$s" | sed -nE 's/[^"]*"([^"]{2,64})".*/\1/p' | head -1)
  if [ -z "$t" ]; then
    t=$(printf '%s' "$s" | sed -nE 's/.*(^|[[:space:]|;&(])(grep|rg)[[:space:]]+((-[^[:space:]]+[[:space:]]+)*)([^-[:space:]][^[:space:]]*).*/\5/p' | head -1)
    case "$t" in */*) t="" ;; esac   # a path, not a search term
  fi
  printf '%s' "$t"
}

# _cmm_recovery_lines <term> -> the two-or-three CMM call lines for the message.
# An identifier-shaped term goes to search_graph first (it resolves definitions);
# anything with regex metacharacters goes to search_code first.
#
# Every emitted call carries project= -- it is a REQUIRED argument on all of
# these tools, and the search term goes in search_code's `pattern`, not `query`
# (there is no `query` parameter). See cmm_project_name() in
# hooks/lib/cmm-registered.sh for why printing a call that cannot run is worse
# than printing no call at all.
_cmm_recovery_lines() {
  local term="$1"
  # $2: the target's own project when it lives in another checkout (see _other_checkout).
  local proj="${2:-}"
  [ -n "$proj" ] || proj="$(cmm_project_name 2>/dev/null)"
  # Omit the argument entirely when the root is unknown; project="" fails the
  # same way a missing project does, and a visibly-empty argument reads as a
  # tool defect rather than a prompt to supply the value.
  local p=""
  [ -n "$proj" ] && p=", project=\"${proj}\""
  if [ -z "$term" ]; then
    printf '%s\n%s\n%s' \
      "  - Symbol search:  mcp__codebase-memory-mcp__search_graph(name_pattern=\"...\"${p})" \
      "  - Text search:    mcp__codebase-memory-mcp__search_code(pattern=\"...\"${p})" \
      "  - Fetch source:   mcp__codebase-memory-mcp__get_code_snippet(qualified_name=\"...\"${p})"
    return
  fi
  local is_ident=false
  if printf '%s' "$term" | grep -qE '^[A-Za-z_][A-Za-z0-9_:]{1,63}$'; then is_ident=true; fi
  if [ "$is_ident" = true ]; then
    printf '%s\n%s' \
      "  - Symbol search:  mcp__codebase-memory-mcp__search_graph(name_pattern=\"${term}\"${p})" \
      "  - Text search:    mcp__codebase-memory-mcp__search_code(pattern=\"${term}\"${p})"
  else
    printf '%s\n%s' \
      "  - Text search:    mcp__codebase-memory-mcp__search_code(pattern=\"${term}\"${p})" \
      "  - Symbol search:  mcp__codebase-memory-mcp__search_graph(name_pattern=\"${term}\"${p})"
  fi
}

# _other_checkout <target-path> <cwd> -> sets _OCN/_OCR/_OCI when the target is in a
# git checkout other than the session's (a sibling worktree, a clone). That
# checkout is its own CMM project: the redirect must name IT, and say when it has
# no index yet. Naming the session's project there returns nothing, which reads as
# "not indexed" -- observed 2026-11-14, see cmm_other_checkout().
_OCN=""; _OCR=""; _OCI=""
_other_checkout() {
  local target="$1" cwd="$2" oc
  [ -n "$target" ] && [ -n "$cwd" ] && declare -F cmm_other_checkout >/dev/null || return 0
  # The raw cwd too: a non-git session root (a multi-repo /work) has no checkout root.
  oc="$(cmm_other_checkout "$target" "$(cmm_checkout_root "$cwd")" "$cwd")"
  [ -n "$oc" ] && IFS=$'\t' read -r _OCN _OCR _OCI <<< "$oc"
  return 0
}

# _first_abs_path <command> -> the first absolute path argument of the search
# segment that exists on disk; else the directory of a leading `cd /abs`; else
# nothing (relative paths then resolve inside the session's own checkout).
_first_abs_path() {
  local seg tok toks
  seg="$(_narrow_to_search_segment "$1")"
  # read -a, not `for tok in $seg`: an unquoted expansion would glob `*.pm` against the cwd.
  read -ra toks <<< "$seg"
  for tok in "${toks[@]}"; do
    tok="${tok#[\"\']}"; tok="${tok%[\"\']}"
    case "$tok" in
      /*) [ -e "$tok" ] && { printf '%s' "$tok"; return 0; } ;;
    esac
  done
  # `cd /other/checkout && grep ... src/`: relative paths resolve in the cd target.
  local re='^[[:space:]]*cd[[:space:]]+["'\'']?(/[^"'\''[:space:];&|]+)'
  [[ "$1" =~ $re ]] && [ -d "${BASH_REMATCH[1]}" ] && printf '%s' "${BASH_REMATCH[1]}"
  return 0
}

# _perl_note <text> -> a Perl reassurance line when the blocked target is Perl.
# Observed failure mode: an agent blocked on `grep --include='*.pm' Foo::Bar .`
# reads a generic message, concludes CMM cannot search Perl, and falls back to
# Read. Perl IS a Hybrid LSP language here; say so at the moment of blocking,
# because that is the only moment the agent is asking the question.
_perl_note() {
  # `*.pl*` is a substring match, so it fired on .plist, .plugin.ts and .pm2 —
  # telling an agent searching a TypeScript file that Perl is indexed. Anchor
  # each extension at a word boundary instead: the extension must be followed by
  # a non-alphanumeric or end of string.
  case "$1" in
    *.pl|*.pm|*.pl[!a-zA-Z0-9]*|*.pm[!a-zA-Z0-9]*|*perl*|*Perl*)
      printf '\n%s' "  Perl is fully indexed (Hybrid LSP): packages, @ISA / use parent inheritance,
  Exporter import maps and bless self-type inference all resolve. Use the graph." ;;
  esac
}

if [ "$TOOL_NAME" = "Bash" ]; then

  # Only block when command is a navigation verb against a source path.
  # Inspect only the command HEAD, dropping the two constructs whose trailing text
  # is CONTENT/DESTINATION rather than a navigation argument:
  #   - output redirection (`>`, `>>`): everything from the first `>` is a write
  #     target, not a path being searched. `cat > x.gd <<'EOF' ... EOF` false-
  #     positived because the verb (cat) matched and a path token in the written
  #     body matched the source-path regex.
  #   - heredoc (`<<`): the body is written content, not a search target.
  # We cut at the first `>` and the first `<<` ONLY — NOT a bare single `<`. A bare
  # `<` is an input redirect or process substitution (`grep foo < src/x`,
  # `diff <(cat src/a.py)`) whose path IS real navigation and must still block
  # (QA round 1, F-01). `2>/dev/null` is safe: the source path precedes the `2>`,
  # so it survives in the head.
  BNAV_HEAD="${BASH_CMD%%>*}"
  BNAV_HEAD="${BNAV_HEAD%%<<*}"
  # Match the nav verb only in COMMAND position — at the start of the command or
  # right after a separator (whitespace, |, ;, &, '(') and followed by whitespace
  # or end. A bare regex like `(grep|...)` matched the verb as a SUBSTRING of an
  # argument (e.g. `git add hooks/global/cmm-grep-nudge.sh` matched "grep" inside
  # the filename, and "headers"/"catalog" would match head/cat), false-positiving
  # on commands that merely name such a file. The path regex stays substring-based
  # (path fragments legitimately appear mid-argument).
  # A verb in PIPE-SINK position consumes upstream stdout; it is not navigation
  # against a path, and CMM has no replacement to offer for it. Measured
  # 2026-09-03: `git log --oneline | cat` and `git diff --stat | cat` were blocked
  # as "code search" because the character before `cat` is a SPACE, which the
  # separator class below matches — dropping `|` from that class would fix
  # nothing. Neutralize the sink occurrence first. The pipeline HEAD, which is
  # what actually names paths (`cat src/a.py | grep foo`), still matches normally.
  # Quoted pipes are safe: `grep 'a|b' src/x` leaves `b` unmatched, and
  # `grep 'a|cat' src/x` fails the trailing-whitespace requirement.
  #
  # A verb left DANGLING at the end of the head — no argument after it — owns no
  # path, so it cannot be navigation. This is what the `<<` cut above creates:
  #
  #   git -C /repo/apps/mobile commit --no-edit -m "$(cat <<'EOF' … EOF)"
  #
  # cuts to `… -m "$(cat `, and the bare `cat` (preceded by `(`, which is in the
  # separator class) then matched the verb test while `apps/` in the `git -C`
  # PATH satisfied the path test — verb and path taken from two different
  # commands. Observed live 2026-09-04 blocking a commit whose message body came
  # from a here-doc: the same shape ctx-execute-enforcer.sh was fixed for in
  # 4d26952, blocked here instead, so the fix bought the agent nothing.
  #
  # Narrow, not a heredoc special case: the invariant is that the verb and the
  # path must belong to the SAME command. `cat src/a.py` keeps its argument and
  # still blocks; `cat < src/x.py` is untouched because a bare `<` is never cut
  # (QA round 1, F-01); `echo "$(cat apps/x.ts)"` has no cut at all and blocks.
  BNAV_SCAN=$(printf '%s ' "$BNAV_HEAD" \
    | sed -E 's/\|[[:space:]]*(grep|rg|find|cat|head|tail|wc)[[:space:]]/| _sink_ /g' \
    | sed -E 's/(^|[[:space:]|;&(])(grep|rg|find|cat|head|tail|wc)[[:space:]]*$/\1_dangling_ /')
  #
  # The invariant is enforced per SIMPLE COMMAND: split on ; & | and newlines
  # outside quotes, and block only when one segment holds both the verb and the
  # path. Testing the whole line let a verb in one command pair with a path in
  # another. Observed 2026-12-17 in a qa-manager subagent:
  #   bash ~/Sources/claude-qa-manager/lib/set-phase.sh $S merging; cat panel-models.json
  # blocked as code search (`lib/` from the script being RUN, `cat` from a JSON
  # read), and so did the `( cd $S; … )` rewrite cwd-guard had recommended.
  #
  # Reading a document is not code search: cat/head/tail/wc whose every file
  # argument is Markdown, JSON, YAML… passes, as the rules promise. grep/rg/find
  # stay gated (search_code covers .md), and so does any argument that is not
  # plainly a document (a source file, a variable, a substitution).
  # $1 has lost everything after the first `>`, so a document read is let through
  # only if the uncut command ($2, redirections removed) is clean as well:
  #   cat apps/x/README.md 2>/dev/null; grep -rn foo src/
  # Still blocked, use Read: document reads in a loop or conditional, after an env
  # prefix, with a trailing comment, with a non-numeric option value, or piped to a
  # grep whose pattern names a source dir.
  _bnav_same_command() {
    command -v python3 >/dev/null 2>&1 || {
      # Without python3, keep the old whole-line test (over-blocks, never under).
      echo "$1" | grep -qE '(^|[[:space:]|;&(])(grep|rg|find|cat|head|tail|wc)([[:space:]]|$)' \
        && echo "$1" | grep -qE '(src/|app/|apps/|lib/|pkg/|internal/|hooks/|agents/|scripts/)'
      return
    }
    printf '%s\0%s' "$1" "$2" | python3 -c '
import re, shlex, sys
def split(s):
    segs = []; cur = ""; q = None; esc = False
    for ch in s:
        if esc:                               # \X outside quotes: X is literal
            cur += " " if ch == "\n" else ch  # (\<newline> continues the command)
            esc = False
        elif q:
            cur += ch
            if ch == q: q = None
        elif ch == "\\":
            esc = True; cur += ch
        elif ch in "\"'"'"'":
            q = ch; cur += ch
        elif ch in ";&|\n":
            segs.append(cur); cur = ""
        else:
            cur += ch
    return segs + [cur]
verb = re.compile(r"(^|[\s(])(grep|rg|find|cat|head|tail|wc)(\s|$)")
path = re.compile(r"(src/|app/|apps/|lib/|pkg/|internal/|hooks/|agents/|scripts/)")
doc = re.compile(r"\.(md|mdx|markdown|txt|rst|json|jsonc|jsonl|ya?ml|toml|csv|log)$", re.I)
def reads_docs(x):
    if re.search(r"[<`]|\$\(", x): return False
    try: w = shlex.split(x.strip(" \t()"))
    except ValueError: return False
    if not w or w[0] not in ("cat", "head", "tail", "wc"): return False
    # Bare numbers are option values (head -n 20) or the fd left by a cut 2>.
    files = [a for a in w[1:] if not a.startswith("-") and not a.isdigit()]
    return bool(files) and all(doc.search(a) for a in files)
head, _, full = sys.stdin.read().partition("\0")
hits = [x for x in split(head) if verb.search(x) and path.search(x)]
if hits and all(reads_docs(x) for x in hits):
    # Quoted strings match first and are kept, so a > inside one is not a redirect.
    # A stray quote (a comment, a here-doc) can still mispair them, so a "target"
    # holding a navigation verb is kept too.
    full = re.sub(r"\\.|\x22(?:\\.|[^\x22\\])*\x22|\x27[^\x27]*\x27"
                  r"|((?:(?<!\S)\d+|&)?>{1,2}[|&]?\s*(?:\x22[^\x22`]*\x22|\x27[^\x27]*\x27|[^\s;&|<>()\x22\x27`]*))",
                  lambda m: " " if m.group(1) and not verb.search(m.group(1)) else m.group(0), full, flags=re.S)
    hits = [x for x in split(full) if verb.search(x) and path.search(x) and not reads_docs(x)]
sys.exit(0 if hits else 1)'
  }
  if _bnav_same_command "$BNAV_SCAN" "$BASH_CMD"; then

    # CMM availability check for Bash block (fail-open if CMM not configured)
    BASH_CWD=$(echo "$INPUT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('cwd',''))" 2>/dev/null)
    # Normalize path to resolve symlinks (macOS /var/folders -> /private/var/folders)
    BASH_REPO_ROOT=$(cd "${BASH_CWD:-.}" 2>/dev/null && pwd -P) || BASH_REPO_ROOT="${BASH_CWD:-.}"
    BASH_CMM_FOUND=false
    cmm_is_registered "$BASH_REPO_ROOT" && BASH_CMM_FOUND=true

    # Only block when CMM sentinel is present (index is ready)
    BASH_PROJECT_HASH=$(echo "$BASH_REPO_ROOT" | md5 -q 2>/dev/null || echo "$BASH_REPO_ROOT" | md5sum | awk '{print $1}')
    BASH_SENTINEL="/tmp/cmm-session-ready-${BASH_PROJECT_HASH}"
    if [ "$BASH_CMM_FOUND" = true ] && [ -f "$BASH_SENTINEL" ] && ! grep -q '^stale$' "$BASH_SENTINEL" 2>/dev/null; then
      # Name the CONCRETE call, not a template. Measured 2026-09-03: gates that
      # name a specific replacement convert 36-50% of blocks; gates that leave a
      # "..." placeholder convert 13-25%, and gates naming no alternative ~0%,
      # sending 90-95% of blocks straight back to Read/Bash.
      _TERM=$(_extract_term "$BASH_CMD")
      _other_checkout "$(_first_abs_path "$BASH_CMD")" "$BASH_REPO_ROOT"
      # The bypass is deliberately NOT the closing line. Observed 2026-09-04: a
      # session read "Add # cmm-exempt to bypass" as the recommended next action,
      # appended it to its next four commands -- including a source-code grep
      # this gate exists to redirect -- and made no further CMM calls all
      # session. The escape hatch must stay discoverable (removing it risks
      # wedging a session), but it is for NON-CODE targets, and saying so is
      # what stops it becoming the default.
      cat >&2 <<EOF
BLOCKED: Use CMM tools instead of Bash navigation for code search.
$(_cmm_recovery_lines "$_TERM" "$_OCN")$(_perl_note "$BASH_CMD")
${_OCN:+$(cmm_other_checkout_note "$_OCN" "$_OCR" "$_OCI")
}See skill \`cmm-rules\` for the full protocol.
(If this target is NOT source code -- generated output, a build artifact, a
data file -- add '# cmm-exempt' to the command. Do not use it to grep source.)
EOF
      bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "bash-nav" 2>/dev/null || true
      exit 2
    fi
  fi
  exit 0
fi

PARSED=$(echo "$INPUT" | python3 -c "
import sys,json
d=json.load(sys.stdin)
ti=d.get('tool_input',{})
glob_field=ti.get('glob','') or ''
type_field=ti.get('type','') or ''
path_field=ti.get('path','') or ''
pattern_field=ti.get('pattern','') or ''
print(glob_field)
print(type_field)
print(path_field)
print(pattern_field)
" 2>/dev/null)

GLOB_FIELD=$(echo "$PARSED" | sed -n '1p')
TYPE_FIELD=$(echo "$PARSED" | sed -n '2p')
PATH_FIELD=$(echo "$PARSED" | sed -n '3p')
PATTERN_FIELD=$(echo "$PARSED" | sed -n '4p')

# --- Exception: Planning/Config Paths (check path early) ---
case "$PATH_FIELD" in
  */.vbw-planning/*|*/.planning/*|*/.claude/*|*/node_modules/*|*/.git/*) exit 0 ;;
esac

# --- CMM Availability Check (safety valve — don't block if CMM isn't configured) ---
# Determine repo root from path field or cwd
if [ -n "$PATH_FIELD" ] && [ -d "$PATH_FIELD" ]; then
  REPO_ROOT=$(git -C "$PATH_FIELD" rev-parse --show-toplevel 2>/dev/null)
elif [ -n "$PATH_FIELD" ] && [ -f "$PATH_FIELD" ]; then
  REPO_ROOT=$(git -C "$(dirname "$PATH_FIELD")" rev-parse --show-toplevel 2>/dev/null)
fi
if [ -z "$REPO_ROOT" ]; then
  CWD=$(echo "$INPUT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('cwd',''))" 2>/dev/null)
  REPO_ROOT="${CWD:-.}"
fi

CMM_FOUND=false
cmm_is_registered "$REPO_ROOT" && CMM_FOUND=true
# If CMM not found anywhere, allow Grep (fail open)
[ "$CMM_FOUND" = false ] && exit 0

# --- Extra extensions cache (from .codebase-memory.json) ---
# Repo-specific source extensions (.cgi is the motivating case) are known to
# neither this hook's built-in list nor CMM itself; both learn them only from
# `extra_extensions` in a repo-root .codebase-memory.json. The two therefore
# agree, and a repo without that file fails open consistently — CMM does not
# index those files and the gate does not claim them.
#
# The cache key includes the config's mtime. Keying on REPO_ROOT alone made the
# first read permanent: adding .cgi to .codebase-memory.json had no effect until
# the /tmp file was manually deleted, so the gate kept using a months-old
# extension list while CMM used the new one.
_EXT_CACHE=""
if [ -n "$REPO_ROOT" ]; then
  _CMM_CFG="${REPO_ROOT}/.codebase-memory.json"
  # GNU FIRST, BSD second -- the order is load-bearing, not stylistic. On GNU
  # coreutils `-f` is --file-system, which SUCCEEDS for any existing file and
  # prints filesystem info, so `stat -f %m || stat -c %Y` never reaches the
  # fallback and the key becomes a per-platform constant. `-c` is unknown to BSD
  # stat, which exits non-zero, so trying it first degrades correctly on both.
  # This hook installs to ~/.claude and runs for every repo, so getting it
  # backwards restores the "first read is permanent" bug on all of Linux.
  _CFG_MTIME=$(stat -c %Y "$_CMM_CFG" 2>/dev/null || stat -f %m "$_CMM_CFG" 2>/dev/null || echo 0)
  _EXT_CACHE="/tmp/cmm-user-ext-$(echo -n "$REPO_ROOT" | md5 -q 2>/dev/null || echo -n "$REPO_ROOT" | md5sum 2>/dev/null | cut -d' ' -f1)-${_CFG_MTIME}"
  if [ ! -f "$_EXT_CACHE" ]; then
    python3 -c "
import json, os
for p in ['${REPO_ROOT}/.codebase-memory.json']:
    if os.path.isfile(p):
        try:
            for ext in json.load(open(p)).get('extra_extensions',{}):
                print(ext)
        except: pass
" 2>/dev/null > "$_EXT_CACHE" || rm -f "$_EXT_CACHE"
  fi
fi

# Helper: check if a filename matches code extensions (inline list + extra_extensions)
_is_code_file() {
  local f="$1"
  case "$f" in
    *.py|*.go|*.js|*.jsx|*.ts|*.tsx|*.rs|*.java|*.cpp|*.cc|*.cxx|*.c|*.h|*.hpp|\
    *.cs|*.php|*.lua|*.scala|*.kt|*.rb|*.sh|*.bash|*.zsh|*.zig|*.ex|*.exs|*.hs|\
    *.swift|*.dart|*.pl|*.pm|*.groovy|*.erl|*.r|*.R|*.clj|*.fs|*.jl|*.el|*.cu|\
    *.sql|*.vue|*.svelte|*.graphql|*.proto|*.ml|*.m|*.mm|*.nix|*.elm|*.lean|\
    *.f90|*.f95|*.f03|*.f08|*.cuh|*.v|*.sv|*.glsl|*.frag|*.vert)
      return 0 ;;
  esac
  if [ -n "$_EXT_CACHE" ] && [ -s "$_EXT_CACHE" ]; then
    local bn; bn=$(basename "$f")
    while IFS= read -r _ext; do
      case "$bn" in *"$_ext") return 0 ;; esac
    done < "$_EXT_CACHE"
  fi
  return 1
}

SHOULD_BLOCK=false
BLOCK_TARGET=""

# --- Check glob field for code extensions ---
if [ -n "$GLOB_FIELD" ]; then
  _GLOB_MATCHED=false
  # Handle brace-expansion globs like *.{ts,tsx}
  if echo "$GLOB_FIELD" | grep -q '{.*}'; then
    _BRACE_CONTENT=$(echo "$GLOB_FIELD" | sed 's/.*{\(.*\)}.*/\1/')
    IFS=',' read -ra _EXTS <<< "$_BRACE_CONTENT"
    for _EXT in "${_EXTS[@]}"; do
      if _is_code_file "file.$_EXT"; then _GLOB_MATCHED=true; break; fi
    done
  fi
  # Standard glob: extract extension suffix
  if [ "$_GLOB_MATCHED" = false ]; then
    _GLOB_SUFFIX="${GLOB_FIELD##*\*}"
    if [ -n "$_GLOB_SUFFIX" ] && [ "$_GLOB_SUFFIX" != "$GLOB_FIELD" ]; then
      _is_code_file "file${_GLOB_SUFFIX}" && _GLOB_MATCHED=true
    fi
  fi
  if [ "$_GLOB_MATCHED" = true ]; then
    SHOULD_BLOCK=true
    BLOCK_TARGET="glob='$GLOB_FIELD'"
  fi
fi

# --- Check type field for code types ---
if [ "$SHOULD_BLOCK" = false ] && [ -n "$TYPE_FIELD" ]; then
  case "$TYPE_FIELD" in
    py|python|go|js|jsx|ts|tsx|rust|java|cpp|c|cs|csharp|php|lua|scala|kotlin|\
    rb|ruby|sh|bash|zsh|zig|elixir|haskell|swift|dart|perl|groovy|erlang|r|\
    clojure|fsharp|julia|elisp|cuda|sql|vue|svelte|graphql|protobuf|ocaml|\
    objc|nix|elm|lean|fortran|verilog|glsl)
      SHOULD_BLOCK=true
      BLOCK_TARGET="type='$TYPE_FIELD'" ;;
  esac
fi

# --- Check path field for specific code file (only if glob/type not set) ---
if [ "$SHOULD_BLOCK" = false ] && [ -z "$GLOB_FIELD" ] && [ -z "$TYPE_FIELD" ] && [ -n "$PATH_FIELD" ]; then
  if _is_code_file "$PATH_FIELD"; then
    SHOULD_BLOCK=true
    BLOCK_TARGET="path='$(basename "$PATH_FIELD")'"
  fi
fi

# --- Allow if no code target detected ---
[ "$SHOULD_BLOCK" = false ] && exit 0

# --- Block: Redirect to CMM search tools (stderr, exit 2) ---
# PATTERN_FIELD is the term the agent was actually looking for; substituting it
# turns a form to fill in into a call to run. Perl targets get an extra line --
# see _perl_note.
_GCWD=$(echo "$INPUT" | python3 -c "import sys,json; print(json.load(sys.stdin).get('cwd',''))" 2>/dev/null)
[ -n "$PATH_FIELD" ] && [ -e "$PATH_FIELD" ] && _other_checkout "$PATH_FIELD" "${_GCWD:-$PWD}"
cat >&2 <<EOF
BLOCKED: Use CMM tools instead of Grep for code search on $BLOCK_TARGET.
$(_cmm_recovery_lines "$PATTERN_FIELD" "$_OCN")
  - Trace callers:  mcp__codebase-memory-mcp__trace_path$(_perl_note "$GLOB_FIELD $TYPE_FIELD $PATH_FIELD")
  Grep is allowed for: non-code files (JSON, YAML, Markdown, config, env)
${_OCN:+$(cmm_other_checkout_note "$_OCN" "$_OCR" "$_OCI")
}See skill \`cmm-rules\` for the full protocol.
EOF

# --- Block Counter ---
bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "grep" 2>/dev/null || true

exit 2
