#!/usr/bin/env bash
# Isolated real-Rex E2E test for rex-ledger under minimal launchd PATH=/usr/bin:/bin.
# Verifies all 8 registered actions on both an empty/missing data dir and seeded records.
set -euo pipefail

if [[ ${1:-} != --fixture ]]; then
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  exec env REX_SERVER_MINIMAL_PATH=1 python3 -I "$here/isolated-rex.py" bash "$here/minimal-path-e2e.sh" --fixture "$@"
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Missing isolated Rex fixture" >&2
  exit 2
fi
shift

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
SCRATCH="$HOME/.cache/rex-ledger/minpath"
mkdir -p "$SCRATCH"

rx() ( exec env -u REX_BLOCK -u REX_SESSION rex "$@" )

pass=0
fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; [[ -z ${2:-} ]] || printf '     %s\n' "$2"; }

SID=""
cleanup() {
  [[ -n $SID ]] && rx session kill "$SID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Install plugin into the isolated Rex server config with a deterministic pick stub.
CONFIG="$XDG_CONFIG_HOME/rex"
mkdir -p "$CONFIG/plugins"
ln -sfn "$ROOT" "$CONFIG/plugins/rex-ledger"
cat > "$CONFIG/init.lua" <<'LUA'
rex.ui.pick = function(spec)
  if spec.items and spec.items[1] then return spec.items[1].id end
  return nil, "cancelled"
end
dofile(os.getenv("XDG_CONFIG_HOME") .. "/rex/plugins/rex-ledger/init.lua").setup{}
LUA

if out=$(rx config check 2>&1) && echo "$out" | grep -qx 'actions: 8'; then
  ok "rex config check registers 8 actions"
else
  bad "rex config check" "$out"
fi
rx config reload >/dev/null

SID=$(rx new "rex-ledger-minpath" --json --shell none -c "$SCRATCH" -- /bin/sleep 120 | jq -er '.session_id')
SLEEP_BID=$(rx block ls -s "$SID" -q --short=false | head -n 1)
SH_BID=$(rx run -s "$SID" --json --shell none -c "$SCRATCH" -- /bin/sh -i | jq -er '.block_ids[0]')

# 1. Empty / missing data dir: all non-ID actions must succeed cleanly without crashing.
DATA="$XDG_DATA_HOME/rex-ledger"
rm -rf "$DATA"

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_list 2>&1) && echo "$out" | jq -e '.count == 0' >/dev/null 2>&1; then
  ok "ledger_list succeeds on missing data dir"
else
  bad "ledger_list (empty)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_search 2>&1) && echo "$out" | jq -e '.message == "no matching ledger entries"' >/dev/null 2>&1; then
  ok "ledger_search succeeds on missing data dir"
else
  bad "ledger_search (empty)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_prune 2>&1) && echo "$out" | jq -e '.pruned.commands == 0' >/dev/null 2>&1; then
  ok "ledger_prune succeeds on missing data dir"
else
  bad "ledger_prune (empty)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_forget all=true confirm=true 2>&1) && echo "$out" | jq -e '.message == "nothing matches"' >/dev/null 2>&1; then
  ok "ledger_forget succeeds on missing data dir"
else
  bad "ledger_forget (empty)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_doctor quiet=true 2>&1) &&
   echo "$out" | jq -e '(.ok | not) and (.checks[] | select(.id == "data_dir") | .status == "fail" and (.fix | contains("/hooks/ledger.sh")))' >/dev/null 2>&1 &&
   [[ ! -e $DATA ]]; then
  ok "ledger_doctor reports a missing data dir, gives the hook line and creates nothing"
else
  bad "ledger_doctor (empty)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_rerun id=missing-1 2>&1); then
  bad "ledger_rerun missing id should fail" "$out"
elif echo "$out" | grep -qi "no ledger entry"; then
  ok "ledger_rerun missing id errors clearly"
else
  bad "ledger_rerun missing id error" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_output id=missing-1 2>&1); then
  bad "ledger_output missing id should fail" "$out"
elif echo "$out" | grep -qi "no ledger entry"; then
  ok "ledger_output missing id errors clearly"
else
  bad "ledger_output missing id error" "$out"
fi

