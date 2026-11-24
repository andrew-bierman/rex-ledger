#!/usr/bin/env bash
# Smoke test against a live Rex server, in a throwaway session labelled
# "spike-rex-ledger" that is destroyed at the end. It never touches
# ~/.config/rex, your sessions, or the default data directory.
#
# What it does:
#   1. rex config check on tests/config.lua
#   2. starts a bash pane with the hook, pointed at a scratch data dir
#   3. starts the recorder (rex do recorder.lua --all)
#   4. types commands into the pane, then runs tests/verify.lua phases
#
# Scratch files live under ~/.cache/rex-ledger (never /tmp).
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$PWD
RUN=$HOME/.cache/rex-ledger/test/run-$(date +%s)-$$
DATA=$RUN/data
mkdir -p "$RUN" "$DATA" || exit 2
export TMPDIR=$HOME/.cache/rex-ledger/tmp
mkdir -p "$TMPDIR"

# Agent shells carry REX_SESSION/REX_BLOCK for their own pane. Scrub them so
# nothing here can reach a pane we did not create, and always pass -s.
rx() { env -u REX_BLOCK -u REX_SESSION REX_LEDGER_DIR="$DATA" rex "$@"; }

SID= REC_PID=
cleanup() {
  [ -n "$REC_PID" ] && kill "$REC_PID" 2>/dev/null
  [ -n "$SID" ] && rx session kill "$SID" >/dev/null 2>&1
}
trap cleanup EXIT
fail() { echo "SMOKE FAILED: $*" >&2; exit 1; }

echo "== hook tests (no Rex server needed)"
bash tests/hook.sh >"$RUN/hook-tests.out" 2>&1 || { sed 's/^/   /' "$RUN/hook-tests.out"; fail "tests/hook.sh"; }
tail -1 "$RUN/hook-tests.out" | sed 's/^/   /'

echo "== rex config check"
rx config check tests/config.lua | tee "$RUN/check.out" | sed 's/^/   /'
grep -q '^error' "$RUN/check.out" && fail "rex config check reported errors"
grep -q '^actions: 7' "$RUN/check.out" || fail "expected 7 actions"

echo "== rex config check via require(\"plugins.rex-ledger\") (the README install layout)"
mkdir -p "$RUN/cfg/plugins"
ln -s "$ROOT" "$RUN/cfg/plugins/rex-ledger"
echo 'require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })' >"$RUN/cfg/init.lua"
rx config check "$RUN/cfg/init.lua" | tee "$RUN/check2.out" | sed 's/^/   /'
grep -q '^error' "$RUN/check2.out" && fail "rex config check (plugins layout) reported errors"
grep -q '^actions: 7' "$RUN/check2.out" && grep -q '^bindings: 1' "$RUN/check2.out" || fail "plugins layout: expected 7 actions and 1 binding"

cat >"$RUN/rc.bash" <<RC
export REX_LEDGER_DIR=$DATA
export REX_LEDGER_AGENT_VARS="CLAUDECODE"
unset CLAUDECODE AI_AGENT REX_LEDGER_ACTOR
source $ROOT/hooks/ledger.sh
PS1='\w \$ '
RC

echo "== new throwaway session"
rx new spike-rex-ledger --json --shell none -c "$ROOT" -- bash --rcfile "$RUN/rc.bash" -i >"$RUN/session.json" || fail "rex new"
SID=$(sed -n 's/.*"session_id": *"\([^"]*\)".*/\1/p' "$RUN/session.json" | head -1)
BID=$(sed -n 's/.*"\(block:[^"]*\)".*/\1/p' "$RUN/session.json" | head -1)
[ -n "$SID" ] && [ -n "$BID" ] || fail "could not read ids from $RUN/session.json"
echo "   session $SID block $BID"

echo "== recorder"
rx do "$ROOT/recorder.lua" --all --for 3m >"$RUN/recorder.out" 2>&1 &
REC_PID=$!
sleep 1.5

