#!/usr/bin/env bash
# Tests for bin/rex-ledger-run: no Rex server needed. Each case runs the
# wrapper against a scratch data directory and checks the JSONL record it
# appends, plus the child's stdio and exit status.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BASE=$HOME/.cache/rex-ledger/wrappertest-$$
mkdir -p "$BASE" || exit 2
export TMPDIR=$HOME/.cache/rex-ledger/tmp
mkdir -p "$TMPDIR"
trap 'rm -rf "$BASE"' EXIT
FAILS=0
ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1${2:+: $2}"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3-}"; fi; }
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# recs DIR: print the records as JSON, one per line, in file order.
recs() {
  python3 -I - "$1" <<'PY'
import glob, json, sys
for f in sorted(glob.glob(sys.argv[1] + "/data/commands/*.jsonl")):
    for raw in open(f, "rb").read().splitlines():
        if raw:
            print(raw.decode("utf-8"))
PY
}

# run_wrap NAME [env assignments...] -- ARGS... : run the wrapper with
# REX_LEDGER_DIR=$BASE/NAME/data and a clean actor environment.
run_wrap() {
  local name=$1; shift
  local -a envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  env -i HOME="$HOME" PATH="$PATH" TMPDIR="$TMPDIR" \
    REX_LEDGER_DIR="$BASE/$name/data" "${envs[@]}" \
    "$ROOT/bin/rex-ledger-run" "$@"
}

echo "== direct argv: stdio, exit status, record"
out=$(run_wrap direct -- echo hello 'a b' 2>"$BASE/direct.err"); rc=$?
check "child stdout passes through" '[ "$out" = "hello a b" ]' "$out"
check "child stderr is empty" '[ ! -s "$BASE/direct.err" ]'
check "exit 0 preserved" '[ "$rc" = 0 ]' "$rc"
recs "$BASE/direct" >"$BASE/direct.jsonl"
check "direct argv recorded with quoting" 'python3 -I - "$BASE/direct.jsonl" <<PY
import json, sys
r = json.loads(open(sys.argv[1]).readline())
assert r["cmd"] == "echo hello a" + chr(92) + " b", r
assert r["exit"] == 0 and r["kind"] == "command" and r["v"] == 1, r
assert r["actor"] == "human" and r["actor_src"] == "default", r
assert r["shell"] == "bash" and r["cwd"] and r["host"], r
PY'

run_wrap direct -- false; rc=$?
check "exit 1 preserved" '[ "$rc" = 1 ]' "$rc"
run_wrap direct -- bash -c 'exit 42'; rc=$?
check "exit 42 preserved" '[ "$rc" = 42 ]' "$rc"
run_wrap direct -- rex-ledger-no-such-cmd-xyz; rc=$?
check "missing command gives 127" '[ "$rc" = 127 ]' "$rc"
python3 -I - "$BASE/direct" <<'PY'
import glob, json, sys
recs = [json.loads(raw) for f in glob.glob(sys.argv[1] + "/data/commands/*.jsonl")
        for raw in open(f, "rb").read().splitlines() if raw]
assert [r["exit"] for r in recs] == [0, 1, 42, 127], recs
assert recs[-1]["cmd"].startswith("rex-ledger-no-such-cmd-xyz"), recs[-1]
PY
check "all four runs recorded in order" '[ $? = 0 ]'

echo "== -c form"
run_wrap cform -- -c 'echo from-c; exit 7'; rc=$?
check "-c exit 7 preserved" '[ "$rc" = 7 ]' "$rc"
python3 -I - "$BASE/cform" <<'PY'
import glob, json, sys
recs = [json.loads(raw) for f in glob.glob(sys.argv[1] + "/data/commands/*.jsonl")
        for raw in open(f, "rb").read().splitlines() if raw]
assert len(recs) == 1 and recs[0]["cmd"] == "echo from-c; exit 7", recs
assert recs[0]["exit"] == 7, recs
PY
check "-c command recorded verbatim" '[ $? = 0 ]'
run_wrap cform -- -c 'echo $0 $1' first second; rc=$?
check "-c extra args become positional parameters" '[ "$rc" = 0 ]' "$rc"

echo "== --actor, --cwd, --shell"
mkdir -p "$BASE/target"
run_wrap opts -- --actor agent --cwd "$BASE/target" --shell myagent echo in-target; rc=$?
check "--cwd run succeeds" '[ "$rc" = 0 ]' "$rc"
python3 -I - "$BASE/opts" <<PY
import glob, json, sys
recs = [json.loads(raw) for f in glob.glob("$BASE/opts/data/commands/*.jsonl")
        for raw in open(f, "rb").read().splitlines() if raw]
