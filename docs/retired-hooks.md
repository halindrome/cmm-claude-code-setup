# Retired hooks

Hooks and blocks this stack used to ship, why they were removed, and how to bring them back.
`setup.sh` purges a retired hook from existing installs through `DEPRECATED_HOOKS`.

## ctx-execute-enforcer.sh (retired 2026-12-17)

**What it did:** `PreToolUse:Bash` gate that pushed Bash toward `ctx_execute`. It was also wired
into the VBW agent frontmatter (`agents/vbw-*.md`).

| Version | Commit | Behaviour |
|---|---|---|
| Last full version | `1104a00` (develop) | Blocked every command not on an allow-list ("Route this command through ctx_execute"), every compound command, and every pipe |
| Pipe-only version | `802c2d8` | Blocked only piped commands (`cmd \| head`, `\| grep`); everything else allowed |

**Why it was removed:** a 30-day audit (1,543 transcripts, 142k tool calls) and a 45-day follow-up:
- Only 4% of "route" redirects reached `ctx_execute` search mode, because the retry carried no
  `intent=`. The rest returned raw output, so the block bought an extra turn and nothing else.
- 66% of compound-command blocks were plain sequencing (`&&`, `;`).
- Truncating pipes did not cause re-runs. Commands capped with `head`/`tail` were re-run 1.7% of
  the time, against 1.8% for uncapped commands.
- In the 45-day window, `ctx-payload-guard`'s pipe blocks alone cost 2,598 extra turns: about
  471M context tokens (97% cache reads) and about 2.7 hours of waiting. The re-runs they could
  have prevented cost about 11M tokens.

What replaced it: `ctx-default-intent.sh` gives a shell `ctx_execute` call with no `intent=` a
default one, and costs no turn.

**To restore:**
```bash
git show 802c2d8:hooks/project/ctx-execute-enforcer.sh > hooks/project/ctx-execute-enforcer.sh
git show 802c2d8:tests/test-ctx-execute-enforcer.sh   > tests/test-ctx-execute-enforcer.sh
```
(use `1104a00` instead for the full allow-list version). Then:
1. Remove it from `DEPRECATED_HOOKS` in `setup.sh`, or the next install deletes it again.
2. Re-add its `PreToolUse` `Bash` entry to `rules/project-settings-example.json` and to the
   frontmatter of `agents/vbw-{debugger,dev,docs,lead,qa}.md`. `git show 802c2d8:<file>`
   has both.
3. Restore the assertions in `tests/test-agent-hook-enforcement.sh` and
   `tests/test-phase-46-bundle-install.sh` from the same commit, then run
   `scripts/generate-checksums.sh`.

## ctx-payload-guard.sh: truncating-pipe block (downgraded 2026-12-17)

The guard still blocks stdout redirected to a file. A pipe into `head`/`tail` inside a ctx
payload is now allowed with a one-line `additionalContext` note, and the allow is counted as
`ctx_payload_note` in `track-hook-blocks.sh`. The reasons are the ones above; about 90% of
the guard's blocks were pipes.

**To restore the block:** take the `if [ "$KIND" = "pipe" ]` branch from
`git show 802c2d8:hooks/project/ctx-payload-guard.sh` and put it back in place of the note,
along with the pipe-block assertions in `git show 802c2d8:tests/test-ctx-payload-guard.sh`.

**When to restore:** re-run the re-run analysis after a couple of weeks of transcripts. If
capped commands get re-run noticeably more often than the ~1.7% baseline, bring the block
back, ideally only for the patterns that are re-run.
