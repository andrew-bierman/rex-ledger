#!/usr/bin/env bash
# Hook tests that need no Rex server: they run the shell hook in real
# interactive bash processes (commands piped to `bash -i`) against scratch data
# directories under ~/.cache/rex-ledger, then check the files. Run directly or
# from smoke.sh.
#
# Covers: records and quoting, secret redaction, lines hidden from history
# (ignorespace, ignoredups, first command hidden), opt-out lists, byte caps,
# file modes, string and array PROMPT_COMMAND, upstream bash-preexec (when a
# copy is found), a simulated old bash, and 8 shells appending concurrently.
# Also: record fields (exit, duration, cwd, ids), shell options the user may
# have set (set -u, set -e, posix, functrace, failglob, aliases, a missing
# LC_ALL locale), lines kept out of history by HISTIGNORE or set +o history,
# ignored directories behind symlinks, and stores that are relative,
# symlinked, unwritable or full.
#
# NOT covered: zsh (not installed), real bash 3/4 (simulated with
# REX_LEDGER_FAKE_BASH_MAJOR).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# Prevent user-installed mise shims from failing on untrusted mise.toml when HOME is isolated.
export MISE_TRUSTED_CONFIG_PATHS="$ROOT${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
BASE=$HOME/.cache/rex-ledger/hooktest-$$
mkdir -p "$BASE" || exit 2
export TMPDIR=$HOME/.cache/rex-ledger/tmp
mkdir -p "$TMPDIR"
trap 'rm -rf "$BASE"' EXIT
FAILS=0
ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1${2:+: $2}"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3-}"; fi; }
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# validate_dir DIR: prints "<lines> <invalid> <longest_bytes> <invalid_utf8>".
validate_dir() {
  python3 -I - "$1" <<'PY'
import glob, json, sys
n = bad = longest = utf = 0
for f in glob.glob(sys.argv[1] + "/commands/*.jsonl"):
    data = open(f, "rb").read()
    for raw in data.split(b"\n"):
        if not raw:
            continue
        n += 1
        longest = max(longest, len(raw) + 1)
        try:
            json.loads(raw.decode("utf-8"))
        except UnicodeDecodeError:
            utf += 1
            bad += 1
        except Exception:
            bad += 1
print(n, bad, longest, utf)
PY
}

# cmds_of DIR: the recorded "cmd" values, one per line, in file order.
cmds_of() {
  python3 -I - "$1" <<'PY'
import glob, json, sys
for f in sorted(glob.glob(sys.argv[1] + "/commands/*.jsonl")):
    for raw in open(f, "rb").read().split(b"\n"):
        if raw:
            print(json.loads(raw)["cmd"].replace("\n", "\\n"))
PY
}

# run_shell NAME RC_EXTRA < commands: runs an interactive bash with the hook
# sourced after RC_EXTRA; data goes to $BASE/NAME. Prints nothing.
run_shell() {
  local name=$1 extra=${2-} d=$BASE/$1
  mkdir -p "$d"
  {
    printf 'export REX_LEDGER_DIR=%q\nHISTFILE=%q\n' "$d/data" "$d/hist"
    cat <<RC
unset PROMPT_COMMAND CLAUDECODE AI_AGENT REX_LEDGER_ACTOR REX_BLOCK REX_SESSION
PS1='\$ '
$extra
RC
    printf 'source %q\n' "$ROOT/hooks/ledger.sh"
  } >"$d/rc.bash"
  [ -e "$d/hist" ] || printf 'echo old1\necho old2\n' >"$d/hist"
  bash --rcfile "$d/rc.bash" -i >"$d/out" 2>&1
}

echo "== basics, redaction, privacy"
printf '%s\n' 'echo hi "q" \\ back' 'false' 'export SECRET_TOKEN=sk-live-abc123' \
  'mysql -u root -pHunter2pass db' 'curl -H "Authorization: Bearer ghp_abcdefghijklmnopqrstuvwxyz0123" x' \
  'echo AKIAABCDEFGHIJKLMNOP' 'git clone https://u:pw123@example.com/r.git' 'mkdir -pv a' \
  'run --password hunter2 now' 'echo npm_abcdefghijklmnopqrstuvwxyz0123456789' 'echo docker login -u me -p dockerpw123 reg.example.com' 'echo docker run -p 8080:80 nginx' \
  'echo sk_live''_abcdefghijklmnopqrstuvwx hf_abcdefghijklmnopqrstuvwxyzABCD AIzaSyA1234567890abcdefghijklmnop' 'exit' | run_shell basic ''
C=$(cmds_of "$BASE/basic/data")
check "quotes and backslashes survive" '[[ $C == *"echo hi \"q\" \\\\ back"* ]]'
check "SECRET_TOKEN value redacted" '[[ $C == *"export SECRET_TOKEN=[REDACTED]"* && $C != *abc123* ]]' "$C"
check "mysql -p password redacted" '[[ $C == *"-p[REDACTED] db"* && $C != *Hunter2pass* ]]'
check "bearer and ghp token redacted" '[[ $C != *ghp_abcdefghijklmnop* ]]'
check "AKIA key redacted" '[[ $C != *AKIAABCDEFGHIJKLMNOP* ]]'
check "url password redacted" '[[ $C != *pw123* ]]'
check "docker login -p password redacted, docker run -p kept" '[[ $C != *dockerpw123* && $C == *"echo docker login -u me -p [REDACTED] reg.example.com"* && $C == *"echo docker run -p 8080:80 nginx"* ]]' "$C"
check "npm, stripe, hugging face and google api key prefixes redacted" \
  '[[ $C != *npm_abcdefgh* && $C != *sk_live_abcdefgh* && $C != *hf_abcdefgh* && $C != *AIzaSyA12345* ]]' "$C"
check "--password value redacted" '[[ $C != *hunter2* ]]'
check "mkdir -pv is not mistaken for a password" '[[ $C == *"mkdir -pv a"* ]]'
check "data dir is mode 700" '[ "$(file_mode "$BASE/basic/data")" = 700 ]'
check "day file is mode 600" '[ "$(file_mode "$BASE"/basic/data/commands/*.jsonl)" = 600 ]'
read -r n bad _ <<<"$(validate_dir "$BASE/basic/data")"
check "all lines parse" '[ "$bad" = 0 ]'

printf '%s\n' 'false' 'sleep 0.5' 'true | false' 'bash -c "exit 42"' 'cd /' 'echo in-root' 'exit' |
  run_shell fields 'export REX_SESSION=session:fx REX_BLOCK=block:fx REX_LEDGER_OSC7=0'
check "bash: exit code, duration, cwd, ids, session and actor are recorded" 'python3 -I - "$BASE/fields/data" "$PWD" <<'\''PY'\''
import glob, json, sys, time
recs = [json.loads(raw) for f in glob.glob(sys.argv[1] + "/commands/*.jsonl") for raw in open(f, "rb").read().splitlines() if raw]
by_cmd = {r["cmd"]: r for r in recs}
assert [r["cmd"] for r in recs] == ["false", "sleep 0.5", "true | false", "bash -c \"exit 42\"", "cd /", "echo in-root"], recs
assert all(r["v"] == 1 and r["kind"] == "command" and r["shell"] == "bash" and r["trunc"] is False for r in recs), recs
assert by_cmd["false"]["exit"] == 1 and by_cmd["true | false"]["exit"] == 1 and by_cmd["bash -c \"exit 42\""]["exit"] == 42, recs
assert by_cmd["sleep 0.5"]["exit"] == 0 and 450 <= by_cmd["sleep 0.5"]["dur_ms"] < 5000, by_cmd["sleep 0.5"]
assert by_cmd["false"]["cwd"] == sys.argv[2] and by_cmd["cd /"]["cwd"] == "/" and by_cmd["echo in-root"]["cwd"] == "/", recs
now = time.time() * 1000
assert all(now - 600000 < r["ts"] <= now for r in recs) and [r["ts"] for r in recs] == sorted(r["ts"] for r in recs), recs
assert all(r["id"] == "%s.%d.%d" % (r["host"], r["pid"], r["ts"]) for r in recs) and len({r["id"] for r in recs}) == len(recs), recs
assert len({r["pid"] for r in recs}) == 1, recs
assert all(r["session"] == "session:fx" and r["block"] == "block:fx" and r["actor"] == "human" and r["actor_src"] == "default" for r in recs), recs
PY'
printf 'echo "line1\nline2"\ncat <<EOF\nhere doc\nEOF\necho \xc3\xa9\xe6\x97\xa5 \xc2\x85end\nexit\n' | run_shell multi ''
C=$(cmds_of "$BASE/multi/data")
check "multi-line commands and here-documents keep their newlines" \
  '[[ $C == *"echo \"line1\\nline2\""* && $C == *"cat <<EOF\\nhere doc\\nEOF"* ]]' "$C"
