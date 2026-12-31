# rex-ledger design

An activity ledger for Rex: every command (and agent action that goes through a
shell) with its directory, exit code, duration, host, Rex session and block,
human/agent marker and an output snippet, stored as JSONL, searchable from the
command palette, with actions to re-run, jump to the pane and get the output.

Status labels used below: **OBSERVED** (run against Rex 0.1.0-preview.22,
API revision 19, Linux, bash 5.3), **DOCS** (from the Rex docs only),
**UNTESTED** (written, never run).

## Gap

I found no existing ledger, command-block, composer or replay plugin for Rex when this was designed.
`terminal.child_exited` fires when the whole shell exits, never per command, so
a client cannot tell "the command exited 1" from "the process exited".

## Architecture

```
  interactive shell in a Rex pane                    Rex server
  ┌───────────────────────────────┐        events   ┌──────────────────┐
  │ hooks/ledger.sh               │  OSC 7 (prompt) │ terminal.        │
  │  preexec: start time, cmd     ├────────────────►│  pwd_changed     │
  │  precmd:  exit, dur, cwd, ids │                 └────────┬─────────┘
  └──────────────┬────────────────┘                          │ rex do recorder.lua --all
                 │ one O_APPEND write per command            ▼
                 ▼                                   ┌──────────────────┐
   <dir>/commands/YYYY-MM-DD.jsonl  ◄── poll ────────┤ recorder.lua     │
                                                     │  format+blob_read│
   <dir>/snippets/YYYY-MM-DD.jsonl  ◄── append ──────┤  tail snippet    │
                 ▲                                   └──────────────────┘
                 │ read
   ledger_search / list / rerun / jump / output  (rex.action, run by the server)
```

Three independent parts, each useful without the next:

1. **Hook** (`hooks/ledger.sh`): the system of record. Needs no Rex process.
2. **Recorder** (`recorder.lua`, optional): adds output snippets.
3. **Actions** (`lua/rex_ledger/actions.lua`, via `setup{}`): read the files.

## Data format (version 1)

Directory: `$REX_LEDGER_DIR`, default `${XDG_DATA_HOME:-~/.local/share}/rex-ledger/`.
One file per local day per kind, JSON Lines, UTF-8, append-only:

```
commands/2026-11-24.jsonl     written by the hook
snippets/2026-11-24.jsonl     written by the recorder
```

Snippets live in their own file because they are large: search reads every
`commands` file in the window and must stay fast.

### `command` record (hook)

```json
{"v":1,"kind":"command","id":"myhost.3899326.1795499300562","ts":1795499300562,
 "dur_ms":1003,"exit":0,"cmd":"sleep 1; cd /var/tmp","trunc":false,
 "cwd":"/var/tmp","host":"myhost","user":"alice","shell":"bash","pid":3899326,
 "tty":"/dev/pts/40","session":"session:01a2...","block":"block:01a2...",
 "actor":"human","actor_src":"default"}
```

| Field | Meaning |
| --- | --- |
| `v` | Format version. Readers ignore records with fields they do not know. |
| `kind` | `command` here; `snippet` below. Unknown kinds are skipped. |
| `id` | `host.shellpid.start_ms`. Unique per shell and start time; the key other records point at. |
| `ts` | Start of the command, epoch milliseconds. |
| `dur_ms` | Wall-clock time between preexec and the next prompt. |
| `exit` | `$?` of the command line (last pipeline element). |
| `cmd` | The command line as typed, **after redaction** (whole line, may hold `;` and newlines). Cut at `REX_LEDGER_MAX_CMD` bytes (default 2000, never inside a UTF-8 character) and further until the whole record is at most 4000 bytes; then `trunc` is true. |
| `cwd` | Directory **after** the command ran (`cd` shows the new one). |
| `host`, `user`, `shell`, `pid`, `tty` | Where it ran. `pid` is the shell's. |
| `session`, `block` | `REX_SESSION` / `REX_BLOCK` from Rex's pane environment, or `null` when unset. Rex 1.0.1 sets only `REX_BLOCK`, so `session` is normally `null` and readers go by `block`. |
| `actor` | `human` or `agent`. |
| `actor_src` | `default` (assumed human), `env:NAME` (from an env var), `env:REX_LEDGER_ACTOR` (explicit). |

