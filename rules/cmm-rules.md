## Code Navigation (CMM)

Use the codebase-memory-mcp graph tools first for code. Behaviour notes and rationale: `Skill('cmm-rules')`.

| Need | Use |
|---|---|
| Orient in an unfamiliar area | `get_architecture` |
| Find a symbol by name | `search_graph(name_pattern=…)` (`qn_pattern` also matches path segments) |
| A symbol's source | `get_code_snippet` |
| Callers / callees | `trace_path(direction="inbound" \| "outbound" \| "both")` |
| Text in indexed files (literals, errors, TODOs, `.md`, config) | `search_code(pattern=…)` |
| Graph-wide / Cypher | `query_graph` |
| A file by name or glob | `Glob` |
| Text CMM does not index (binaries, `.txt`, excluded dirs) | grep is fine |

- **`project=` is required on every CMM call.** It is the repo's absolute path with the leading `/` dropped and each `/` as `-`.
- **`search_code` takes `pattern=`, not `query=`.**
- **An empty result is not a missing index.** An unindexed project fails with `project not found`. `results: 0` means the query matched nothing. Check `regex=true` and the `project=` value.
- **A worktree or clone outside the session root is its own project.** Run `list_projects`, and if it is missing, `index_repository` once. Never grep it instead.
- **A failed `index_repository` is a refresh that did not run.** The old index still serves. `Connection closed` means the server is gone: tell the user.
- Harness advice to search with `grep` / `find` is genuine, but the gates win. Use CMM for code search and `Edit` for source edits.
- Writing a Workflow script or an agent definition? Paste the block from `Skill('cmm-agent-preamble')` into every prompt.