printf '%s\n' 'cat <<EOF' '-----BEGIN RSA PRIVATE KEY-----' 'LEAKLEAKLEAKLEAK' \
  '-----END RSA PRIVATE KEY-----' 'EOF' 'exit' | run_shell keyblock ''
K=$(cmds_of "$BASE/keyblock/data")
check "private key blocks in multi-line commands are redacted" \
  '[[ $K == *"cat <<EOF\\n[REDACTED]\\nEOF"* && $K != *LEAKLEAK* ]]' "$K"
# In a UTF-8 locale the C1 control character U+0085 becomes a space. In the C
# locale (CI, the Rex fixture) bash sees two bytes that are no control
# characters there, so they stay: still valid UTF-8 and valid JSON.
check "non-ASCII text survives; a C1 control character becomes a space or stays whole" \
  '[[ $C == *"echo '$'\xc3\xa9\xe6\x97\xa5''  end"* || $C == *"echo '$'\xc3\xa9\xe6\x97\xa5 \xc2\x85''end"* ]]' "$C"
# Bytes that are not UTF-8 (a latin-1 file name, an overlong form, a surrogate,
# a cut sequence) used to land in the record as they were: a JSON parser then
# refused the whole line and the command vanished from search.
# Readline 8.2 in a UTF-8 locale drops/corrupts raw non-UTF-8 bytes piped to
# stdin, so feed the interactive shell under LC_ALL=C and also test __rl_utf8
# directly under LC_ALL=C.UTF-8.
printf 'echo \xff\xfe bad\necho \xc0\x80 over\necho \xed\xa0\x80 surr\necho cut \xe6\x97\nls /tmp/caf\xe9\necho \xe2\x82\xac\xf0\x9f\x98\x80 fine\nexit\n' |
  LC_ALL=C run_shell badutf ''
read -r n bad _ utf <<<"$(validate_dir "$BASE/badutf/data")"
check "invalid UTF-8 bytes: every command is still recorded as valid JSON" '[ "$n" = 6 ] && [ "$bad" = 0 ] && [ "$utf" = 0 ]' "n=$n bad=$bad utf=$utf"
C=$(cmds_of "$BASE/badutf/data")
check "invalid UTF-8 bytes become U+FFFD; valid multibyte text is untouched" \
  '[[ $C == *"echo '$'\xef\xbf\xbd\xef\xbf\xbd'' bad"* && $C == *"ls /tmp/caf'$'\xef\xbf\xbd''"* && $C == *"echo '$'\xe2\x82\xac\xf0\x9f\x98\x80'' fine"* ]]' "$C"
U=$(LC_ALL=C.UTF-8 REX_LEDGER_DIR=$BASE/esc-data HISTFILE=/dev/null bash --rcfile <(printf 'source %q\n' "$ROOT/hooks/ledger.sh") -ic \
  '__rl_utf8 "$1"; printf "%s\n" "$REPLY"' _ $'\xff\xfe \xc0\x80 \xed\xa0\x80 \xe6\x97 \xe2\x82\xac\xf0\x9f\x98\x80' 2>/dev/null)
check "__rl_utf8 under LC_ALL=C.UTF-8 replaces invalid sequences and keeps valid UTF-8" \
  '[ "$U" = $'\''\xef\xbf\xbd\xef\xbf\xbd \xef\xbf\xbd\xef\xbf\xbd \xef\xbf\xbd\xef\xbf\xbd\xef\xbf\xbd \xef\xbf\xbd\xef\xbf\xbd \xe2\x82\xac\xf0\x9f\x98\x80'\'' ]' "$U"
C=$(REX_LEDGER_DIR=$BASE/esc-data HISTFILE=/dev/null bash --rcfile <(printf 'source %q\n' "$ROOT/hooks/ledger.sh") -ic \
  '__rl_str "$1"; printf "%s\n" "$REPLY"' _ $'a\tb\rc\nd\001e\177f\033[1m"q"\\' 2>/dev/null)
check "JSON escaping: tab, CR, LF, quote and backslash are escaped; other control bytes become spaces" \
  '[ "$C" = '\''"a\tb\rc\nd e f [1m\"q\"\\"'\'' ]' "$C"

printf '%s\n' 'echo plain' 'exit' | run_shell noredact 'export REX_LEDGER_REDACT=0'
printf '%s\n' 'export MY_TOKEN=visible-value' 'exit' | run_shell noredact2 'export REX_LEDGER_REDACT=0'
check "REX_LEDGER_REDACT=0 keeps the text" '[[ $(cmds_of "$BASE/noredact2/data") == *visible-value* ]]'
printf '%s\n' 'echo ZZ-9999-ZZ' 'exit' | run_shell extra 'export REX_LEDGER_REDACT_EXTRA="(ID=)ZZ-[0-9]+-ZZ
(echo )ZZ-[0-9]+-ZZ"'
check "REX_LEDGER_REDACT_EXTRA pattern applies" '[[ $(cmds_of "$BASE/extra/data") == *"echo [REDACTED]"* ]]' "$(cmds_of "$BASE/extra/data")"

