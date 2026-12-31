#!/bin/bash
# ctx-execute-cmm-nudge.sh — PreToolUse hook: hard-block source-code search laundered through ctx_execute in indexed CMM repos (plugin-form and MCP-server-form coverage).
# BLOCKING: exits 2 when tool_input.code is an unambiguous grep/rg/ack/ag/ugrep/find-name against an indexed project path.
# BLOCKING: also exits 2 on a whole-disk scan of this machine (find /, find ~, os.walk('/')) run from shell, Python, JavaScript, Perl, Ruby or PHP, indexed repo or not. Scans inside ssh or a container pass.
# WARNING: a Python payload that searches source, or a recursive search inside a compound or multi-line payload (cd X && grep -rn ...) exits 0 with an additionalContext advisory; anything else exits 0 silently.
#
# Install: cp hooks/project/ctx-execute-cmm-nudge.sh .claude/hooks/ && chmod +x .claude/hooks/ctx-execute-cmm-nudge.sh
# Register in .claude/settings.json (Phase 57 G3 — plugin-form FIRST, MCP-server-form second):
#   "hooks": { "PreToolUse": [{
#     "matcher": "mcp__plugin_context-mode_context-mode__ctx_execute|mcp__context-mode__ctx_execute",
#     "hooks": [{"type": "command", "command": "bash .claude/hooks/ctx-execute-cmm-nudge.sh"}] }] }
# Matcher: PreToolUse: plugin-form (mcp__plugin_context-mode_context-mode__ctx_execute) OR
#                      MCP-server-form (mcp__context-mode__ctx_execute) — see internal tool_name probe.
#
# Sibling of hooks/project/grep-cmm-gate.sh (Grep-tool hard block). Same REPLACE WITH: machine-readable recovery format.
# Parser is intentionally conservative per 46-CONTEXT.md — single-statement, pipe-less, heredoc-less command lines only; anything else fails open.

# --- Input Parsing ---
INPUT=$(cat 2>/dev/null)
[ -z "$INPUT" ] && exit 0

