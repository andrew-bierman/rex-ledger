# Reference

## Check the install in isolation

Run this from the clone with Bash 5, Python 3.9+ and a Rex build that supports `rex server run --no-fs` on `PATH`. Full smoke passed on Linux with Rex 1.0.2-preview.1 (API 37).

```sh
rex server run --no-fs --help
bash tests/smoke.sh
```

The fixture checks and reloads the README config on its own Rex server and confirms all seven actions are registered. It runs the marker in a fresh interactive Bash pane, finds its ID with `ledger_list` and verifies the exact output line with `ledger_output`. The automated search test uses a stubbed picker to exercise the output choice. The fixture prints the synthetic command ID and verifies an empty session list and a refused connection after shutdown.

With `TMPDIR` unset, the fixture creates its private home and socket under `~/.cache/rex-test`. To use another SSD directory, create it first and pass it as `TMPDIR`:

```sh
mkdir -p "$HOME/.cache/rex-test"
TMPDIR="$HOME/.cache/rex-test" bash tests/smoke.sh
```

Use a short path so the Unix socket fits. The fixture rejects directories that resolve under `/tmp`.

## Actions

Run from the palette (category "Ledger"), a key, or `rex do NAME k=v`.

| Action | Arguments | What it does |
| --- | --- | --- |
| `ledger_search` | `query`, `days`, `limit`, `failed`, `actor`, `cwd`, `block`, `host`, `exit`, `here`, `unique` | Palette picker of recorded commands, newest first. Pick one, then put it on this pane's prompt, run it here (with a confirmation), jump to its pane or show its output. |
| `ledger_list` | same filters, plus `include_snippet?` | Matching entries as JSON, plus `skipped` (unreadable lines). `include_snippet=true` adds each entry's newest snippet record under `snippet`. No prompt. |
| `ledger_rerun` | `id`, `enter?`, `confirm?`, `block?`, `force?` | Types the command into a pane without running it. `enter=true` also presses Enter after a confirmation. |
| `ledger_jump` | `id` | Focuses the pane the command ran in. For a pane in another session the result has `other_session: true`: switch to that session to see it. |
| `ledger_output` | `id`, `view?` | Returns the recorded snippet. `view=true` opens it in a pager window. |
| `ledger_forget` | `id?`, `query?`, `before_days?`, `all?`, `confirm?` | Deletes matching entries, their snippets and any output file `view=true` wrote, after a count and a confirmation. |
| `ledger_prune` | none | Deletes day files older than the retention settings. |

Filters: `query` matches the command or directory, case-insensitively. `failed=true` keeps non-zero exits. `actor` is `human` or `agent`. `cwd`, `block` and `host` match those fields exactly, and `exit` matches one exit code exactly. `here=true` keeps the current session (Rex does not tell a shell its session, so commands from panes that are closed by now are left out). `limit` and `days` must be 1 or more. `unique` (default true) collapses identical command and directory pairs, keeping the newest. Filters combine with AND. `include_snippet=true` on `ledger_list` reads each day's snippet file once and joins the newest snippet with text for each entry; entries without one have no `snippet` field.

### Re-running a command

`ledger_search` offers **Put on this pane's prompt** (types the command, does not run it) and **Run in this pane...** (asks again, with the full command and both directories on screen, before pressing Enter). `ledger_rerun` only types unless `enter=true`.

Before Enter, the prompt line is cleared, so text already on it does not run. This does not hold when the shell is waiting at a continuation prompt (`>`) or the line editor is in vi mode: there the pending text runs together with the command, so leave `enter` off in those cases. The pane is checked again after you confirm.

A command with several lines or tabs is pasted, and stays on the prompt until you press Enter. It is refused when the pane is not ready for a bracketed paste. Commands with any other control character (carriage return, ESC...) are never typed, not even with `force=true`.