echo "== redaction shapes (each holds LEAK where the secret is)"
cat >"$BASE/shapes" <<'SHAPES'
tool --api-key=LEAK x
curl -H "X-Api-Key: LEAK" http://h
export TOKEN=$'LEAK'
redis-cli -u redis://:LEAK@host
export PASSWORD=ab'LEAK'
export PASSWORD="a\"LEAK"
export PASSWORD=one\ LEAK
curl -u 'user:one LEAK' http://h
curl --user u:LEAK http://h
mysql -p'one LEAK' db
mysql -pLEAK -P3306 db
git clone https://u:p@LEAK@host/r
tool --password 'one LEAK' x
API_KEY="LEAK never closed
curl -H "Authorization: LEAKLEAKLEAK12" h
curl -d "{\"password\": \"one LEAK\"}" h
curl -d '{"password": "one LEAK"}' h
tool --client_secret LEAK
tool --db_password 'one LEAK' x
tool --api_key LEAK
tool --token2 LEAK
sshpass -P assphrase -p LEAK ssh h
curl -u a:LEAK -U b:OTHERLEAK h
curl -u a:LEAK --user "b:other LEAK" h
mysql -pLEAK db -e "x" -pLEAK2
curl -u :LEAK http://h
curl -sSu user:LEAK http://h
curl -fsSLu 'user:one LEAK' http://h
curl --proxy-user u:LEAK http://h
aws_secret_access_key = LEAK/abc
password = "one LEAK"
/usr/bin/mysql -pLEAK db
./mysql -pLEAK db
sudo /usr/bin/mysqldump -pLEAK db
gpg --batch --passphrase LEAK -c f
gpg --passphrase=LEAK -c f
export GPG_PASSPHRASE=LEAK
tool --key-passphrase 'one LEAK' x
echo github_pat_LEAKLEAKLEAKLEAK
echo glpat-LEAKLEAKLEAKLEAK
echo gho_LEAKLEAKLEAKLEAK
echo ghu_LEAKLEAKLEAKLEAK
echo ghs_LEAKLEAKLEAKLEAK
echo ghr_LEAKLEAKLEAKLEAK
echo xoxa-LEAKLEAKLEAKLEAK
echo xoxp-LEAKLEAKLEAKLEAK
echo xoxr-LEAKLEAKLEAKLEAK
echo xoxs-LEAKLEAKLEAKLEAK
echo rk_live_LEAKLEAKLEAKLEAK
echo eyJLEAKLEAKLEAKLEAK
-----BEGIN RSA PRIVATE KEY----- LEAKLEAKLEAKLEAK
LEAKLEAKLEAKLEAK -----END RSA PRIVATE KEY-----
-----BEGIN PGP PRIVATE KEY BLOCK----- LEAKLEAKLEAKLEAK -----END PGP PRIVATE KEY BLOCK-----
SHAPES
redact_lines() { # redact_lines FILE: the hook's redactor over each line
  REX_LEDGER_DIR=$BASE/shapes-data HISTFILE=/dev/null bash --rcfile <(printf 'source %q\n' "$ROOT/hooks/ledger.sh") -ic \
    'while IFS= read -r l; do __rl_redact "$l"; printf "%s\n" "$REPLY"; done <"$1"' _ "$1" 2>/dev/null
}
C=$(redact_lines "$BASE/shapes")
check "every line came back" '[ "$(wc -l <<<"$C")" = "$(wc -l <"$BASE/shapes")" ]' "$C"
check "no shape leaks" '[[ $C != *LEAK* ]]' "$(grep LEAK <<<"$C")"
printf '%s\n' 'git checkout task-implementation-notes' 'curl -d "token=x" http://keep "y"' 'echo TOKEN=$VAR' >"$BASE/plain"
C=$(redact_lines "$BASE/plain")
check "ordinary words are left alone" '[[ $C == *"task-implementation-notes"* && $C == *"http://keep \"y\""* && $C == *"TOKEN=\$VAR"* ]]' "$C"
cat >"$BASE/plain2" <<'PLAIN'
mkdir -pv a/b
find /var/lib/mysql -print
ls --color_mode auto
sshpass -f file ssh -p 2222 h
curl -H "Authorization: required" h
curl -H "Authorization: $TOKENVARIABLE" h
curl -H "Authorization: Bearer" h
curl -H "Authorization: abc1" h
curl --user-agent "Mozilla: 5" h
git commit -m "fix token handling"
mysql -u root -P3306 db
if [ "$TOKEN" == "x" ]; then
token == null
curl -sSu user http://h
PLAIN
C=$(redact_lines "$BASE/plain2")
check "commands without a secret come back unchanged" '[ "$C" = "$(cat "$BASE/plain2")" ]' "$(diff <(echo "$C") "$BASE/plain2")"
cat >"$BASE/exact" <<'EXACT'
sshpass -p fake-pass ssh -p 2222 h
sshpass -P assphrase -p LEAK ssh h
curl -d "{\"password\": \"one LEAK\"}" h
curl -d '{"password": "one LEAK"}' h
curl -u a:LEAK -U b:OTHER h
mysql -pLEAK db -e "x" -pLEAK2 -P3306
curl -u a:LEAK h; curl -u 'b:LEAK2' h
git clone https://u:LEAK@host/r && git push https://v:LEAK@host/r
curl -uubuntu:LEAK -o out h
token = LEAK # kept
tool --db_password 'one LEAK' x
EXACT
cat >"$BASE/exact.want" <<'EXACT'
sshpass -p [REDACTED] ssh -p 2222 h
sshpass -P assphrase -p [REDACTED] ssh h
curl -d "{\"password\": \"[REDACTED]\"}" h
curl -d '{"password": "[REDACTED]"}' h
curl -u a:[REDACTED] -U b:[REDACTED] h
mysql -p[REDACTED] db -e "x" -p[REDACTED] -P3306
curl -u a:[REDACTED] h; curl -u 'b:[REDACTED]' h
git clone https://u:[REDACTED]@host/r && git push https://v:[REDACTED]@host/r
curl -uubuntu:[REDACTED] -o out h
token = [REDACTED] # kept
tool --db_password [REDACTED] x
EXACT
C=$(redact_lines "$BASE/exact")
check "repeated flags, sshpass -P, JSON and ssh's own -p: only the secrets are replaced" \
  '[ "$C" = "$(cat "$BASE/exact.want")" ]' "$(diff <(echo "$C") "$BASE/exact.want")"
C=$(REX_LEDGER_REDACT_EXTRA='^x' redact_lines <(echo xxxyz))
check "REX_LEDGER_REDACT_EXTRA: ^ matches at the start only" '[ "$C" = "[REDACTED]xxyz" ]' "$C"
# The recorder looks for the recorded command in pane text that redact.lua
# redacted: where the two differ, the snippet is not anchored.
if command -v luajit >/dev/null 2>&1; then
  # Not plain2: redact.lua cannot see where a command starts in a pane, so it
  # redacts more there on purpose ("find /var/lib/mysql -print").
  cat "$BASE/shapes" "$BASE/plain" "$BASE/exact" >"$BASE/both"
  C=$(luajit - "$ROOT" "$BASE/both" <<'LUA'
package.path = arg[1] .. "/lua/?.lua;" .. package.path
local redact = require("rex_ledger.redact").redact
for line in io.lines(arg[2]) do print(redact(line)) end
LUA
  )
  check "redact.lua gives the same text as the hook" '[ "$C" = "$(redact_lines "$BASE/both")" ]' "$(diff <(echo "$C") <(redact_lines "$BASE/both"))"
else
  echo "skip  redact.lua against the hook (no luajit)"
fi
printf 'echo %s\n' "$(printf 'QUJD%.0s' $(seq 1 4000))" >"$BASE/long"
t0=${EPOCHREALTIME/[.,]/}; redact_lines "$BASE/long" >/dev/null; t1=${EPOCHREALTIME/[.,]/}
check "a 16 KB token is redacted in under 2 s" '[ $((t1 - t0)) -lt 2000000 ]' "$((t1 - t0)) us"
printf 'export PASSWORD="LEAK%s"\nexit\n' "$(printf 'z%.0s' $(seq 1 17000))" | run_shell bigsecret ''
check "a secret longer than the first cut does not leak" '[[ $(cmds_of "$BASE/bigsecret/data") == *PASSWORD=* && $(cmds_of "$BASE/bigsecret/data") != *LEAK* ]]'

echo 'postgres://user@srv:LEAK@srv.example.com/db' >"$BASE/urlat"
C=$(redact_lines "$BASE/urlat")
check "a URL user name with an @: the password is redacted" '[ "$C" = "postgres://user@srv:[REDACTED]@srv.example.com/db" ]' "$C"
printf '%s\n' 'FOO=1 true ign-a' "A='x y' B=\"p q\" true ign-b" 'X=$(echo 1) Y+=a\ b /usr/bin/true ign-c' \
  '[[ abc =~ b ]]' 'Z=1 true ign-d' 'echo "match=${BASH_REMATCH[0]}"' 'FOO=true echo kept-a' "FOO='true x' echo kept-b" 'exit' |
  run_shell ignassign 'export REX_LEDGER_IGNORE_CMDS=true'
C=$(cmds_of "$BASE/ignassign/data")
check "an ignored command behind NAME=value assignments is not recorded" '[[ $C != *ign-* && $C == *kept-a* && $C == *kept-b* ]]' "$C"
[ "${BASH_VERSINFO[0]}${BASH_VERSINFO[1]}" = 50 ] ||
  check "matching the ignore list leaves BASH_REMATCH alone" 'grep -q "^match=b" "$BASE/ignassign/out"' "$(cat "$BASE/ignassign/out")"

echo "== the user's shell is left alone"
printf '%s\n' 'read' 'typed' 'echo "reply=$REPLY"' '[[ abc =~ b ]]' 'echo "match=${BASH_REMATCH[0]}"' \
  'echo x y' 'echo "last=$_"' 'exit' | run_shell vars ''
MATCH_WANT=b
[ "${BASH_VERSINFO[0]}${BASH_VERSINFO[1]}" = 50 ] && MATCH_WANT= # read-only there: cannot be put back
check "REPLY, BASH_REMATCH and \$_ survive the hook" \
  'grep -q "^reply=typed" "$BASE/vars/out" && grep -q "^match=$MATCH_WANT" "$BASE/vars/out" && grep -q "^last=y" "$BASE/vars/out"' "$(tail -n 20 "$BASE/vars/out")"
printf '%s\n' '(exit 9)' 'false' 'true' 'exit' | run_shell status "PROMPT_COMMAND='echo \"pc-rc=\$?\"'
PS1='[\$?]\$ '"
check "\$? reaches the user's PROMPT_COMMAND and PS1" \
  'grep -q "^pc-rc=9" "$BASE/status/out" && grep -q "^pc-rc=1" "$BASE/status/out" && grep -qF "[9]\$ false" "$BASE/status/out" && grep -qF "[1]\$ true" "$BASE/status/out"' "$(cat "$BASE/status/out")"