# Parse JSON + classify the code field in one python3 block.
# Output (one per line):
#   1: tool_name
#   2: kind (grep-family | find-name | other | exempt | empty)
#   3: pattern (extracted search term; empty when kind=other/exempt/empty)
#   4: target_path (extracted last positional arg, or empty)
#   5: cwd
PARSED=$(echo "$INPUT" | python3 -c "
import sys, json, re, shlex, os

def emit(tool_name='', kind='other', pattern='', target='', cwd=''):
    print(tool_name)
    print(kind)
    print(pattern)
    print(target)
    print(cwd)

try:
    d = json.load(sys.stdin)
except Exception:
    emit()
    sys.exit(0)

tool_name = d.get('tool_name','') or ''
ti = d.get('tool_input',{}) or {}
cwd = d.get('cwd','') or ''

# ctx_execute / ctx_execute_file carry the payload in .code; ctx_batch_execute
# carries a list of {label, command}. Registering only ctx_execute left the
# batch tool completely ungated: a blocked Bash grep became
# ctx_batch_execute(grep -rn ...) and sailed through. Reported by a live session
# 2026-09-04: the two hooks composed into a hole rather than a fence.
# NOTE: this whole program is passed to python3 -c inside a DOUBLE-QUOTED shell
# string, so a literal double quote anywhere in it -- even in a comment --
# truncates the program silently; it then prints nothing and the caller fails
# open. Single quotes only, here and below.
_cmds = []
if tool_name.endswith('ctx_batch_execute'):
    for _c in (ti.get('commands') or []):
        if isinstance(_c, dict) and isinstance(_c.get('command'), str):
            _cmds.append(_c['command'])
else:
    _cmds.append(ti.get('code','') or '')

# Classify on the first command that LOOKS like a code search, so one grep
# hidden among several batch commands is still caught. This verb set mirrors
# GREP_FAMILY below and must stay in lockstep with it.
_SEARCH_VERBS = ('grep', 'egrep', 'fgrep', 'rg', 'ack', 'ag', 'ugrep', 'find')
code = _cmds[0] if _cmds else ''
for _c in _cmds:
    _toks = _c.strip().split()
    if _toks and _toks[0].rsplit('/', 1)[-1] in _SEARCH_VERBS:
        code = _c
        break

# Accept both install-form prefixes across all THREE ctx execution tools. The
# install matcher in setup.sh, this set, and the 'case \$TOOL_NAME' block near
# the bottom of this file are three layers that must agree — the header note
# warned that widening the matcher requires updating all of them together, and
# that is what this change does. Previously only ctx_execute was routed, which
# made ctx_batch_execute a documented-in-hindsight bypass.
# Any other tool_name routes to 'other' and exits 0 (no nudge needed).
_ACCEPTED = {
    'mcp__plugin_context-mode_context-mode__ctx_execute',
    'mcp__plugin_context-mode_context-mode__ctx_execute_file',
    'mcp__plugin_context-mode_context-mode__ctx_batch_execute',
    'mcp__context-mode__ctx_execute',
    'mcp__context-mode__ctx_execute_file',
    'mcp__context-mode__ctx_batch_execute',
}
if tool_name not in _ACCEPTED:
    emit(tool_name, 'other', '', '', cwd)
    sys.exit(0)

if not code.strip():
    emit(tool_name, 'empty', '', '', cwd)
    sys.exit(0)

# Exempt marker anywhere in code
if '# cmm-exempt' in code:
    emit(tool_name, 'exempt', '', '', cwd)
    sys.exit(0)

# Whole-disk scan, also inside strings (subprocess.run('find / ...')
# is one quoted token to shlex). Checked before any project lookup: / is in no
# project. Observed 2026-12-13: a subagent's find / -path ... ran 28 minutes for a
# module that existed only in a container, and outlived the agent.
# Only a scan that RUNS on this machine counts, so find the commands and calls
# instead of matching text: a find that is an argument of ssh, docker or echo is
# not a command here. shortcut: names built at run time are not followed, and
# languages other than shell and Python are matched by call shape; use a real parser
# if either misses scans in practice.
_ROOT = re.compile(r'(?:/|(?:~|\x24HOME|\x24\{HOME\}|/Users|/home|' + re.escape(os.path.expanduser('~').rstrip('/') or '/') + r')/?)\Z')
_WRAP = set('sudo doas env time timeout gtimeout nohup nice ionice command exec builtin xargs if elif while until do then else { !'.split())
_HEREDOC = re.compile(r'<<-?\s*[\x27\x22\x5c]?([A-Za-z_]\w*)[\x27\x22]?')

def _commands(s, i=0, close=''):
    # Simple commands in shell text as (words, heredoc bodies), and the end index.
    # Recurses into command substitutions, which run even inside double quotes.
    out, words, docs, want = [], [], [], []
    w, skip, depth = None, False, 0
    def subst(i):
        sub, i = _commands(s, i + (1 if s[i] == '\x60' else 2), '\x60' if s[i] == '\x60' else ')')
        out.extend(sub)
        return i
    while i < len(s):
        c, two = s[i], s[i:i+2]
        if c == '\x5c':
            if two[1:] != '\n':
                w = (w or '') + two[1:]
            i += 2
            continue
        if c == '\x27':
            j = s.find(c, i + 1)
            j = len(s) if j < 0 else j
            w, i = (w or '') + s[i+1:j], j + 1
            continue
        if c == '\x22':
            w, i = w or '', i + 1
            while i < len(s) and s[i] != '\x22':
                if s[i] == '\x5c':
                    w, i = w + s[i+1:i+2], i + 2
                elif s[i] == '\x60' or s[i:i+2] == '\x24(':
                    w, i = w + '?', subst(i)
                else:
                    w, i = w + s[i], i + 1
            i += 1
            continue
        if c == '#' and w is None:
            j = s.find('\n', i)
            i = len(s) if j < 0 else j
            continue
        if two == '\x24(' or (c == '\x60' and close != c):
            w, i = (w or '') + '?', subst(i)
            continue
        if two == '\x24\x27':
            m = re.compile(r'(?:\x5c.|[^\x27\x5c])*', re.S).match(s, i + 2)
            w, i = (w or '') + m.group(0), m.end() + 1
            continue
        if c not in ' \t\r\n;&|()<>\x60':
            w, i = (w or '') + c, i + 1
            continue
        # The word ends here. The 2 of 2>/dev/null and a redirect target are not arguments.
        if w is not None and not skip and not (c in '<>' and w.isdigit()):
            words.append(w)
        if w is not None:
            w, skip = None, False
        if c in '<>' or two == '&>':
            m = _HEREDOC.match(s, i)
            if m:
                want.append((docs, m.group(1)))
                i = m.end()
            else:
                skip, i = True, i + len(re.match(r'[<>&|]+', s[i:i+3]).group(0))
            continue
        i += 1
        if c in ' \t\r':
            continue
        if words or docs or want:
            out.append((words, docs))
        words, docs, skip = [], [], False
        if c == close and depth == 0:
            return out, i
        depth = max(0, depth + (c == '(') - (c == ')'))
        if c == '\n':
            for body, tag in want:
                m = re.compile(r'^[ \t]*' + tag + r'[ \t]*(?=\n|\Z)', re.M).search(s, i)
                body.append(s[i:m.start() if m else len(s)])
                i = m.end() if m else len(s)
            want = []
    if w is not None and not skip:
        words.append(w)
    out.append((words, docs))
    return out, i

def _argv_scan(w, docs=(), n=0):
    # The whole-disk scan one command runs, or ''.
    while w and (w[0] in _WRAP or re.match(r'\w+=|-|\d+[smhd]?\Z', w[0])):
        w = w[2 if re.match(r'-[ug]\Z', w[0]) else 1:]
    if not w or n > 4:
        return ''
    verb, a = w[0].rsplit('/', 1)[-1], w[1:]
    if verb in ('find', 'gfind'):
        if any(x == '-maxdepth' and re.match(r'[0-3]\Z', y) for x, y in zip(a, a[1:])):
            return ''
        while a and re.match(r'-[A-Za-z]\Z', a[0]):
            a = a[1:]
        for p in a:
            if p[:1] in ('-', '(', '!'):
                break
            if _ROOT.match(p):
                return 'find ' + p
        return ''
    if verb == 'eval':
        return _scan(' '.join(a), 'shell', n + 1)
    m = re.match(r'((?:ba|z|da|k)?sh|python|node|perl|ruby)[\d.]*\Z', verb)
    if not m:
        return ''
    lang = 'shell' if m.group(1).endswith('sh') else m.group(1)
    flag = re.compile(r'-\w*' + ('c' if lang in ('shell', 'python') else 'e') + r'\Z')
    k = next((k for k, x in enumerate(a) if flag.match(x)), None)
    if k is not None:
        docs = a[k+1:k+2]
    elif any(x[:1] != '-' for x in a):
        return ''   # it runs a script file, not its stdin
    return next(filter(None, (_scan(t, lang, n + 1) for t in docs)), '')

_PY_RUN = re.compile(r'(?:subprocess\.(?:run|call|Popen|check_\w+|getoutput|getstatusoutput)|os\.(?:system|popen))\Z')

def _python_scan(text, n):
    import ast, collections
    try:
        nodes = list(ast.walk(ast.parse(text)))
    except Exception:
        return ''
    alias = {}
    for s in nodes:
        if isinstance(s, (ast.Import, ast.ImportFrom)):
            mod = (getattr(s, 'module', '') or '') + '.' if isinstance(s, ast.ImportFrom) else ''
            alias.update({x.asname or x.name: mod + x.name for x in s.names if mod or x.asname})
    def func(c):
        head, dot, rest = ast.unparse(c.func).partition('.')
        return alias.get(head, head) + dot + rest
    def arg(c):
        return c.args[0] if c.args else next((k.value for k in c.keywords if k.arg in ('top', 'args')), None)
    def stored(tree):
        return [x.id for x in tree if isinstance(x, ast.Name) and isinstance(x.ctx, ast.Store)]
    # A name bound twice, or also a parameter, has no single value: leave it unknown.
    bound = collections.Counter(stored(nodes) + [x.arg for x in nodes if isinstance(x, ast.arg)])
    names = {t.id: s.value for s in nodes if isinstance(s, ast.Assign) for t in s.targets if isinstance(t, ast.Name) and bound[t.id] == 1}
    def look(e):
        return names.get(e.id, e) if isinstance(e, ast.Name) else e
    def val(e, d=0):
        # The string an expression gives; ? for a part that is not known.
        e = look(e)
        if isinstance(e, ast.Constant) and isinstance(e.value, str):
            return e.value
        if d < 9 and isinstance(e, ast.JoinedStr):
            return ''.join(val(v, d + 1) for v in e.values)
        if d < 9 and isinstance(e, ast.BinOp) and isinstance(e.op, ast.Add):
            return val(e.left, d + 1) + val(e.right, d + 1)
        if d < 9 and isinstance(e, ast.Call):
            f = ast.unparse(e.func).rsplit('.', 1)[-1]
            if f == 'home':
                return '~'
            if f in ('Path', 'expanduser', 'split', 'str') and e.args:
                return val(e.args[0], d + 1)
        return '?'
    def runs(c):
        return isinstance(c, ast.Call) and arg(c) and _PY_RUN.match(func(c))
    # def sh(c): subprocess.run(c, shell=True) -- a call to sh() runs its argument.
    helpers = {f.name for f in nodes if isinstance(f, ast.FunctionDef) for c in ast.walk(f)
               if runs(c) and isinstance(arg(c), ast.Name) and arg(c).id in [p.arg for p in f.args.args]
               and arg(c).id not in stored(ast.walk(f))}
    # next(os.walk(x)) lists one directory.
    once = {id(c.args[0]) for c in nodes if isinstance(c, ast.Call) and c.args and func(c) == 'next'}
    for c in nodes:
        if not isinstance(c, ast.Call) or id(c) in once:
            continue
        f, a = func(c), look(arg(c))
        if f == 'os.walk' and a and _ROOT.match(val(a)):
            return 'os.walk ' + val(a)
        if f in ('glob.glob', 'glob.iglob') and a and '**' in val(a) and any(k.arg == 'recursive' for k in c.keywords) and _ROOT.match(val(a).split('**')[0]):
            return 'glob ' + val(a)
        if isinstance(c.func, ast.Attribute) and c.func.attr in ('rglob', 'glob') and a:
            base = val(c.func.value)
            if _ROOT.match(base) and (c.func.attr == 'rglob' or re.match(r'[*/]*\*\*', val(a))):
                return c.func.attr + ' ' + base
        if runs(c) or (f in helpers and a):
            hit = _argv_scan([val(x) for x in a.elts], (), n + 1) if isinstance(a, (ast.List, ast.Tuple)) else _scan(val(a), 'shell', n + 1)
            if hit:
                return hit
    return ''

_STR = r'([\x27\x22\x60])((?:\x5c.|(?!\1)[^\x5c])*)\1'
# exec and spawn are also methods of remote connections, so with a dot only child_process counts.
_RUN = re.compile(r'(?:(?:(?<![\w.\x24])(?<!->)|(?<=\bcp\.)|(?<=\bchildProcess\.)|(?<=child_process\.)|(?<=child_process[\x27\x22]\)\.))(?:exec|spawn)|\b(?:execSync|execFile|execFileSync|spawnSync|system|popen|shell_exec))\s*(?:\(\s*)?'
                  + _STR + r'(?:\s*,\s*(\[[^\]]*|(?:[\x27\x22][^\x27\x22]*[\x27\x22][\s,]*)+))?', re.S)

def _scan(text, lang, n=0):
    if lang in ('shell', 'bash', 'sh', 'zsh'):
        cmds = _commands(text)[0]
        if any(x[:5] == 'HOME=' for w, _ in cmds if w[:1] == ['export'] or all(re.match(r'\w+=', x) for x in w) for x in w):   # a sandbox home
            cmds = [([re.sub(r'(?:~|\x24HOME|\x24\{HOME\})', '?', x) for x in w], docs) for w, docs in cmds]
        return next(filter(None, (_argv_scan(w, docs, n) for w, docs in cmds)), '')
    if lang == 'python':
        return _python_scan(text, n)
    def comment(m):
        return text[text.rfind('\n', 0, m.start()) + 1:m.start()].lstrip()[:2].startswith(('//', '/*', '*', '#'))
    if lang in ('perl', 'ruby', 'php'):
        for m in re.finditer(r'\x60[^\x60]*\x60|(?:\bqx|%x)\s*(?:\{[^}]*\}|\([^)]*\))', text):
            hit = '' if comment(m) else _scan(re.sub(r'\A(?:qx|%x)?\s*.|.\Z', '', m.group(0)), 'shell', n + 1)
            if hit:
                return hit
    for m in _RUN.finditer(text):
        rest = [x[1] for x in re.findall(_STR, m.group(3) or '', re.S)]
        hit = _argv_scan([m.group(2)] + rest, (), n + 1) or _scan(m.group(2), 'shell', n + 1)
        name = re.match(r'\w+', m.group(0)).group(0)
        # A payload that defines its own exec() may send it anywhere.
        if hit and not comment(m) and not re.search(r'\b(?:function|sub|def)\s+' + name + r'\b|\b' + name + r'\s*=[^=;\n]{0,80}(?:=>|function)', text):
            return hit
    return ''

for _c in _cmds:
    if '# cmm-exempt' in _c:
        continue
    try:
        _hit = _scan(_c, (ti.get('language') or 'shell'))
    except Exception:
        _hit = ''   # not parseable: fail open, and let the checks below run
    if _hit:
        emit(tool_name, 'disk-scan', _hit, '', cwd)
        sys.exit(0)

# The shell parser below sees only shell text a Python payload embeds. Classify a source search -- file enumeration + a line regex + a
# code-extension glob -- and hand its directory to the same target checks.
if (ti.get('language') or '') == 'python':
    _ENUM = re.compile(r'(?:\b(?:glob\.iglob|os\.walk|os\.scandir|os\.listdir)|\.r?glob)\s*\(')
    _RE = re.compile(r'\bre\.(?:search|findall|finditer|match|fullmatch|compile)\s*\(\s*r?([\x27\x22])(.+?)\1')
    _EXT = re.compile(r'\*\.(\w+)[\x27\x22]|endswith\(\s*\(?\s*[\x27\x22]\.(\w+)[\x27\x22]')
    _LIT = re.compile(r'[\x27\x22]((?:/|~/)[^\x27\x22\s]+)[\x27\x22]')
    _PY_EXTS = {'go','py','js','jsx','ts','tsx','sh','bash','rs','java','rb','c','cc','cpp','h','hpp','swift','kt','php','cs','scala','lua','pl','pm','cgi','ex','exs','hs','dart','sql','vue','svelte','graphql','proto','ml'}
    _rm = _RE.search(code)
    _exts = {x for g in _EXT.findall(code) for x in g if x}
    if _ENUM.search(code) and _rm and (_exts & _PY_EXTS):
        _dirs = []
        for _p in _LIT.findall(code):
            _d = os.path.expanduser(re.split(r'[*?\[]', _p, 1)[0])
            _d = _d if os.path.isdir(_d) else os.path.dirname(_d)
            if _d and _d != '/' and os.path.isdir(_d):
                _dirs.append(_d)
        if _dirs:
            # Prefer the session's repo over an unrelated path such as a log file.
            _d = next((d for d in _dirs if cwd and (d + '/').startswith(cwd.rstrip('/') + '/')), _dirs[0])
            emit(tool_name, 'python-search', _rm.group(2), _d, cwd)
            sys.exit(0)

# Conservative parser: reject any ambiguity -> kind 'other' (fail open)
# Reject: pipes, semicolons, &&, ||, heredocs, backticks, \$(...), multi-line, leading keyword
# Metacharacters INSIDE quotes do NOT count as shell operators.
def _strip_quoted(s):
    # Remove single/double-quoted substrings so subsequent metachar checks only see
    # unquoted shell text. Conservative: on mismatched quotes, return original (parser
    # will likely fail downstream anyway -> fail open).
    out = []
    i = 0; n = len(s)
    while i < n:
        c = s[i]
        if c == '\\\\' and i + 1 < n:
            i += 2
            continue
        if c == \"'\":
            j = s.find(\"'\", i + 1)
            if j == -1:
                return s
            i = j + 1
            continue
        if c == '\"':
            j = i + 1
            while j < n:
                if s[j] == '\\\\' and j + 1 < n:
                    j += 2
                    continue
                if s[j] == '\"':
                    break
                j += 1
            if j >= n:
                return s
            i = j + 1
            continue
        out.append(c)
        i += 1
    return ''.join(out)

def is_simple_single_statement(s):
    stripped = s.strip()
    if not stripped:
        return False
    # Multi-line command text (more than one non-blank non-comment line)
    non_blank_lines = [l for l in stripped.splitlines() if l.strip() and not l.strip().startswith('#')]
    if len(non_blank_lines) != 1:
        return False
    line = non_blank_lines[0]
    # Check metacharacters only OUTSIDE quotes
    unquoted = _strip_quoted(line)
    forbidden = ['|', ';', '&&', '||', '<<', '\`', '\$(']
    for tok in forbidden:
        if tok in unquoted:
            return False
    # Leading shell keywords that begin compound commands
    first_word = line.split(None, 1)[0] if line.split() else ''
    if first_word in ('for','while','if','case','until','select','function','{','('):
        return False
    return True

GREP_FAMILY = {'grep','egrep','fgrep','rg','ripgrep','ack','ag','ugrep'}

def extract_grep_family(toks, tool_first):
    # First non-flag positional arg is the pattern; last remaining positional is target path.
    positionals = []
    i = 1
    skip_next = False
    # Value-taking flags, conservative. -r takes a value only in rg (--replace); it is boolean
    # in grep/egrep/fgrep/ack/ag/ugrep. -o is boolean everywhere we care about. Treating either
    # as value-taking consumed the next token and either masked the pattern or shifted it to
    # the target (QA round 1 M1).
    value_flags = {'-e','--regexp','-f','--file','--include','--exclude','--exclude-dir','-m','--max-count','-A','--after-context','-B','--before-context','-C','--context','-g','--glob','-t','--type','--type-add','--replace'}
    if tool_first in ('rg','ripgrep'):
        value_flags = value_flags | {'-r'}
    explicit_pattern = None
    while i < len(toks):
        t = toks[i]
        if skip_next:
            skip_next = False
            i += 1
            continue
        if t == '--':
            # rest are positional
            positionals.extend(toks[i+1:])
            break
        if t.startswith('-'):
            # -e PATTERN: treat next token as explicit pattern
            if t in ('-e','--regexp','-f','--file') and i+1 < len(toks):
                if t in ('-e','--regexp') and explicit_pattern is None:
                    explicit_pattern = toks[i+1]
                skip_next = True
                i += 1
                continue
            # --include=... attached-value form: ignore
            if '=' in t:
                i += 1
                continue
            # Other value-taking flags we recognize
            if t in value_flags and i+1 < len(toks):
                skip_next = True
                i += 1
                continue
            # Bare boolean flag
            i += 1
            continue
        positionals.append(t)
        i += 1
    if explicit_pattern is not None:
        pattern = explicit_pattern
        target = positionals[-1] if positionals else ''
    else:
        if not positionals:
            return ('', '')
        pattern = positionals[0]
        target = positionals[-1] if len(positionals) > 1 else ''
    return (pattern, target)

def extract_find_name(toks):
    # Look for '-name GLOB'. Target is the first positional directory before any flag.
    # Only classify as find-name if the glob ends in a code extension.
    CODE_EXTS = {'.go','.py','.js','.jsx','.ts','.tsx','.sh','.bash','.rs','.java','.rb','.c','.cc','.cpp','.cxx','.h','.hpp','.swift','.kt','.php','.cs','.scala','.lua','.zig','.ex','.exs','.hs','.dart','.pl','.pm','.groovy','.erl','.r','.clj','.fs','.jl','.el','.cu','.sql','.vue','.svelte','.graphql','.proto','.ml','.m','.mm','.nix','.elm','.lean','.f90','.f95','.f03','.f08','.cuh','.v','.sv','.glsl','.frag','.vert'}
    target = ''
    glob_val = None
    i = 1
    # target = first positional arg (before any -flag)
    while i < len(toks):
        t = toks[i]
        if t.startswith('-') or t in ('(',')','!'):
            break
        target = t
        i += 1
    # Scan for -name
    j = 1
    while j < len(toks) - 1:
        if toks[j] in ('-name','-iname'):
            glob_val = toks[j+1]
            break
        j += 1
    if glob_val is None:
        return (None, '', '')
    # Strip wildcards from glob for pattern extraction
    stripped = glob_val.lstrip('*').rstrip('*')
    # Determine extension
    ext = ''
    if '.' in glob_val:
        ext = '.' + glob_val.rsplit('.', 1)[-1].rstrip('*')
    if ext and ext.lower() in CODE_EXTS:
        # Use the bare stem (without *) as the pattern if non-empty; else the extension stem
        pat = stripped.rstrip('.') or ext.lstrip('.')
        return ('find-name', pat, target)
    # Not a code extension -> not a code-search
    return (None, '', '')

# Compound payloads (cd X && grep -rn ..., multi-line scripts, a search buried in
# a batch) are WARNED, not blocked: such scripts legitimately grep unindexed
# files (binaries, extensionless Dockerfile-* variants, excluded dirs). A 30-day
# transcript replay (2026-10-23) found the single-statement parser above saw
# ~1.4% of source searches in indexed repos -- 33 of ~2,330; the rest were
# cd-prefixed or multi-line. Only a RECURSIVE search at a command position
# counts: a grep after a pipe is a filter, and a grep on one file is not a
# codebase search.
_RECURSIVE_BY_DEFAULT = {'rg', 'ripgrep', 'ag', 'ack', 'ugrep'}
_OPS = set('();<>|&')
_SEG_SKIP = {'if', 'elif', 'while', 'until', 'do', 'then', 'else', '{', '!', 'time', 'command', 'exec'}

def _segments(line):
    # Yield (tokens, operator-before-them) for each simple command in a line.
    lx = shlex.shlex(line, posix=True, punctuation_chars=True)
    lx.whitespace_split = True
    seg, prev = [], ''
    for t in lx:
        if t and all(ch in _OPS for ch in t):
            if seg and seg[-1].isdigit() and ('>' in t or '<' in t):
                seg.pop()   # the 2 of 2>/dev/null is not a positional
            yield seg, prev
            seg, prev = [], t
        else:
            seg.append(t)
    yield seg, prev

def _compound_search(cmds):
    # Return (pattern, absolute target) for the first recursive search, else None.
    for c in cmds:
        if '# cmm-exempt' in c:
            continue
        cd = ''
        for ln in c.replace('\\\\\n', ' ').splitlines():
            try:
                segs = list(_segments(ln))
            except Exception:
                continue
            for seg, prev in segs:
                if prev in ('|', '|&') or '<' in prev or '>' in prev:
                    continue
                while seg and seg[0] in _SEG_SKIP:
                    seg = seg[1:]
                if not seg:
                    continue
                verb = seg[0].rsplit('/', 1)[-1]
                if verb == 'cd' and len(seg) > 1:
                    cd = os.path.join(cd, os.path.expanduser(seg[1]))
                    continue
                rec = verb in _RECURSIVE_BY_DEFAULT
                if verb == 'git' and 'grep' in seg:
                    seg = seg[seg.index('grep'):]
                    verb, rec = 'grep', True
                if verb in GREP_FAMILY:
                    rec = rec or any(t == '--recursive' or (t.startswith('-') and not t.startswith('--') and ('r' in t or 'R' in t)) for t in seg[1:])
                    if not rec:
                        continue
                    pat, tgt = extract_grep_family(seg, verb)
                elif verb == 'find':
                    kind, pat, tgt = extract_find_name(seg)
                    if kind is None:
                        continue
                else:
                    continue
                if pat:
                    full = os.path.normpath(os.path.join(cwd, cd, tgt or '.'))
                    if os.path.isfile(full):
                        continue   # one named file is not a codebase search
                    return pat, full
    return None

def _other():
    r = _compound_search(_cmds)
    if r:
        emit(tool_name, 'compound-search', r[0], r[1], cwd)
    else:
        emit(tool_name, 'other', '', '', cwd)
    sys.exit(0)

if not is_simple_single_statement(code):
    _other()

line = [l for l in code.strip().splitlines() if l.strip() and not l.strip().startswith('#')][0]

# Tokenize respecting quotes
try:
    tokens = shlex.split(line, posix=True)
except Exception:
    _other()

if not tokens:
    _other()

first = tokens[0]
# Sub-command laundering: git <git-opts...> grep ... is still a grep invocation.
# Skip leading git-level options (-c key=val, -C path, --git-dir=..., --work-tree=...,
# --no-pager, -p/--paginate, --bare, --no-replace-objects, --exec-path[=...], --namespace[=...])
# and unwrap to the subcommand. If the subcommand is grep, treat the remainder as a grep call.
if first == 'git' and len(tokens) >= 2:
    git_value_opts = {'-c','-C','--git-dir','--work-tree','--namespace','--exec-path','--super-prefix','--list-cmds','--attr-source'}
    j = 1
    while j < len(tokens):
        t = tokens[j]
        if not t.startswith('-'):
            break
        # attached-value form: --flag=value
        if '=' in t:
            j += 1
            continue
        if t in git_value_opts and j + 1 < len(tokens):
            j += 2
            continue
        # bare boolean flag
        j += 1
    if j < len(tokens) and tokens[j] == 'grep':
        tokens = tokens[j:]
        first = tokens[0]
if first in GREP_FAMILY:
    pattern, target = extract_grep_family(tokens, first)
    if not pattern:
        _other()
    emit(tool_name, 'grep-family', pattern, target, cwd)
    sys.exit(0)

if first == 'find':
    kind, pat, target = extract_find_name(tokens)
    if kind is None:
        _other()
    emit(tool_name, kind, pat, target, cwd)
    sys.exit(0)

_other()
" 2>/dev/null)

# Malformed JSON or parse failure → fail open
[ -z "$PARSED" ] && exit 0

TOOL_NAME=$(echo "$PARSED" | sed -n '1p')
KIND=$(echo "$PARSED"      | sed -n '2p')
PATTERN_FIELD=$(echo "$PARSED" | sed -n '3p')
TARGET_PATH=$(echo "$PARSED"   | sed -n '4p')
CWD_FIELD=$(echo "$PARSED"     | sed -n '5p')

# Phase 57 G3: only match Context Mode ctx_execute (plugin form OR legacy MCP-server
# form). Plugin form listed first per ordering rule; trigger behavior identical.
# Layer 3 of 3 — keep in lockstep with _ACCEPTED above and the setup.sh matcher.
case "$TOOL_NAME" in
    mcp__plugin_context-mode_context-mode__ctx_execute) ;;
    mcp__plugin_context-mode_context-mode__ctx_execute_file) ;;
    mcp__plugin_context-mode_context-mode__ctx_batch_execute) ;;
    mcp__context-mode__ctx_execute) ;;
    mcp__context-mode__ctx_execute_file) ;;
    mcp__context-mode__ctx_batch_execute) ;;
    *) exit 0 ;;
