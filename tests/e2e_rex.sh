#!/usr/bin/env bash
# Real-Rex E2E for the ledger actions, in panes set up the way users have them:
# the hook is sourced by an interactive Bash started by `rex new`, `rex split`
# and `rex run`, and nothing sets REX_SESSION by hand (Rex 1.0.1 only sets
# REX_BLOCK; tests/smoke.sh injects a session ID to test that path).
#
# Runs on its own disposable server (tests/isolated-rex.py), never the live one.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  exec python3 -I "$ROOT/tests/isolated-rex.py" bash "$ROOT/tests/e2e_rex.sh" --fixture
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi
# Agent shells carry the IDs of their own pane.
unset REX_BLOCK REX_SESSION

DATA=$XDG_DATA_HOME/rex-ledger
WORK=$HOME/work
mkdir -p "$WORK/sub dir" "$DATA/commands" "$XDG_CONFIG_HOME/rex/plugins"
ln -s "$ROOT" "$XDG_CONFIG_HOME/rex/plugins/rex-ledger"
echo 'require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })' >"$XDG_CONFIG_HOME/rex/init.lua"

cat >"$HOME/rc.bash" <<RC
unset CLAUDECODE AI_AGENT REX_LEDGER_ACTOR HISTCONTROL HISTIGNORE PROMPT_COMMAND
HISTFILE=$HOME/hist
PS1='e2e\$ '
source "$ROOT/hooks/ledger.sh"
RC
SHELL_CMD=(bash --rcfile "$HOME/rc.bash" -i)