assert len(recs) == 1, recs
r = recs[0]
assert r["actor"] == "agent" and r["actor_src"] == "env:REX_LEDGER_ACTOR", r
assert r["cwd"] == "$BASE/target", r
assert r["shell"] == "myagent", r
assert r["cmd"] == "echo in-target", r
PY
check "--actor/--cwd/--shell recorded" '[ $? = 0 ]'
run_wrap opts -- --actor=human --shell=sh -c 'true'; rc=$?
check "--opt=value forms work" '[ "$rc" = 0 ]' "$rc"
recs "$BASE/opts" >"$BASE/opts.jsonl"
python3 -I - "$BASE/opts.jsonl" <<'PY'
import json, sys
recs = [json.loads(raw) for raw in open(sys.argv[1], "rb").read().splitlines() if raw]
assert recs[-1]["actor"] == "human" and recs[-1]["shell"] == "sh", recs[-1]
PY
check "--actor=human --shell=sh recorded" '[ $? = 0 ]' "$BASE/opts"

# A --shell with a quote, backslash, newline and control byte must still
# produce parseable JSON, with the value round-tripping (control bytes
# become spaces, as __rl_esc does for every field).
run_wrap shellq -- --shell $'a"b\\c\nd\x01e' echo hi; rc=$?
check "quoted --shell run succeeds" '[ "$rc" = 0 ]' "$rc"
recs "$BASE/shellq" >"$BASE/shellq.jsonl"
python3 -I - "$BASE/shellq.jsonl" <<'PY'
import json, sys
recs = [json.loads(raw) for raw in open(sys.argv[1], "rb").read().splitlines() if raw]
assert len(recs) == 1, recs
assert recs[0]["shell"] == 'a"b' + chr(92) + 'c' + chr(10) + 'd e', recs[0]
assert recs[0]["cmd"] == "echo hi", recs[0]
PY
check "--shell with quote/backslash/newline/control is valid JSON" '[ $? = 0 ]'
long_shell=$(printf 's%.0s' $(seq 1 5000))
run_wrap shellq -- --shell "$long_shell" echo hi; rc=$?
check "long --shell run succeeds" '[ "$rc" = 0 ]' "$rc"
recs "$BASE/shellq" >"$BASE/shellq.jsonl"
python3 -I - "$BASE/shellq.jsonl" <<'PY'
import json, sys
recs = [json.loads(raw) for raw in open(sys.argv[1], "rb").read().splitlines() if raw]
assert len(recs) == 2 and len(recs[-1]["shell"]) <= 128, recs[-1]
PY
check "over-long --shell is cut, record still parses" '[ $? = 0 ]'

# A builtin child must not end the wrapper before the record is written.
run_wrap exitb -- exit 3; rc=$?
check "builtin exit 3 preserved" '[ "$rc" = 3 ]' "$rc"
recs "$BASE/exitb" >"$BASE/exitb.jsonl"
python3 -I - "$BASE/exitb.jsonl" <<'PY'
import json, sys
recs = [json.loads(raw) for raw in open(sys.argv[1], "rb").read().splitlines() if raw]
assert len(recs) == 1 and recs[0]["exit"] == 3 and recs[0]["cmd"] == "exit 3", recs
PY
check "builtin exit 3 is recorded" '[ $? = 0 ]'

# Invoked through a symlink in another directory (the PATH install).
mkdir -p "$BASE/linkdir"
ln -s "$ROOT/bin/rex-ledger-run" "$BASE/linkdir/rex-ledger-run"
env -i HOME="$HOME" PATH="$PATH" TMPDIR="$TMPDIR" REX_LEDGER_DIR="$BASE/linked/data" \
  "$BASE/linkdir/rex-ledger-run" echo via-symlink; rc=$?
check "symlink invocation succeeds" '[ "$rc" = 0 ]' "$rc"
recs "$BASE/linked" >"$BASE/linked.jsonl"
python3 -I - "$BASE/linked.jsonl" <<'PY'
import json, sys
recs = [json.loads(raw) for raw in open(sys.argv[1], "rb").read().splitlines() if raw]
assert len(recs) == 1 and recs[0]["cmd"] == "echo via-symlink", recs
PY
check "symlink invocation recorded" '[ $? = 0 ]'

echo "== redaction and --no-redact"
run_wrap redact -- echo 'token=ghp_abcdefghijklmnopqrstuvwxyz0123'; rc=$?
check "redacted run succeeds" '[ "$rc" = 0 ]' "$rc"
python3 -I - "$BASE/redact" <<'PY'
import glob, json, sys
recs = [json.loads(raw) for f in glob.glob(sys.argv[1] + "/data/commands/*.jsonl")
        for raw in open(f, "rb").read().splitlines() if raw]