esac

# A whole-disk scan is blocked wherever the session is, indexed or not: it is
# never a code search, and with no timeout= it outlives the call.
if [ "$KIND" = "disk-scan" ]; then
    cat >&2 <<EOF
[ctx-execute-cmm-nudge] BLOCKED -- whole-disk scan (${PATTERN_FIELD}).
It walks every mounted filesystem, and a ctx_execute without timeout= sets no
limit, so it keeps running after the call returns.
- Source in a checkout: mcp__codebase-memory-mcp__search_code / search_graph.
- An installed module: ask its runtime, e.g. perl -MFoo::Bar -e 'print \$INC{"Foo/Bar.pm"}'
  or python3 -c 'import m; print(m.__file__)'.
- A file inside a container: docker exec <container> ...
- Otherwise scope it to a directory and pass timeout=. ('# cmm-exempt' if you must.)
EOF
    bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "ctx_execute" 2>/dev/null || true
    exit 2
fi

# Fail-open for anything other than a classified code-search kind
case "$KIND" in
    grep-family|find-name|compound-search|python-search) ;;
    *) exit 0 ;;
esac

# --- Determine the SESSION's project root ---
#
# Previously this walked up from the search TARGET with a bare
# `git -C <target> rev-parse --show-toplevel`. In a submodule that returns the
# SUBMODULE root, while the session writes /tmp/cmm-session-ready-<hash> for the
# MONOREPO root — the hashes never match, the sentinel looks absent, and the gate
# fails open.
#
# Measured 2026-09-04 in a submodule monorepo (every apps/* and mcp-server a
# submodule): a source grep at apps/webapp/src/ sailed through, while docs/ and
# `.` were blocked. Planting the submodule's own sentinel flipped it to blocked,
# which is what identified the mismatch. Net effect: enforcement inert across the
# whole codebase while still firing at the root, so it looked armed.
#
# The right question is "is THIS SESSION's project indexed?", not "is the
# target's repo indexed?" — so use the shared resolver, which already handles
# nested submodules, git worktrees (via git-common-dir) and orphaned
# .git/modules trees, and caches the answer.
_PRLIB=""
for _d in "$(dirname "${BASH_SOURCE[0]}")/lib" "$(dirname "${BASH_SOURCE[0]}")/../lib"; do
    [ -f "$_d/project-root.sh" ] && { _PRLIB="$_d/project-root.sh"; break; }