# 2. Seed commands (including corrupted JSONL, quotes, tabs, newlines) in a non-git dir and exercise all 8 actions under PATH=/usr/bin:/bin.
DAY=$(date +%Y-%m-%d)
NOW_MS=$(( $(date +%s) * 1000 ))
mkdir -p "$DATA/commands" "$DATA/snippets"
jq -nc --arg id "minpath-1" --argjson ts "$NOW_MS" --arg cwd "$SCRATCH" --arg sid "$SID" --arg bid "$SH_BID" \
  '{kind:"command",id:$id,ts:$ts,cmd:"echo hello-minpath",cwd:$cwd,exit:0,dur_ms:10,host:"localhost",actor:"human",session:$sid,block:$bid}' \
  > "$DATA/commands/$DAY.jsonl"
printf '{"kind":"command","id":"corrupt-1","ts":%s,"cmd":\n' "$NOW_MS" >> "$DATA/commands/$DAY.jsonl"
jq -nc --arg id "minpath-tab" --argjson ts "$((NOW_MS - 1000))" --arg cwd "$SCRATCH" --arg sid "$SID" --arg bid "$SH_BID" \
  '{kind:"command",id:$id,ts:$ts,cmd:"printf \"a\\tb\"\n",cwd:$cwd,exit:0,dur_ms:5,host:"localhost",actor:"human",session:$sid,block:$bid}' \
  >> "$DATA/commands/$DAY.jsonl"
jq -nc --arg id "minpath-quotes" --argjson ts "$((NOW_MS - 2000))" --arg cwd "$SCRATCH" --arg sid "$SID" --arg bid "$SH_BID" \
  '{kind:"command",id:$id,ts:$ts,cmd:"echo '\''QUOTED_RUN_OK'\''",cwd:$cwd,exit:0,dur_ms:5,host:"localhost",actor:"human",session:$sid,block:$bid}' \
  >> "$DATA/commands/$DAY.jsonl"
jq -nc --arg id "minpath-1" \
  '{kind:"snippet",cmd_id:$id,text:"hello-minpath",mode:"tail",anchored:true,truncated:false,late:false,redacted:false}' \
  > "$DATA/snippets/$DAY.jsonl"

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_list 2>&1) && echo "$out" | jq -e '.count == 3 and .skipped == 1 and .entries[0].id == "minpath-1"' >/dev/null 2>&1; then
  ok "ledger_list returns seeded entries and counts corrupted JSONL line under PATH=/usr/bin:/bin"
else
  bad "ledger_list (seeded+corrupt)" "$out"
fi

# Without quiet=true the result also goes through rex.ui.pick (the stub above answers).
if out=$(rx do -s "$SID" -b "$SH_BID" ledger_doctor 2>&1) &&
   echo "$out" | jq -e --arg f "commands/$DAY.jsonl (first: line 2)" '
     (.checks | map({key: .id, value: .}) | from_entries) as $c
     | $c.hook.status == "ok" and $c.recorder.status == "ok" and (.not_shown == null)
       and $c.integrity.status == "warn" and ($c.integrity.summary | contains($f))' >/dev/null 2>&1; then
  ok "ledger_doctor locates the corrupted JSONL line under PATH=/usr/bin:/bin"
else
  bad "ledger_doctor (seeded+corrupt)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_search 2>&1) && echo "$out" | jq -e '.id == "minpath-1" and .entered == false and .bytes_written > 0' >/dev/null 2>&1; then
  ok "ledger_search picks and types command under PATH=/usr/bin:/bin"
else
  bad "ledger_search (seeded)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_rerun id=minpath-1 2>&1) && echo "$out" | jq -e '.id == "minpath-1" and .entered == false and .bytes_written > 0' >/dev/null 2>&1 &&
   rx block capture -s "$SID" -b "$SH_BID" --unwrap --trim 2>/dev/null | grep -qF "echo hello-minpath"; then
  ok "ledger_rerun types command into idle shell pane (verified via block capture)"
else
  bad "ledger_rerun (seeded)" "$out"
fi

# 2b. at_prompt guard: refuse running foreground command (sleep) unless force=true, and still refuse enter=true
if out=$(rx do -s "$SID" -b "$SLEEP_BID" ledger_rerun id=minpath-1 2>&1); then
  bad "ledger_rerun should refuse non-shell foreground pane" "$out"
elif echo "$out" | grep -qi "not waiting at a shell prompt"; then
  ok "at_prompt refuses pane running sleep"
