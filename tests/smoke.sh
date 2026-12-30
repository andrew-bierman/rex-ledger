#!/usr/bin/env bash
if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec python3 -I "$here/isolated-rex.py" bash "$here/smoke.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$PWD
# Prevent user-installed mise shims from failing on untrusted mise.toml when HOME is isolated.
export MISE_TRUSTED_CONFIG_PATHS="$ROOT${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
RUN=$HOME/.cache/rex-ledger/test/run-$(date +%s)-$$
DATA=$XDG_DATA_HOME/rex-ledger
mkdir -p "$RUN" "$DATA" || exit 2
export TMPDIR=$HOME/.cache/rex-ledger/tmp
mkdir -p "$TMPDIR"

# Agent shells carry REX_SESSION/REX_BLOCK for their own pane. Scrub them so
# nothing here can reach a pane we did not create, and always pass -s.
rx() ( exec env -u REX_BLOCK -u REX_SESSION REX_LEDGER_DIR="$DATA" REX_LEDGER_SNIPPETS=1 rex "$@" )

SID= REC_PID=
cleanup() {
  # Not stop_recorder: it exits when the recorder is already gone, and an exit
  # in this trap would skip the session kill below.
  [ -n "$REC_PID" ] && kill "$REC_PID" 2>/dev/null
  [ -n "$SID" ] && rx session kill "$SID" >/dev/null 2>&1
}
trap cleanup EXIT
fail() { echo "SMOKE FAILED: $*" >&2; exit 1; }

case ${1-} in
  '' | --blank-enter-only | --restart-only) ;;
  *) fail "usage: bash tests/smoke.sh [--blank-enter-only|--restart-only]" ;;
esac

echo "== hook tests (no Rex server needed)"
bash tests/hook.sh >"$RUN/hook-tests.out" 2>&1 || { sed 's/^/   /' "$RUN/hook-tests.out"; fail "tests/hook.sh"; }
tail -1 "$RUN/hook-tests.out" | sed 's/^/   /'

echo "== install.sh (throwaway dirs)"
bash tests/install.sh || fail "tests/install.sh"

echo "== rex config check"
rx config check tests/config.lua >"$RUN/check.out" || { cat "$RUN/check.out"; fail "rex config check"; }
sed 's/^/   /' "$RUN/check.out"
grep -q '^actions: 8' "$RUN/check.out" || fail "expected 8 actions"

echo "== README install layout: check, reload and list registered actions"
CONFIG=$XDG_CONFIG_HOME/rex
PLUGIN=$CONFIG/plugins/rex-ledger
mkdir -p "$CONFIG/plugins" && ln -s "$ROOT" "$PLUGIN" || fail "install fixture plugin"
echo 'require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })' >"$CONFIG/init.lua"
rx config check >"$RUN/install-check.out" || { cat "$RUN/install-check.out"; fail "check installed config"; }
sed 's/^/   /' "$RUN/install-check.out"
grep -qx 'exists: yes' "$RUN/install-check.out" && grep -qx 'actions: 8' "$RUN/install-check.out" &&
  grep -qx 'bindings: 1' "$RUN/install-check.out" || fail "installed config: expected 8 actions and 1 binding"
rx config reload || fail "reload installed config"
rx actions >"$RUN/actions.out" || fail "list installed actions"
installed=$(awk '$1 ~ /^ledger_/ {print $1}' "$RUN/actions.out" | LC_ALL=C sort)
expected=$'ledger_doctor\nledger_forget\nledger_jump\nledger_list\nledger_output\nledger_prune\nledger_rerun\nledger_search'
[ "$installed" = "$expected" ] || fail "unexpected registered Ledger actions: $installed"
printf '%s\n' "$installed"

cat >"$RUN/rc.bash" <<'RC'
export REX_LEDGER_AGENT_VARS="CLAUDECODE"
export REX_LEDGER_IGNORE_CMDS=cd REX_LEDGER_OSC7=1
unset CLAUDECODE AI_AGENT REX_LEDGER_ACTOR REX_LEDGER_IGNORE_DIRS HISTFILE HISTCONTROL HISTIGNORE
set -o history
# Distinguish the hook's initial report from the session's launch directory.
builtin cd -- "$REX_LEDGER_DIR"
prompt_number=0
fixture_prompt() {
  if [ "${fixture_restore_osc7-}" = 1 ]; then
    REX_LEDGER_OSC7=1
    unset fixture_restore_osc7
  fi
  ((prompt_number += 1))
  PS1="ledger-smoke[$prompt_number]\$ "
}
PROMPT_COMMAND=(fixture_prompt)
source "$LEDGER_FIXTURE_PLUGIN/hooks/ledger.sh"
RC