# count_cmd TEXT: how many recorded commands have exactly this text.
count_cmd() { cat "$DATA"/commands/*.jsonl 2>/dev/null | grep -c "\"cmd\":\"$1\","; }
# count_records: command lines written so far.
count() { cat "$DATA"/commands/*.jsonl 2>/dev/null | wc -l; }
# send CMD: type a line, wait until the hook has recorded it (or 6 s pass).
send() {
  local before; before=$(count)
  rx send -s "$SID" "$1"$'\r'
  for _ in $(seq 1 30); do
    [ "$(count)" -gt "$before" ] && { sleep 0.4; return 0; }
    sleep 0.2
  done
  fail "hook did not record: $1"
}

for _ in $(seq 1 25); do rx capture -s "$SID" | grep -q '\$ *$' && break; sleep 0.2; done

echo "== sending commands"
send 'echo hi "q" \\ back'
send 'false'
send 'echo $?'
send 'sleep 1; cd /var/tmp'
send 'echo repeat-me'
send 'echo repeat-me'
send 'echo repeat-me'
send 'echo marker-output-line; seq 1 5'
send 'seq 1 3000'
send 'echo rerun-target'
send 'export CLAUDECODE=1'
send 'true # as agent'
send 'export REX_LEDGER_ACTOR=human'
send 'true # forced human'
send 'echo GITHUB_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123'
send 'echo mysql -pZZSECRET1 db'
send 'echo tool --password ZZSECRET2 x'
send 'echo curl -u u:ZZSECRET3 http://h'
send 'echo forget-me'

# The recorder snippets each command shortly after its prompt returns; wait
# until every recorded command has one (up to 20 s).
snips() { cat "$DATA"/snippets/*.jsonl 2>/dev/null | wc -l; }
for _ in $(seq 1 100); do [ "$(snips)" -ge "$(count)" ] && break; sleep 0.2; done
[ "$(snips)" -ge "$(count)" ] || fail "recorder wrote $(snips) snippets for $(count) commands"

for n in 1 2 3; do
  cat "$DATA"/snippets/*.jsonl | grep -q "ZZSECRET$n" && fail "secret ZZSECRET$n is in clear in snippets"
done

echo "== recorder restart: commands sent after a restart still get snippets"
kill "$REC_PID" 2>/dev/null; wait "$REC_PID" 2>/dev/null
rx do "$ROOT/recorder.lua" --all --for 3m >>"$RUN/recorder.out" 2>&1 &
REC_PID=$!
sleep 1.5
send 'echo after-restart'
for _ in $(seq 1 100); do [ "$(snips)" -ge "$(count)" ] && break; sleep 0.2; done
[ "$(snips)" -ge "$(count)" ] || fail "after restart: $(snips) snippets for $(count) commands"

echo "== phase: hook"
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=hook session="$SID" block="$BID" || fail "hook phase"

echo "== phase: actions"
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=actions session="$SID" block="$BID" || fail "actions phase"

echo "== re-run safety: typed without Enter, refused while busy, Enter only after a confirmation"
sleep 2
[ "$(count_cmd 'echo rerun-target')" = 1 ] || fail "re-run pressed Enter without a confirmation"
rx capture -s "$SID" -b "$BID" | grep -v '^$' | tail -2 | grep -q 'echo rerun-target' || fail "re-run text is not waiting on the prompt line"
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=norun session="$SID" block="$BID" || fail "norun phase"
rx send -s "$SID" -b "$BID" "$(printf '\025')" # Ctrl-U: clear the typed line
rx send -s "$SID" -b "$BID" $'sleep 6\r'
sleep 1.5
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=busy session="$SID" block="$BID" || fail "busy phase"
for _ in $(seq 1 60); do rx capture -s "$SID" -b "$BID" | grep -v '^$' | tail -1 | grep -q '\$ *$' && break; sleep 0.3; done
sleep 1
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=confirm session="$SID" block="$BID" || fail "confirm phase"
sleep 2
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=rerun session="$SID" block="$BID" || fail "rerun phase"

echo "== phase: bench"
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$RUN/bench" phase=bench session="$SID" block="$BID" || fail "bench phase"

echo "== recorder log"
sed 's/^/   /' "$RUN/recorder.out"
grep -q 'warn' "$RUN/recorder.out" && fail "recorder logged warnings"

echo "== destroy session"
rx session kill "$SID" >/dev/null 2>&1 && SID=
echo "SMOKE PASSED (scratch: $RUN)"