else
  bad "at_prompt refusal message" "$out"
fi

if out=$(rx do -s "$SID" -b "$SLEEP_BID" ledger_rerun id=minpath-1 force=true enter=true confirm=true 2>&1) &&
   echo "$out" | jq -e '.entered == false and (.enter_refused | contains("not at a shell prompt"))' >/dev/null 2>&1; then
  ok "ledger_rerun force=true enter=true still refuses Enter on non-shell pane"
else
  bad "ledger_rerun force=true enter=true" "$out"
fi

# 2c. Commands with tabs/newlines refuse Enter; commands with quotes execute with enter=true confirm=true
if out=$(rx do -s "$SID" -b "$SH_BID" ledger_rerun id=minpath-tab enter=true confirm=true 2>&1) &&
   echo "$out" | jq -e '.entered == false and (.enter_refused | contains("control character"))' >/dev/null 2>&1; then
  ok "ledger_rerun refuses Enter for command containing tab/newline control characters"
else
  bad "ledger_rerun tab/newline enter_refusal" "$out"
fi

# Clear prompt line on SH_BID with Ctrl-C before executing minpath-quotes
rx send-key -s "$SID" -b "$SH_BID" ctrl+c >/dev/null 2>&1 || true
sleep 0.3
if out=$(rx do -s "$SID" -b "$SH_BID" ledger_rerun id=minpath-quotes enter=true confirm=true 2>&1) &&
   echo "$out" | jq -e '.entered == true' >/dev/null 2>&1; then
  sleep 0.5
  if rx block capture -s "$SID" -b "$SH_BID" --unwrap --trim 2>/dev/null | grep -qF "QUOTED_RUN_OK"; then
    ok "ledger_rerun enter=true confirm=true executed quoted command in shell pane"
  else
    bad "ledger_rerun quoted execution capture" "$(rx block capture -s "$SID" -b "$SH_BID" --unwrap --trim 2>&1)"
  fi
else
  bad "ledger_rerun quoted enter=true" "$out"
fi

if out=$(rx do -s "$SID" -b "$SLEEP_BID" ledger_jump id=minpath-1 2>&1) && echo "$out" | jq -e --arg b "$SH_BID" '.block_id == $b' >/dev/null 2>&1; then
  ok "ledger_jump focuses original block under PATH=/usr/bin:/bin"
else
  bad "ledger_jump (seeded)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_output id=minpath-1 2>&1) && echo "$out" | jq -e '.id == "minpath-1" and .text == "hello-minpath"' >/dev/null 2>&1; then
  ok "ledger_output returns snippet under PATH=/usr/bin:/bin"
else
  bad "ledger_output (seeded)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_output id=minpath-1 view=true 2>&1) &&
   win_id=$(echo "$out" | jq -er '.window_id') &&
   [[ -n "$win_id" ]]; then
  sleep 0.5
  view_blk=$(rx block ls -s "$SID" -w "$win_id" -q --short=false | head -n 1)
  if [[ -n "$view_blk" ]] && rx block capture -s "$SID" -b "$view_blk" --unwrap --trim 2>/dev/null | grep -qF "hello-minpath"; then
    ok "ledger_output view=true opens pager window displaying snippet under PATH=/usr/bin:/bin"
  else
    bad "ledger_output view=true pane capture" "$(rx block capture -s "$SID" -b "${view_blk:-}" --trim 2>&1)"
  fi
else
  bad "ledger_output view=true" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_forget id=minpath-1 confirm=true 2>&1) && echo "$out" | jq -e '.forgotten.commands == 1 and .forgotten.snippets == 1' >/dev/null 2>&1 &&
   grep -qF '"id":"corrupt-1"' "$DATA/commands/$DAY.jsonl"; then
  ok "ledger_forget deletes seeded entry while preserving corrupted JSONL line"
else
  bad "ledger_forget (seeded)" "$out"
fi

if out=$(rx do -s "$SID" -b "$SH_BID" ledger_prune 2>&1) && echo "$out" | jq -e '.pruned.commands == 0' >/dev/null 2>&1; then
  ok "ledger_prune succeeds after forget under PATH=/usr/bin:/bin"
else
  bad "ledger_prune (post)" "$out"
fi

rx session kill "$SID" >/dev/null 2>&1 && SID=""
echo
echo "$pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
