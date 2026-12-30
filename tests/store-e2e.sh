#!/usr/bin/env bash
# Storage-layer E2E: lua/rex_ledger/store.lua against day files that real
# interactive Bash processes write through hooks/ledger.sh, in Rex's own Lua.
#
#   bash tests/store-e2e.sh
#
# Covers: hook-written records read back byte for byte (backslashes,
# quotes, UTF-8, an invalid byte) through a symlinked data directory; forget
# keeping every other line and the 600/700 modes; shells appending while
# forget rewrites a day file over 1 MB; a rewrite killed half-way; the
# recorder's daily retention (tests/recorder_prune.lua).
#
# Runs on its own disposable server (tests/isolated-rex.py), never the live
# one. Skips when there is no Rex: plain lua and luajit are not the Lua the
# store runs in (their patterns, io and JSON differ).
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  for tool in rex python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "SKIP tests/store-e2e.sh: no $tool on PATH (the store is only tested in Rex's own Lua)"
      exit 0
    fi
  done
  exec python3 -I "$ROOT/tests/isolated-rex.py" bash "$ROOT/tests/store-e2e.sh" --fixture
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi
# Agent shells carry the IDs of their own pane.
unset REX_BLOCK REX_SESSION

WORK=$(mktemp -d "$TMPDIR/store-e2e.XXXXXX") || exit 2
pids=()
cleanup() {
  local p
  for p in "${pids[@]}"; do kill -9 "$p" 2>/dev/null; done
  chmod -R u+rwx "$WORK" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

FAILS=0
ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1${2:+: $2}"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3-}"; fi; }
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
sha() { python3 -I -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"; }

# The store, driven from Rex's Lua: rex do store.lua data=DIR mode=...
cat >"$WORK/store.lua" <<LUA
package.path = "$ROOT/lua/?.lua;$ROOT/lua/?/init.lua;" .. package.path
local store = require("rex_ledger.store")
local config = require("rex_ledger.config")
local a = rex.args
local cfg = config.merge({ dir = a.data, view_dir = a.data .. "/view" })
local function slurp(path)
  local f = assert(io.open(path, "r"))
  local data = f:read("*a")
  f:close()
  return data
end
if a.mode == "roundtrip" then
  -- Every line of the file "expect" must be the cmd of exactly one record.
  local want, n = {}, 0
  local data = slurp(a.expect)
  local pos = 1
  while pos <= #data do
    local nl = data:find("\n", pos, true) or (#data + 1)
    local line = data:sub(pos, nl - 1)
    want[line] = (want[line] or 0) + 1
    n = n + 1
    pos = nl + 1
  end
  local recs, skipped = store.search(cfg, { unique = false, limit = 2000 })
  local wrong = {}
  for _, r in ipairs(recs) do
    if want[r.cmd] and want[r.cmd] > 0 then
      want[r.cmd] = want[r.cmd] - 1
    else
      wrong[#wrong + 1] = rex.json.encode(r.cmd)
    end
  end
  print(string.format("roundtrip want=%d got=%d skipped=%d wrong=%s", n, #recs, skipped, table.concat(wrong, " ")))
elseif a.mode == "forget" then
  local res = store.forget(cfg, function(r) return r.cmd == a.cmd end)
  print(string.format("forgot commands=%d files=%d", res.commands, res.files))
elseif a.mode == "forget_loop" then
  -- One rewrite per victim, while shells append.
  local total, errors = 0, 0
  for i = 1, tonumber(a.n) do
    local done, res = pcall(store.forget, cfg, function(r) return r.id == "victim." .. i end)
    if done then total = total + res.commands else errors = errors + 1; print("forget error: " .. tostring(res)) end
  end
  print(string.format("forgot commands=%d errors=%d", total, errors))
elseif a.mode == "forget_all" then
  local res = store.forget(cfg, nil, { all = true })
  print(string.format("forgot commands=%d files=%d", res.commands, res.files))
elseif a.mode == "poll" then
  -- A poller that starts on the file as it is, then sees what "more" holds.
  local p = store.poller(cfg)
  local f = assert(io.open(a.file, "a"))
  assert(f:write(slurp(a.more)))
  assert(f:close())
  local out = {}
  for _, r in ipairs(p:poll()) do out[#out + 1] = r.id end
  print("polled " .. table.concat(out, ","))
end
LUA
store() { rex "do" "$WORK/store.lua" "$@" 2>&1; }

# run_shell DATA < commands: an interactive Bash with the hook sourced last.
cat >"$WORK/rc.bash" <<RC
unset PROMPT_COMMAND CLAUDECODE AI_AGENT REX_LEDGER_ACTOR REX_BLOCK REX_SESSION HISTCONTROL HISTIGNORE
PS1='\$ '
source "$ROOT/hooks/ledger.sh"
RC
UTF8=C
if locale -a 2>/dev/null | grep -qix 'C\.utf-\?8'; then UTF8=C.UTF-8; fi
run_shell() {
  local hist
  hist=$(mktemp "$WORK/hist.XXXXXX")
  REX_LEDGER_DIR=$1 HISTFILE=$hist LC_ALL=$UTF8 bash --rcfile "$WORK/rc.bash" -i >/dev/null 2>&1
}
# valid FILE: prints "<lines> <invalid json> <duplicate ids>".
valid() {
  python3 -I - "$1" <<'PY'
import collections, json, sys
n = bad = 0
ids = collections.Counter()
for raw in open(sys.argv[1], "rb").read().split(b"\n"):
    if not raw:
        continue
    n += 1
    try:
        ids[json.loads(raw.decode("utf-8", "replace"))["id"]] += 1
    except Exception:
        bad += 1
print(n, bad, sum(1 for v in ids.values() if v > 1))
PY
}
# seed FILE COUNT VICTIMS: COUNT rows of about 300 bytes; the first VICTIMS have ids victim.N.
seed() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import json, sys, time
path, count, victims = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
now = int(time.time() * 1000)
with open(path, "w") as out:
    for i in range(1, count + 1):
        row = {"v": 1, "kind": "command", "id": ("victim" if i <= victims else "pad") + "." + str(i), "ts": now - i - 1000,
               "dur_ms": 1, "exit": 0, "cmd": "echo " + "p" * 220, "trunc": False, "cwd": "/", "host": "h", "actor": "human",
               "session": None, "block": "b"}
        out.write(json.dumps(row, separators=(",", ":")) + "\n")
PY
  chmod 600 "$1"
}
DAY=$(date +%F)

# 1. What the hook writes is what the store reads, through a symlinked directory.
mkdir "$WORK/real-data"
ln -s "$WORK/real-data" "$WORK/data"
DATA=$WORK/data
printf '%s\n' \
  ': plain' \
  ': semi; : colon && : amp | cat' \
  ': back\slash \\ \n \t "double" '"'single'"' {"json":[1,2]}' \
  ': unicode é ü 日本語 😀 …' \
  $': invalid \xff byte' \
  ': forget-me-not-this' \
  ': forget-me' \
  ": long $(printf 'x%.0s' $(seq 1 600))" \
  ': last' >"$WORK/expect"
run_shell "$DATA" <"$WORK/expect"
# Rex's JSON decoder reads an invalid byte as U+FFFD; the row stays readable.
LC_ALL=C sed $'s/\xff/\xef\xbf\xbd/' "$WORK/expect" >"$WORK/expect.read"
FILE=$DATA/commands/$DAY.jsonl
[[ -f $FILE ]] || FILE=$(ls "$DATA"/commands/*.jsonl | tail -n 1) # midnight
out=$(store "data=$DATA" mode=roundtrip "expect=$WORK/expect.read")
check "hook to store: 9 commands read back byte for byte" '[[ $out == *"roundtrip want=9 got=9 skipped=0 wrong="* && $out != *"wrong="?* ]]' "$out"

# 2. Forget one row: the others stay byte for byte, modes stay private.
cp "$FILE" "$WORK/before"
grep -vF '"cmd":": forget-me",' "$WORK/before" >"$WORK/want"
out=$(store "data=$DATA" mode=forget 'cmd=: forget-me')
check "forget: one hook-written row dropped" '[[ $out == *"forgot commands=1 files=1"* && $(wc -l <"$WORK/want") -eq 8 ]]' "$out"
check "forget: every other hook-written line is kept byte for byte" 'cmp -s "$WORK/want" "$FILE"' "$(wc -l <"$FILE") lines"
check "forget: the rewritten file is mode 600" '[[ $(file_mode "$FILE") == 600 ]]' "$(file_mode "$FILE")"
check "forget: the directories stay mode 700" '[[ $(file_mode "$WORK/real-data") == 700 && $(file_mode "$WORK/real-data/commands") == 700 ]]'
check "forget: the data directory is still a symlink" '[[ -L $DATA && ! -L $FILE ]]'
check "forget: no temporary file is left" '[[ -z $(ls "$DATA/commands" | grep -v "^[0-9-]*\.jsonl$") ]]' "$(ls "$DATA/commands")"
printf ': after-forget\n' | run_shell "$DATA"
check "forget: a shell appends to the rewritten file" 'grep -qF "\"cmd\":\": after-forget\"" "$FILE" && [[ $(valid "$FILE") == "9 0 0" ]]' "$(valid "$FILE")"

# 3. Shells append through the hook while forget rewrites a day file over 1 MB.
# A row that lands between the last read and the rename is lost (LIMITATIONS):
# the count of lost rows is printed, not asserted. Nothing may be torn, doubled
# or resurrected.
DATA=$WORK/race
mkdir -p "$DATA/commands"
chmod 700 "$DATA" "$DATA/commands"
FILE=$DATA/commands/$DAY.jsonl
SHELLS=3 EACH=120 VICTIMS=20 ROWS=4000
seed "$FILE" "$ROWS" "$VICTIMS"
check "race: the seeded day file is over 1 MB" '[[ $(wc -c <"$FILE") -gt 1048576 ]]' "$(wc -c <"$FILE")"
for s in $(seq 1 "$SHELLS"); do
  for i in $(seq 1 "$EACH"); do printf ': tag-%s-%s\n' "$s" "$i"; done | run_shell "$DATA" &
  pids+=($!)
done
out=$(store "data=$DATA" mode=forget_loop "n=$VICTIMS")
wait "${pids[@]}"
pids=()
[[ -f $FILE ]] || bad "race: the day changed during the test; run it again"
tags=$(cat "$DATA"/commands/*.jsonl | grep -c '"cmd":": tag-')
check "race: every forget of a 1 MB day file succeeded" '[[ $out == *"forgot commands=$VICTIMS errors=0"* ]]' "$out"
check "race: no forgotten row came back" '[[ $(cat "$DATA"/commands/*.jsonl | grep -c "\"id\":\"victim\.") == 0 ]]'
check "race: no other seeded row was lost" '[[ $(grep -c "\"id\":\"pad\." "$FILE") == $((ROWS - VICTIMS)) ]]' "$(grep -c '"id":"pad\.' "$FILE")"
check "race: no line is torn and no id is doubled" '[[ $(valid "$FILE") == *" 0 0" ]]' "$(valid "$FILE")"
check "race: the shells' rows are there" '[[ $tags -gt 0 && $tags -le $((SHELLS * EACH)) ]]' "$tags"
echo "note  race: $((SHELLS * EACH - tags)) of $((SHELLS * EACH)) rows appended during $VICTIMS rewrites were lost (documented window)"
check "race: the file is still mode 600" '[[ $(file_mode "$FILE") == 600 ]]' "$(file_mode "$FILE")"

# A poller (the recorder's reader) starts on that file and sees a new row.
printf '%s\n' '{"v":1,"kind":"command","id":"polled.1","ts":9999999999999,"dur_ms":1,"exit":0,"cmd":"echo polled","cwd":"/","block":"b"}' >"$WORK/more"
out=$(store "data=$DATA" mode=poll "file=$FILE" "more=$WORK/more")
check "poller: starts on a day file over 1 MB and returns only the new row" '[[ $out == *"polled polled.1"* ]]' "$out"

# 4. A rewrite killed half-way leaves the day file whole; what it leaves
# behind goes with "forget all".
DATA=$WORK/kill
mkdir -p "$DATA/commands"
chmod 700 "$DATA" "$DATA/commands"
FILE=$DATA/commands/$DAY.jsonl
seed "$FILE" 40000 1
before=$(sha "$FILE")
rex "do" "$WORK/store.lua" "data=$DATA" mode=forget_loop n=1 >"$WORK/kill.out" 2>&1 &
victim=$!
pids+=("$victim")
killed=
for _ in $(seq 1 6000); do
  if [[ -e $FILE.tmp ]]; then kill -9 "$victim" 2>/dev/null && killed=1; break; fi
  kill -0 "$victim" 2>/dev/null || break
  sleep 0.005
done
wait "$victim" 2>/dev/null
pids=()
if [[ -n $killed && $(sha "$FILE") == "$before" ]]; then
  ok "kill: a rewrite killed half-way leaves the day file as it was"
  if [[ -e $FILE.tmp ]]; then
    out=$(store "data=$DATA" mode=forget_all)
    check "kill: forget all removes the day file and the leftover" '[[ -z $(ls -A "$DATA/commands") ]]' "$out $(ls -A "$DATA/commands")"
  else
    echo "note  kill: the rewrite was killed and left no temporary file"
  fi
elif [[ $(grep -c '"id":"victim\.' "$FILE") == 0 && $(valid "$FILE") == "39999 0 0" ]]; then
  echo "note  kill: the rewrite finished before it could be killed; the file is whole (not counted)"
else
  bad "kill: the day file is neither as it was nor rewritten whole" "$(valid "$FILE") $(cat "$WORK/kill.out")"
fi

# 5. The recorder applies retention every day it runs. The Lua test moves the
# clock itself; each of its checks counts here.
prior=$FAILS
out=$(rex "do" "$ROOT/tests/recorder_prune.lua" "dir=$WORK/prune" 2>&1)
status=$?
while IFS= read -r line; do
  case $line in
    "ok    "*) ok "${line#ok    }" ;;
    "FAIL  "*) bad "${line#FAIL  }" ;;
  esac
done <<<"$out"
# A script that raised half-way has no FAIL line of its own.
if [[ $FAILS -eq $prior && ( $status -ne 0 || $out != *"ALL PASSED"* ) ]]; then
  bad "recorder: tests/recorder_prune.lua did not finish" "exit $status: $out"
fi

if [[ $FAILS -eq 0 ]]; then
  echo "STORE_E2E_OK"
else
  echo "$FAILS FAILED"
  exit 1
fi
