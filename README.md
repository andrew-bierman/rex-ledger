# rex-ledger

An activity ledger for [Rex](https://www.superlogical.com/rex). A small shell
hook records every command you run in a pane (directory, exit code, duration,
host, Rex session and block, human or agent, optionally an output snippet) as
JSON Lines under `~/.local/share/rex-ledger/`. A palette search over that
history lets you re-run a command, jump to the pane it ran in, or get its
output.

Status: preview, built against Rex 0.1.0-preview.22 on Linux with bash 5.3.
Read [what is untested](#limitations-and-untested) before relying on it.

## What you get

- `hooks/ledger.sh`: one JSON line per command, no Rex process needed.
- `recorder.lua` (optional): stores an output snippet for each command while it runs.
- Actions: `ledger_search` (palette), plus `ledger_list`, `ledger_rerun`, `ledger_jump`, `ledger_output`.

Why it exists and how it was designed: [docs/DESIGN.md](docs/DESIGN.md).

## Install

Requirements: Rex 0.1.0-preview.22 or later, bash 5 (or zsh, untested). Nothing else.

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

The recorder is a separate process, so it reads `REX_LEDGER_DIR` and `REX_LEDGER_SNIPPET_BYTES` from its environment, or `dir=...` / `snippet_bytes=...` as `rex do` arguments.

Hook environment (set before sourcing, or in the shell): `REX_LEDGER_DIR`, `REX_LEDGER_ACTOR` (`human` or `agent`), `REX_LEDGER_AGENT_VARS` (env var names that mark an agent shell, default `AI_AGENT CLAUDECODE`), `REX_LEDGER_MAX_CMD` (default 2000 bytes), `REX_LEDGER_OSC7=0` (stop reporting the directory; the recorder then gets no trigger). In a shell, `rex_ledger_actor agent` marks the following commands as agent commands.

## Actions

Names follow the Rex rule (lowercase letters, digits, underscores). Run from the palette (category "Ledger"), a key, or `rex do NAME k=v`.

| Action | Arguments | What it does |
| --- | --- | --- |
| `ledger_search` | `query`, `days`, `limit`, `failed`, `actor`, `here`, `unique` | Opens a `rex.ui.pick` of recorded commands (newest first; title = command, subtitle = directory, host, actor; detail = exit, duration, age; the gear icon marks agent commands). Pick one, then pick **Re-run in this pane**, **Jump to the original pane** or **Show recorded output**. |
| `ledger_list` | same filters | Returns the matching entries as JSON. No prompt. |
| `ledger_rerun` | `id`, `enter?`, `block?` | Types the command into a pane (`block`, default the pane the action ran in) and presses Enter. It does not press Enter for multi-line or truncated commands. |
| `ledger_jump` | `id` | Focuses the block the command ran in (`session.focus_block`). |
| `ledger_output` | `id`, `view?` | Returns the recorded snippet. With `view=true` it also opens it in a pager window. |

Filters: `query` matches the command or directory, case-insensitively; `failed=true` keeps non-zero exits; `actor` is `human` or `agent`; `here=true` keeps the current session; `unique` (default true) collapses identical command and directory pairs, keeping the newest.

Examples:

```sh
rex do ledger_list failed=true limit=5 --json
rex do ledger_output id=<id from ledger_list> view=true
```

## How it records

The hook runs `preexec`/`precmd` (a `DEBUG` trap and `PROMPT_COMMAND` in plain bash, or the arrays of bash-preexec or zsh when present) and appends one line per command. Inside a Rex pane it stamps `REX_SESSION` and `REX_BLOCK`, which Rex puts in the shell's environment, and prints OSC 7 at each prompt so Rex emits `terminal.pwd_changed`. The recorder treats that event as "a command just finished", reads the new record and stores the tail of the pane's output next to it. Formats: [docs/DESIGN.md](docs/DESIGN.md#data-format-version-1).

## Limitations and untested

Things that work, by test: the bash hook (plain bash, a string or array `PROMPT_COMMAND`, upstream bash-preexec), the recorder under `--all`, and the actions, run against a live server in a throwaway session (`mise run test`).

Limits you will meet:

- **Output is a tail, not the command's own output.** Rex's API returns only scrollback, in byte ranges. A snippet is the last 4000 bytes at the next prompt, cut to start at the command line when that line is still in range. It ends with the new prompt line. Short commands look right; a command that printed more than the window shows only its end.
- **Human versus agent is a guess.** There is no signal in Rex events for it. The hook uses an explicit marker, then `AI_AGENT`/`CLAUDECODE`, else records `human` (`actor_src: default`). Text an agent sends into your pane with `rex send` looks like typing. Commands an agent runs in its own non-interactive shell never reach the hook at all.
- **Exit code and duration come from the shell**, not from Rex events (none carries them). `exit` is `$?` of the whole command line.
- Records exist only for shells that sourced the hook. Remote (ssh) shells write to their own disk.
- Bash 5.0 or later (uses `EPOCHREALTIME`). Linux only was exercised.
- `ledger_jump` needs the block to still exist; closed panes give an error.

**UNTESTED** (marked in the code too):

- The **zsh** hook: zsh is not installed where this was built.
- The real **`rex.ui.pick` prompt**: it asks every connected app, so the flow is tested with the picker stubbed, not with an actual app answering.
- `ledger_jump` into a **different session** than the one the action runs in (the spike saw `session.focus_block` answer 409 for a script not attached to that session).
- Handler-side `session.focus_block`, recorder survival across a **server restart**, **client reconnect** or runs longer than a few minutes, and `rex config reload` with this recorder (the spike checked reload with its own script).
- Agent markers other than `AI_AGENT` and `CLAUDECODE`.
- Behaviour with a very large (tens of MiB) scrollback.
- macOS, Windows, bash 3/4.

## Development

```sh
mise run check   # rex config check tests/config.lua
mise run test    # smoke test against the live server (throwaway session "spike-rex-ledger")
```

`tests/smoke.sh` creates a session labelled `spike-rex-ledger`, points the hook and the recorder at a scratch directory under `~/.cache/rex-ledger/test/`, types commands, runs `tests/verify.lua` inside the Rex runtime, and destroys the session. It scrubs `REX_SESSION` and `REX_BLOCK` so it cannot write into the pane you run it from. It never touches `~/.config/rex`.
