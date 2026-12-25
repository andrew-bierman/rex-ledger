# Development

```sh
git clone https://github.com/andrew-bierman/rex-ledger && cd rex-ledger
mise trust
mise run check   # rex config check tests/config.lua
mise run test    # hook tests, then a smoke test in a throwaway Rex session
luacheck lua init.lua recorder.lua tests
scripts/e2e      # everything CI runs against a disposable Rex server
```

`tests/smoke.sh` starts a private Rex server and creates a `test-rex-ledger` fixture session inside it. The test runs `tests/verify.lua` against its own temporary Ledger store, then removes the session and stops the server. `bash tests/hook.sh` runs the hook tests alone.

`tests/e2e_rex.sh` covers the actions and recorder in panes from `rex new`, `rex split` and `rex run`, set up as users have them, and runs `tests/unit.lua` in Rex's own Lua. Each script starts its own server and never touches yours.

Notes from past reviews are in [docs/history/](docs/history/).

# Releasing

Bump `M.version` in [lua/rex_ledger/init.lua](lua/rex_ledger/init.lua) in a PR. After it merges and CI passes on `main`, the `release` job tags that commit `vX.Y.Z` and publishes a GitHub release with generated notes. `install.sh` and Amber version ranges pick up the new tag, so merge a bump only when `main` is ready to ship.