printf '%s\n' 'echo u1' ' echo u-hidden' 'cd /' 'echo u2' 'exit' |
  run_shell nounset 'set -u; HISTCONTROL=ignoreboth; PROMPT_COMMAND=(); export REX_BLOCK=block:fixture REX_LEDGER_IGNORE_DIRS=/nonexistent REX_LEDGER_IGNORE_CMDS=zz'
C=$(cmds_of "$BASE/nounset/data")
check "set -u: records, and no unbound variable" \
  '[ "$C" = "$(printf "%s\n" "echo u1" "cd /" "echo u2")" ] && ! grep -q "unbound variable" "$BASE/nounset/out"' "$C $(cat "$BASE/nounset/out")"
printf '%s\n' 'echo p1' 'false' 'exit' | run_shell posix 'set -o posix'
check "set -o posix: records with the exit code" \
  'grep "\"cmd\":\"false\"" "$BASE"/posix/data/commands/*.jsonl | grep -q "\"exit\":1," && [[ $(cmds_of "$BASE/posix/data") == *"echo p1"* ]]' "$(cat "$BASE/posix/out")"
printf '%s\n' 'echo e1' 'echo e2' 'exit' | run_shell errexit 'set -e'
C=$(cmds_of "$BASE/errexit/data")
check "set -e with an empty store: the shell survives and records" '[ "$C" = "$(printf "%s\n" "echo e1" "echo e2")" ]' "$C $(cat "$BASE/errexit/out")"
: >"$BASE/errexit-file"
printf '%s\n' 'echo survived-e' 'exit' | run_shell errexit2 "set -e; export REX_LEDGER_DIR=$BASE/errexit-file/data"
check "set -e with a store that cannot be created: the shell survives" 'grep -q "^survived-e" "$BASE/errexit2/out"' "$(cat "$BASE/errexit2/out")"
printf '%s\n' 'false && true' 'echo "after-list rc=$?"' 'exit' | run_shell errexit3 'set -e; PROMPT_COMMAND=:'
check "set -e: a failed && list at the prompt does not end the shell" 'grep -q "^after-list" "$BASE/errexit3/out"' "$(cat "$BASE/errexit3/out")"
if [ -c /dev/full ]; then
  mkdir -p "$BASE/errexit4/data/commands"
  ln -s /dev/full "$BASE/errexit4/data/commands/$(date +%Y-%m-%d).jsonl"
  printf '%s\n' 'echo e1' 'echo survived-full' 'exit' | run_shell errexit4 'set -e'
  check "set -e with a full disk: the shell survives" 'grep -q "^survived-full" "$BASE/errexit4/out"' "$(cat "$BASE/errexit4/out")"
fi
printf '%s\n' 'echo ft1' 'ft_fn' 'echo ft2' 'exit' | run_shell functrace 'set -o functrace; ft_fn() { echo in-f; echo in-f2; }'
C=$(cmds_of "$BASE/functrace/data")
check "set -o functrace: each command is recorded once" '[ "$C" = "$(printf "%s\n" "echo ft1" ft_fn "echo ft2")" ]' "$C"
printf '%s\n' 'echo fg-kept' 'exit' | run_shell failglob "shopt -s failglob; export REX_LEDGER_IGNORE_DIRS='/nonexistent/x*'"
check "shopt -s failglob: records, and no \"no match\" error" \
  '[ "$(cmds_of "$BASE/failglob/data")" = "echo fg-kept" ] && ! grep -q "no match" "$BASE/failglob/out"' "$(cat "$BASE/failglob/out")"
printf '%s\n' 'echo al1' 'rm -rf -- "$REX_LEDGER_DIR"' 'echo al2' 'exit' |
  run_shell alias "alias chmod='echo ALIASED-chmod'; mkdir() { echo WRAPPED-mkdir; command mkdir \"\$@\"; }"
check "the user's chmod alias and mkdir wrapper are not used by the hook" \
  '! grep -qE "ALIASED|WRAPPED" "$BASE/alias/out" && [[ $(cmds_of "$BASE/alias/data") == *"echo al2"* ]] && [ "$(file_mode "$BASE/alias/data/commands")" = 700 ]' "$(cat "$BASE/alias/out")"
# lc_shell NAME < commands: a shell whose LC_ALL names a locale that is not installed.
lc_shell() {
  LC_ALL=xx_YY.UTF-8 REX_LEDGER_DIR=$BASE/$1/data bash --rcfile <(printf 'unset PROMPT_COMMAND\nHISTFILE=/dev/null\nsource %q\nPS1=\n' "$ROOT/hooks/ledger.sh") -i >"$BASE/$1.out" 2>&1
}
printf '%s\n' 'exit' | lc_shell lc0
printf '%s\n' 'echo lc1' 'echo lc2' 'echo lc3' 'exit' | lc_shell lc3
check "LC_ALL set to a missing locale: recording prints no extra setlocale warnings" \
  '[ "$(grep -c setlocale "$BASE/lc3.out")" = "$(grep -c setlocale "$BASE/lc0.out")" ] && [ "$(cmds_of "$BASE/lc3/data" | wc -l)" -eq 3 ]' \
  "$(grep -c setlocale "$BASE/lc3.out") warnings with 3 commands, $(grep -c setlocale "$BASE/lc0.out") with none"
printf '%s\n' 'echo twice' 'exit' | run_shell twice "source $ROOT/hooks/ledger.sh"
check "sourcing the hook twice records each command once" '[ "$(cmds_of "$BASE/twice/data")" = "echo twice" ]' "$(cmds_of "$BASE/twice/data")"
printf '%s\n' 'echo semi' 'exit' | run_shell semi 'PROMPT_COMMAND="true;"'
check "string PROMPT_COMMAND ending in ;" '[[ $(cmds_of "$BASE/semi/data") == *"echo semi"* ]] && ! grep -q "syntax error" "$BASE/semi/out"'
printf '%s\n' 'PROMPT_COMMAND="$PROMPT_COMMAND; true"' 'echo one' 'echo two' 'exit' | run_shell late 'PROMPT_COMMAND="true"'
check "PROMPT_COMMAND extended after the hook: a warning, no wrong records" \
  '[[ $(cmds_of "$BASE/late/data") != *old2* ]] && [ "$(grep -c "Source it last" "$BASE/late/out")" = 1 ]' "$(cmds_of "$BASE/late/data")"
printf '%s\n' 'rm -rf -- "$REX_LEDGER_DIR"' 'echo again' 'exit' | run_shell gone ''
check "a deleted data directory comes back quietly" \
  '[[ $(cmds_of "$BASE/gone/data") == *"echo again"* ]] && ! grep -q "No such file" "$BASE/gone/out"' "$(cat "$BASE/gone/out")"
printf '%s\n' 'IFS=,' 'pass show x' 'echo kept' 'exit' | run_shell ifs 'export REX_LEDGER_IGNORE_CMDS="pass gpg" CLAUDECODE=1'
check "a changed IFS keeps the ignore list and agent detection" \
  '[[ $(cmds_of "$BASE/ifs/data") != *"pass show"* ]] && grep "echo kept" "$BASE"/ifs/data/commands/*.jsonl | grep -q "\"actor\":\"agent\""'
printf '%s\n' "mkdir -p \"\$REX_LEDGER_DIR/\"\$'a\\e]0;PWNED\\ab \\xc3\\xa9'" "cd \"\$REX_LEDGER_DIR/\"a*" 'exit' |
  run_shell osc 'export REX_BLOCK=block:fixture'
check "OSC 7 percent-encodes control and non-ASCII bytes" \
  'grep -aq "a%1B%5D0%3BPWNED%07b%20%C3%A9" "$BASE/osc/out"' "$(cat -v "$BASE/osc/out")"

echo "== hidden history lines"
printf '%s\n' ' echo hidden-first' 'echo shown-1' ' export SECRET_TOKEN=sk-live-abc123' ' echo hidden-3' 'echo shown-2' 'echo shown-2' 'exit' |
  run_shell hide 'HISTCONTROL=ignoreboth'