echo "== new throwaway session (Bash $BASH_VERSION)"
rx new "test-rex-ledger-${RUN##*/}" --json --shell none -c "$ROOT" -- sleep 180 >"$RUN/session.json" || fail "rex new"
SID=$(python3 -I -c 'import json, sys; print(json.load(sys.stdin)["session_id"])' <"$RUN/session.json") || fail "session id"
# Current Rex supplies REX_BLOCK but omits REX_SESSION. Supply the known fixture
# ID to exercise Ledger's explicit session filter without probing any other server.
rx run -s "$SID" --json --shell none -c "$ROOT" -- \
  env REX_SESSION="$SID" USER=ledger-fixture REX_LEDGER_DIR="$DATA" LEDGER_FIXTURE_PLUGIN="$PLUGIN" \
  bash --rcfile "$RUN/rc.bash" -i >"$RUN/pane.json" || fail "rex run"
BID=$(python3 -I -c 'import json, sys; print(json.load(sys.stdin)["block_ids"][0])' <"$RUN/pane.json") || fail "block id"
echo "   session $SID block $BID"

start_recorder() {
  local log=$1
  REX_LEDGER_DIR="$DATA" REX_LEDGER_SNIPPETS=1 rex do "$PLUGIN/recorder.lua" \
    -s "$SID" --for 3m >"$log" 2>&1 &
  REC_PID=$!
  for _ in $(seq 1 50); do
    grep -q 'listening' "$log" && return
    kill -0 "$REC_PID" 2>/dev/null || break
    sleep 0.1
  done
  cat "$log" >&2
  fail "recorder did not start"
}
stop_recorder() {
  kill "$REC_PID" 2>/dev/null || fail "recorder was already stopped"
  wait "$REC_PID" 2>/dev/null
  REC_PID=
}

echo "== recorder"
start_recorder "$RUN/recorder.out"

