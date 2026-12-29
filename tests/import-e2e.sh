#!/usr/bin/env bash
# E2E for the Atuin import (import.lua), in Rex's own Lua.
#
#   bash tests/import-e2e.sh
#
# First tests/import.lua (canned sqlite3 output), then the script itself on a
# real SQLite database with Atuin's schema. The second part needs a sqlite3 that
# knows -json (3.33 or newer) and jq, and is skipped without them.
#
# Runs on its own disposable server (tests/isolated-rex.py), never the live one,
# and never reads the real Atuin history. Skips when there is no Rex.
set -u

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
if [[ ${1:-} != --fixture ]]; then
  for tool in rex python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "SKIP tests/import-e2e.sh: no $tool on PATH (the import is only tested in Rex's own Lua)"
      exit 0
    fi
  done
  exec python3 -I "$ROOT/tests/isolated-rex.py" bash "$ROOT/tests/import-e2e.sh" --fixture
fi
if [[ ${REX_TEST_SOCKET:-} != "$HOME/rex.sock" || ! -S "$HOME/rex.sock" ||
      $(command -v rex) != "$HOME/bin/rex" ]]; then
  echo "Refusing to run without the disposable Rex fixture" >&2
  exit 2
fi
# Nothing of the caller's shell may steer the import.
unset REX_BLOCK REX_SESSION ATUIN_DB_PATH "${!REX_LEDGER_@}"

WORK=$(mktemp -d "$TMPDIR/import-e2e.XXXXXX") || exit 2
trap 'rm -rf "$WORK"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

FAILS=0
ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1${2:+: $2}"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3-}"; fi; }
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
finish() {
  if [[ $FAILS -eq 0 ]]; then
    echo "IMPORT_E2E_OK"
    exit 0
  fi
  echo "$FAILS FAILED"
  exit 1
}

# 1. The canned cases.
mkdir "$WORK/unit"
if rex "do" "$ROOT/tests/import.lua" "dir=$WORK/unit" >"$WORK/unit.log" 2>&1 && grep -q '^ALL PASSED$' "$WORK/unit.log"; then
  ok "tests/import.lua ($(grep -c '^ok' "$WORK/unit.log") checks)"
else
  bad "tests/import.lua" "$(grep -v '^ok' "$WORK/unit.log")"
fi

# 2. The script on a real database.
if ! command -v jq >/dev/null 2>&1 || [[ $(sqlite3 -init /dev/null -json :memory: 'SELECT 1 AS n' 2>/dev/null) != '[{"n":1}]' ]]; then
  echo "SKIP the real database: needs jq and a sqlite3 that knows -json"
  finish
fi

# The default place: $XDG_DATA_HOME/atuin/history.db.
DB=$XDG_DATA_HOME/atuin/history.db
mkdir -p "${DB%/*}"
START=$(($(date +%s) - 3 * 86400)) # three days ago
TOKEN="ghp_$(printf 'a1%.0s' {1..18})"
# ns SECONDS: nanoseconds, with digits a double cannot hold.
ns() { echo "$((START + $1))123456789"; }
sqlite3 -init /dev/null "$DB" >/dev/null <<SQL
PRAGMA journal_mode = wal;
CREATE TABLE history (
  id TEXT PRIMARY KEY, timestamp INTEGER NOT NULL, duration INTEGER NOT NULL, exit INTEGER NOT NULL,
  command TEXT NOT NULL, cwd TEXT NOT NULL, session TEXT NOT NULL, hostname TEXT NOT NULL, deleted_at INTEGER,
  author TEXT, intent TEXT, shell TEXT, author_kind INTEGER, UNIQUE(timestamp, cwd, command));
INSERT INTO history (id, timestamp, duration, exit, command, cwd, session, hostname, deleted_at, shell, author_kind) VALUES
  ('id1', $(ns 0), 1500999999, 0, 'make test', '/srv/app', 's', 'box:alice', NULL, 'bash', 1),
  ('id2', $(ns 10), 2000000, 127, 'say "hi" \\ it''s 日本語' || char(10) || 'second line', '/srv/my dir', 's', 'box:alice', NULL, 'zsh', 2),
  ('id3', $(ns 20), 2000000, 0, 'export GITHUB_TOKEN=$TOKEN', '/srv/app', 's', 'box:alice', NULL, 'bash', 1),
  ('id4', $(ns 30), 2000000, 0, 'deleted-one', '/srv/app', 's', 'box:alice', $(ns 40), 'bash', 1),
  ('id5', $(ns 50), -1, -1, 'still-running', '/srv/app', 's', 'box:alice', NULL, 'bash', 1);