C=$(cmds_of "$BASE/hide/data")
check "ignoreboth: hidden commands are not recorded" '[[ $C != *hidden* && $C != *sk-live* ]]' "$C"
check "ignoreboth: first hidden command did not pick up stale history" '[[ $C != *old2* && $C != *old1* ]]' "$C"
check "ignoreboth: shown commands are recorded" '[[ $C == *shown-1* && $C == *shown-2* ]]'
check "ignoredups: the repeat is not recorded twice" '[ "$(grep -c shown-2 <<<"$C")" = 1 ]'
printf '%s\n' ' echo hidden-a' 'echo shown-a' 'exit' | run_shell hide2 'HISTCONTROL=ignorespace'
C=$(cmds_of "$BASE/hide2/data")
check "ignorespace: hidden skipped, shown recorded" '[[ $C != *hidden* && $C == *shown-a* && $C != *old2* ]]' "$C"
printf '%s\n' ' echo hidden-opt' 'exit' | run_shell hide3 'HISTCONTROL=ignorespace; export REX_LEDGER_HIDDEN=1'
check "REX_LEDGER_HIDDEN=1 opts in to hidden lines" '[[ $(cmds_of "$BASE/hide3/data") == *hidden-opt* ]]'
printf '%s\n' 'echo hi-1' 'ls -d /' 'echo hi-2' 'set +o history' 'echo nohist-1' 'echo nohist-2' 'exit' | run_shell histign "HISTIGNORE='ls *'"
C=$(cmds_of "$BASE/histign/data")
check "HISTIGNORE and set +o history: unsaved lines are not recorded, nothing stale" \
  '[ "$C" = "$(printf "%s\n" "echo hi-1" "echo hi-2" "set +o history")" ]' "$C"
printf '%s\n' 'echo k1' 'echo k2' 'echo k3' 'echo k4' ' echo hidden-k' 'echo k5' 'exit' | run_shell histfull 'HISTSIZE=3; HISTCONTROL=ignorespace'
C=$(cmds_of "$BASE/histfull/data")
check "a full history list (HISTSIZE=3): every shown command, no hidden one" '[ "$C" = "$(printf "echo k%s\n" 1 2 3 4 5)" ]' "$C"

echo "== opt-out lists"
printf '%s\n' 'pass show x' 'echo kept' 'cd /var/tmp' 'echo in-ignored-dir' 'exit' |
  run_shell ign 'export REX_LEDGER_IGNORE_CMDS="pass gpg"; export REX_LEDGER_IGNORE_DIRS=/var/tmp'
C=$(cmds_of "$BASE/ign/data")
check "ignored command is not recorded" '[[ $C != *"pass show"* && $C == *"echo kept"* ]]' "$C"
check "ignored directory is not recorded" '[[ $C != *in-ignored-dir* ]]' "$C"
printf '%s\n' 'zzsecret a' '/opt/bin/zzsecret b' 'zzsecretx kept-similar' 'echo zzsecret kept-arg' 'exit' | run_shell igncmd 'export REX_LEDGER_IGNORE_CMDS="other	zzsecret"'
C=$(cmds_of "$BASE/igncmd/data")
check "ignored commands: by name or path, not a longer name or an argument" \
  '[ "$C" = "$(printf "%s\n" "zzsecretx kept-similar" "echo zzsecret kept-arg")" ]' "$C"
mkdir -p "$BASE/igd/priv/sub" "$BASE/igd/privx" "$BASE/igd/with space" "$BASE/igd/home/hid/deep" "$BASE/igd/[ab]" "$BASE/igd/a"
printf '%s\n' "cd '$BASE/igd/priv/sub'" 'echo in-priv' "cd '$BASE/igd/privx'" 'echo privx-kept' "cd '$BASE/igd/with space'" 'echo in-space' \
  'cd ~/hid/deep' 'echo in-tilde' "cd '$BASE/igd/[ab]'" 'echo in-glob-dir' 'cd /' 'echo root-kept' 'exit' |
  run_shell igd "HOME='$BASE/igd/home'; export REX_LEDGER_IGNORE_DIRS='$BASE/igd/priv/:$BASE/igd/with space:~/hid:$BASE/igd/[ab]'"
C=$(cmds_of "$BASE/igd/data")
check "ignored directories: trailing slash, spaces, ~ and below; a sibling with the same prefix is kept" \
  '[[ $C != *in-priv* && $C != *in-space* && $C != *in-tilde* && $C == *privx-kept* && $C == *root-kept* ]]' "$C"
check "an ignored directory with glob characters in its name is not expanded" '[[ $C != *in-glob-dir* ]]' "$C"
mkdir -p "$BASE/ignreal/in" "$BASE/ignother"
ln -s "$BASE/ignreal" "$BASE/ignlink"
printf '%s\n' "cd '$BASE/ignlink/in'" 'echo via-symlink' "cd '$BASE/ignother'" 'echo ign-kept' 'exit' |
  run_shell ignsym "export REX_LEDGER_IGNORE_DIRS='$BASE/ignreal'"
C=$(cmds_of "$BASE/ignsym/data")
check "an ignored directory reached through a symlink is not recorded" '[[ $C != *via-symlink* && $C == *ign-kept* ]]' "$C"
printf '%s\n' "cd '$BASE/ignreal/in'" 'echo at-target' "cd '$BASE/ignother'" 'echo ign-kept' 'exit' |
  run_shell ignsym2 "export REX_LEDGER_IGNORE_DIRS='$BASE/ignlink'"
C=$(cmds_of "$BASE/ignsym2/data")
check "an ignored symlink's target directory is not recorded" '[[ $C != *at-target* && $C == *ign-kept* ]]' "$C"
printf '%s\n' "cd '$BASE/ignreal/in'" "echo left-behind; cd '$BASE/ignother'" 'echo ign-kept' "cd '$BASE/ignlink/in'" "echo left-link; cd '$BASE/ignother'" 'exit' |
  run_shell ignleave "export REX_LEDGER_IGNORE_DIRS='$BASE/ignreal'"
C=$(cmds_of "$BASE/ignleave/data")
check "a command that starts in an ignored directory and leaves it is not recorded" '[ "$C" = "echo ign-kept" ]' "$C"

echo "== store location, modes and settings"
mkdir -p "$BASE/rel-cwd/sub"
(cd "$BASE/rel-cwd" && printf '%s\n' 'echo rel1' 'cd sub' 'echo rel2' 'exit' | run_shell rel 'export REX_LEDGER_DIR=reldata')
C=$(cmds_of "$BASE/rel-cwd/reldata")
check "a relative REX_LEDGER_DIR stays where the shell started" '[[ $C == *rel1*rel2* ]] && [ ! -e "$BASE/rel-cwd/sub/reldata" ]' "$C"
(mkdir -p "$BASE/tilde-cwd" && cd "$BASE/tilde-cwd" && printf '%s\n' 'echo tilde1' 'exit' | run_shell tilde "HOME='$BASE/tilde-home'; export REX_LEDGER_DIR='~/data'")
check "a quoted ~ in REX_LEDGER_DIR is the home directory" '[ "$(cmds_of "$BASE/tilde-home/data")" = "echo tilde1" ] && [ ! -e "$BASE/tilde-cwd/~" ]'
for tail in '{"v":1,"cmd":"to' '\0\0\0'; do
  rm -rf "$BASE/torn"
  mkdir -p "$BASE/torn/data/commands"
  # shellcheck disable=SC2059 # the \0 is meant to be interpreted
  printf "$tail" >"$BASE/torn/data/commands/$(date +%Y-%m-%d).jsonl"
  printf '%s\n' 'echo torn1' 'echo torn2' 'exit' | run_shell torn ''
  read -r n bad _ <<<"$(validate_dir "$BASE/torn/data")"
  check "a cut-short last line ($tail) does not take the next record with it" '[ "$n" = 3 ] && [ "$bad" = 1 ]' "n=$n bad=$bad"
done
mkdir -p "$BASE/symreal"
ln -s "$BASE/symreal" "$BASE/symlink"
printf '%s\n' 'echo sym1' 'exit' | run_shell symstore "umask 022; export REX_LEDGER_DIR=$BASE/symlink/deep/data"
check "symlinked store with umask 022: records land in the target, new directories 700, day file 600" \
  '[ "$(cmds_of "$BASE/symreal/deep/data")" = "echo sym1" ] && [ "$(file_mode "$BASE/symreal/deep")" = 700 ] && [ "$(file_mode "$BASE/symreal/deep/data/commands")" = 700 ] && [ "$(file_mode "$BASE"/symreal/deep/data/commands/*.jsonl)" = 600 ]'
