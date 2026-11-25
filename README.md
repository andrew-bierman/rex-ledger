# rex-ledger

A searchable history of every command you run in your [Rex](https://www.superlogical.com/rex) panes, with actions to re-run a command, jump to its pane or read its output.

## Why

Shell history forgets where a command ran, which Rex pane ran it, whether it failed and who ran it, you or an agent. rex-ledger records that for each command. You search it from the Rex palette.

Status: preview. Built and tested against Rex 0.1.0-preview.22 on Linux with bash 5.3. Read [Limitations](#limitations-and-what-is-untested) and [Secrets and privacy](#secrets-and-privacy) before relying on it.

## Install

You need:

- Rex 0.1.0-preview.22 or later (`rex` on your `PATH`).
- bash 5.0 or later. zsh is untested. On older bash the hook prints one line to stderr and records nothing.
- git. No other tools.

1. Clone the plugin where Rex's `require` finds it:

   ```sh
   git clone https://github.com/andrew-bierman/rex-ledger ~/.config/rex/plugins/rex-ledger
   ```

2. Add this to `~/.config/rex/init.lua` (rex-ledger never edits it for you). `key` is optional:

   ```lua
   require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })
   ```

3. Check the config, then reload:

   ```sh
   rex config check
   rex config reload
   ```

4. Record commands. Add this as the last line of `~/.bashrc`:

   ```sh
   source ~/.config/rex/plugins/rex-ledger/hooks/ledger.sh
   ```

   It does nothing in non-interactive shells. Open a new pane to pick it up.

5. Optional, for output snippets: keep the recorder running in a pane, under `nohup` or as a user service. Nothing starts it for you.

   ```sh
   rex do ~/.config/rex/plugins/rex-ledger/recorder.lua --all
   ```

   Without it everything works except `ledger_output`.

## Quick start

In a new Rex pane:

```sh
ls /does-not-exist
cat ~/.local/share/rex-ledger/commands/$(date +%F).jsonl | tail -n 1
rex do ledger_list failed=true limit=5 --json
```

Or press `ctrl+alt+h` (or open the palette, category "Ledger") and run `ledger_search`.

Real output from a throwaway session (home path, host and user replaced, ids shortened, some fields trimmed; the actor is `agent` because the shell ran inside an agent session):

```text
$ rex do ledger_list failed=true limit=3 --json
{
  "count": 1,
  "entries": [
    {
      "actor": "agent",
      "actor_src": "env:AI_AGENT",
      "block": "block:01a2...",
      "cmd": "ls /does-not-exist",
      "cwd": "~/Code/rex-ledger",
      "dur_ms": 3,
      "exit": 2,
      "host": "myhost",
      "id": "myhost.3167031.1795571547650",
      "session": "session:01a2...",
      "ts": 1795571547650,
      "user": "alice"
    }
  ],
  "skipped": 0
}
```

## Actions

Run from the palette (category "Ledger"), a key, or `rex do NAME k=v`.

| Action | Arguments | What it does |
| --- | --- | --- |
| `ledger_search` | `query`, `days`, `limit`, `failed`, `actor`, `here`, `unique` | Palette picker of recorded commands, newest first. Pick one, then put it on this pane's prompt, run it here (with a confirmation), jump to its pane or show its output. |
| `ledger_list` | same filters | Matching entries as JSON, plus `skipped` (unreadable lines). No prompt. |
| `ledger_rerun` | `id`, `enter?`, `confirm?`, `block?`, `force?` | Types the command into a pane without running it. `enter=true` also presses Enter after a confirmation. |
| `ledger_jump` | `id` | Focuses the block the command ran in. |
| `ledger_output` | `id`, `view?` | Returns the recorded snippet. `view=true` opens it in a pager window. |
| `ledger_forget` | `id?`, `query?`, `before_days?`, `all?`, `confirm?` | Deletes matching entries and their snippets after a count and a confirmation. |
| `ledger_prune` | none | Deletes day files older than the retention settings. |

Filters: `query` matches the command or directory, case-insensitively. `failed=true` keeps non-zero exits. `actor` is `human` or `agent`. `here=true` keeps the current session. `unique` (default true) collapses identical command and directory pairs, keeping the newest.

### Re-running a command

`ledger_search` offers **Put on this pane's prompt** (types the command, does not run it) and **Run in this pane...** (asks again, with the full command and both directories on screen, before pressing Enter). `ledger_rerun` only types unless `enter=true`.

Enter is never pressed for commands over 500 bytes, commands with any control character (newline, tab, ESC...), cut commands, or when the pane is not at a shell prompt. Nothing is typed unless the pane's foreground process is a shell (bash, zsh, fish, sh, dash, ksh, nu); `force=true` overrides that for typing only. The result's `enter_refused` field says why Enter was withheld. The recorded directory is the one the command ended in, not where it started.

## Configuration

`setup{}` options, all optional:

| Option | Default | Meaning |
| --- | --- | --- |
| `key` | none | Key bound to `ledger_search`. |
| `dir` | `~/.local/share/rex-ledger` (env `REX_LEDGER_DIR`) | Data directory. |
| `days` | `30` | How far back search looks. |
| `limit` | `500` | Most entries a search shows (Rex allows 2000 per picker). |
| `snippet_bytes` | `4000` (env `REX_LEDGER_SNIPPET_BYTES`) | Largest output snippet the recorder stores. |
| `pager` | `{ "less", "-R" }` | Command used to show output in a window. |
| `view_dir` | `~/.cache/rex-ledger/view` | Where shown output is written. |
| `redact` | `true` (env `REX_LEDGER_REDACT=0` turns it off) | Redact secrets in snippets. |
| `redact_patterns` | `{}` | Extra Lua patterns replaced in snippets. A first capture is kept. |
| `snippets` | `true` (env `REX_LEDGER_SNIPPETS=0`) | `false`: the recorder stores no output at all. |
| `ignore_cmds`, `ignore_dirs` | none (env `REX_LEDGER_IGNORE_CMDS`, `REX_LEDGER_IGNORE_DIRS`) | Command names and directories the recorder never snippets. |
| `retention_days` | `365` | `ledger_prune` and recorder start delete command day files older than this (0 keeps all). |
| `snippet_retention_days` | `30` | Same, for snippet files. |
| `max_snippets_per_day` | `5000` | Most snippets the recorder writes per day. |

**`setup{}` does not reach the recorder.** The recorder is a separate `rex do` process and reads its options from the environment: `REX_LEDGER_DIR`, `REX_LEDGER_SNIPPET_BYTES`, `REX_LEDGER_REDACT`, `REX_LEDGER_REDACT_PATTERNS` (one Lua pattern per line), `REX_LEDGER_SNIPPETS`, `REX_LEDGER_IGNORE_CMDS`, `REX_LEDGER_IGNORE_DIRS`, `REX_LEDGER_RETENTION_DAYS`, `REX_LEDGER_SNIPPET_RETENTION_DAYS` and `REX_LEDGER_MAX_SNIPPETS_PER_DAY`. Setting `redact_patterns`, `ignore_dirs` and the like only in `setup{}` protects nothing in snippets. `setup{}` logs a warning for such options. The recorder logs the values it runs with when it starts. Check that line.

Hook environment (set before sourcing the hook, or in the shell):

| Variable | Meaning |
| --- | --- |
| `REX_LEDGER_DIR` | Data directory. |
| `REX_LEDGER_ACTOR` | `human` or `agent`. In a shell, `rex_ledger_actor agent` marks the following commands as agent commands. |
| `REX_LEDGER_AGENT_VARS` | Env var names that mark an agent shell. Default `AI_AGENT CLAUDECODE`. |
| `REX_LEDGER_MAX_CMD` | Largest command line stored. Default 2000 bytes. A whole record is always under 4000 bytes. |
| `REX_LEDGER_OSC7=0` | Stop reporting the directory. The recorder then gets no trigger. |
| `REX_LEDGER_REDACT=0` | Turn redaction off. |
| `REX_LEDGER_REDACT_EXTRA` | Extra ERE patterns, one per line. An optional first group is kept. |
| `REX_LEDGER_IGNORE_CMDS` | Space-separated command names never recorded. |
| `REX_LEDGER_IGNORE_DIRS` | Colon-separated directories never recorded. |
| `REX_LEDGER_HIDDEN=1` | Also record lines kept out of history. |

## Secrets and privacy

The ledger stores what you type. Treat `~/.local/share/rex-ledger` like your shell history.

- **Redaction is best effort, not a guarantee.** The hook rewrites command lines before they are written. The recorder rewrites snippets. Covered: `NAME=value` and `NAME: value` where the name mentions secret, token, password, passwd, api key, private key, access key, credential or `_key`; `--password x` and `--token x` style flags; `Authorization:` headers and `Bearer` tokens; token prefixes (`ghp_`, `github_pat_`, `glpat-`, `sk-`, `AKIA`, `xox*-`, JWT `eyJ`); `user:password@` in URLs; `mysql -pPASSWORD`, `sshpass -p`, `curl -u user:pass`. All are matched case-insensitively in command lines and snippets. In snippets only: private key blocks and JSON `"password": "..."`. A secret in any other shape (a bare password on the command line, a value printed by `cat`) is stored as typed. Add your own patterns with `REX_LEDGER_REDACT_EXTRA` (hook) and `redact_patterns` (snippets).
- **Lines you hide from history are not recorded.** That means a leading space with `HISTCONTROL=ignorespace` or `ignoreboth`, and repeats dropped by `ignoredups`. Under bash-preexec (which removes `ignorespace`), any line that starts with a space is skipped. `REX_LEDGER_HIDDEN=1` opts in to recording them.
- **Opt-outs.** `REX_LEDGER_IGNORE_CMDS` and `REX_LEDGER_IGNORE_DIRS` stop the hook from recording. `snippets = false` stops all output capture.
- **Permissions.** The data directory and its subdirectories are mode 700 and new files 600. That protects against other local accounts, not against your own processes.
- **Forgetting.** `ledger_forget` deletes by `id`, `query`, `before_days` or `all=true`, with a count and a confirmation first (`confirm=true` skips the question). It rewrites the day files, so a shell appending in that instant can lose one line. `ledger_prune` applies the retention settings.
- Output snippets can contain anything a program printed. Set `snippets = false` or an ignore list if that matters.

## How it works

Three parts. Each is useful without the next.

1. **Hook** (`hooks/ledger.sh`): runs at `preexec` and `precmd` in your shell and appends one JSON line per command to `~/.local/share/rex-ledger/commands/<day>.jsonl`. It needs no Rex process.
2. **Recorder** (`recorder.lua`, optional): a `rex do` script that watches Rex's prompt events and stores the tail of the pane's output next to each command, redacted.
3. **Actions** (`lua/rex_ledger/`, loaded by `setup{}`): search and act on the files.

Inside a Rex pane the hook adds `REX_SESSION` and `REX_BLOCK` to each record and prints OSC 7 at each prompt, so Rex emits `terminal.pwd_changed`. The recorder treats that event as "a command just finished". A snippet taken after other commands finished is marked `late`. One whose command line was not found is marked `anchored: false`. `ledger_output` returns a `warning` for both.

Design, data format and what was observed: [docs/DESIGN.md](docs/DESIGN.md).

## Limitations and what is untested

Tested: `tests/hook.sh` runs the hook in real interactive bash 5.3 processes. It covers plain bash with a string and with an array `PROMPT_COMMAND`, upstream bash-preexec when a copy is found, redaction, hidden history lines, byte caps, file modes, and 8 shells appending at once with every line checked as JSON. `tests/smoke.sh` also runs the recorder (including a restart), the actions and the re-run safety checks against a live server in a throwaway session, plus a 40,000-record search timing.

Limits you will meet:

- **Output is a tail, not the command's own output.** Rex's API returns only scrollback, in byte ranges. A snippet is the last 4000 bytes at the next prompt, cut to start at the command line when that line is still in range. It ends with the new prompt line. Short commands look right. A command that printed more than the window shows only its end. An empty Enter also triggers a snippet for the previous command, so a snippet can belong to an earlier command than the one on screen.
- **Commands that ran before the recorder started, or while it was down, never get snippets.**
- **Human versus agent is a guess.** Rex events carry no such signal. The hook uses an explicit marker, then `AI_AGENT` or `CLAUDECODE`, else records `human` (`actor_src: default`). Text an agent sends into your pane with `rex send` looks like typing. Commands an agent runs in its own non-interactive shell never reach the hook. This was not observed with a real agent.
- **Exit code and duration come from the shell**, not from Rex events. `exit` is `$?` of the whole command line.
- Records exist only for shells that sourced the hook. Remote (ssh) shells write to their own disk.
- Needs bash 5.0 or later (`EPOCHREALTIME`). Only Linux was exercised.
- `ledger_jump` needs the block to still exist. Closed panes give an error.
- Search reads and sorts every day file in the window. `tests/smoke.sh` prints the time for 40,000 records. Invalid UTF-8 in a command line can make that record unreadable. Such lines are counted in `skipped` and logged.
- The recorder pulls the whole scrollback into a blob each time it takes a snippet. The cost with a very large (tens of MiB) scrollback is unmeasured.

Untested (marked in the code too):

- The **zsh** hook. zsh is not installed where this was built, so the zsh branches are written from the zsh manual.
- The real **`rex.ui.pick` prompt** (search, the re-run confirmation and the forget confirmation). It asks every connected app, so these flows are tested with the picker stubbed. A stub proves the logic around the answer, not the UI.
- `ledger_jump` into a **different session** than the one the action runs in. Rex answered 409 for a script not attached to that session. `session.focus_block` in general is also unverified.
- Recorder survival across a **server restart**, **client reconnect** or runs longer than a few minutes. The test only restarts the recorder process itself. `rex config reload` with this recorder is also untested.
- Agent markers other than `AI_AGENT` and `CLAUDECODE`.
- The old-bash refusal is tested by simulation (`REX_LEDGER_FAKE_BASH_MAJOR`), not on a real bash 3 or 4. macOS and Windows.
- The bash-preexec case in `tests/hook.sh` needs a copy of `bash-preexec.sh` (set `REX_LEDGER_BASH_PREEXEC`, default `~/.cache/rex-ledger/test/bash-preexec.sh`). It is skipped without one.

## Development

```sh
git clone https://github.com/andrew-bierman/rex-ledger && cd rex-ledger
mise trust
mise run check   # rex config check tests/config.lua
mise run test    # hook tests, then a smoke test in a throwaway Rex session
```

`tests/smoke.sh` creates a session labelled `test-rex-ledger`, points the hook and the recorder at a scratch directory under `~/.cache/rex-ledger/test/`, types commands, runs `tests/verify.lua` inside Rex and destroys the session. It scrubs `REX_SESSION` and `REX_BLOCK` so it cannot write into the pane you run it from. It never touches `~/.config/rex`. `bash tests/hook.sh` runs the hook tests alone.

Notes from past reviews are in [docs/history/](docs/history/).

## Related projects

- [rex-composer](https://github.com/andrew-bierman/rex-composer)
- [rex-blocks](https://github.com/andrew-bierman/rex-blocks)
- [rex-status](https://github.com/andrew-bierman/rex-status)
- [rex-broadcast](https://github.com/andrew-bierman/rex-broadcast)
- [rex-worktree-ops](https://github.com/andrew-bierman/rex-worktree-ops)
- [rex-fleet](https://github.com/andrew-bierman/rex-fleet)
- [rex-markdown](https://github.com/andrew-bierman/rex-markdown)

rex-blocks reads this ledger's data to show commands as blocks.

## License

GPL-3.0-only. See [LICENSE](LICENSE).