SQL
check "fixture: the database holds five rows" '[[ $(sqlite3 -init /dev/null "$DB" "SELECT count(*) FROM history" 2>/dev/null) == 5 ]]'
dump() { sqlite3 -init /dev/null "$DB" .dump 2>/dev/null; }
dump >"$WORK/before.sql"

DATA=$WORK/data
import() { rex "do" "$ROOT/import.lua" "dir=$DATA" "$@" 2>"$WORK/err"; }

out=$(import dry=true)
check "dry run: counts three rows" 'jq -e ".dry and .read == 5 and .imported == 3" <<<"$out" >/dev/null' "$out $(cat "$WORK/err")"
check "dry run: creates nothing" '[[ ! -e $DATA ]]'

out=$(import batch=2)
check "import: three of five rows" 'jq -e ".imported == 3 and .skipped.deleted == 1 and .skipped.unfinished == 1" <<<"$out" >/dev/null' "$out $(cat "$WORK/err")"
check "import: reports the database it found" '[[ $(jq -r .db <<<"$out") == "$DB" ]]' "$out"
cat "$DATA"/commands/*.jsonl >"$WORK/rows" 2>/dev/null
# row ID FILTER [jq args]: the jq filter holds for the record with this id.
row() { jq -se --arg id "$1" "${@:3}" "map(select(.id == \$id)) | length == 1 and (.[0] | $2)" "$WORK/rows" >/dev/null; }
check "row: milliseconds are exact" 'row atuin.id1 ".ts == \$ts and .dur_ms == 1500" --argjson ts "$((START * 1000 + 123))"' "$(cat "$WORK/rows")"
check "row: the other fields" 'row atuin.id1 ".v == 1 and .kind == \"command\" and .exit == 0 and .cwd == \"/srv/app\" and .host == \"box\" and .user == \"alice\" and .shell == \"bash\" and .actor == \"human\" and .actor_src == \"import:atuin\" and .trunc == false and .block == null and .session == null"' "$(cat "$WORK/rows")"
want=$'say "hi" \\ it\'s 日本語\nsecond line'
check "row: quotes, a backslash, UTF-8 and a newline survive" 'row atuin.id2 ".cmd == \$cmd and .exit == 127 and .actor == \"agent\"" --arg cmd "$want"' "$(cat "$WORK/rows")"
check "row: the token is redacted" 'row atuin.id3 ".cmd | contains(\"[REDACTED]\")" && ! grep -rqF "$TOKEN" "$DATA"'
check "modes: directories 700, files 600" '[[ $(file_mode "$DATA") == 700 && $(file_mode "$DATA/commands") == 700 && $(for f in "$DATA"/commands/*.jsonl; do file_mode "$f"; done | sort -u) == 600 ]]'

cat >"$WORK/search.lua" <<LUA
package.path = "$ROOT/lua/?.lua;$ROOT/lua/?/init.lua;" .. package.path
local recs, skipped = require("rex_ledger.store").search(require("rex_ledger.config").merge({ dir = rex.args.data }), { query = rex.args.query })
local ids = {}
for _, r in ipairs(recs) do ids[#ids + 1] = r.id end
print(table.concat(ids, ",") .. " skipped=" .. skipped)
LUA
got=$(rex "do" "$WORK/search.lua" "data=$DATA" 2>&1)
check "search: newest first" '[[ $got == "atuin.id3,atuin.id2,atuin.id1 skipped=0" ]]' "$got"
got=$(rex "do" "$WORK/search.lua" "data=$DATA" query=make 2>&1)
check "search: by text" '[[ $got == "atuin.id1 skipped=0" ]]' "$got"

out=$(import)
cat "$DATA"/commands/*.jsonl >"$WORK/rows2" 2>/dev/null
check "again: nothing is added" 'jq -e ".imported == 0 and .skipped.already_imported == 3" <<<"$out" >/dev/null && cmp -s "$WORK/rows" "$WORK/rows2"' "$out"
dump >"$WORK/after.sql"
check "Atuin's rows are as they were" 'cmp -s "$WORK/before.sql" "$WORK/after.sql"'

# The message is looked for in both streams: where `rex do` prints an error is
# not part of what is tested here.
out=$(import "db=$WORK/none.db")
code=$?
said="$out $(cat "$WORK/err")"
check "a database that is not there is an error" '[[ $code -ne 0 && $said == *"cannot open the Atuin database"* ]]' "$code $said"
out=$(import sinse_days=3)
code=$?
said="$out $(cat "$WORK/err")"
check "a misspelt option is an error" '[[ $code -ne 0 && $said == *"unknown option sinse_days"* ]]' "$code $said"
check "...and neither run wrote anything" 'cat "$DATA"/commands/*.jsonl | cmp -s - "$WORK/rows"'

finish
