# Development

```sh
git clone https://github.com/andrew-bierman/rex-ledger && cd rex-ledger
mise trust
mise run check   # rex config check tests/config.lua
mise run test    # hook tests, then a smoke test in a throwaway Rex session
```

`tests/smoke.sh` starts a private Rex server and creates a `test-rex-ledger` fixture session inside it. The test runs `tests/verify.lua` against its own temporary Ledger store, then removes the session and stops the server. `bash tests/hook.sh` runs the hook tests alone.

Notes from past reviews are in [docs/history/](docs/history/).