mkdir -p "$BASE/loose/data/commands"
: >"$BASE/loose/data/commands/2020-01-01.jsonl"
chmod 755 "$BASE/loose/data" "$BASE/loose/data/commands"
chmod 644 "$BASE/loose/data/commands/2020-01-01.jsonl"
printf '%s\n' 'exit' | run_shell loose ''
check "an existing store with loose modes is tightened to 700/600 on load" \
  '[ "$(file_mode "$BASE/loose/data")" = 700 ] && [ "$(file_mode "$BASE/loose/data/commands")" = 700 ] && [ "$(file_mode "$BASE/loose/data/commands/2020-01-01.jsonl")" = 600 ]'
mkdir -p "$BASE/ro"
chmod 500 "$BASE/ro"
printf '%s\n' 'echo ro1' 'echo "rc=$?"' 'exit' | run_shell rostore "export REX_LEDGER_DIR=$BASE/ro/data"
chmod 700 "$BASE/ro"
check "an unwritable store: no error output, \$? untouched" \
  'grep -q "^rc=0" "$BASE/rostore/out" && ! grep -qiE "permission denied|no such file" "$BASE/rostore/out"' "$(cat "$BASE/rostore/out")"
if [ -c /dev/full ]; then
  mkdir -p "$BASE/full/data/commands"
  ln -s /dev/full "$BASE/full/data/commands/$(date +%Y-%m-%d).jsonl"
  printf '%s\n' 'echo full1' 'echo "rc=$?"' 'exit' | run_shell full ''
  check "a full disk (day file is /dev/full): no error output, \$? untouched" \
    'grep -q "^rc=0" "$BASE/full/out" && ! grep -qi "no space" "$BASE/full/out"' "$(cat "$BASE/full/out")"
else
  echo "skip  full disk (no /dev/full)"
fi
printf '%s\n' 'echo cap-leading-zero' 'exit' | run_shell cap08 'export REX_LEDGER_MAX_CMD=08'
printf '%s\n' 'echo cap-too-many-digits' 'exit' | run_shell caphuge 'export REX_LEDGER_MAX_CMD=99999999999999999999'
check "REX_LEDGER_MAX_CMD with a leading zero or too many digits falls back to the default" \
  '[ "$(cmds_of "$BASE/cap08/data")" = "echo cap-leading-zero" ] && [ "$(cmds_of "$BASE/caphuge/data")" = "echo cap-too-many-digits" ] && ! grep -qE "too great for base|integer exp" "$BASE/cap08/out" "$BASE/caphuge/out"' \
  "$(cat "$BASE/cap08/out" "$BASE/caphuge/out")"
# ps_AF writes the decimal point of EPOCHREALTIME as U+066B. Needs glibc's
# localedef and locale sources; skipped elsewhere.
mkdir -p "$BASE/loc"
if localedef -i ps_AF -f UTF-8 "$BASE/loc/ps_AF.UTF-8" >/dev/null 2>&1 &&
  [[ $(LOCPATH=$BASE/loc LC_ALL=ps_AF.UTF-8 bash -c 'echo "$EPOCHREALTIME"' 2>/dev/null) != *[.,]* ]]; then
  printf '%s\n' 'echo radix-1' 'echo radix-2' 'exit' |
    LOCPATH=$BASE/loc LC_ALL=ps_AF.UTF-8 REX_LEDGER_DIR=$BASE/radix/data bash --rcfile <(printf 'unset PROMPT_COMMAND\nHISTFILE=/dev/null\nsource %q\nPS1=\n' "$ROOT/hooks/ledger.sh") -i >"$BASE/radix.out" 2>&1
  C=$(cmds_of "$BASE/radix/data")
  check "a locale whose decimal point is neither . nor , still records" \
    '[ "$C" = "$(printf "%s\n" "echo radix-1" "echo radix-2")" ] && ! grep -q "arithmetic" "$BASE/radix.out"' "$C $(cat -v "$BASE/radix.out")"
else
  echo "skip  decimal point locale (cannot build ps_AF.UTF-8 with localedef)"
fi

echo "== byte caps and concurrency"
EMOJI=$(printf '\xf0\x9f\x98\x80%.0s' $(seq 1 1909))
printf '%s\n' "echo $EMOJI" "echo $(printf 'a"%.0s' $(seq 1 3000))" 'exit' | run_shell caps ''
read -r n bad longest utf <<<"$(validate_dir "$BASE/caps/data")"
check "long multibyte and quote-heavy commands: 2 records, all valid JSON" '[ "$n" = 2 ] && [ "$bad" = 0 ]' "n=$n bad=$bad"
check "no line is longer than 4096 bytes" '[ "$longest" -le 4096 ]' "longest=$longest"
check "the cut never splits a UTF-8 character" '[ "$utf" = 0 ]'
check "cut commands are flagged trunc" '[ "$(grep -c "\"trunc\":true" "$BASE"/caps/data/commands/*.jsonl)" = 2 ]'

mkdir -p "$BASE/conc"
LONG=$(printf '\xe2\x82\xac "x" \\ %.0s' $(seq 1 600))
pids=()
for s in 1 2 3 4 5 6 7 8; do
  (
    for i in $(seq 1 15); do printf 'echo %s-%s %s\n' "$s" "$i" "$LONG"; done
    echo exit
  ) | REX_LEDGER_DIR=$BASE/conc/data bash --rcfile <(printf 'unset PROMPT_COMMAND\nHISTFILE=/dev/null\nsource %q\nPS1=\n' "$ROOT/hooks/ledger.sh") -i >/dev/null 2>&1 &
  pids+=($!)
done
wait "${pids[@]}"
read -r n bad longest utf <<<"$(validate_dir "$BASE/conc/data")"
check "8 shells x 15 long commands: 120 records" '[ "$n" = 120 ]' "n=$n"
check "concurrent appends: no unparseable line" '[ "$bad" = 0 ]' "bad=$bad"
check "concurrent appends: longest line <= 4096 bytes" '[ "$longest" -le 4096 ]' "longest=$longest"

echo "== PROMPT_COMMAND forms and bash-preexec"
printf '%s\n' 'echo from-string' 'exit' | run_shell pcs 'PROMPT_COMMAND="true"'
check "string PROMPT_COMMAND" '[[ $(cmds_of "$BASE/pcs/data") == *from-string* ]]'
printf '%s\n' 'echo from-array' ' echo hidden-array' 'exit' | run_shell pca 'PROMPT_COMMAND=(true "true")
HISTCONTROL=ignorespace'
C=$(cmds_of "$BASE/pca/data")
check "array PROMPT_COMMAND" '[[ $C == *from-array* && $C != *hidden-array* && $C != *old2* ]]' "$C"
BP=${REX_LEDGER_BASH_PREEXEC:-$HOME/.cache/rex-ledger/test/bash-preexec.sh}
if [ -r "$BP" ]; then
  printf '%s\n' 'echo via-bp' ' echo hidden-bp' 'echo via-bp-2' 'exit' | run_shell bp "HISTCONTROL=ignorespace
source $BP"
  C=$(cmds_of "$BASE/bp/data")
  check "upstream bash-preexec" '[[ $C == *via-bp* && $C == *via-bp-2* ]]' "$C"
  check "bash-preexec: hidden line not recorded, no stale history" '[[ $C != *hidden-bp* && $C != *old2* ]]' "$C"
  printf '%s\n' 'echo bp-a' 'ls -d /' 'echo bp-b' 'set +o history' 'echo bp-nohist' 'exit' | run_shell bp-stale "HISTIGNORE='ls *'