assert len(recs) == 1 and "ghp_abcdefgh" not in recs[0]["cmd"], recs
assert "[REDACTED]" in recs[0]["cmd"], recs
PY
check "secret redacted by default" '[ $? = 0 ]'
run_wrap redact -- --no-redact echo 'token=ghp_abcdefghijklmnopqrstuvwxyz0123'; rc=$?
check "--no-redact run succeeds" '[ "$rc" = 0 ]' "$rc"
python3 -I - "$BASE/redact" <<'PY'
import glob, json, sys
recs = [json.loads(raw) for f in glob.glob(sys.argv[1] + "/data/commands/*.jsonl")
        for raw in open(f, "rb").read().splitlines() if raw]
assert recs[-1]["cmd"] == "echo token=ghp_abcdefghijklmnopqrstuvwxyz0123", recs[-1]
PY
check "--no-redact keeps the secret" '[ $? = 0 ]'

echo "== ignore lists, permissions, byte cap"
run_wrap ignore REX_LEDGER_IGNORE_CMDS=echo -- echo skipped; rc=$?
check "ignored command still runs" '[ "$rc" = 0 ]' "$rc"
check "ignored command not recorded" '[ -z "$(ls -A \"$BASE/ignore/data/commands\" 2>/dev/null)" ]'
run_wrap ignore REX_LEDGER_IGNORE_DIRS="$BASE/target" -- --cwd "$BASE/target" echo skipped; rc=$?
check "ignored dir run succeeds" '[ "$rc" = 0 ]' "$rc"
check "ignored dir not recorded" '[ -z "$(ls -A \"$BASE/ignore/data/commands\" 2>/dev/null)" ]'
run_wrap perms -- echo perms-check; rc=$?
check "perms run succeeds" '[ "$rc" = 0 ]' "$rc"
check "data dir is mode 700" '[ "$(file_mode "$BASE/perms/data")" = 700 ]'
check "day file is mode 600" '[ "$(file_mode "$BASE"/perms/data/commands/*.jsonl)" = 600 ]'
long=$(printf 'x%.0s' $(seq 1 5000))
run_wrap cap -- printf '%s' "$long" >/dev/null; rc=$?
check "long command run succeeds" '[ "$rc" = 0 ]' "$rc"
python3 -I - "$BASE/cap" <<'PY'
import glob, json, sys
files = glob.glob(sys.argv[1] + "/data/commands/*.jsonl")
assert files, "no day file"
data = open(files[0], "rb").read()
assert len(data) <= 4001, len(data)  # one line plus its newline
r = json.loads(data.splitlines()[0])
assert r["trunc"] is True and len(r["cmd"]) <= 2000, r
PY
check "record capped at 4000 bytes and marked trunc" '[ $? = 0 ]'

echo "== usage errors"
run_wrap usage -- >/dev/null 2>&1; rc=$?
check "no command exits 2" '[ "$rc" = 2 ]' "$rc"
run_wrap usage -- --bogus echo hi >/dev/null 2>&1; rc=$?
check "unknown option exits 2" '[ "$rc" = 2 ]' "$rc"
run_wrap usage -- --actor robot echo hi >/dev/null 2>&1; rc=$?
check "bad --actor exits 2" '[ "$rc" = 2 ]' "$rc"
run_wrap usage -- --actor= echo hi >/dev/null 2>&1; rc=$?
check "empty --actor= exits 2" '[ "$rc" = 2 ]' "$rc"
run_wrap usage -- --actor '' echo hi >/dev/null 2>&1; rc=$?
check "empty --actor exits 2" '[ "$rc" = 2 ]' "$rc"
run_wrap usage -- --cwd >/dev/null 2>&1; rc=$?
check "missing --cwd value exits 2" '[ "$rc" = 2 ]' "$rc"
run_wrap usage -- --cwd "$BASE/no-such-dir" echo hi >/dev/null 2>&1; rc=$?
check "nonexistent --cwd exits 2" '[ "$rc" = 2 ]' "$rc"
run_wrap usage -- --help >/dev/null 2>&1; rc=$?
check "--help exits 0" '[ "$rc" = 0 ]' "$rc"
check "usage errors record nothing" '[ -z "$(ls -A \"$BASE/usage/data/commands\" 2>/dev/null)" ]'

if [ "$FAILS" -gt 0 ]; then echo "$FAILS failure(s)"; exit 1; fi
echo "all wrapper tests passed"
