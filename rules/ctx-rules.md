## Context Mode (session memory)

Every Bash, Read, Grep and MCP result this session is indexed. Full protocol: `Skill('ctx-rules')`.

- **`ctx_search(queries=[…])` before re-running a command or re-querying an MCP.** The earlier output is already indexed.
- **Output you cannot size in advance:** use `ctx_execute` / `ctx_batch_execute` with `intent="<your question>"`. Over 5 KB, it returns the matching sections instead of raw bytes.
- **Avoid `| head`, `| tail` and redirecting stdout to a file.** They drop bytes before indexing, and a wrong guess about the output's shape means running the command again. Use `intent=` instead.
- **Do not grep output for a failure string you guessed.** A pattern that misses reports clean. Ask the question with `intent=`.
- **`language="shell"` runs `$SHELL` (zsh), not bash.** There is no `${!var}`, `mapfile` or `declare -n`, and an unquoted `$var` does not word-split. For bash, use `bash -c '…'`.
- Fetch URLs with `ctx_fetch_and_index`, not curl. Use `ctx_purge` only when the user asks for it.