done
# Partial install -> cannot tell -> fail open. Never block on our own absence.
[ -n "$_PRLIB" ] || exit 0
# project-root.sh resolves from $(pwd). The hook's own cwd is normally the
# session cwd, but the payload states it explicitly — honour the declared value
# so resolution does not depend on how the hook happens to be invoked.
_ORIG_PWD="$(pwd)"
if [ -n "$CWD_FIELD" ] && [ -d "$CWD_FIELD" ]; then
    cd "$CWD_FIELD" 2>/dev/null || true
fi
# shellcheck disable=SC1090
source "$_PRLIB"
cd "$_ORIG_PWD" 2>/dev/null || true
REPO_ROOT="$PROJECT_ROOT"

# Resolve the target so the non-code-dir exemptions below can inspect it, and so
# a target OUTSIDE this project can be released: our sentinel says nothing about
# another repo's index.
if [ -n "$TARGET_PATH" ]; then
    case "$TARGET_PATH" in
        /*) _ABS="$TARGET_PATH" ;;
        *)  _ABS="${CWD_FIELD%/}/$TARGET_PATH" ;;
    esac
    if [ ! -e "$_ABS" ]; then
        # Absolute target that doesn't exist -> don't misattribute to this repo (QA m1).
        case "$TARGET_PATH" in
            /*) exit 0 ;;
        esac
    else
        _RESOLVED="$(cd "$(dirname "$_ABS")" 2>/dev/null && pwd -P)/$(basename "$_ABS")"
        case "$_RESOLVED" in
            "$REPO_ROOT"|"$REPO_ROOT"/*) ;;   # inside this project — gate it
            *)
                # Another repo: our sentinel says nothing about its index, so never
                # block. But if it is a git checkout (a sibling worktree is the
                # common case), SAY which CMM project it is and whether it needs
                # indexing -- staying silent here is how an agent grepped a whole
                # task in an unindexed worktree. See cmm_other_checkout().
                for _d in "$(dirname "${BASH_SOURCE[0]}")/lib" "$(dirname "${BASH_SOURCE[0]}")/../lib"; do
                    # shellcheck disable=SC1091
                    [ -f "$_d/cmm-registered.sh" ] && { source "$_d/cmm-registered.sh"; break; }
                done
                if declare -F cmm_other_checkout >/dev/null && cmm_is_registered "$REPO_ROOT"; then
                    # A worktree session's own checkout is outside REPO_ROOT (project-root.sh
                    # maps a linked worktree to its main repo) -- pass the cwd's checkout too.
                    _OC="$(cmm_other_checkout "$_RESOLVED" "$REPO_ROOT" "$(cmm_checkout_root "${CWD_FIELD:-$PWD}")")"
                    if [ -n "$_OC" ]; then
                        IFS=$'\t' read -r _OCN _OCR _OCI <<< "$_OC"
                        _EG=""
                        # A find -name glob is a filename, not a text pattern -- no example for it.
                        if [ "$KIND" != "find-name" ] && [ -n "$PATTERN_FIELD" ]; then
                            _EG="
  e.g. mcp__codebase-memory-mcp__search_code(pattern=\"${PATTERN_FIELD}\", project=\"${_OCN}\")"
                        fi
                        _MSG="[ctx-execute-cmm-nudge] This payload searches source outside this session's project. Allowed.
$(cmm_other_checkout_note "$_OCN" "$_OCR" "$_OCI")${_EG}"
                        python3 -c 'import json,sys; print(json.dumps({"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":sys.argv[1]}}))' "$_MSG" 2>/dev/null
                    fi
                fi
                exit 0 ;;
        esac
    fi
fi
# Exempt non-code dirs. Match against the path RELATIVE to the project root, so a checkout that itself lives
# under (or is named) build/, target/, … is not exempted wholesale.
_EXPATH="${_RESOLVED:-$TARGET_PATH}"
case "$_EXPATH" in
    "$REPO_ROOT")   _EXPATH="." ;;
    "$REPO_ROOT"/*) _EXPATH="${_EXPATH#"$REPO_ROOT"/}" ;;
esac
case "$_EXPATH" in
    */node_modules/*|*/dist/*|*/build/*|*/.git/*|*/vendor/*|*/target/*|node_modules/*|dist/*|build/*|.git/*|vendor/*|target/*) exit 0 ;;
    # The excluded dir's own root, with no trailing component (compound targets are normpath'd).
    */node_modules|*/dist|*/build|*/.git|*/vendor|*/target|node_modules|dist|build|.git|vendor|target) exit 0 ;;
