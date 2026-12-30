# Import from Atuin

`import.lua` copies the commands [Atuin](https://atuin.sh) already recorded into the ledger, so search has something to show before the shell hook has run for a while. It is a script you start yourself, not an action, and nothing runs it for you.

It needs `sqlite3` 3.33 or newer on `PATH`.

```sh
plugin="${XDG_DATA_HOME:-$HOME/.local/share}/rex/plugins/andrew-bierman/rex-ledger"
rex do "$plugin/import.lua" dry=true   # count only, writes nothing
rex do "$plugin/import.lua"
```

Use the directory you installed the plugin to. The script prints a summary as JSON:

```json
{"db":"/home/alice/.local/share/atuin/history.db","dry":false,"read":5210,"imported":4876,"days":231,
 "skipped":{"deleted":3,"unfinished":12,"invalid":0,"too_old":0,"ignored":41,"recorded":278,"already_imported":0}}
```

Search looks back 30 days by default. For older imported commands pass `days`, as in `rex do ledger_search days=365`, or set it in `setup{}`.

## Options

| Option | Default | Meaning |
| --- | --- | --- |
| `dry=true` | off | Only count. |
| `db=PATH` | see below | Atuin's database. |
| `since_days=N` | everything | Only commands that ended in the last N days. |
| `all=true` | off | Also import commands the shell hook may have recorded itself. |
| `batch=N` | `200` | Rows read by one `sqlite3` run, at most 1000. |

Without `db`, the script uses `ATUIN_DB_PATH`, or else the first of `$XDG_DATA_HOME/atuin/history.db`, `~/.local/share/atuin/history.db` and `~/.atuin/history.db` that exists. It does not read Atuin's `config.toml`, so pass `db` when `db_path` is set there.

The ledger's own options work as they do for the recorder: as `REX_LEDGER_*` variables or as arguments, for example `ignore_cmds="pass op"`. The ones that matter here are `dir`, `redact`, `redact_patterns`, `ignore_cmds`, `ignore_dirs` and `retention_days`. Like the recorder, the script never sees `setup{}`.

## What is skipped

| Count | Why |
| --- | --- |
| `recorded` | The command ended after the first one the hook recorded, or less than a second before it. Those are normally in the ledger already. `all=true` imports them too, and then a command that both recorded shows up twice. |
| `already_imported` | An earlier run imported it. Running the script again only adds what is new. |
| `unfinished` | Atuin has no duration or no exit code for it (it stores `-1`): the command is still running, its shell was closed, or it came from `atuin import`, which never knows the exit code. Stored with `-1`, it would show as a failed command. |
| `deleted` | Deleted in Atuin. |
| `ignored` | `ignore_cmds` or `ignore_dirs` covers it. |
| `too_old` | Older than `since_days`, or than `retention_days` (365), after which the ledger would delete it anyway. `retention_days=0` imports everything, but set `REX_LEDGER_RETENTION_DAYS=0` for the recorder too, or it prunes those days when it starts. |
| `invalid` | No command text, or a time more than a day in the future. |

## What is stored

Each row becomes a `command` record as described in [DESIGN.md](DESIGN.md#command-record-hook), in the file of the day the command ended.

| Field | From Atuin |
| --- | --- |
| `id` | `atuin.` and Atuin's id |
| `ts`, `dur_ms` | `timestamp` and `duration`, cut to milliseconds |
| `exit`, `shell` | the same (`shell` only when the database has it) |
| `cmd`, `trunc` | `command`, redacted, then cut to 2000 bytes like the hook does |
| `cwd` | `cwd` as Atuin stored it |
| `host`, `user` | `hostname`, which holds `host:user` |
| `actor` | `agent` when `author_kind` says so, else `human` (also when `author_kind` is empty and only Atuin's `author` names an agent) |
| `actor_src` | `import:atuin` |

There is no `session`, `block`, `pid` or `tty`, and no output. **Jump to its pane** and **Show recorded output** therefore have nothing to show for an imported command.

## Privacy

Commands go through the Lua redactor before they are written, with the coverage and the gaps listed in [REDACTION.md](REDACTION.md). Atuin's history can hold secrets that were typed long before you installed this plugin. Look at what it kept, and treat the result like your shell history.

`REX_LEDGER_REDACT_EXTRA` holds ERE patterns that only the shell hook can use. When the script sees it, it refuses to start unless you also give the shapes as Lua patterns in `REX_LEDGER_REDACT_PATTERNS`. It cannot see the variable when your shell sets it without exporting it.

Nothing is sent anywhere. Atuin's database is opened read-only, so its rows never change. SQLite may still create its usual `-wal` and `-shm` files next to it while reading.

## Undo

`ledger_forget` removes imported commands like any other. They come back if you run the import again, because Atuin still has them. There is no single command that removes everything imported and nothing else. Those records are the ones with `"actor_src":"import:atuin"`.

## Limits

- Run one import at a time. Two at once can both write the same command.
- Atuin's sync brings in commands from your other machines. They are imported like local ones, under the host they ran on. The `recorded` rule goes by time alone, so it also holds back what those machines ran after the hook's first command here; `all=true` brings that in, along with the duplicates described above.
- An import that stops half-way, on a full disk for example, keeps what it wrote. Run it again to go on.
- The script is one pass over the whole history, one `sqlite3` run per batch. It has not been timed on a large history.
