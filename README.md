# rex-ledger

A searchable history of every command you run in Rex: which pane ran it, in what directory, whether it failed, and whether you or an agent typed it. Search it from the Rex palette, then re-run a command, jump to its pane or read its output.

Shell history forgets all of that. `rex-ledger` keeps it.

![rex-ledger recording and inspecting command history in Rex](docs/screenshot.png)

## Install

Needs Rex `1.0.1+`, Bash `5.0+` and Git. Tested on Linux with Bash 5.3; zsh is untested.

### With Amber (recommended)

Add `rex-ledger` to `~/.config/rex/init.lua` using [Amber](https://github.com/rawnly/amber) (set `main = "rex_ledger"` because the Lua module uses an underscore):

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

If you installed Amber with Homebrew, replace the `dofile` path with the path printed by `brew info amber-rex` (for example `/opt/homebrew/opt/amber-rex/libexec/amber.lua`). If your `init.lua` already loads `amber`, omit the `local amber = ...` line.

Reload Rex so it reads the plugin spec, install `rex-ledger`, then verify the config:

```sh
rex config reload
amber install andrew-bierman/rex-ledger
rex config check
```

Add the shell hook as the last line of `~/.bashrc` and open a new pane:

```sh
source "${XDG_DATA_HOME:-$HOME/.local/share}/rex/plugins/andrew-bierman/rex-ledger/hooks/ledger.sh"
```

To capture command output snippets as well, start the recorder:

```sh
rex do "${XDG_DATA_HOME:-$HOME/.local/share}/rex/plugins/andrew-bierman/rex-ledger/recorder.lua" --all
```

<details>
<summary>Alternative: install.sh or manual install</summary>

```sh
curl -fsSL https://raw.githubusercontent.com/andrew-bierman/rex-ledger/main/install.sh | bash
```

Or clone to `~/.config/rex/plugins/rex-ledger`, add `require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })` to `~/.config/rex/init.lua`, run `rex config check && rex config reload`, and source `~/.config/rex/plugins/rex-ledger/hooks/ledger.sh` on the last line of `~/.bashrc`.

</details>

## Try it

Start the recorder, open a new Bash pane in Rex and run:

```sh
printf '%s\n' ledger-snippet-check
```

Open the palette, run `ledger_search` (or press `ctrl+alt+h`), pick the command and choose **Show recorded output**.

## Record one command without an interactive shell

`bin/rex-ledger-run` runs one command and appends it to the same ledger, for agents and scripts in non-interactive shells that never source the hook. It uses the hook's redaction, ignore lists, byte cap and file permissions, passes the child's stdio through, and returns its exact exit status:

```sh
rex-ledger-run --actor agent --cwd /path/to/project echo hello
rex-ledger-run -c 'make test' --actor agent
```

Options: `--actor human|agent`, `--cwd DIR`, `--shell NAME`, `--no-redact`, and `-c COMMAND`. See `docs/REFERENCE.md`.

## Secrets and privacy

The ledger stores what you type. Treat `~/.local/share/rex-ledger` like your shell history.

- **What is recorded:** commands from interactive shells that source `hooks/ledger.sh`, plus the scrollback tail when the recorder is running. Best-effort redaction covers common token, password, and header patterns ([docs/REDACTION.md](docs/REDACTION.md)).
- **What is skipped by default:** lines with a leading space (`HISTCONTROL=ignorespace` or `ignoreboth`), duplicates dropped by `ignoredups`, and commands or directories listed in `REX_LEDGER_IGNORE_CMDS` or `REX_LEDGER_IGNORE_DIRS`.
- **Where the data lives:** `~/.local/share/rex-ledger` (mode `700` directory, `600` files). Use `ledger_forget` or `ledger_prune` to remove entries.

## More

Actions, configuration, design and known limits: [docs/REFERENCE.md](docs/REFERENCE.md), [docs/LIMITATIONS.md](docs/LIMITATIONS.md), [docs/DESIGN.md](docs/DESIGN.md), [CONTRIBUTING.md](CONTRIBUTING.md). Works with [rex-blocks](https://github.com/andrew-bierman/rex-blocks) and [rex-composer](https://github.com/andrew-bierman/rex-composer), which read its history.

## License

GPL-3.0-or-later. See [LICENSE](LICENSE).