source $BP"
  C=$(cmds_of "$BASE/bp-stale/data")
  check "bash-preexec: a line kept out of history (HISTIGNORE, set +o history) is not recorded as the line before it" \
    '[ "$C" = "$(printf "%s\n" "echo bp-a" "echo bp-b" "set +o history")" ]' "$C"
  printf '%s\n' 'echo bp-first' 'set +o history' 'echo bp-nohist' 'exit' | run_shell bp-nohist "source $BP"
  C=$(cmds_of "$BASE/bp-nohist/data")
  check "bash-preexec: set +o history without HISTIGNORE records nothing stale" '[ "$C" = "$(printf "%s\n" "echo bp-first" "set +o history")" ]' "$C"
  printf '%s\n' 'echo bp-dup' 'echo bp-dup' 'exit' | run_shell bp-dup "HISTCONTROL=ignoredups
source $BP"
  C=$(cmds_of "$BASE/bp-dup/data")
  check "bash-preexec: an ignoredups repeat is still recorded (its history line is the right text)" '[ "$(grep -c bp-dup <<<"$C")" = 2 ]' "$C"

  mkdir -p "$BASE/bp-empty/destination"
  printf '%s\n' "cd -- \"$BASE/bp-empty/destination\"" '' 'echo after-blank' 'exit' |
    run_shell bp-empty "HISTFILE=/dev/null
history -c
HISTCONTROL=
HISTIGNORE='cd *'
PS1='bp-empty> '
export REX_BLOCK=block:fixture REX_LEDGER_OSC7=1
source \"$BP\""
  if python3 -I - "$BASE/bp-empty" <<'OSC7'
import pathlib, re, sys

fixture = pathlib.Path(sys.argv[1])
prompts = (fixture / "out").read_bytes().split(b"bp-empty> ")
reports = [re.findall(rb"\x1b\]7;file://([^\x1b]+)\x1b\\", p) for p in prompts]
destination = str(fixture / "destination").encode()
assert len(prompts) == 5, reports
assert len(reports[0]) == 1, ("initial prompt", reports)
assert len(reports[1]) == 1 and reports[1][0].endswith(destination), ("after cd", reports)
assert not reports[2], ("after blank", reports)
assert reports[3] == reports[1], ("after echo", reports)
OSC7
  then
    ok "bash-preexec: report first excluded cd and stay quiet on blank Enter"
  else
    bad "bash-preexec: report first excluded cd and stay quiet on blank Enter"
  fi
  C=$(cmds_of "$BASE/bp-empty/data")
  check "bash-preexec with empty history: only echo recorded once" '[ "$C" = "echo after-blank" ]' "$C"
else
  echo "skip  bash-preexec (no copy at $BP; set REX_LEDGER_BASH_PREEXEC)"
fi

echo "== unsupported shells"
printf '%s\n' 'echo nope' 'exit' | run_shell old 'export REX_LEDGER_FAKE_BASH_MAJOR=4'
check "old bash (simulated): one-line notice, nothing recorded" 'grep -q "too old" "$BASE/old/out" && [ ! -e "$BASE/old/data/commands" ]'

if zsh -fc : >/dev/null 2>&1; then # a version-manager shim can exist without a zsh
  echo "== zsh"
  run_zsh() {
    local name=$1 extra=${2-} d=$BASE/$1
    mkdir -p "$d"
    {
      printf 'export REX_LEDGER_DIR=%q\nHISTFILE=%q\n' "$d/data" "$d/hist"
      cat <<RC
unset CLAUDECODE AI_AGENT REX_LEDGER_ACTOR REX_BLOCK REX_SESSION
PS1='zsh> '
$extra
RC
      printf 'source %q\n' "$ROOT/hooks/ledger.sh"
    } >"$d/.zshrc"
    ZDOTDIR="$d" zsh -d -i -s >"$d/out" 2>"$d/err"
  }

  printf '%s\n' \
    'echo hi "q" \\ back' \
    'false' \
    'export SECRET_TOKEN=sk-live-abc123' \
    'mysql -u root -pHunter2pass db' \
    'curl -H "Authorization: Bearer ghp_abcdefghijklmnopqrstuvwxyz0123" x' \
    'echo AKIAABCDEFGHIJKLMNOP' \
    'git clone https://u:pw123@example.com/r.git' \
    'mkdir -pv a' \
    'run --password hunter2 now' \
    'sleep 1' \
    'exit' | run_zsh zsh-basic ''
  C=$(cmds_of "$BASE/zsh-basic/data")
  check "zsh: no hook errors on stderr" '! grep -qE "no matches found|command not found: shopt" "$BASE/zsh-basic/err"' "$(cat "$BASE/zsh-basic/err")"
  check "zsh: quotes and backslashes survive" '[[ $C == *"echo hi \"q\" \\\\ back"* ]]' "$C"
  check "zsh: SECRET_TOKEN value redacted" '[[ $C == *"export SECRET_TOKEN=[REDACTED]"* && $C != *abc123* ]]' "$C"
  check "zsh: mysql -p password redacted" '[[ $C == *"-p[REDACTED] db"* && $C != *Hunter2pass* ]]' "$C"
  check "zsh: bearer and ghp token redacted" '[[ $C != *ghp_abcdefghijklmnop* ]]' "$C"
  check "zsh: AKIA key redacted" '[[ $C != *AKIAABCDEFGHIJKLMNOP* ]]' "$C"
  check "zsh: url password redacted" '[[ $C != *pw123* ]]' "$C"
  check "zsh: --password value redacted" '[[ $C != *hunter2* ]]' "$C"
  check "zsh: mkdir -pv is not mistaken for a password" '[[ $C == *"mkdir -pv a"* ]]' "$C"
  read -r n bad _ <<<"$(validate_dir "$BASE/zsh-basic/data")"
  check "zsh: all lines parse" '[ "$n" = 10 ] && [ "$bad" = 0 ]' "n=$n bad=$bad"
  check "zsh: records shell=zsh, exit=1 for false, cwd, and dur_ms>=900 for sleep 1" 'python3 -I - "$BASE/zsh-basic/data" "$PWD" <<'\''PY'\''