A line is at most 4000 bytes: every field is cut by bytes (`LC_ALL=C`), the
line is built in a variable, and the command is shrunk until it fits (JSON
escaping can double it). The file is opened with `O_APPEND`. Linux Bash writes
the bounded line with one `printf`. macOS Bash can split the same line across
writes, so the hook uses the system Perl to issue one `syswrite` for the record.
The hook stress test runs eight shells and checks every record for valid JSON
and the byte cap. The store counts unparseable lines as `skipped`.

### `snippet` record (recorder)

```json
{"v":1,"kind":"snippet","cmd_id":"myhost.3899326.1795499300562","ts":1795499300000,
 "session":"session:...","block":"block:...","mode":"tail","anchored":true,
 "truncated":false,"total":303,"bytes":69,"text":"/var/tmp $ seq 1 5\n1\n2\n3\n4\n5\n/var/tmp $"}
```

`cmd_id` links to the command (same day-file name). `mode` is always `tail`:
the last `snippet_bytes` (default 4000) of the pane's scrollback when the prompt
came back. `anchored` means the text was cut to start at the command's own
prompt line; when the command line has scrolled out of the window it is false
and the text is just the last bytes. The text normally ends with the new prompt
line. `total` is the size of the whole scrollback at that moment, `truncated`
whether older text was dropped. If several snippets exist for one command the
newest wins.

### Why this shape supports later views

| View | Built from |
| --- | --- |
| Command blocks (a card per command with exit, duration, output) | `command` + `snippet` joined on `cmd_id`, grouped by `block`, ordered by `ts`. `ledger_list` with `block=...` and `include_snippet=true` returns a whole block with its newest snippets in one batched read. Needs command-scoped snippets to be good; see roadmap. |
| Composer fed by history | `ledger_list` / `store.search` filtered by `cwd`, `block`, `host`, `exit`, `session` (and the other filters). Entries are already plain command strings. |
| Session replay | A third kind, `event` lines (`pwd_changed`, `process_changed`, `ports_changed`, with `ts`, `session`, `block`) in `events/YYYY-MM-DD.jsonl`, merged with `command` records by `ts`. Not built; the format has room for it. |
| Ports / listeners | Same `event` file; `terminal.ports_changed` carries the payload (DOCS + OBSERVED, below). |

## What was observed while designing it

Each item is a question, then the answer.

1. **Do shell hook and events give per-command exit and duration?** The hook does (OBSERVED: `false` gives 1, `sleep 2` gives about 2000 ms). Events do not.
   - No terminal event carries an exit code. `child_exited` fires only when the whole shell exits (`exit 7` gives `exit_code 7`, then `block_closed`).
   - `pwd_changed` is `{pwd:"file://host/path", owner{pid,name}}`. In plain Bash it fires when the hook prints OSC 7 at the initial prompt or after a command completes. It also fires when the reported directory is the same.
   - `process_changed` is `{generation, foreground{pid,user,name,path,invoked_path,argv0,cwd}, ancestors[]}`. It is sampled, so it misses short commands.
   - `title_changed` and `program_status_changed` fire only on OSC 0 and OSC 7501.
2. **Human versus agent from `process_changed` ancestors?** No. Ancestors are names and argv0 up to the pane shell, and a `rex send` or API write is an ordinary PTY write that looks like typing. Only an in-shell heuristic works: env markers.
3. **Output snippet from `capture` or `format`?**
   - Both return the whole scrollback only (about 64 MiB, DOCS).
   - `format {max_bytes}` returns a head chunk plus `{id,total}`.
   - `blob_read {id,offset,max_bytes}` reads the tail by raw byte offset (at most 960 KiB per call, blobs live about 5 minutes).
   - A tail snippet works (OBSERVED). Command-scoped capture is not available.