esac

# REPO_ROOT is already the resolved session project root (from project-root.sh).
# It is deliberately NOT re-derived from the target here — that re-derivation was
# the submodule bug described above.
[ -z "$REPO_ROOT" ] && exit 0

# --- CMM availability check (.mcp.json cascade) ---
_CMMREG_LIB=""
for _d in "$(dirname "${BASH_SOURCE[0]}")/lib" "$(dirname "${BASH_SOURCE[0]}")/../lib"; do
    [ -f "$_d/cmm-registered.sh" ] && { _CMMREG_LIB="$_d/cmm-registered.sh"; break; }
done
# Cannot determine availability -> fail open. Never block on our own absence.
[ -n "$_CMMREG_LIB" ] || exit 0
# shellcheck disable=SC1090
source "$_CMMREG_LIB"

CMM_FOUND=false
cmm_is_registered "$REPO_ROOT" && CMM_FOUND=true
# If CMM not registered anywhere, fail open
[ "$CMM_FOUND" = false ] && exit 0

# --- Indexed-repo sentinel probe ---
# PROJECT_HASH / CMM_SENTINEL come from project-root.sh, so they are derived from
# the same root the session-start hook used when it wrote the sentinel. Computing
# them here from a locally-derived root is what let the hashes diverge.
[ -z "${PROJECT_HASH:-}" ] && exit 0
# If project not indexed for this session, fail open
[ ! -f "$CMM_SENTINEL" ] && exit 0

