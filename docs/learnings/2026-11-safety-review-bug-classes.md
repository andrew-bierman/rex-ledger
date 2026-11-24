---
title: Bug classes found in review of rex-ledger, and the checklist that catches them
date: 2026-11-24
category: safety
track: knowledge
fix_commit: ebfef7c
---

# Bug classes found in review of rex-ledger

Earlier reviews and the ce-code-review pass (fixed in ebfef7c) kept finding the same
few classes of defect. The tests added with each fix are the primary guard; this note
holds what the tests cannot: why the class recurs here, and what to ask before adding
a feature.

## The recurring pattern

Every important finding was a safety claim (README, code comment, option name) that
was stronger than the code behind it. Fixing the code was easy; the cause was that
two paths implemented "the same" rule and drifted.

| Class | Rex-specific cause | Guard now |
|---|---|---|
| Two redactors drift | `hooks/` (shell, JSON-escaped) and `lua/rex_ledger/redact.lua` (Lua 5.1, no `%f`, no `goto`) each hold a pattern list. Snippets are the pane tail, which includes the typed command line, so anything the hook redacts must also be redacted there. | smoke test types `mysql -pSECRET`, `--password SECRET`, `curl -u u:SECRET`, asserts absence from `snippets/*.jsonl` |
| Option does not reach the process it protects | The recorder is launched by `rex do recorder.lua`, so `setup{}` never reaches it. Only `REX_LEDGER_*` env vars do. | setup warns; recorder logs effective config; README lists env vars |
| Confirmation shows less than what runs | The dialog shortened to 500 bytes while records hold 2000. CR, tab and ESC survive JSON round-trip and act as Enter or escapes in a pane. | rerun refuses `enter` for over-long, control-char, trunc, non-prompt cases (`enter_refused`) |
| Fail-open prompt detection | `fg.pid == child.pid` is true for any pane Rex started directly (pager, vim, REPL). | only the foreground process name in `SHELLS` counts; `force=true` types only |
| Truthy-empty filters in Lua | `""` and `0` are truthy; `find("", 1, true)` matches everything, so `ledger_forget{query=""}` matched the whole ledger. Agents pass `confirm=true`, skipping the prompt. | forget rejects empty query/id, `before_days < 1`, `all` combined with filters; tests assert nothing deleted |

## Checklist for the next change

1. Add a secret shape or an option? Change hook, `redact.lua`, recorder env, README and a test in one commit. Search for the other copy first.
2. Destructive or input-injecting action? Validate arguments as if a script passes `confirm=true` with empty or zero values. Show everything that will run, or refuse the auto-Enter path.
3. Process detection? Gate on the foreground process name, never on pid equality with something Rex started.
4. Writing a README claim ("fails closed", "covered", "shown in full")? Point to the test that proves it, or say "untested".
5. Shell snippets (hook install): no `eval`, no aliases; the hook must be a plain sourced file, byte-capped, and must not put secrets in argv (visible in `ps`).

## Not yet covered (honest gaps)

- Concurrent appends to the JSONL log are bounded by byte caps and single-write appends but have no stress test.
- Stale recorder state after SIGKILL (leftover `rex do recorder.lua` processes, lock or pid files) has no test; test recorders only expire via `--for`.
- `rex.ui.pick` is stubbed in tests; no real UI client answers it.
- `expect=N` exact-count guard for `ledger_forget` with `confirm=true` was considered and skipped as new API surface.
- Smoke tests use a throwaway session labelled `spike-rex-ledger`, not a `ce-pass-` label.