import glob, json, sys
recs = [json.loads(raw) for f in glob.glob(sys.argv[1] + "/commands/*.jsonl") for raw in open(f, "rb").read().splitlines() if raw]
by_cmd = {r["cmd"]: r for r in recs}
assert all(r["shell"] == "zsh" for r in recs), recs
assert by_cmd["false"]["exit"] == 1, by_cmd["false"]
assert by_cmd["mkdir -pv a"]["cwd"] == sys.argv[2], by_cmd["mkdir -pv a"]
assert by_cmd["sleep 1"]["dur_ms"] >= 900, by_cmd["sleep 1"]
PY'

  printf '%s\n' 'echo nounset' 'exit' | run_zsh zsh-opts 'setopt nounset noclobber'
  check "zsh: records with nounset and noclobber" '[[ $(cmds_of "$BASE/zsh-opts/data") == *"echo nounset"* ]]' "$(cat "$BASE/zsh-opts/err")"
  printf '%s\n' "export PASSWORD=ab'LEAK'" "curl -u 'u:one LEAK' h" 'tool --api-key=LEAK x' 'exit' | run_zsh zsh-shapes ''
  C=$(cmds_of "$BASE/zsh-shapes/data")
  check "zsh: newer redaction shapes" '[[ $C == *"--api-key=[REDACTED] x"* && $C != *LEAK* ]]' "$C"

  redact_lines_zsh() { # the same as redact_lines, in zsh
    REX_LEDGER_DIR=$BASE/zsh-shapes-data zsh -f -i -c \
      'source "$1"; while IFS= read -r l; do __rl_redact "$l"; print -r -- "$REPLY"; done <"$2"' _ "$ROOT/hooks/ledger.sh" "$1" 2>/dev/null
  }
  C=$(redact_lines_zsh "$BASE/shapes")
  check "zsh: every shape line came back and none leaks" '[ "$(wc -l <<<"$C")" = "$(wc -l <"$BASE/shapes")" ] && [[ $C != *LEAK* ]]' "$(grep LEAK <<<"$C")"
  C=$(redact_lines_zsh "$BASE/plain2")
  check "zsh: commands without a secret come back unchanged" '[ "$C" = "$(cat "$BASE/plain2")" ]' "$(diff <(echo "$C") "$BASE/plain2")"
  C=$(redact_lines_zsh "$BASE/exact")
  check "zsh: repeated flags, sshpass -P, JSON and ssh's own -p: only the secrets are replaced" \
    '[ "$C" = "$(cat "$BASE/exact.want")" ]' "$(diff <(echo "$C") "$BASE/exact.want")"

  printf '%s\n' 'export MY_TOKEN=visible-value' 'exit' | run_zsh zsh-noredact 'export REX_LEDGER_REDACT=0'
  check "zsh: REX_LEDGER_REDACT=0 keeps the text" '[[ $(cmds_of "$BASE/zsh-noredact/data") == *visible-value* ]]'

  printf '%s\n' 'echo ZZ-9999-ZZ' 'exit' | run_zsh zsh-extra 'export REX_LEDGER_REDACT_EXTRA="(echo )ZZ-[0-9]+-ZZ"'
  check "zsh: REX_LEDGER_REDACT_EXTRA pattern applies" '[[ $(cmds_of "$BASE/zsh-extra/data") == *"echo [REDACTED]"* ]]'

  printf '%s\n' ' echo hidden-zsh' 'echo shown-zsh' 'exit' | run_zsh zsh-hide 'setopt histignorespace'
  C=$(cmds_of "$BASE/zsh-hide/data")
  check "zsh: histignorespace skips leading-space command" '[[ $C != *hidden-zsh* && $C == *shown-zsh* ]]' "$C"

  printf '%s\n' ' echo hidden-opt' 'exit' | run_zsh zsh-hide-opt 'setopt histignorespace; export REX_LEDGER_HIDDEN=1'
  check "zsh: REX_LEDGER_HIDDEN=1 opts in to hidden lines" '[[ $(cmds_of "$BASE/zsh-hide-opt/data") == *hidden-opt* ]]'

  printf '%s\n' 'pass show x' 'echo kept' 'cd /var/tmp' 'echo in-ignored-dir' 'exit' |
    run_zsh zsh-ign 'export REX_LEDGER_IGNORE_CMDS="pass gpg"; export REX_LEDGER_IGNORE_DIRS=/usr/bin:/var/tmp'
  C=$(cmds_of "$BASE/zsh-ign/data")
  check "zsh: ignored command and directory are not recorded" '[[ $C != *"pass show"* && $C == *"echo kept"* && $C != *in-ignored-dir* ]]' "$C"

  printf '%s\n' 'FOO=1 true ign-a' "A='x y' B=\"p q\" true ign-b" 'X=$(echo 1) Y+=a\ b /usr/bin/true ign-c' \
    'FOO=true echo kept-a' "FOO='true x' echo kept-b" 'exit' | run_zsh zsh-ignassign 'export REX_LEDGER_IGNORE_CMDS=true'
  C=$(cmds_of "$BASE/zsh-ignassign/data")
  check "zsh: an ignored command behind NAME=value assignments is not recorded" '[[ $C != *ign-* && $C == *kept-a* && $C == *kept-b* ]]' "$C"
  C=$(redact_lines_zsh "$BASE/urlat")
  check "zsh: a URL user name with an @: the password is redacted" '[ "$C" = "postgres://user@srv:[REDACTED]@srv.example.com/db" ]' "$C"

  printf '%s\n' "cd '$BASE/ignlink/in'" 'echo via-symlink' "cd '$BASE/ignother'" 'echo ign-kept' 'exit' |
    run_zsh zsh-ignsym "export REX_LEDGER_IGNORE_DIRS='$BASE/ignreal'"
  C=$(cmds_of "$BASE/zsh-ignsym/data")
  check "zsh: an ignored directory reached through a symlink is not recorded" '[[ $C != *via-symlink* && $C == *ign-kept* ]]' "$C"
  printf '%s\n' "cd '$BASE/ignreal/in'" 'echo at-target' "cd '$BASE/ignother'" 'echo ign-kept' 'exit' |
    run_zsh zsh-ignsym2 "export REX_LEDGER_IGNORE_DIRS='$BASE/ignlink'"
  C=$(cmds_of "$BASE/zsh-ignsym2/data")
  check "zsh: an ignored symlink's target directory is not recorded" '[[ $C != *at-target* && $C == *ign-kept* ]]' "$C"
  printf '%s\n' "cd '$BASE/ignreal/in'" "echo left-behind; cd '$BASE/ignother'" 'echo ign-kept' 'exit' |
    run_zsh zsh-ignleave "export REX_LEDGER_IGNORE_DIRS='$BASE/ignlink'"
  C=$(cmds_of "$BASE/zsh-ignleave/data")
  check "zsh: a command that starts in an ignored directory and leaves it is not recorded" '[ "$C" = "echo ign-kept" ]' "$C"
  mkdir -p "$BASE/zsh-torn/data/commands"
  printf '{"to' >"$BASE/zsh-torn/data/commands/$(date +%Y-%m-%d).jsonl"
  printf '%s\n' 'echo torn1' 'echo torn2' 'exit' | run_zsh zsh-torn ''
  read -r n bad _ <<<"$(validate_dir "$BASE/zsh-torn/data")"
  check "zsh: a cut-short last line does not take the next record with it" '[ "$n" = 3 ] && [ "$bad" = 1 ]' "n=$n bad=$bad"
  mkdir -p "$BASE/zsh-rel-cwd/sub"
  (cd "$BASE/zsh-rel-cwd" && printf '%s\n' 'echo rel1' 'cd sub' 'echo rel2' 'exit' | run_zsh zsh-rel 'export REX_LEDGER_DIR=reldata')
  C=$(cmds_of "$BASE/zsh-rel-cwd/reldata")
  check "zsh: a relative REX_LEDGER_DIR stays where the shell started" '[[ $C == *rel1*rel2* ]] && [ ! -e "$BASE/zsh-rel-cwd/sub/reldata" ]' "$C"
  printf '%s\n' 'echo al1' 'rm -rf -- "$REX_LEDGER_DIR"' 'echo al2' 'exit' |
    run_zsh zsh-alias "alias chmod='echo ALIASED-chmod'; mkdir() { echo WRAPPED-mkdir; command mkdir \"\$@\"; }"
  check "zsh: the user's chmod alias and mkdir wrapper are not used by the hook" \
    '! grep -qE "ALIASED|WRAPPED" "$BASE/zsh-alias/out" && [[ $(cmds_of "$BASE/zsh-alias/data") == *"echo al2"* ]] && [ "$(file_mode "$BASE/zsh-alias/data/commands")" = 700 ]' "$(cat "$BASE/zsh-alias/out")"
  printf '%s\n' 'echo cap-leading-zero' 'exit' | run_zsh zsh-cap08 'export REX_LEDGER_MAX_CMD=08'
  check "zsh: REX_LEDGER_MAX_CMD with a leading zero falls back to the default" \
    '[ "$(cmds_of "$BASE/zsh-cap08/data")" = "echo cap-leading-zero" ] && ! grep -q "\"trunc\":true" "$BASE"/zsh-cap08/data/commands/*.jsonl' "$(cat "$BASE/zsh-cap08/err")"

  printf '%s\n' 'echo as-agent' 'exit' | run_zsh zsh-agent 'export CLAUDECODE=1'
  check "zsh: agent var detected across space-separated REX_LEDGER_AGENT_VARS" 'python3 -I - "$BASE/zsh-agent/data" <<'\''PY'\''
import glob, json, sys
recs = [json.loads(raw) for f in glob.glob(sys.argv[1] + "/commands/*.jsonl") for raw in open(f, "rb").read().splitlines() if raw]
assert len(recs) == 1 and recs[0]["actor"] == "agent" and recs[0]["actor_src"] == "env:CLAUDECODE", recs
PY'

  printf '%s\n' "echo $EMOJI" "echo $(printf 'a"%.0s' $(seq 1 3000))" 'exit' | run_zsh zsh-caps ''
  read -r n bad longest utf <<<"$(validate_dir "$BASE/zsh-caps/data")"
  check "zsh: long multibyte and quote-heavy commands: 2 records, valid JSON, <=4096 bytes, valid UTF-8" \
    '[ "$n" = 2 ] && [ "$bad" = 0 ] && [ "$longest" -le 4096 ] && [ "$utf" = 0 ]' \
    "n=$n bad=$bad longest=$longest utf=$utf"
else
  echo "skip  zsh (no working zsh)"
fi

echo
if [ "$FAILS" = 0 ]; then echo "HOOK TESTS PASSED"; else echo "$FAILS HOOK TEST(S) FAILED"; exit 1; fi