# --- REPLACE WITH classifier (duplicated verbatim from grep-cmm-gate.sh per 46-CONTEXT.md §Open) ---
IS_IDENTIFIER=false
if [[ "$PATTERN_FIELD" =~ ^[A-Za-z_][A-Za-z0-9_]{2,63}$ ]]; then
    case "$PATTERN_FIELD" in
      *\|*|*.*|*\**|*\+*|*\?*|*\[*|*\(*|*\)*|*\\*|*\^*|*\$*) ;;
      *) IS_IDENTIFIER=true ;;
    esac
fi

# project= is REQUIRED on both tools, and search_code takes `pattern`, not
# `query` -- see cmm_project_name() in hooks/lib/cmm-registered.sh. Omit the
# argument when the root is unknown rather than emitting project="".
_PROJ="$(cmm_project_name 2>/dev/null)"
_P=""
[ -n "$_PROJ" ] && _P=", project=\"${_PROJ}\""

if [ "$IS_IDENTIFIER" = true ]; then
    FIRST_LINE="REPLACE WITH: mcp__codebase-memory-mcp__search_graph(name_pattern=\"${PATTERN_FIELD}\"${_P})"
    SECOND_LINE="OR:           mcp__codebase-memory-mcp__search_code(pattern=\"${PATTERN_FIELD}\"${_P})"
