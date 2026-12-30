# Troubleshooting

Commands missing from the search, or "no output recorded for this command"? Run **Ledger: Check Setup** from the palette, in the pane that has the problem. It lists what is wrong first, each with the line that fixes it for your install. Picking an entry does nothing else, and the check never changes a file.

From a script, or without the list on screen:

```sh
rex do ledger_doctor quiet=true --json
```

```json
{
  "ok": false,
  "problems": 1,
  "version": "0.3.0",
  "dir": "/home/me/.local/share/rex-ledger",
  "checks": [
    {
      "id": "recorder",
      "status": "warn",
      "summary": "the newest command has no output: the recorder is probably not running (...)",
      "fix": "Start it and leave it running, then run a command and check again: rex do \"/home/me/.config/rex/plugins/rex-ledger/recorder.lua\" --all"
    }
  ]
}
```

(`checks` always holds every check; the example shows one.) `status` is `ok`, `warn` or `fail`. `ok` at the top is true when nothing warns or fails. `fix` is left out when there is nothing to do. When the list could not be shown, for example because no Rex app is attached, `not_shown` says why.

## What it checks

| Check | A problem means | Fix |
| --- | --- | --- |
| `data_dir` | The data directory does not exist (no shell with the hook has started yet), other users can read it, or you cannot write to it. | Source the hook and open a new pane, or run the `chmod` it shows. |
| `dir_match` | `setup{ dir = ... }` or `REX_LEDGER_DIR` reached only some of the three parts, so the hook writes to one directory and the actions read another. | Export `REX_LEDGER_DIR` above the hook line and start the recorder from a shell that has it. `setup{}` reaches the actions only. |
| `hook` | No command from this pane was recorded in the last day. | See [Commands are missing](#commands-are-missing). |
| `shell` | The pane's Bash is older than 5.0 (the hook refuses to load) or is 5.0 (it can record the wrong line), or the pane runs a shell the hook does not support. | Use Bash 5.1 or later, or zsh. macOS ships Bash 3.2: install a newer one and make it the shell of your panes. |
| `recorder` | The newest commands have no output. | See [Commands are there, output is not](#commands-are-there-output-is-not). |
| `integrity` | A recent day file has lines that do not parse, ends in half a line, cannot be read, or an interrupted `ledger_forget` left a `.jsonl.tmp` file. | Searches skip such lines and every other entry is fine. Delete the lines it names to silence the warning. Remove a `.tmp` file only while no `ledger_forget` is running; it holds copies of command lines. |
| `retention` | Never a problem. Shows how many day files there are, the oldest one and how long they are kept. | A copy that reports version `0.0.0` was installed from a branch, not from a release. |

## Commands are missing

1. A pane you have not run a command in yet has nothing recorded, so the `hook` check warns there too. Run one and check again.
2. The hook has to be sourced by the shell in the pane, on the **last line** of `~/.bashrc` (`~/.zshrc` for zsh). In plain Bash, a line after it that changes `PROMPT_COMMAND` makes the hook stop recording.
3. Panes that were open before you added the line do not have the hook. Open a new one.
4. When the hook does not load or stops, it prints one line starting with `rex-ledger:` in that pane. Look for it near the top.
5. Some lines are left out on purpose: those with a leading space or repeated ones (depending on `HISTCONTROL`), and commands or directories in `REX_LEDGER_IGNORE_CMDS` and `REX_LEDGER_IGNORE_DIRS`.

The check reads only that one rc file. When yours sources the hook through another file, the advice to add the line does not apply, but the rest does.

## Commands are there, output is not

The recorder is a separate program that has to keep running. The check cannot see the process. It looks at whether the newest commands from Rex panes have output, so "probably not running" has other explanations:

- The command ended before the recorder printed `listening`. Those never get output. Run another command and check again.
- The command or its directory is on an ignore list that only the recorder was given.
- `REX_LEDGER_OSC7=0` is set in the shell, so the recorder is never told that a command ended.
- The recorder writes to another directory. It logs the one it uses when it starts.

When the day's `max_snippets_per_day` is reached, the check says so instead.
