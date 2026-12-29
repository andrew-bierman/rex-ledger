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
# on_screen SESSION BLOCK REGEX: a line of the pane matches.
on_screen() {
  local text
  text=$(screen "$1" "$2") && grep -q -- "$3" <<<"$text"
}
# block_gone SESSION BLOCK: the session no longer lists the block.
block_gone() {
  local blocks
  blocks=$(rex block ls -s "$1" --json) && jq -e --arg b "$2" 'all(.blocks[]; .block_id != $b)' <<<"$blocks" >/dev/null
}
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

rex config check --json | jq -e '(.diagnostics // []) == [] and (.actions | length) == 8' >/dev/null ||
  fail "config check: $(rex config check --json)"
rex config reload >/dev/null
[[ $(rex actions | grep -c '^ledger_') == 8 ]] || fail "server does not offer the 8 actions"
pass "config check is clean and the server registers all 8 actions"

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
rex block close "$B4" -s "$S1" >/dev/null
until_ok "the closed pane" block_gone "$S1" "$B4"
refused "is closed" "$S1" "$B1" ledger_jump "id=$closed_id"
pass "ledger_jump says when the pane is closed"

now=$(date +%s)
seed multi "$now" $'echo multi-one\necho multi-two'
seed esc "$now" $'echo esc\e[A'
seed cr "$now" $'echo cr-one\recho cr-two'
out=$(act "$S1" "$B1" ledger_rerun id=multi enter=true confirm=true)
expect "$out" '.entered == false and (.enter_refused | length > 0)'
until_ok "the pasted command" on_screen "$S1" "$B1" 'echo multi-two'
sleep 0.5 # Nothing to wait for: this is the time a wrongly pressed Enter gets to show.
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
until_ok "the leftover text" on_screen "$S1" "$B1" '^e2e\$ echo LEFTOVER;'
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
type_cmd "$S1" "$B1" $'bind -x \'"\\C-t": READLINE_LINE="echo picked; false"; READLINE_POINT=18\''
until_ok "prompt after bind" at_prompt "$S1" "$B1"
rex send -s "$S1" -b "$B1" $'\024'
until_ok "the widget's text" on_screen "$S1" "$B1" '^e2e\$ echo picked; false *$'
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
if grep -Ei 'warn|bad argument|^Error' "$HOME/recorder.log"; then fail "the recorder logged a problem"; fi
kill "$REC_PID"; wait "$REC_PID" 2>/dev/null || true; REC_PID=
if REX_LEDGER_REDACT_PATTERNS='ZZ%d+[' rex "do" "$ROOT/recorder.lua" --all --for 1s >"$HOME/bad.log" 2>&1; then
  fail "the recorder started with a broken redaction pattern"
fi
grep -q 'not a valid Lua pattern' "$HOME/bad.log" || fail "no reason given: $(cat "$HOME/bad.log")"
pass "recorder: snippets survive a forget, view files go with it, bad patterns stop it"