else
    FIRST_LINE="REPLACE WITH: mcp__codebase-memory-mcp__search_code(pattern=\"${PATTERN_FIELD}\"${_P})"
    SECOND_LINE="OR:           mcp__codebase-memory-mcp__search_graph(name_pattern=\"${PATTERN_FIELD}\"${_P})"
fi

# --- Compound payload: warn, do not block ---
# Delivered as additionalContext JSON on stdout: on exit 0, stderr never reaches
# the model, so a stderr warning would be a warning nobody reads.
if [ "$KIND" = "compound-search" ] || [ "$KIND" = "python-search" ]; then
    _MSG="[ctx-execute-cmm-nudge] This payload searches source in a CMM-indexed repo. Allowed, but the graph is usually faster and exact:
${FIRST_LINE}
${SECOND_LINE}
search_code covers every indexed text file (.md, .cgi and config included). grep remains right for files CMM does not index (binaries, extensionless Dockerfile-* variants, .txt, excluded dirs); use Glob to find files by name."
    python3 -c 'import json,sys; print(json.dumps({"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":sys.argv[1]}}))' "$_MSG" 2>/dev/null
    exit 0
fi

# --- Block message (stderr, exit 2) ---
# Bypass last and scoped to non-code: see the note in cmm-grep-nudge.sh.
cat >&2 <<EOF
[ctx-execute-cmm-nudge] BLOCKED -- source-code search via ctx_execute in indexed repo.
${FIRST_LINE}
${SECOND_LINE}
(Non-code target -- a build artifact or a non-indexed path? Add '# cmm-exempt'
to your code. Not for searching source.)
EOF

# --- Block counter (best-effort, parity with siblings) ---
bash "$(dirname "${BASH_SOURCE[0]}")/track-hook-blocks.sh" "ctx_execute" 2>/dev/null || true

exit 2