# count_cmd TEXT: how many recorded commands have exactly this text.
count_cmd() { cat "$DATA"/commands/*.jsonl 2>/dev/null | grep -c "\"cmd\":\"$1\","; }
# count_records: command lines written so far.
count() { cat "$DATA"/commands/*.jsonl 2>/dev/null | wc -l; }
snips() { cat "$DATA"/snippets/*.jsonl 2>/dev/null | wc -l; }
# send CMD: type a line, wait until the hook has recorded it (or 6 s pass).
send() {
  local before; before=$(count)
  rx send -s "$SID" -b "$BID" "$1"$'\r' || fail "could not send: $1"
  for _ in $(seq 1 30); do
    [ "$(count)" -gt "$before" ] && { sleep 0.4; return 0; }
    sleep 0.2
  done
  fail "hook did not record: $1"
}

prompt() {
  rx capture -s "$SID" -b "$BID" --trim |
    sed '/^$/d' | tail -1 | sed -n 's/^ledger-smoke\[\([0-9][0-9]*\)\]\$ *$/\1/p'
}

wait_prompt() {
  local expected=$1
  for _ in $(seq 1 50); do
    [ "$(prompt)" = "$expected" ] && return
    sleep 0.1
  done
  fail "did not reach prompt $expected (scratch: $RUN)"
}

submit() {
  local before
  before=$(prompt)
  [ -n "$before" ] || fail "pane is not at a numbered prompt"
  rx send -s "$SID" -b "$BID" "$1" || fail "could not send prompt input"
  wait_prompt "$((before + $2))"
}

expect_pwd() {
  local reported
  reported=$(rx block call -s "$SID" -b "$BID" pwd) || fail "could not read Rex cwd"
  python3 -I -c '
import json
import sys
from urllib.parse import unquote, urlsplit

uri = urlsplit(json.load(sys.stdin)["pwd"])
sys.exit(uri.scheme != "file" or unquote(uri.path) != sys.argv[1])
  ' "$1" <<<"$reported" || fail "Rex cwd should be $1: $reported"
}

# Snapshot every raw row, including duplicates a normal snippet lookup can hide.
snapshot() (
  shopt -s nullglob
  local kind
  for kind in commands snippets; do
    cat /dev/null "$DATA/$kind/"*.jsonl >"$RUN/$1.$kind" || exit 1
  done
)

unchanged_rows() {
  sleep 0.5 # Let asynchronous recorder work reach disk before comparing.
  snapshot after || fail "could not snapshot rows"
  cmp -s "$RUN/$1.commands" "$RUN/after.commands" || fail "$2 changed command rows"
  cmp -s "$RUN/$1.snippets" "$RUN/after.snippets" || fail "$2 changed snippet rows"
}

# snippet_audit WHAT: every command row has exactly one snippet row and no
# snippet lacks its command. Counting rows cannot show that: a snippet written
# twice would make up for a missing one.
snippet_audit() {
  snapshot audit || fail "could not snapshot rows"
  python3 -I - "$RUN/audit.commands" "$RUN/audit.snippets" <<'PYTHON' || fail "$1"
import collections
import json
import sys

commands, snippets = (
    [json.loads(line) for line in open(path, "rb").read().splitlines()] for path in sys.argv[1:]
)
wanted = collections.Counter(row["id"] for row in commands)
taken = collections.Counter(row["cmd_id"] for row in snippets)
texts = {row["id"]: row["cmd"] for row in commands}
problems = [
    f"{taken[key]} snippets for {texts.get(key, 'no command')!r} ({key})"
    for key in sorted(set(wanted) | set(taken)) if (wanted[key], taken[key]) != (1, 1)
]
if problems:
    raise SystemExit("\n".join(problems))
PYTHON
}

wait_snips() {
  for _ in $(seq 1 50); do
    [ "$(snips)" -ge "$1" ] && return
    sleep 0.1
  done
  fail "timed out waiting for $1 snippets"
}

withheld_completion() {
  local commands_before snippets_before
  commands_before=$(count)
  snippets_before=$(snips)
  echo "== blank Enter after a withheld completion notification"
  submit 'REX_LEDGER_OSC7=0; fixture_restore_osc7=1; echo ledger-withheld'$'\r' 1
  sleep 0.5
  [ "$(count)" -eq "$((commands_before + 1))" ] || fail "withheld command was not recorded once"
  [ "$(snips)" -eq "$snippets_before" ] || fail "withheld command unexpectedly received a snippet"
  snapshot withheld || fail "could not snapshot pending row"
  submit $'\r' 1
  unchanged_rows withheld "blank after withheld completion"
}

echo "== blank Enter and real command associations"
wait_prompt 1
expect_pwd "$DATA"
snapshot initial || fail "could not snapshot startup rows"
[ ! -s "$RUN/initial.commands" ] && [ ! -s "$RUN/initial.snippets" ] || fail "startup wrote ledger rows"
submit $'\r' 1
unchanged_rows initial "initial blank"

submit "printf 'ledger-blank-%s\n' A"$'\r' 1
wait_snips 1
snapshot settled || fail "could not snapshot first marker"
for _ in 1 2 3; do
  submit $'\r' 1
  unchanged_rows settled "settled blank"
done

submit "printf 'ledger-blank-%s\n' B"$'\r\r' 2
wait_snips 2
snapshot immediate || fail "could not snapshot second marker"
for kind in commands snippets; do
  head -n 1 "$RUN/immediate.$kind" | cmp -s "$RUN/settled.$kind" - ||
    fail "second command changed the first marker's $kind"
done
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=blank snapshot="$RUN/immediate" || fail "blank phase"

printf -v cd_command 'cd -- %q' "$RUN"
submit "$cd_command"$'\r' 1
expect_pwd "$RUN"
unchanged_rows immediate "ignored cd"

if [ "${1-}" = --blank-enter-only ]; then
  withheld_completion
  echo "BLANK ENTER PASSED (scratch: $RUN)"
  exit 0
fi

if [ "${1-}" = --restart-only ]; then
  echo "== recorder restart with a command completed during downtime"
  submit "echo rex-restart-before"$'\r' 1
  wait_snips 3
  stop_recorder
  snapshot stopped || fail "could not snapshot stopped recorder"
  submit "echo rex-restart-offline"$'\r' 1
  [ "$(snips)" -eq 3 ] || fail "recorded a snippet while the recorder was stopped"
  start_recorder "$RUN/restarted.out"
  submit "echo rex-restart-after"$'\r' 1
  wait_snips 4
  stop_recorder
  snapshot restarted || fail "could not snapshot restarted recorder"
  python3 -I "$ROOT/tests/check-restart.py" "$RUN" "$SID" "$BID" || fail "restart row audit"
  echo "RECORDER RESTART PASSED"
  exit 0
fi

echo "== first snippet through installed actions"
MARKER=ledger-snippet-check
MARKER_COMMAND="printf '%s\\n' $MARKER"
send "$MARKER_COMMAND"
wait_snips "$(count)"
rx do -s "$SID" -b "$BID" ledger_list "query=$MARKER" --json >"$RUN/first-list.json" ||
  fail "find first command"
FIRST_ID=$(python3 -I - "$MARKER_COMMAND" "$SID" "$BID" "$RUN/first-list.json" <<'PYTHON'
import json
import sys

command, session, block, path = sys.argv[1:]
with open(path) as source:
    results = json.load(source)
matches = [row["id"] for row in results["entries"]
           if (row["cmd"], row["session"], row["block"]) == (command, session, block)]
if len(matches) != 1 or not matches[0]:
    raise SystemExit("Expected one exact marker command from the fresh Bash pane")
print(matches[0])
PYTHON
) || fail "identify first command"
rx do -s "$SID" -b "$BID" ledger_output "id=$FIRST_ID" --json >"$RUN/first-output.json" ||
  fail "retrieve first snippet"
python3 -I - "$FIRST_ID" "$MARKER" "$RUN/first-output.json" <<'PYTHON' || fail "verify first snippet"
import json
import sys

command_id, marker, path = sys.argv[1:]
with open(path) as source:
    output = json.load(source)
if output["id"] != command_id or marker not in output["text"].splitlines():
    raise SystemExit("Expected the same command ID and a complete marker output line")
print(f"First snippet {command_id}: exact output line {marker}")
PYTHON

echo "== sending commands"
send 'echo hi "q" \\ back'
send 'false'
send 'echo $?'
mkdir -p "$RUN/next"
send "sleep 1; cd next"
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
for _ in $(seq 1 100); do [ "$(snips)" -ge "$(count)" ] && break; sleep 0.2; done
[ "$(snips)" -ge "$(count)" ] || fail "recorder wrote $(snips) snippets for $(count) commands"
snippet_audit "not every command has exactly one snippet"

for n in 1 2 3; do
  cat "$DATA"/snippets/*.jsonl | grep -q "ZZSECRET$n" && fail "secret ZZSECRET$n is in clear in snippets"
done

echo "== recorder restart: commands sent after a restart still get snippets"
stop_recorder
start_recorder "$RUN/restarted.out"
send 'echo after-restart'
for _ in $(seq 1 100); do [ "$(snips)" -ge "$(count)" ] && break; sleep 0.2; done
[ "$(snips)" -ge "$(count)" ] || fail "after restart: $(snips) snippets for $(count) commands"
snippet_audit "after restart: not every command has exactly one snippet"

echo "== phase: hook"
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=hook session="$SID" block="$BID" cwd="$RUN/next" || fail "hook phase"

echo "== phase: actions"
rx do -s "$SID" -b "$BID" tests/verify.lua dir="$DATA" phase=actions session="$SID" block="$BID" first_id="$FIRST_ID" ||
  fail "actions phase"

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

# This test intentionally leaves a pending row. Run after all shared counts
# and restart checks, and send no other commands before comparing the files.
withheld_completion

echo "== recorder log"
sed 's/^/   /' "$RUN/recorder.out" "$RUN/restarted.out"
# "Error: interrupted" is how `rex do` reports the kill in stop_recorder.
grep -hE 'warn|^Error' "$RUN/recorder.out" "$RUN/restarted.out" | grep -qv '^Error: interrupted$' &&
  fail "recorder logged warnings or a handler error"

echo "== destroy session"
stop_recorder
rx session kill "$SID" >/dev/null 2>&1 || fail "destroy session"
SID=
echo "SMOKE PASSED (scratch: $RUN)"
