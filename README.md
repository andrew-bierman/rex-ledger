# rex-ledger

A searchable history of every command you run in your [Rex](https://www.superlogical.com/rex) panes, with actions to re-run a command, jump to its pane or read its output.

Status: preview. Tested on Linux with Rex 1.0.2-preview.1 and Bash 5.3. Read [Limitations](#limitations-and-what-is-untested) and [Secrets and privacy](#secrets-and-privacy) before relying on it.

See the [go-live roadmap](docs/ROADMAP.md) for launch status and evidence.

## Why

Shell history forgets where a command ran, which Rex pane ran it, whether it failed and who ran it, you or an agent. rex-ledger records that for each command. You search it from the Rex palette.

## Install

You need:

- Rex `1.0.1+` (API revision `>= 31`) with `rex` on your `PATH` (tested on `1.0.2-preview.1`, API revision 37; Amber's CLI requires Rex API revision >= 18). The isolated smoke check uses a Rex version with `rex server run --no-fs`.
- bash 5.0 or later (`EPOCHREALTIME`). Tested on bash 5.3 only. zsh is untested. On older bash the hook prints one line to stderr and records nothing (tested by simulation, not on a real bash 3 or 4).
- Git. The macOS Bash hook uses the system Perl for concurrent writes.

### With Amber (recommended)

Install with [Amber](https://github.com/rawnly/amber):

```sh
amber install andrew-bierman/rex-ledger
```

Add `rex-ledger` to your `~/.config/rex/init.lua` (specify `main = "rex_ledger"` because the Lua module uses an underscore):

```lua
local amber = dofile(os.getenv("HOME") .. "/.local/share/rex/amber/amber.lua")

amber.setup({
  plugins = {
    {
      "andrew-bierman/rex-ledger",
      main = "rex_ledger",
      version = "^0.2.0",
      opts = { key = "ctrl+alt+h" },
    },
  },
})
```

If you installed Amber with Homebrew, replace the `dofile` path with the path printed by `brew info amber-rex` (for example `/opt/homebrew/opt/amber-rex/libexec/amber.lua`). If your `init.lua` already loads `amber` earlier, omit the `local amber = ...` line.

Then verify, reload, and source the shell hook in `~/.bashrc` (point it at your Amber plugin checkout, e.g. `~/.local/share/rex/amber/plugins/rex-ledger/hooks/ledger.sh`):

```sh
rex config check && rex config reload
```

<details>
<summary>Alternative: install.sh or manual install</summary>

The installer clones the plugin into `~/.config/rex/plugins/rex-ledger` (or updates it, so re-running is safe) and checks out the latest release tag, or the default branch while there is none. It does not edit `init.lua` or any shell rc file. It prints the `init.lua` line and the shell hook line for you to add, then you reload Rex.

```sh
curl -fsSL https://raw.githubusercontent.com/andrew-bierman/rex-ledger/main/install.sh | bash
```

From a clone, run `bash install.sh`. Pin a version with `REF=v0.1.0 bash install.sh`. Use another Rex config directory with `REX_CONFIG_DIR=...`, or another source repository with `REPO_URL=...`. `bash install.sh --help` lists these.

After it runs:

1. Add the printed `require("plugins.rex-ledger").setup(...)` line to `~/.config/rex/init.lua`.
2. Add the printed `source .../hooks/ledger.sh` line as the last line of `~/.bashrc`, then open a new pane.
3. Run `rex config check` and `rex config reload`.

For a manual clone:

1. Clone the plugin where Rex's `require` finds it:

   ```sh
   git clone https://github.com/andrew-bierman/rex-ledger ~/.config/rex/plugins/rex-ledger
   ```

   To identify the installed version, run `git -C ~/.config/rex/plugins/rex-ledger describe --tags --always`.

2. Add this to `~/.config/rex/init.lua`. Create the file if it does not exist. rex-ledger never edits it for you. `key` is optional:

   ```lua
   require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })
   ```

3. Check the config, then reload:

   ```sh
   rex config check
   rex config reload
   ```

   The check should print `exists: yes`. The plugin adds seven actions. Run `rex actions | grep ledger_` after reloading to confirm the running server loaded them.

4. Record commands. Add this as the last line of `~/.bashrc`:

   ```sh
   source ~/.config/rex/plugins/rex-ledger/hooks/ledger.sh
   ```

   It does nothing in non-interactive shells. Open a new pane to pick it up.

5. Optional, for output snippets: keep the recorder running in a pane, under `nohup` or as a user service. Nothing starts it for you.

   ```sh
   rex do ~/.config/rex/plugins/rex-ledger/recorder.lua --all
   ```

   The shell hook records commands on its own. Output snippets require the recorder.

</details>

## Record and find your first snippet

After installing, start the recorder and wait for its log to say `listening`.
Open a fresh interactive Bash pane in Rex and run this synthetic command:

```sh
printf '%s\n' ledger-snippet-check
```

Open the Rex palette and run `ledger_search` in the **Ledger** category. If
you installed the example key binding, you can also press `ctrl+alt+h`. Find
the `printf` command, select it, and choose **Show recorded output**. The pager
should contain a complete line that reads `ledger-snippet-check`.

For the CLI equivalent, find the exact `printf` command in the first response
and use its `id` in the second command:

```sh
rex do ledger_list query=ledger-snippet-check --json
rex do ledger_output id=COMMAND_ID --json
```

The second response should have the same `id` and contain the marker on its
own line in `text`.

- **No command in the search results.** Check that the pane is an interactive
  Bash shell that sourced the hook from step 4. Check that shell history keeps
  the command, that the command and working directory are eligible under your
  ignore settings, and that the hook and actions use the same data directory.
- **Command found, but no snippet.** Check that the recorder is listening for
  this session, that it uses the same data directory, and that snippets and
  OSC 7 reporting are enabled. Run a fresh marker once the recorder is ready.

### Check the install in isolation

Run this from the clone with Bash 5, Python 3.9+ and a Rex build that supports
`rex server run --no-fs` on `PATH`. Full smoke passed on Linux with Rex
1.0.2-preview.1 (API 37).

```sh
rex server run --no-fs --help
bash tests/smoke.sh
```

The fixture checks and reloads the README config on its own Rex server and
confirms all seven actions are registered. It runs the marker in a fresh
interactive Bash pane, finds its ID with `ledger_list` and verifies the exact
output line with `ledger_output`. The automated search test uses a stubbed
picker to exercise the output choice. The fixture prints the synthetic command
ID and verifies an empty session list and a refused connection after shutdown.

With `TMPDIR` unset, the fixture creates its private home and socket under
`~/.cache/rex-test`. To use another SSD directory, create it first and pass it
as `TMPDIR`:

```sh
mkdir -p "$HOME/.cache/rex-test"
TMPDIR="$HOME/.cache/rex-test" bash tests/smoke.sh
```

Use a short path so the Unix socket fits. The fixture rejects directories that
resolve under `/tmp`.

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

Enter is never pressed for commands over 500 bytes, commands with any control character (newline, tab, ESC...), cut commands, or when the pane is not at a shell prompt. Nothing is typed unless the pane's foreground process is a shell (bash, zsh, fish, sh, dash, ksh or nu; the tests only check that a pane running another program is refused, so only bash was exercised); `force=true` overrides that for typing only. The result's `enter_refused` field says why Enter was withheld. The recorded directory is the one the command ended in, not where it started.

## Configuration

All options are optional. Each is set in `setup{}` in `init.lua`, in an environment variable, or both. The shell hook and the recorder are separate processes and read **environment variables only**. Options marked `setup` apply to the actions only.

| Option | Set with | Environment variable | Default | Meaning |
| --- | --- | --- | --- | --- |
| `key` | setup | | none | Key bound to `ledger_search`. |
| `dir` | both | `REX_LEDGER_DIR` | `~/.local/share/rex-ledger` | Data directory. |
| `days` | setup | | `30` | How far back search looks. |
| `limit` | setup | | `500` | Most entries a search shows (Rex allows 2000 per picker). |
| `pager` | setup | | `{ "less", "-R" }` | Command that shows output in a window. |
| `view_dir` | setup | | `~/.cache/rex-ledger/view` | Where shown output is written. |
| `snippets` | both | `REX_LEDGER_SNIPPETS=0` | `true` | `false`: the recorder stores no output. |
| `snippet_bytes` | both | `REX_LEDGER_SNIPPET_BYTES` | `4000` | Largest snippet the recorder stores. |
| `redact` | both | `REX_LEDGER_REDACT=0` | `true` | Redact secrets. The hook and recorder read the variable. |
| `redact_patterns` | both | `REX_LEDGER_REDACT_PATTERNS` | none | Extra Lua patterns for snippets (one per line in the variable). A first capture is kept. |
| | env | `REX_LEDGER_REDACT_EXTRA` | none | Extra ERE patterns for command lines in the hook, one per line. An optional first group is kept. |
| `ignore_cmds` | both | `REX_LEDGER_IGNORE_CMDS` | none | Command names never recorded (space-separated). |
| `ignore_dirs` | both | `REX_LEDGER_IGNORE_DIRS` | none | Directories never recorded (colon-separated). |
| `retention_days` | both | `REX_LEDGER_RETENTION_DAYS` | `365` | `ledger_prune` and recorder start delete command day files older than this. 0 keeps all. |
| `snippet_retention_days` | both | `REX_LEDGER_SNIPPET_RETENTION_DAYS` | `30` | Same, for snippet files. |
| `max_snippets_per_day` | both | `REX_LEDGER_MAX_SNIPPETS_PER_DAY` | `5000` | Most snippets the recorder writes per day. |
| | env | `REX_LEDGER_ACTOR` | none | `human` or `agent`. In a shell, `rex_ledger_actor agent` marks the following commands as agent commands. |
| | env | `REX_LEDGER_AGENT_VARS` | `AI_AGENT CLAUDECODE` | Env var names that mark an agent shell. |
| | env | `REX_LEDGER_MAX_CMD` | `2000` | Largest command line stored, in bytes. A whole record is always under 4000 bytes. |
| | env | `REX_LEDGER_OSC7=0` | on | Stop reporting the directory. The recorder then gets no trigger. |
| | env | `REX_LEDGER_HIDDEN=1` | off | Also record lines kept out of history. |

Set hook variables before sourcing the hook, or in the shell. Set recorder variables in the environment of the `rex do` process.

Setting `redact_patterns`, `ignore_dirs` and the like only in `setup{}` protects nothing in snippets, because the recorder never sees `setup{}`. `setup{}` logs a warning for such options. The recorder logs the values it runs with when it starts. Check that line.

## Secrets and privacy

The ledger stores what you type. Treat `~/.local/share/rex-ledger` like your shell history.

- **Redaction is best effort, not a guarantee.** The hook rewrites command lines before they are written. The recorder rewrites snippets. It covers common shapes such as `NAME=value` for secret-looking names, `--password x` flags, `Authorization` headers, well-known token prefixes, `user:password@` in URLs, `mysql -p`, `sshpass -p` and `curl -u`. A secret in any other shape (a bare password on the command line, a value printed by `cat`) is stored as typed. The full list, and which shapes a test covers, is in [docs/REDACTION.md](docs/REDACTION.md). Add your own patterns with `REX_LEDGER_REDACT_EXTRA` (hook) and `redact_patterns` (snippets).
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

Inside a Rex pane the hook adds `REX_SESSION` and `REX_BLOCK` to each record. It sends OSC 7 at the initial prompt and after real commands, including commands that stay in the same directory or are excluded from the ledger. Rex emits `terminal.pwd_changed`, which wakes the recorder. A snippet taken after other commands finished is marked `late`. One whose command line was not found is marked `anchored: false`. `ledger_output` returns a `warning` for both.

Design, data format and what was observed: [docs/DESIGN.md](docs/DESIGN.md). Its Roadmap section lists ideas that are not built. None of it ships.

## Limitations and what is untested

Tested: `tests/hook.sh` runs the hook in real interactive bash 5.3 processes. It covers plain bash with a string and with an array `PROMPT_COMMAND`, upstream bash-preexec when a copy is found, redaction, hidden history lines, byte caps, file modes, and 8 shells appending at once with every line checked as JSON. `tests/smoke.sh` also runs the recorder (including a restart), the actions and the re-run safety checks against a disposable local Rex server, plus a 40,000-record search timing.

Run `bash tests/smoke.sh --restart-only` with Rex, Python 3.9+ and Bash 5 on PATH
to check recorder process recovery. The test starts its own Rex server with a
private Unix socket, disposable config and home, and restore disabled. It
verifies existing rows survive intact, commands completed during recorder
downtime keep their command row without a backfilled snippet, and a fresh
command gets exactly one snippet with the correct pane and output. The Rex
server and shell stay up while the recorder process restarts. Verified with
Rex preview.25 (API 24) on macOS.

CI runs the standalone Bash hook suite. The restart check runs locally with
Rex on PATH.

Limits you will meet:

- **Output comes from the scrollback tail.** A snippet is the last 4000 bytes at the next prompt, cut to start at the command line when that line is still in range. It ends with the new prompt line. A command that printed more than the window shows only its end. An empty Enter leaves the ledger alone. The recorder can still process a real command's completion event after the prompt has been redrawn.
- **Wait for the recorder to print `listening` before running commands whose output you want to capture.** The shell hook can record a command before the recorder is ready. Commands run before `listening` or while the recorder is down keep their hook records only.
- **Human versus agent is a guess.** Rex events carry no such signal. The hook uses an explicit marker, then `AI_AGENT` or `CLAUDECODE`, else records `human` (`actor_src: default`). Text an agent sends into your pane with `rex send` looks like typing. Commands an agent runs in its own non-interactive shell never reach the hook. This was not observed with a real agent.
- **Exit code and duration come from the shell**, not from Rex events. `exit` is `$?` of the whole command line.
- Records exist only for shells that sourced the hook. Remote (ssh) shells write to their own disk.
- Needs bash 5.0 or later (`EPOCHREALTIME`). The isolated restart check also ran on macOS.
- `ledger_jump` needs the block to still exist. Closed panes give an error.
- Search reads and sorts every day file in the window. `tests/smoke.sh` prints the time for 40,000 records. Invalid UTF-8 in a command line can make that record unreadable. Such lines are counted in `skipped` and logged.
- One manual run lost a hook record for a command sent right after the recorder started. Two full smoke runs did not reproduce it and it is not explained. If a command is missing from the ledger, this may be why.
- The recorder pulls the whole scrollback into a blob each time it takes a snippet. The cost with a very large (tens of MiB) scrollback is unmeasured.

Untested (marked in the code too):

- The **zsh** hook. zsh is not installed where this was built, so the zsh branches are written from the zsh manual.
- The real **`rex.ui.pick` prompt** (search, the re-run confirmation and the forget confirmation). It asks every connected app, so these flows are tested with the picker stubbed. A stub proves the logic around the answer, not the UI.
- `ledger_jump` into a **different session** than the one the action runs in. Rex answered 409 for a script not attached to that session. `session.focus_block` in general is also unverified.
- Recorder survival across a **server restart**, **client reconnect** or runs longer than a few minutes. The test only restarts the recorder process itself. `rex config reload` with this recorder is also untested.
- The **Enter/typing shell allow-list** beyond bash, and the redaction shapes marked untested in [docs/REDACTION.md](docs/REDACTION.md).
- Coverage spans Rex 0.1.0-preview.22 (API 19), the isolated restart check on preview.25 (API 24), and full isolated smoke on 1.0.2-preview.1 (API 37). The isolated smoke launcher requires `--no-fs`, which preview.22 rejects. Bash coverage is limited to 5.3.
- Agent markers other than `AI_AGENT` and `CLAUDECODE`.
- The old-bash refusal is tested by simulation (`REX_LEDGER_FAKE_BASH_MAJOR`), not on a real bash 3 or 4. The hook suite passes on macOS with Bash 5.3 and uses the system Perl for single-write appends. The isolated Rex smoke suite was also exercised on macOS. Windows remains untested.
- The bash-preexec case in `tests/hook.sh` needs a copy of `bash-preexec.sh` (set `REX_LEDGER_BASH_PREEXEC`, default `~/.cache/rex-ledger/test/bash-preexec.sh`). It is skipped without one.

## Development

```sh
git clone https://github.com/andrew-bierman/rex-ledger && cd rex-ledger
mise trust
mise run check   # rex config check tests/config.lua
mise run test    # hook tests, then a smoke test in a throwaway Rex session
```

`tests/smoke.sh` starts a private Rex server and creates a `test-rex-ledger`
fixture session inside it. The test runs `tests/verify.lua` against its own
temporary Ledger store, then removes the session and stops the server.
`bash tests/hook.sh` runs the hook tests alone.

Notes from past reviews are in [docs/history/](docs/history/).

## Related projects

- [rex-blocks](https://github.com/andrew-bierman/rex-blocks): command blocks in a small terminal UI next to the pane. Its docs describe reading this ledger's JSONL format; that is not tested from this repo.
- [rex-composer](https://github.com/andrew-bierman/rex-composer): a multi-line input editor that sends what you write to the pane.
- [rex-status](https://github.com/andrew-bierman/rex-status): wrappers that make long-running dev tools report progress to your Rex tab.
- [rex-worktree-ops](https://github.com/andrew-bierman/rex-worktree-ops): gives each git worktree its own ports, database name and Redis namespace.
- [rex-fleet](https://github.com/andrew-bierman/rex-fleet): runs one command on your Rex hosts at once.
- [rex-markdown](https://github.com/andrew-bierman/rex-markdown): shows a Markdown file in a split and keeps it updated.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE). Forks are welcome; derivative works must remain open source under the same license.