# The recorder again, in the situations it meets when left running.
# start_recorder LOG SCRIPT [OPTION=VALUE...]: listens to every session.
start_recorder() {
  local log=$1
  shift
  REX_LEDGER_SNIPPETS=1 rex "do" "$@" --all --for 2m >"$log" 2>&1 &
  REC_PID=$!
  until_ok "the recorder ($log)" grep -q listening "$log"
}
# stop_recorder: fails when the recorder did not live until now.
stop_recorder() {
  kill "$REC_PID" || fail "the recorder had stopped by itself"
  wait "$REC_PID" 2>/dev/null || true
  REC_PID=
}
snippets_of() { cat "$DATA"/snippets/*.jsonl 2>/dev/null | jq -c --arg id "$1" 'select(.cmd_id == $id)'; }
# expect_snippet QUERY SESSION BLOCK LINE: the command found by QUERY gets
# exactly one snippet, taken in that pane, not late, with LINE as a whole line.
expect_snippet() {
  local id
  id=$(id_of "$1")
  until_ok "snippet of $1" snippet_of "$id"
  expect "$(snippets_of "$id" | jq -sc .)" \
    'length == 1 and .[0].session == $s and .[0].block == $b and .[0].late != true and (.[0].text | split("\n") | index($l) != null)' \
    --arg s "$2" --arg b "$3" --arg l "$4"
}
# no_snippet QUERY: the command found by QUERY has a record and no snippet.
no_snippet() {
  local id
  id=$(id_of "$1")
  if snippet_of "$id"; then fail "unexpected snippet for $1: $(snippets_of "$id")"; fi
}

# A command that is still running when the recorder starts ends after it.
waiting='while [ ! -e go ]; do sleep 0.1; done; echo spans-the-start'
rex send -s "$S1" -b "$B1" "$waiting"$'\r'
until_ok "the waiting command" on_screen "$S1" "$B1" 'echo spans-the-start$'
start_recorder "$HOME/rec2.log" "$ROOT/recorder.lua"
touch "$WORK/go"
until_ok "record of the waiting command" recorded "$waiting"
expect_snippet spans-the-start "$S1" "$B1" spans-the-start
pass "recorder: a command already running when it starts gets its snippet"

# Panes that did not exist when the recorder started.
created=$(rex new ledger-e2e-3 --json --shell none -c "$WORK" -- "${SHELL_CMD[@]}")
S3=$(jq -er .session_id <<<"$created"); sessions+=("$S3")
B5=$(jq -er '.initial_windows[0].block_ids[0]' <<<"$created")
until_ok "third session prompt" at_prompt "$S3" "$B5"
type_cmd "$S3" "$B5" 'echo late-new-pane'
split=$(rex split -s "$S3" -b "$B5" --json --shell none -c "$WORK" -- "${SHELL_CMD[@]}")
B6=$(jq -er '.block_ids[0]' <<<"$split")
until_ok "late split prompt" at_prompt "$S3" "$B6"
type_cmd "$S3" "$B6" 'echo late-split-pane'
run=$(rex run -s "$S3" --json --shell none -c "$WORK" -- "${SHELL_CMD[@]}")
B7=$(jq -er '.block_ids[0]' <<<"$run")
until_ok "late rex run prompt" at_prompt "$S3" "$B7"
type_cmd "$S3" "$B7" 'echo late-run-pane'
expect_snippet late-new-pane "$S3" "$B5" late-new-pane
expect_snippet late-split-pane "$S3" "$B6" late-split-pane
expect_snippet late-run-pane "$S3" "$B7" late-run-pane
pass "recorder: panes from rex new, split and run opened after it started are recorded"

rex config reload >/dev/null
type_cmd "$S3" "$B5" 'echo after-config-reload'
expect_snippet after-config-reload "$S3" "$B5" after-config-reload
pass "recorder: it keeps recording after rex config reload"

# Two panes in two sessions finish at the same moment; one command fails.
rex send -s "$S1" -b "$B1" $'sleep 1; echo both-first; false\r'
rex send -s "$S3" -b "$B5" $'sleep 1; echo both-second\r'
until_ok "record of the first of two" recorded 'sleep 1; echo both-first; false'
until_ok "record of the second of two" recorded 'sleep 1; echo both-second'
expect_snippet both-first "$S1" "$B1" both-first
expect_snippet both-second "$S3" "$B5" both-second
expect "$(snippets_of "$(id_of both-first)")" '.text | contains("both-second") | not'
expect "$(snippets_of "$(id_of both-second)")" '.text | contains("both-first") | not'
expect "$(act "$S1" "$B1" ledger_list query=both-first)" '.entries[0] | .exit == 1 and .dur_ms >= 1000 and .dur_ms < 10000'
pass "recorder: commands ending together in two sessions keep their own output, exit code and duration"

# The command is typed in ASCII (panes here run in the C locale); its output is UTF-8.
type_cmd "$S1" "$B1" 'printf '\''caf\303\251 \342\234\223 %s\n'\'' "double quoted"'
expect_snippet 'double quoted' "$S1" "$B1" $'caf\303\251 \342\234\223 double quoted'
expect "$(snippets_of "$(id_of 'double quoted')")" '.anchored'
pass "recorder: a command with quotes and backslashes gets an anchored snippet with its UTF-8 output"

# Regression: the hook dropped the @ after a URL password and redact.lua kept it,
# so the recorded command was never found in the pane.
type_cmd_as() { rex send -s "$1" -b "$2" "$3"$'\r'; until_ok "record of: $4" recorded "$4"; }
type_cmd_as "$S1" "$B1" 'echo https://u:hunter2@url-anchor' 'echo https://u:[REDACTED]@url-anchor'
expect_snippet url-anchor "$S1" "$B1" 'https://u:[REDACTED]@url-anchor'
expect "$(snippets_of "$(id_of url-anchor)")" '.anchored and (.text | contains("hunter2") | not)'
pass "recorder: a command with a URL password gets an anchored, redacted snippet"

# Regression: with -p right after "docker login" the hook redacted the record,
# and the snippet kept the password. Nothing in the store may hold it.
type_cmd_as "$S1" "$B1" 'echo docker login -p hunter3 docker-anchor' 'echo docker login -p [REDACTED] docker-anchor'
expect_snippet docker-anchor "$S1" "$B1" 'docker login -p [REDACTED] docker-anchor'
expect "$(snippets_of "$(id_of docker-anchor)")" '.anchored and (.text | contains("hunter3") | not)'
! grep -rq hunter3 "$DATA" || fail "docker login password stored under $DATA"
pass "recorder: docker login -p PASSWORD gets an anchored, redacted snippet"

# A pane closed while its command runs leaves no record and does not disturb the recorder.
type_cmd "$S3" "$B7" 'echo before-the-close'
rex send -s "$S3" -b "$B7" $'sleep 60; echo never-finished\r'
until_ok "the running command" on_screen "$S3" "$B7" 'sleep 60; echo never-finished$'
rex block close "$B7" -s "$S3" >/dev/null
until_ok "the closed pane" block_gone "$S3" "$B7"
type_cmd "$S3" "$B5" 'echo after-the-close'
expect_snippet after-the-close "$S3" "$B5" after-the-close
if recorded 'sleep 60; echo never-finished'; then fail "a command killed with its pane was recorded"; fi
if grep -Ei 'warn|bad argument|^Error' "$HOME/rec2.log"; then fail "the recorder logged a problem"; fi
stop_recorder
pass "recorder: a pane closed mid-command leaves no record and later commands are still recorded"

# ledger_doctor in a pane set up as users have it, with the recorder up, then down.
# doctor_says CHECK STATUS: what the check reports for the first pane.
doctor_says() {
  act "$S1" "$B1" ledger_doctor quiet=true |
    jq -e --arg id "$1" --arg status "$2" '.checks[] | select(.id == $id) | .status == $status' >/dev/null
}
start_recorder "$HOME/doctor-recorder.log" "$ROOT/recorder.lua"
type_cmd "$S1" "$B1" 'echo doctor-up'
expect_snippet doctor-up "$S1" "$B1" doctor-up
out=$(act "$S1" "$B1" ledger_doctor quiet=true)
expect "$out" '.dir == $dir and ([.checks[] | select(.status == "ok") | .id] | contains(["data_dir", "dir_match", "hook", "recorder", "integrity"]))' --arg dir "$DATA"
stop_recorder
type_cmd "$S1" "$B1" 'echo doctor-down'
until_ok "ledger_doctor to miss the recorder" doctor_says recorder warn
out=$(act "$S1" "$B1" ledger_doctor quiet=true)
expect "$out" '(.ok | not) and (.checks[] | select(.id == "recorder") | .fix | endswith("/plugins/rex-ledger/recorder.lua\" --all"))'
doctor_says hook ok || fail "ledger_doctor no longer sees the hook: $out"
pass "ledger_doctor: the hook and the recorder are ok while they run, and a stopped recorder is reported with its start line"

# Regression: recorder.lua loaded twice in one process (seen once with Rex, see
# recorder.lua) registered two handlers and wrote every snippet twice.
printf 'dofile([[%s/recorder.lua]])\ndofile([[%s/recorder.lua]])\n' "$ROOT" "$ROOT" >"$HOME/twice.lua"
start_recorder "$HOME/twice.log" "$HOME/twice.lua"
type_cmd "$S1" "$B1" 'echo loaded-twice'
expect_snippet loaded-twice "$S1" "$B1" loaded-twice
# Handlers run in event order: once this one has a snippet, every handler is done with the one before.
type_cmd "$S1" "$B1" 'echo settled-twice'
expect_snippet settled-twice "$S1" "$B1" settled-twice
[[ $(snippets_of "$(id_of loaded-twice)" | wc -l) == 1 ]] || fail "a recorder loaded twice wrote a snippet twice"
if grep -Ei 'warn|bad argument|^Error' "$HOME/twice.log"; then fail "the recorder logged a problem"; fi
stop_recorder
pass "recorder: loading it twice in one process still writes each snippet once"

# Regression: a row whose cmd is not a string raised in the handler and took
# the snippet of the next command in that pane with it.
start_recorder "$HOME/rec3.log" "$ROOT/recorder.lua"
jq -nc --arg b "$B1" --argjson ts "$(date +%s)" \
  '{v:1,kind:"command",id:"bad-row",ts:($ts*1000),dur_ms:1,exit:0,cmd:5,cwd:"/",block:$b}' \
  >>"$DATA/commands/$(date +%F).jsonl"
type_cmd "$S1" "$B1" 'echo after-bad-row'
expect_snippet after-bad-row "$S1" "$B1" after-bad-row
if snippet_of bad-row; then fail "a row that is no command got a snippet"; fi
if grep -Ei 'warn|^Error' "$HOME/rec3.log"; then fail "the recorder logged a problem"; fi
pass "recorder: a row with a cmd that is not a string does not cost the next command its snippet"

# Regression: after the data directory was deleted the hook recreated its part
# and the recorder failed every write until it was restarted.
rm -rf "$DATA"
type_cmd "$S1" "$B1" 'echo after-data-dir-removed'
expect_snippet after-data-dir-removed "$S1" "$B1" after-data-dir-removed
[[ -n $(find "$DATA/snippets" -maxdepth 0 -perm 700) ]] || fail "the recreated snippets directory is not private"
if grep -E '^Error|cannot write snippet' "$HOME/rec3.log"; then fail "the recorder could not write after the directory was deleted"; fi
stop_recorder
pass "recorder: it writes again after the data directory was deleted under it"

# Opt-outs and the daily cap given to the recorder only: the shell records, the recorder skips.
have=$(cat "$DATA"/snippets/*.jsonl | wc -l)
start_recorder "$HOME/rec4.log" "$ROOT/recorder.lua" ignore_cmds=secrettool "ignore_dirs=$WORK/sub dir" "max_snippets_per_day=$((have + 2))"
type_cmd "$S1" "$B1" 'secrettool 2>/dev/null; echo ignored-command'
type_cmd "$S1" "$B2" 'echo ignored-directory'
type_cmd "$S1" "$B1" 'echo kept-one'
expect_snippet kept-one "$S1" "$B1" kept-one
type_cmd "$S1" "$B1" 'echo kept-two'
expect_snippet kept-two "$S1" "$B1" kept-two
type_cmd "$S1" "$B1" 'echo over-the-cap'
until_ok "the cap warning" grep -q 'snippet cap reached' "$HOME/rec4.log"
no_snippet ignored-command
no_snippet ignored-directory
no_snippet over-the-cap
[[ $(cat "$DATA"/snippets/*.jsonl | wc -l) == $((have + 2)) ]] || fail "the recorder wrote past max_snippets_per_day"
if grep -E '^Error' "$HOME/rec4.log"; then fail "the recorder's handler raised"; fi
stop_recorder
pass "recorder: ignore_cmds, ignore_dirs and max_snippets_per_day given as arguments are honoured"

mkdir "$HOME/unit"
rex "do" -s "$S1" -b "$B1" "$ROOT/tests/unit.lua" "dir=$HOME/unit" >"$HOME/unit.log" 2>&1 ||
  { grep -v '^ok' "$HOME/unit.log" >&2; fail "tests/unit.lua"; }
pass "unit checks in Rex's Lua ($(grep -c '^ok' "$HOME/unit.log") checks)"

mkdir "$HOME/doctor"
rex "do" -s "$S1" -b "$B1" "$ROOT/tests/doctor.lua" "dir=$HOME/doctor" >"$HOME/doctor.log" 2>&1 ||
  { grep -v '^ok' "$HOME/doctor.log" >&2; fail "tests/doctor.lua"; }
pass "ledger_doctor checks in Rex's Lua ($(grep -c '^ok' "$HOME/doctor.log") checks)"

printf 'REX_E2E_OK (%d passed)\n' "$PASS"