sessions=()
REC_PID=
cleanup() {
  local rc=$? s
  if [[ -n $REC_PID ]]; then kill "$REC_PID" 2>/dev/null || true; fi
  for s in "${sessions[@]}"; do rex session kill "$s" >/dev/null 2>&1 || true; done
  if [[ $rc -ne 0 ]]; then
    echo "E2E FAILED (exit $rc)" >&2
    cat "$DATA"/commands/*.jsonl >&2 2>/dev/null || true
  fi
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

PASS=0
pass() { PASS=$((PASS + 1)); printf 'PASS [%d] %s\n' "$PASS" "$1"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
# expect JSON FILTER [jq args]: the jq filter must hold.
expect() {
  local json=$1 filter=$2
  shift 2
  jq -e "$@" "$filter" <<<"$json" >/dev/null || fail "expected $filter in: $json"
}
# until_ok DESCRIPTION COMMAND...: retry for up to 10 s.
until_ok() {
  local what=$1 _
  shift
  for _ in $(seq 1 100); do
    if "$@"; then return 0; fi
    sleep 0.1
  done
  fail "timed out waiting for $what"
}
screen() { rex capture -s "$1" -b "$2" --trim; }
at_prompt() { [[ $(screen "$1" "$2" | sed '/^$/d' | tail -n 1) == 'e2e$'* ]]; }
recorded() { cat "$DATA"/commands/*.jsonl 2>/dev/null | jq -e --arg c "$1" 'select(.cmd == $c)' >/dev/null; }
count_cmd() { cat "$DATA"/commands/*.jsonl | jq -c --arg c "$1" 'select(.cmd == $c)' | wc -l; }
# type SESSION BLOCK COMMAND: run a command in a pane and wait for its record.
type_cmd() {
  rex send -s "$1" -b "$2" "$3"$'\r'
  until_ok "record of: $3" recorded "$3"
}
act() { # act SESSION BLOCK ACTION [k=v...]
  local s=$1 b=$2
  shift 2
  rex "do" "$@" -s "$s" -b "$b" --json
}
refused() { # refused TEXT ACT-ARGS...: the action must fail and say TEXT.
  local text=$1 out
  shift
  if out=$(act "$@" 2>&1); then fail "expected an error containing '$text', got: $out"; fi
  [[ $out == *"$text"* ]] || fail "expected '$text' in: $out"
}
id_of() { act "$S1" "$B1" ledger_list "query=$1" --json | jq -er '.entries[0].id'; }
# seed ID EPOCH CMD: a record written by hand into the day file of EPOCH.
seed() {
  jq -nc --arg id "$1" --argjson ts "$2" --arg cmd "$3" \
    '{v:1,kind:"command",id:$id,ts:($ts*1000),dur_ms:1,exit:0,cmd:$cmd,trunc:false,cwd:"/",host:"h",actor:"human",session:null,block:null}' \
    >>"$DATA/commands/$(date -d "@$2" +%F 2>/dev/null || date -r "$2" +%F).jsonl"
}

rex config check --json | jq -e '(.diagnostics // []) == [] and (.actions | length) == 7' >/dev/null ||
  fail "config check: $(rex config check --json)"
rex config reload >/dev/null
[[ $(rex actions | grep -c '^ledger_') == 7 ]] || fail "server does not offer the 7 actions"
pass "config check is clean and the server registers all 7 actions"

created=$(rex new ledger-e2e-1 --json --shell none -c "$WORK" -- "${SHELL_CMD[@]}")
S1=$(jq -er .session_id <<<"$created"); sessions+=("$S1")
B1=$(jq -er '.initial_windows[0].block_ids[0]' <<<"$created")
split=$(rex split -s "$S1" -b "$B1" --json --shell none -c "$WORK/sub dir" -- "${SHELL_CMD[@]}")
B2=$(jq -er '.block_ids[0]' <<<"$split")
created=$(rex new ledger-e2e-2 --json --shell none -c "$HOME" -- "${SHELL_CMD[@]}")
S2=$(jq -er .session_id <<<"$created"); sessions+=("$S2")
B3=$(jq -er '.initial_windows[0].block_ids[0]' <<<"$created")
until_ok "first prompt" at_prompt "$S1" "$B1"
until_ok "split prompt" at_prompt "$S1" "$B2"
until_ok "second session prompt" at_prompt "$S2" "$B3"

type_cmd "$S1" "$B1" 'echo from-first-pane'
type_cmd "$S1" "$B2" 'echo from-split-pane'
type_cmd "$S2" "$B3" 'echo from-other-session'
rows=$(act "$S1" "$B1" ledger_list query=from-)
expect "$rows" '.count == 3 and .skipped == 0'
expect "$rows" '[.entries[] | select(.cmd == "echo from-split-pane")][0] | .block == $b and (.cwd | endswith("/work/sub dir"))' --arg b "$B2"
pass "commands from rex new, split and a second session carry their own block and cwd"

expect "$(act "$S1" "$B1" ledger_list here=true query=from-)" '[.entries[].cmd] | sort == ["echo from-first-pane", "echo from-split-pane"]'
expect "$(act "$S2" "$B3" ledger_list here=true query=from-)" '[.entries[].cmd] == ["echo from-other-session"]'
pass "here=true finds this session's panes, without REX_SESSION"

focused() { rex block ls -s "$1" --json | jq -r '.blocks[] | select(.focused) | .block_id'; }
first_id=$(id_of from-first-pane)
other_id=$(id_of from-other-session)
jump=$(act "$S1" "$B2" ledger_jump "id=$first_id")
expect "$jump" '.block_id == $b and .session_id == $s and (.other_session | not)' --arg b "$B1" --arg s "$S1"
jump=$(act "$S1" "$B1" ledger_jump "id=$other_id")
expect "$jump" '.block_id == $b and .session_id == $s and .other_session' --arg b "$B3" --arg s "$S2"
pass "ledger_jump focuses the pane, also in another session"

run=$(rex run -s "$S1" --json --shell none -c "$WORK" -- "${SHELL_CMD[@]}")
B4=$(jq -er '.block_ids[0]' <<<"$run")
until_ok "prompt of the rex run window" at_prompt "$S1" "$B4"
type_cmd "$S1" "$B4" 'echo soon-closed'
closed_id=$(id_of soon-closed)
rex block kill "$B4" -s "$S1" >/dev/null 2>&1 || rex send -s "$S1" -b "$B4" $'exit\r'
sleep 1
refused "is closed" "$S1" "$B1" ledger_jump "id=$closed_id"
pass "ledger_jump says when the pane is closed"

now=$(date +%s)
seed multi "$now" $'echo multi-one\necho multi-two'
seed esc "$now" $'echo esc\e[A'
seed cr "$now" $'echo cr-one\recho cr-two'
out=$(act "$S1" "$B1" ledger_rerun id=multi enter=true confirm=true)
expect "$out" '.entered == false and (.enter_refused | length > 0)'
sleep 1
[[ $(count_cmd $'echo multi-one\necho multi-two') == 1 ]] || fail "a multi-line command ran"
[[ $(screen "$S1" "$B1" | grep -cx 'multi-one') == 0 ]] || fail "the first line of a multi-line command ran"
screen "$S1" "$B1" | grep -q 'echo multi-two' || fail "the multi-line command is not on the prompt"
rex send -s "$S1" -b "$B1" $'\003'
until_ok "clean prompt" at_prompt "$S1" "$B1"
refused "control character" "$S1" "$B1" ledger_rerun id=esc
refused "control character" "$S1" "$B1" ledger_rerun id=cr force=true
[[ $(screen "$S1" "$B1" | grep -cx 'cr-one') == 0 ]] || fail "a command with a carriage return ran"
pass "typing a multi-line command leaves it on the prompt; ESC and CR are refused"

seed rerun "$now" 'echo ran-again'
rex send -s "$S1" -b "$B1" 'echo LEFTOVER; '
sleep 0.5
expect "$(act "$S1" "$B1" ledger_rerun id=rerun enter=true confirm=true)" '.entered'
until_ok "the re-run" bash -c "[ \"\$(cat '$DATA'/commands/*.jsonl | grep -c '\"cmd\":\"echo ran-again\"')\" = 2 ]"
[[ $(screen "$S1" "$B1" | grep -cx 'LEFTOVER') == 0 ]] || fail "text left on the prompt ran too"
pass "Enter runs exactly the recorded command, not what was left on the prompt"

rex send -s "$S1" -b "$B1" $'read -p "answer? " answer\r'
until_ok "the read prompt" bash -c "rex capture -s '$S1' -b '$B1' | grep -q '^answer? '"
out=$(act "$S1" "$B1" ledger_rerun id=rerun enter=true confirm=true)
expect "$out" '.entered == false and (.enter_refused | contains("not waiting"))'
rex send -s "$S1" -b "$B1" $'\003'
until_ok "prompt after read" at_prompt "$S1" "$B1"
pass "Enter is refused while a shell builtin waits for input"

old=$((now - 90 * 86400))
seed ancient "$old" 'echo ancient-command'
expect "$(act "$S1" "$B1" ledger_list query=ancient)" '.count == 0'
expect "$(act "$S1" "$B1" ledger_list query=ancient days=365)" '.count == 1'
expect "$(act "$S1" "$B1" ledger_rerun id=ancient)" '.id == "ancient" and (.entered | not)'
rex send -s "$S1" -b "$B1" $'\025'
pass "an entry older than the search window works by id"

refused "limit must be" "$S1" "$B1" ledger_list limit=0
refused "days must be" "$S1" "$B1" ledger_list days=0
refused "actor must be" "$S1" "$B1" ledger_list actor=robot
expect "$(act "$S1" "$B1" ledger_list days=1000000 query=from-)" '.count == 3'
pass "out-of-range filters are refused and a huge window is quick"

# A key bound with bind -x, as fzf does, must not be recorded as a command.
rex send -s "$S1" -b "$B1" $'bind -x \'"\\C-t": READLINE_LINE="echo picked; false"; READLINE_POINT=18\'\r'
sleep 0.5
rex send -s "$S1" -b "$B1" $'\024'
sleep 0.5
rex send -s "$S1" -b "$B1" $'\r'
until_ok "record of the picked command" recorded 'echo picked; false'
expect "$(act "$S1" "$B1" ledger_list query=picked limit=1)" '.entries[0].cmd == "echo picked; false" and .entries[0].exit == 1'
pass "a command inserted by a bind -x widget is recorded as itself"

# The recorder, with a forget underneath it.
REX_LEDGER_SNIPPETS=1 rex "do" "$ROOT/recorder.lua" --all --for 2m >"$HOME/recorder.log" 2>&1 &
REC_PID=$!
until_ok "the recorder" grep -q listening "$HOME/recorder.log"
snippet_of() { cat "$DATA"/snippets/*.jsonl 2>/dev/null | jq -e --arg id "$1" 'select(.cmd_id == $id)' >/dev/null; }
type_cmd "$S1" "$B1" 'echo snip-one'
snip_one=$(id_of snip-one)
until_ok "first snippet" snippet_of "$snip_one"
expect "$(act "$S1" "$B1" ledger_output "id=$snip_one")" '.anchored and (.text | contains("\nsnip-one\n"))'
view=$(act "$S1" "$B1" ledger_output "id=$snip_one" view=true)
view_file=$(jq -er .file <<<"$view")
[[ -s $view_file ]] || fail "no view file"
expect "$(act "$S1" "$B1" ledger_forget "id=$snip_one" confirm=true)" '.forgotten.commands == 1 and .forgotten.snippets == 1'
[[ ! -e $view_file ]] || fail "forget left the viewed output behind"
type_cmd "$S1" "$B2" 'echo snip-two after a forget'
until_ok "snippet after forget" snippet_of "$(id_of snip-two)"
sleep 0.5
if snippet_of "$first_id"; then fail "a command from before the recorder got a snippet"; fi
if grep -Ei 'warn|bad argument' "$HOME/recorder.log"; then fail "the recorder logged a problem"; fi
kill "$REC_PID"; wait "$REC_PID" 2>/dev/null || true; REC_PID=
if REX_LEDGER_REDACT_PATTERNS='ZZ%d+[' rex "do" "$ROOT/recorder.lua" --all --for 1s >"$HOME/bad.log" 2>&1; then
  fail "the recorder started with a broken redaction pattern"
fi
grep -q 'not a valid Lua pattern' "$HOME/bad.log" || fail "no reason given: $(cat "$HOME/bad.log")"
pass "recorder: snippets survive a forget, view files go with it, bad patterns stop it"

mkdir "$HOME/unit"
rex "do" -s "$S1" -b "$B1" "$ROOT/tests/unit.lua" "dir=$HOME/unit" >"$HOME/unit.log" 2>&1 ||
  { grep -v '^ok' "$HOME/unit.log" >&2; fail "tests/unit.lua"; }
pass "unit checks in Rex's Lua ($(grep -c '^ok' "$HOME/unit.log") checks)"

printf 'REX_E2E_OK (%d passed)\n' "$PASS"