4. **Does a long-running `rex do recorder.lua --all` survive and keep receiving events?** A 5 minute run did, including across `rex config reload`. Not tested: server restart, runs over 5 minutes, client reconnect. Running the recorder for several minutes at a time across many sessions without a drop is not a longevity test.
5. **Hook-to-Lua channel?** Direct JSONL append from the shell. It is durable with no recorder and carries `REX_BLOCK`, `REX_SESSION`, cwd, exit and duration. OSC 7501 was rejected (see Decisions).
6. **Ports method or event?**
   - There is no server-level method.
   - The `com.superlogical.terminal.ports` block method and the `terminal.ports_changed` event exist. OBSERVED: starting an HTTP server fired the event, killing it fired an empty list. Daemons detached from the terminal are missed.
   - Not used in v1.
7. **Atuin?** Extend, not adopt or reject. See Prior art below.

### New findings while building (OBSERVED)

- `file:lines()` in this Rex build (preview.22) cuts a line longer than 4096 bytes into pieces. Snippet records exceed that, so the store reads whole files and splits on newlines itself (`store.lua`).
- `blob_read`'s `offset` counts raw bytes but `max_bytes` counts the JSON-encoded reply (a newline costs two). The first version asked for `max_bytes = N` and lost the end of the output; the recorder now asks for the maximum and reads to `eof`.
- A script's or config file's `debug.getinfo(1,"S").source` is the plain path, without the leading `@`; `package.path` already contains the config file's directory (`?.lua`, `?/init.lua`). That is why `require("plugins.rex-ledger")` works from `~/.config/rex/plugins/`.
- `rex.ui.pick` can be replaced by a stub inside a `rex do` script, which is how the search flow is tested without prompting a client.
- Prompts go to **every** connected Rex app (DOCS, custom-ui "Which Apps Are Asked"), so the real picker was not run against the live server.
- Handlers in an `--all` script can call `com.superlogical.terminal.format` / `blob_read` on any session by passing `session_id` and `block_id` explicitly; no `session.attach` was needed (OBSERVED).
- In a `rex do` script, after `rex.invoke` of an action that **raised an error**, later increments of a plain `local` number captured by a closure were lost (the enclosing local and the closure's upvalue diverged), while table fields and globals were fine. Reproduced with a ten-line script; cause unknown, possibly the same thing as the "top-level code runs twice" quirk. `tests/verify.lua` keeps its failure count in a table because of it; the plugin's own closures only share tables.
- `rex.block.call` ignores a `block_id` in its 4th argument and targets the script's own block. All block calls here use `rex.call(method, {session_id, block_id, args})`.

## Decisions

0. **Secrets (see README "Secrets and privacy").** Command lines are redacted in the hook before the single write, snippets in the recorder before they are stored; lines kept out of history are not recorded (HISTCMD: a line that was added keeps the prompt's number while it runs, a hidden one runs with one less, so `history 1` is never trusted for a hidden line; bash-preexec strips `ignorespace`, so leading-space lines are skipped there). Directories are mode 700. Redaction is regex based and best effort. Considered and not done: using gitleaks or trufflehog rules as the pattern source (a Go binary per snippet, own rule format); their lists are a place to copy prefixes from.
1. **JSONL is the system of record, written by the shell.** Durable when Rex or the recorder is down; greppable; one atomic append. The recorder only adds snippets.
2. **Not OSC 7501** (program status) as the channel: `done`/`error` records show as unseen indicators in the session picker and tab headers and collide with real programs (claude-code), values are limited to `[A-Za-z0-9_.,+/=-]` with a 2 KiB base64 message, and events are lost when nothing is attached (DOCS).
3. **OSC 7 reports the directory at startup and on command completion.** The hook consumes its preexec flag once, appends the command record when eligible, and reports the directory. This emits `terminal.pwd_changed` for the recorder and keeps Rex's directory current even for an ignored `cd`. `REX_BLOCK` must be set and `REX_LEDGER_OSC7=0` disables the report.
4. **Snippets are tails, anchored when possible.** Honest about what the API allows. Marked `mode: "tail"` so a future command-scoped mode is a new value, not a new format.
5. **Actor is a hint, not a fact.** `REX_LEDGER_ACTOR` wins, then `AI_AGENT` and `CLAUDECODE` (both were set in the agent shell used during development; extend with `REX_LEDGER_AGENT_VARS`), else `human` with `actor_src: default`. A `rex send` into a pane is recorded as `human` unless the pane's shell was told otherwise (`rex_ledger_actor agent`). Agents whose commands run in a non-interactive shell are not seen by the hook at all.
6. **No `/proc` ancestor walk** for actor detection: untested against real agent shells, and no data says it beats the env markers.
7. **Actions**: names are lowercase letters and underscores, each declares an `args` schema, only `ctx.session_id` and `ctx.block_id` are read, prompts occur only inside `run`. The palette flow is `ledger_search` -> pick an entry -> pick `rerun`/`jump`/`output`. The same operations exist as id-taking actions (`ledger_rerun`, `ledger_jump`, `ledger_output`, `ledger_list`) so scripts and tests need no prompt.
8. **Re-run types, and presses Enter only after a yes**: by default it only types the command onto the prompt line. Enter needs an on-screen confirmation showing the full command and the directories (or `confirm=true` from a caller that already asked), is never pressed for multi-line or cut commands, and nothing is typed unless `terminal.process` says the pane's foreground process is its shell. The recorded `cwd` is the directory after the command ran, so the confirmation shows it next to the pane's own.
9. **Output action** returns the snippet as the action result (JSON on the CLI) and, with `view=true`, writes `~/.cache/rex-ledger/view/rex-ledger-<id>.txt` and opens it in a pager window (`less -R` by default) because Rex has no panel, toast or clipboard-write API for Lua.
10. **Config via `setup{}` plus env vars.** The recorder is another process and cannot see `setup{}`, so data dir and snippet size are env-configurable and the recorder also takes `key=value` args.

## Prior art and libraries

### Atuin 18.25.1: extend (not adopted as the store, not rejected)

Atuin is structured shell history with exit, duration, cwd, host, sync and an MCP server.

- OBSERVED: `atuin history start --author X --author-kind user|agent --intent T -- CMD` and `atuin history end --exit N --duration NS ID` exist.
- The SQLite `history` table has id, timestamp (ns), duration (ns), exit, command, cwd, session, hostname (`host:user`), author, intent, shell and author_kind (agent = 2), with `UNIQUE(timestamp, cwd, command)`.
- `sqlite3` can read it from Lua through `rex.exec{"sqlite3","-json",db,sql}`.
- Gaps: no Rex block or session ids, no output snippet, no extension column (the schema is Atuin's own), no JSON mode in `atuin history list` or `search`, and no event stream for replay.
- It writes to `~/.atuin` even with `XDG_*` set. `ATUIN_CONFIG_DIR` and `ATUIN_DB_PATH` were not tried.
- It covers command, exit, duration, cwd, host and an author marker, with mature hooks.
- So rex-ledger keeps its own JSONL, which must carry block, session and snippet. Atuin is a possible read-only importer through a sqlite3 sidecar, and a better `author_kind` source. Not built; see the roadmap.
- Atuin's own bash hook is bash-preexec, which `hooks/ledger.sh` cooperates with.

### bash-preexec (rcaloras, MIT; also used by Atuin and ble.sh): cooperate, do not vendor

- `ledger.sh` detects it (`bash_preexec_imported`) and registers in `preexec_functions` and `precmd_functions`.
- `tests/hook.sh` tests this against an upstream copy and skips the case when none is found.
- Requiring it outright was rejected. It would add a hard dependency and still not handle hidden lines or `$?`, because it removes `ignorespace`.
- Without it, the hook uses a DEBUG trap and `PROMPT_COMMAND` (about 40 lines). That avoids a vendored copy with its own licence notice.

### Rex community plugins: conventions only

`devert/rex-fzf-url` (MIT) and `vanducng/rexboard` (MIT).

- Their READMEs show the layout: plugin root has `init.lua` exposing `setup{}`, installed under `~/.config/rex/plugins/<name>`, loaded with `require("plugins.<name>").setup({ key = ... })`, with a `key` option. rex-ledger follows that layout and option name.
- No code was copied.
- `rexboard` is a Rust binary. A snapshot of its Lua (no licence stated there) was read for style only.
- Plugins named `rex-projects` and `rex-session-manager` were not found on GitHub. The closest are `rtuszik/sex` and `CruelAddict/resh`, session managers built on sesh. They were not read.

### Smaller choices

| Candidate | Verdict | Why |
| --- | --- | --- |
| zsh hook arrays (`preexec_functions`, `precmd_functions`, `zsh/datetime`) | Use | Documented zsh builtins. UNTESTED: zsh was not installed on the development machine. |
| SQLite as the store | Reject for v1 | The hook would fork `sqlite3` per command and fight WAL locking across panes. One `O_APPEND` write has neither problem. Fine for a derived index later. |
| `rex.json`, `rex.exec`, `rex.ui`, `rex.layout`, Lua `io` and `os` | Use | Rex built-ins. `rex.exec{"mkdir","-p"}` stands in for the missing Lua mkdir. |
| fzf, hstr, McFly | Reject | They draw their own TUI. `rex.ui.pick` is the palette Rex already offers. |
| asciinema `.cast` | Reference for replay | Timestamped event lines are a proven replay shape. The roadmap `event` kind follows it. |

## Limits and risks

- **Linux and bash only were exercised.** macOS (BSD `date`, bash 3.2 without `EPOCHREALTIME`) is not supported by the hook; bash >= 5.0 is required and the hook refuses to load on older bash.
- Records are per command *line*, not per pipeline stage; `exit` is `$?`.
- Snippets are per prompt: a prompt that returns before a long background job's output arrives gets a snippet of what was there.
- `format` pulls the whole scrollback into a server-side blob each time (OBSERVED fine for ~40 KB; cost on a full 64 MiB scrollback is **unmeasured**).
- Search reads every day file in the window on each call (30 days by default). `tests/smoke.sh` times a 40,000-record search; millions are not benchmarked. `store.find` and `store.snippet` check the raw JSON string field for the id (`id` / `cmd_id`) before decoding a line, so other rows (including snippet text with escaped newlines, quotes or backslashes) are skipped without decoding; an escaped field value is decoded for comparison, keeping `\u` spellings exact. `store.find` tries the hook id's timestamp day first but returns a match from the newest day file when ids repeat. `store.snippet` uses the command's day when known, otherwise the timestamp/id hint plus all snippet day files, with the newest write winning. Retention (`retention_days` 365, `snippet_retention_days` 30, `max_snippets_per_day` 5000) is applied by `ledger_prune` and when the recorder starts; the recorder's bookkeeping is bounded (5000 remembered ids, 50 queued commands per pane).
- Top-level script code ran twice in one `rex do` process once during development. The cause is unknown and it was not seen again. The recorder keeps a module-level `running` guard per data directory, so a second registration in the same process returns without adding handlers.
- One manual run lost a hook record for a command sent right after the recorder started. Two full smoke runs and the hook variants did not reproduce it, and the cause is unknown. Unproven candidates: the character-count cap bug (since fixed), or a hidden-line skip. Also listed in the README Limitations.
- A snippet is matched to a command by prompt timing. The recorder keeps a queue per pane and marks snippets taken after other commands finished as `late`. An empty Enter emits no new report. A later real completion can still pick up a pending row whose own event was missed.
- Remote hosts: a hook on an ssh host writes to that host's disk. Merging is not built.

## Roadmap (not built)

None of this ships. It is a list of ideas, not features.

1. Command-scoped snippets: record the scrollback `total` at preexec and at precmd and read that byte range (needs a `format` offset that stays stable), or use OSC 133 prompt marks, which Rex documents (`client.prompt.previous/next`) but whose shell integration was not examined here.
2. `events/` kind for replay (`pwd_changed`, `process_changed`, `ports_changed`) and a replay view on top.
3. Command-block view and a composer that reads `ledger_list`. Neither has a Lua UI surface today (Rex has no panel API), so they wait for one or for a block plugin protocol.
4. Atuin importer (read-only, sqlite3 sidecar) and `author_kind` lookup.
5. A wrapper (`rex-ledger-run`) or an agent-tool hook so commands run by agents in non-interactive shells are recorded too. Built as `bin/rex-ledger-run` (see `tests/wrapper.sh`); the agent-tool hook is not built.
6. Scheduled pruning (today: `ledger_prune` and recorder start) and an SQLite/FTS index.