Enter is never pressed for commands over 500 bytes, commands with any control character (newline, tab, ESC...), cut commands, commands holding a `[REDACTED]` secret, or when the shell is not waiting at its prompt. That last check uses bracketed paste mode, which Bash 5.1+, zsh and fish turn on while they read a command line; a shell with it switched off only gets the text typed. Nothing is typed unless the pane's foreground process is a shell (bash, zsh, fish, sh, dash, ksh or nu; the tests only check that a pane running another program is refused, so only bash was exercised); `force=true` overrides that for typing only. The result's `enter_refused` field says why Enter was withheld. The recorded directory is the one the command ended in, not where it started.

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
| `ignore_cmds` | both | `REX_LEDGER_IGNORE_CMDS` | none | Command names never recorded (space-separated). Leading `NAME=value` assignments are skipped; `sudo`, `env` and the like are not. |
| `ignore_dirs` | both | `REX_LEDGER_IGNORE_DIRS` | none | Directories never recorded (colon-separated). The hook skips a command that starts or ends in one; the recorder only sees where it ended. |
| `retention_days` | both | `REX_LEDGER_RETENTION_DAYS` | `365` | `ledger_prune` and recorder start delete command day files older than this. 0 keeps all. |
| `snippet_retention_days` | both | `REX_LEDGER_SNIPPET_RETENTION_DAYS` | `30` | Same, for snippet files. Snippets are never kept longer than commands. |
| `max_snippets_per_day` | both | `REX_LEDGER_MAX_SNIPPETS_PER_DAY` | `5000` | Most snippets the recorder writes per day. |
| | env | `REX_LEDGER_ACTOR` | none | `human` or `agent`. In a shell, `rex_ledger_actor agent` marks the following commands as agent commands. |
| | env | `REX_LEDGER_AGENT_VARS` | `AI_AGENT CLAUDECODE` | Env var names that mark an agent shell. |
| | env | `REX_LEDGER_MAX_CMD` | `2000` | Largest command line stored, in bytes. A whole record is always under 4000 bytes. |
| | env | `REX_LEDGER_OSC7=0` | on | Stop reporting the directory. The recorder then gets no trigger. |
| | env | `REX_LEDGER_HIDDEN=1` | off | Also record lines kept out of history. |

Set hook variables before sourcing the hook, or in the shell. Set recorder variables in the environment of the `rex do` process, or pass options as arguments (`ignore_dirs=/a:/b`). A number that is not valid is reported in the log and the default is used. The recorder does not start with a malformed `redact_patterns` entry.

Setting `redact_patterns`, `ignore_dirs` and the like only in `setup{}` protects nothing in snippets, because the recorder never sees `setup{}`. `setup{}` logs a warning for such options. The recorder logs the values it runs with when it starts. Check that line.

## Wrapper for non-interactive shells

`bin/rex-ledger-run` runs one command and appends it to the same JSONL ledger, for coding agents and scripts that never source the hook. It sources `hooks/ledger.sh` in library mode (`__RL_LIB_ONLY=1`) and calls the same `__rl_record`, so redaction, ignore lists, UTF-8 sanitization, the 4000-byte cap, atomic append and 700/600 permissions match the hook. The child's stdin, stdout and stderr pass through untouched and its exact exit status is returned.

```sh
rex-ledger-run [--actor human|agent] [--cwd DIR] [--shell NAME] [--no-redact] COMMAND [ARGS...]
rex-ledger-run [--actor human|agent] [--cwd DIR] [--shell NAME] [--no-redact] -c COMMAND [ARGS...]
```

`--actor` sets `REX_LEDGER_ACTOR` for the record; without it the hook's env-var detection applies. `--cwd` changes directory before running, so the record's `cwd` is the target. `--shell` names the recorded `shell` field (default: the wrapper's shell). `--no-redact` sets `REX_LEDGER_REDACT=0`. Usage errors exit 2. `tests/wrapper.sh` covers this.

## How it works

Three parts. Each is useful without the next.

1. **Hook** (`hooks/ledger.sh`): runs at `preexec` and `precmd` in your shell and appends one JSON line per command to `~/.local/share/rex-ledger/commands/<day>.jsonl`. It needs no Rex process.
2. **Recorder** (`recorder.lua`, optional): a `rex do` script that watches Rex's prompt events and stores the tail of the pane's output next to each command, redacted.
3. **Actions** (`lua/rex_ledger/`, loaded by `setup{}`): search and act on the files.

Inside a Rex pane the hook adds `REX_SESSION` and `REX_BLOCK` to each record. It sends OSC 7 at the initial prompt and after real commands, including commands that stay in the same directory or are excluded from the ledger. Rex emits `terminal.pwd_changed`, which wakes the recorder. A snippet taken after other commands finished is marked `late`. One whose command line was not found is marked `anchored: false`. `ledger_output` returns a `warning` for both.

Design, data format and what was observed: [DESIGN.md](DESIGN.md). Its Roadmap section lists ideas that are not built. None of it ships.
