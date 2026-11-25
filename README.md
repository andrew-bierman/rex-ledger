# rex-ledger

An activity ledger for [Rex](https://www.superlogical.com/rex). A small shell
hook records every command you run in a pane (directory, exit code, duration,
host, Rex session and block, human or agent, optionally an output snippet) as
JSON Lines under `~/.local/share/rex-ledger/`. A palette search over that
history lets you re-run a command, jump to the pane it ran in, or get its
output.

Status: preview, built against Rex 0.1.0-preview.22 on Linux with bash 5.3.
Read [Secrets and privacy](#secrets-and-privacy) and [what is untested](#limitations-and-untested) before relying on it.

## What you get

- `hooks/ledger.sh`: one JSON line per command, no Rex process needed.
- `recorder.lua` (optional): stores an output snippet for each command while it runs.
- Actions: `ledger_search` (palette), plus `ledger_list`, `ledger_rerun`, `ledger_jump`, `ledger_output`, `ledger_forget`, `ledger_prune`.

Why it exists and how it was designed: [docs/DESIGN.md](docs/DESIGN.md).

## Install

Requirements: Rex 0.1.0-preview.22 or later, bash 5.0 or later (or zsh, untested). Nothing else. On bash older than 5 or any other shell the hook prints one line to stderr and records nothing.

1. Put the repo where Rex's `require` can find it, the layout other Rex plugins use:

   ```sh
   git clone <this repo> ~/.config/rex/plugins/rex-ledger
   # or keep it elsewhere and symlink it:
   ln -s ~/Code/rex-ledger ~/.config/rex/plugins/rex-ledger
   ```

2. In `~/.config/rex/init.lua`:

   ```lua
   require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })
   ```

   `key` is optional and only binds `ledger_search`. Without a `plugins/` folder you can load it from any path:

   ```lua
   dofile(os.getenv("HOME") .. "/Code/rex-ledger/init.lua").setup({})
   ```

3. `rex config reload`.

4. Record commands: add this **last** in `~/.bashrc` (or `~/.zshrc`):

   ```sh
   source ~/.config/rex/plugins/rex-ledger/hooks/ledger.sh
   ```

   It does nothing in non-interactive shells. Open a new pane; run a command; look at
   `~/.local/share/rex-ledger/commands/<today>.jsonl`.

5. Optional, for output snippets: run the recorder somewhere it will keep running (a pane you keep, `nohup`, a user service). It listens to every session:

   ```sh
   rex do ~/.config/rex/plugins/rex-ledger/recorder.lua --all
   ```

   Nothing starts it for you. Without it everything works except `ledger_output`.

Docs this relies on: [Configuration](https://www.superlogical.com/rex/docs/customize/config.md),
[Custom Actions](https://www.superlogical.com/rex/docs/customize/actions.md),
[Custom UI](https://www.superlogical.com/rex/docs/customize/custom-ui.md),
[Lua Scripts](https://www.superlogical.com/rex/docs/automate/lua-scripts.md),
[Lua Events](https://www.superlogical.com/rex/docs/automate/lua-events.md),
[Lua API](https://www.superlogical.com/rex/docs/reference/lua.md),
[Events](https://www.superlogical.com/rex/docs/reference/events.md).

## Configuration

`setup{}` options, all optional:

| Option | Default | Meaning |
| --- | --- | --- |
| `dir` | `~/.local/share/rex-ledger` (env `REX_LEDGER_DIR`) | Data directory. |
| `days` | `30` | How far back search looks. |
| `limit` | `500` | Most entries a search shows (Rex allows 2000 per picker). |
| `snippet_bytes` | `4000` (env `REX_LEDGER_SNIPPET_BYTES`) | Largest output snippet the recorder stores. |
| `pager` | `{ "less", "-R" }` | Command used to show output in a window. |
| `view_dir` | `~/.cache/rex-ledger/view` | Where shown output is written. |
| `key` | none | Key bound to `ledger_search`. |
| `redact` | `true` (env `REX_LEDGER_REDACT=0` turns it off) | Redact secrets in snippets. |
| `redact_patterns` | `{}` | Extra Lua patterns replaced in snippets; a first capture is kept. |
| `snippets` | `true` (env `REX_LEDGER_SNIPPETS=0`) | `false`: the recorder stores no output at all. |
| `ignore_cmds`, `ignore_dirs` | none (env `REX_LEDGER_IGNORE_CMDS`, `REX_LEDGER_IGNORE_DIRS`) | Command names and directories the recorder never snippets. |
| `retention_days` | `365` | `ledger_prune` and recorder start delete command day files older than this (0 keeps all). |
| `snippet_retention_days` | `30` | Same, for snippet files. |
| `max_snippets_per_day` | `5000` | Most snippets the recorder writes per day. |

**`setup{}` does not reach the recorder.** The recorder is a separate `rex do` process. It reads its options from the environment: `REX_LEDGER_DIR`, `REX_LEDGER_SNIPPET_BYTES`, `REX_LEDGER_REDACT`, `REX_LEDGER_REDACT_PATTERNS` (one Lua pattern per line), `REX_LEDGER_SNIPPETS`, `REX_LEDGER_IGNORE_CMDS`, `REX_LEDGER_IGNORE_DIRS`, `REX_LEDGER_RETENTION_DAYS`, `REX_LEDGER_SNIPPET_RETENTION_DAYS` and `REX_LEDGER_MAX_SNIPPETS_PER_DAY`. Setting `redact_patterns`, `ignore_dirs` and the like only in `setup{}` protects nothing in snippets. `setup{}` logs a warning for such options, and the recorder logs the values it runs with when it starts. Check that line in the recorder output.

Hook environment (set before sourcing, or in the shell): `REX_LEDGER_DIR`, `REX_LEDGER_ACTOR` (`human` or `agent`), `REX_LEDGER_AGENT_VARS` (env var names that mark an agent shell, default `AI_AGENT CLAUDECODE`), `REX_LEDGER_MAX_CMD` (default 2000 bytes; a whole record is always under 4000 bytes), `REX_LEDGER_OSC7=0` (stop reporting the directory; the recorder then gets no trigger), `REX_LEDGER_REDACT=0`, `REX_LEDGER_REDACT_EXTRA` (extra ERE patterns, one per line; an optional first group is kept), `REX_LEDGER_IGNORE_CMDS` (space separated command names never recorded), `REX_LEDGER_IGNORE_DIRS` (colon separated directories never recorded), `REX_LEDGER_HIDDEN=1` (also record lines kept out of history). In a shell, `rex_ledger_actor agent` marks the following commands as agent commands.

## Secrets and privacy

The ledger stores what you type. Treat `~/.local/share/rex-ledger` like your shell history, with these protections and limits:

- **Redaction is best effort, not a guarantee.** The hook rewrites command lines before they are written, and the recorder rewrites snippets. Covered: `NAME=value` / `NAME: value` where the name mentions secret, token, password, passwd, api key, private key, access key, credential or `_key`; `--password x`, `--token x` style flags; `Authorization:` headers and `Bearer` tokens; token prefixes (`ghp_`, `github_pat_`, `glpat-`, `sk-`, `AKIA`, `xox*-`, JWT `eyJ`); `user:password@` in URLs; `mysql -pPASSWORD`, `sshpass -p`, `curl -u user:pass`; all matched case-insensitively and applied to both command lines and snippets; and, in snippets only, private key blocks and JSON `"password": "..."`. A secret in any other shape (a bare password on the command line, a value printed by `cat`) is stored as typed. Add your own patterns with `REX_LEDGER_REDACT_EXTRA` (hook) and `redact_patterns` (snippets).
- **Lines you hide from history are not recorded**: a leading space with `HISTCONTROL=ignorespace` or `ignoreboth`, and repeats dropped by `ignoredups`. Under bash-preexec (which removes `ignorespace`), any line that starts with a space is skipped. `REX_LEDGER_HIDDEN=1` opts in to recording them.
- **Opt-outs**: `REX_LEDGER_IGNORE_CMDS` and `REX_LEDGER_IGNORE_DIRS` stop the hook from recording; `snippets = false` stops all output capture.
- **Permissions**: the data directory and its subdirectories are mode 700 and new files 600, so other local users cannot read them. This only protects against other accounts, not against your own processes.
- **Forgetting**: `ledger_forget` deletes by `id`, `query`, `before_days` or `all=true`, with a count and a confirmation first (`confirm=true` skips the question); it rewrites the day files, so a shell appending in that instant can lose one line. `ledger_prune` applies the retention settings.
- Output snippets may still contain anything a program printed. Set `snippets = false` or an ignore list if that matters.

## Re-running a command

`ledger_search` offers **Put on this pane's prompt** (types the command, does not run it) and **Run in this pane...** (asks again with the full command and both directories on screen before pressing Enter). `ledger_rerun` only types by default; `enter=true` shows the same confirmation unless the caller passes `confirm=true`. Enter is never pressed for commands longer than 500 bytes (the most the dialog shows), commands containing any control character (newline, CR, tab, ESC...) or cut commands, and never when the pane is not at a shell prompt. Nothing is typed unless the pane's foreground process is named as a shell (bash, zsh, fish, sh, dash, ksh, nu); `force=true` overrides that for typing only. The result's `enter_refused` field says why Enter was withheld. The recorded directory is the one the command ended in, not where it started; the action reports it next to the pane's directory.

## Actions

Names follow the Rex rule (lowercase letters, digits, underscores). Run from the palette (category "Ledger"), a key, or `rex do NAME k=v`.

| Action | Arguments | What it does |
| --- | --- | --- |
| `ledger_search` | `query`, `days`, `limit`, `failed`, `actor`, `here`, `unique` | Opens a `rex.ui.pick` of recorded commands (newest first; title = command, subtitle = directory, host, actor; detail = exit, duration, age; the gear icon marks agent commands). Pick one, then **Put on this pane's prompt**, **Run in this pane...**, **Jump to the original pane** or **Show recorded output**. |
| `ledger_list` | same filters | Returns the matching entries as JSON, plus `skipped` (unreadable lines). No prompt. |
| `ledger_rerun` | `id`, `enter?`, `confirm?`, `block?`, `force?` | Types the command into a pane (`block`, default the pane the action ran in) without running it. `enter=true` also presses Enter after a confirmation; see [Re-running a command](#re-running-a-command). |
| `ledger_forget` | `id?`, `query?`, `before_days?`, `all?`, `confirm?` | Deletes matching entries and their snippets, after a count and a confirmation. An empty `query`, `before_days` below 1, or `all=true` combined with another filter is an error. |
| `ledger_prune` | none | Deletes day files past `retention_days` / `snippet_retention_days` and old output view files. |
| `ledger_jump` | `id` | Focuses the block the command ran in (`session.focus_block`). |
| `ledger_output` | `id`, `view?` | Returns the recorded snippet. With `view=true` it also opens it in a pager window. |

Filters: `query` matches the command or directory, case-insensitively; `failed=true` keeps non-zero exits; `actor` is `human` or `agent`; `here=true` keeps the current session; `unique` (default true) collapses identical command and directory pairs, keeping the newest.

Examples:

```sh
rex do ledger_list failed=true limit=5 --json
rex do ledger_output id=<id from ledger_list> view=true
```

## How it records

The hook runs `preexec`/`precmd` (a `DEBUG` trap and `PROMPT_COMMAND` in plain bash, or the arrays of bash-preexec or zsh when present) and appends one line per command. Inside a Rex pane it stamps `REX_SESSION` and `REX_BLOCK`, which Rex puts in the shell's environment, and prints OSC 7 at each prompt so Rex emits `terminal.pwd_changed`. The recorder treats that event as "a command just finished", reads the new records (a queue per pane, so none is dropped when two finish before one prompt event) and stores the tail of the pane's output next to each, redacted. A snippet taken after other commands finished is marked `late`, and one whose command line was not found is `anchored: false`; `ledger_output` returns a `warning` for both. Formats: [docs/DESIGN.md](docs/DESIGN.md#data-format-version-1).

## Limitations and untested

Things that work, by test: `tests/hook.sh` runs the hook in real interactive bash 5.3 processes (plain bash with a string and with an array `PROMPT_COMMAND`, upstream bash-preexec when a copy is found, redaction, hidden history lines, byte caps, file modes, and 8 shells appending concurrently with every line checked as JSON). `tests/smoke.sh` additionally runs the recorder (including a restart), the actions and the re-run safety checks against a live server in a throwaway session (`mise run test`), plus a 40,000-record search timing.

Limits you will meet:

- **Output is a tail, not the command's own output.** Rex's API returns only scrollback, in byte ranges. A snippet is the last 4000 bytes at the next prompt, cut to start at the command line when that line is still in range. It ends with the new prompt line. Short commands look right; a command that printed more than the window shows only its end. An empty Enter also triggers a snippet for the previous command, so a snippet can belong to an earlier command than the one on screen.
- **Commands that ran before the recorder started, or while it was down, never get snippets** (the poller starts at the end of the files).
- **Human versus agent is a guess.** There is no signal in Rex events for it. The hook uses an explicit marker, then `AI_AGENT`/`CLAUDECODE`, else records `human` (`actor_src: default`). Text an agent sends into your pane with `rex send` looks like typing. Commands an agent runs in its own non-interactive shell never reach the hook at all; that is how the design says it works, and it was **not observed with a real agent** (UNTESTED).
- **Exit code and duration come from the shell**, not from Rex events (none carries them). `exit` is `$?` of the whole command line.
- Records exist only for shells that sourced the hook. Remote (ssh) shells write to their own disk.
- Bash 5.0 or later (uses `EPOCHREALTIME`); the hook refuses to load on older bash. Linux only was exercised.
- `ledger_jump` needs the block to still exist; closed panes give an error.
- Search reads and sorts every day file in the window; the generated benchmark in `tests/smoke.sh` prints the time for 40,000 records. Invalid UTF-8 in a command line can make that record unreadable; such lines are counted in `skipped` and logged, not silently dropped.
- `format` pulls the whole scrollback into a blob each time the recorder takes a snippet; the cost with a very large (tens of MiB) scrollback is unmeasured.

**UNTESTED** (marked in the code too):

- The **zsh** hook: zsh is not installed where this was built and mise cannot install it, so the zsh branches are written from the zsh manual (including `strftime`, `${(P)v}`, the `histignorespace` check and byte slicing).
- The real **`rex.ui.pick` prompt** (search, the re-run confirmation and the forget confirmation): it asks every connected app, so these flows are tested with the picker stubbed, not with an actual app answering. A stub proves the logic around the answer, not the UI.
- `ledger_jump` into a **different session** than the one the action runs in (the spike saw `session.focus_block` answer 409 for a script not attached to that session), and `rex.call("session.focus_block")` generally.
- Recorder survival across a **server restart**, **client reconnect** or runs longer than a few minutes (the test only restarts the recorder process itself), and `rex config reload` with this recorder.
- Agent markers other than `AI_AGENT` and `CLAUDECODE`.
- The old-bash refusal is tested by simulation (`REX_LEDGER_FAKE_BASH_MAJOR`), not on a real bash 3 or 4. macOS, Windows.
- bash-preexec and array `PROMPT_COMMAND` are covered by `tests/hook.sh`; the bash-preexec case needs a copy of `bash-preexec.sh` (set `REX_LEDGER_BASH_PREEXEC`, default `~/.cache/rex-ledger/test/bash-preexec.sh`) and is skipped without one.

## Roadmap (not built)

- **Command-scoped snippets**: record the scrollback size at preexec and precmd, or use OSC 133 prompt marks, so a snippet is the command's own output.
- **Event / replay log**: an `events/` kind (`pwd_changed`, `process_changed`, `ports_changed`) merged with commands by time, and a replay view.
- **Atuin importer** (read-only, through `sqlite3 -json` on Atuin's database; verdict in [docs/DESIGN.md](docs/DESIGN.md): extend, do not replace) and Atuin's `author_kind` for the human/agent marker.
- A wrapper or agent-tool hook so commands agents run in non-interactive shells are recorded.
- A derived SQLite/FTS index for search over very large histories.

## Development

```sh
mise run check   # rex config check tests/config.lua
mise run test    # hook tests (no server) + smoke test against the live server (throwaway session "spike-rex-ledger")
bash tests/hook.sh   # hook tests only
```

`tests/smoke.sh` creates a session labelled `spike-rex-ledger`, points the hook and the recorder at a scratch directory under `~/.cache/rex-ledger/test/`, types commands, runs `tests/verify.lua` inside the Rex runtime, and destroys the session. It scrubs `REX_SESSION` and `REX_BLOCK` so it cannot write into the pane you run it from. It never touches `~/.config/rex`.

## License

GPL-3.0-only (SPDX: `GPL-3.0-only`). See [LICENSE](LICENSE).
