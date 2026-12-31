# Limitations and what is untested

Tested: `tests/hook.sh` runs the hook in real interactive bash 5.3 processes. It covers plain bash with a string and with an array `PROMPT_COMMAND`, upstream bash-preexec when a copy is found, redaction, hidden history lines, byte caps, file modes, and 8 shells appending at once with every line checked as JSON. `tests/smoke.sh` also runs the recorder (including a restart), the actions and the re-run safety checks against a disposable local Rex server, plus a 40,000-record search timing.

Run `bash tests/smoke.sh --restart-only` with Rex, Python 3.9+ and Bash 5 on PATH to check recorder process recovery. The test starts its own Rex server with a private Unix socket, disposable config and home, and restore disabled. It verifies existing rows survive intact, commands completed during recorder downtime keep their command row without a backfilled snippet, and a fresh command gets exactly one snippet with the correct pane and output. The Rex server and shell stay up while the recorder process restarts. Verified with Rex preview.25 (API 24) on macOS.

CI runs luacheck, the hook suite, `tests/smoke.sh` and `tests/e2e_rex.sh` with Rex 1.0.1. The restart check runs locally with Rex on PATH.

## Limits you will meet

- **Output comes from the scrollback tail.** A snippet is the last 4000 bytes at the next prompt, cut to start at the command line when that line is still in range. It ends with the new prompt line. A command that printed more than the window shows only its end. An empty Enter leaves the ledger alone. The recorder can still process a real command's completion event after the prompt has been redrawn.
- **Wait for the recorder to print `listening` before running commands whose output you want to capture.** The shell hook can record a command before the recorder is ready. Commands run before `listening` or while the recorder is down keep their hook records only.
- **Human versus agent is a guess.** Rex events carry no such signal. The hook uses an explicit marker, then `AI_AGENT` or `CLAUDECODE`, else records `human` (`actor_src: default`). Text an agent sends into your pane with `rex send` looks like typing. Commands an agent runs in its own non-interactive shell are recorded only when run through `bin/rex-ledger-run`. This was not observed with a real agent.
- **Exit code and duration come from the shell**, not from Rex events. `exit` is `$?` of the whole command line.
- Records exist only for shells that sourced the hook. Remote (ssh) shells write to their own disk.
- Use bash 5.1 or later. The hook loads on 5.0 (it needs `EPOCHREALTIME`), but there it fails five checks in `tests/hook.sh`: after a line kept out of history it can record an older one, and it does not support an array `PROMPT_COMMAND`. The isolated restart check also ran on macOS.
- `ledger_jump` needs the pane to still exist. Closed panes give an error. For a pane in another session it sets that session's focus but cannot switch your app to it.
- **Source the hook last.** In plain Bash, commands added to `PROMPT_COMMAND` after it look like typed ones. The hook then prints one warning and records nothing.
- Plain Bash (without bash-preexec) does not record a line that starts with a subshell, such as `(cd x; make)`, or a backgrounded loop. For `(a); b` the duration covers only `b`.
- In plain Bash the hook replaces a `DEBUG` trap set earlier in the rc file, and `PROMPT_COMMAND` code that reads `PIPESTATUS` sees the hook's instead.
- `HISTCONTROL=erasedups`, like `ignoredups`, keeps repeated commands out of the ledger.
- `ledger_forget` rewrites day files. A command that finishes in the instant between its last read and the rename loses its record.
- Search reads and sorts every day file in the window. `tests/smoke.sh` prints the time for 40,000 records. Invalid UTF-8 in a command line or directory name can make that record unreadable. Such lines are counted in `skipped` and logged.
- One manual run lost a hook record for a command sent right after the recorder started. Two full smoke runs did not reproduce it and it is not explained. If a command is missing from the ledger, this may be why.
- The recorder pulls the whole scrollback into a blob each time it takes a snippet. The cost with a very large (tens of MiB) scrollback is unmeasured.

## Untested

- The **zsh** hook in CI. `tests/hook.sh` tests it where a zsh is installed (last run with 5.8 on Linux) and skips it otherwise.
- The real **`rex.ui.pick` prompt** (search, the re-run confirmation and the forget confirmation). It asks every connected app, so these flows are tested with the picker stubbed. A stub proves the logic around the answer, not the UI.
- `ledger_jump` into a different session **with an app attached**. The server-side focus is tested.
- Recorder survival across a **server restart**, **client reconnect** or runs longer than a few minutes. The test only restarts the recorder process itself. `rex config reload` with this recorder is also untested.
- The **Enter/typing shell allow-list** beyond bash, and the redaction shapes marked untested in [REDACTION.md](REDACTION.md).
- Coverage spans Rex 0.1.0-preview.22 (API 19), the isolated restart check on preview.25 (API 24), and full isolated smoke on 1.0.2-preview.1 (API 37). The isolated smoke launcher requires `--no-fs`, which preview.22 rejects. The hook suite passes with Bash 5.1, 5.2 and 5.3 on glibc. On Alpine (musl), Bash splits long writes, so shells that finish long commands at the same moment can garble each other's records.
- Agent markers other than `AI_AGENT` and `CLAUDECODE`.
- The old-bash refusal is tested by simulation (`REX_LEDGER_FAKE_BASH_MAJOR`), not on a real bash 3 or 4. The hook suite passes on macOS with Bash 5.3 and uses the system Perl for single-write appends. The isolated Rex smoke suite was also exercised on macOS. Windows remains untested.
- The bash-preexec case in `tests/hook.sh` needs a copy of `bash-preexec.sh` (set `REX_LEDGER_BASH_PREEXEC`, default `~/.cache/rex-ledger/test/bash-preexec.sh`). It is skipped without one.
