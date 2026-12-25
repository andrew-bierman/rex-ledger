#!/usr/bin/env bash
# Tests install.sh against throwaway dirs. Never touches the real HOME, rc files
# or Rex config. Run: bash tests/install.sh
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BASE=${REX_LEDGER_TEST_BASE:-$HOME/.cache/rex-ledger/tmp}
mkdir -p "$BASE"
W=$(mktemp -d "$BASE/install.XXXXXX")
trap 'rm -rf "$W"' EXIT
fail() { echo "install.sh test failed: $*" >&2; exit 1; }

bash -n "$ROOT/install.sh"
bash "$ROOT/install.sh" --help | grep -q 'REX_CONFIG_DIR' || fail "--help"

# Throwaway HOME with sentinel rc files; REX_CONFIG_DIR is not the real default.
H=$W/home CFG=$W/cfg
mkdir -p "$H" "$CFG"
for f in .bashrc .bash_profile .zshrc .profile; do echo "# sentinel $f" >"$H/$f"; done
printf -- '-- user line\n' >"$CFG/init.lua"
rc_sum() { (cd "$H" && cksum .bashrc .bash_profile .zshrc .profile); }
rc_before=$(rc_sum)
init_before=$(cksum <"$CFG/init.lua")

run() { env HOME="$H" REX_CONFIG_DIR="$CFG" REPO_URL="$1" ${2:+REF="$2"} bash "$ROOT/install.sh"; }
P=$CFG/plugins/rex-ledger

# Source repo without tags: default-branch fallback.
SRC=$W/src
git clone -q "$ROOT" "$SRC"
git -C "$SRC" tag -l | xargs -r git -C "$SRC" tag -d >/dev/null
git -C "$SRC" branch -f main HEAD 2>/dev/null || true

run "$SRC" "" >"$W/out1"
run "$SRC" "" >"$W/out2"
[ -f "$P/lua/rex_ledger/init.lua" ] || fail "plugin not cloned"
[ -f "$P/hooks/ledger.sh" ] || fail "hook missing"
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$SRC" rev-parse HEAD)" ] || fail "not at default branch tip"

# Pinned ref and a new upstream commit are picked up on re-run.
head=$(git -C "$ROOT" rev-parse HEAD)
run "$SRC" "$head" >/dev/null
[ "$(git -C "$P" rev-parse HEAD)" = "$head" ] || fail "REF pin"

# Tag tracking: unset REF follows the newest v* tag; a branch REF follows new commits.
UP=$W/up
rm -rf "$P" # the clone remembers its origin; start fresh against UP
git clone -q "$ROOT" "$UP"
git -C "$UP" tag -l | xargs -r git -C "$UP" tag -d >/dev/null
gu() { git -C "$UP" -c user.name=t -c user.email=t@example.invalid "$@"; }
gu checkout -q -B test-branch # CI checks out a detached HEAD; the branch-REF case needs a branch
gu tag v0.1.0
run "$UP" "" >/dev/null
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$UP" rev-parse v0.1.0)" ] || fail "initial tag"
gu commit -q --allow-empty -m "newer"
gu tag v0.2.0
run "$UP" "" >/dev/null
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$UP" rev-parse v0.2.0)" ] || fail "did not move to newest tag"
gu commit -q --allow-empty -m "candidate"
gu tag v0.3.0-rc1
run "$UP" "" >/dev/null
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$UP" rev-parse v0.2.0)" ] || fail "installed a prerelease by default"
BR=$(git -C "$UP" symbolic-ref --short HEAD)
gu commit -q --allow-empty -m "newer still"
run "$UP" "$BR" >/dev/null
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$UP" rev-parse HEAD)" ] || fail "branch REF did not follow upstream"
gu commit -q --allow-empty -m "again"
run "$UP" "$BR" >/dev/null
[ "$(git -C "$P" rev-parse HEAD)" = "$(git -C "$UP" rev-parse HEAD)" ] || fail "branch REF re-run is stale"

# Piped into bash (curl | bash form), including --help.
env HOME="$H" REX_CONFIG_DIR="$CFG" REPO_URL="$UP" bash <"$ROOT/install.sh" >"$W/piped" || fail "piped install"
grep -q '^Next: rex config reload$' "$W/piped" || fail "piped run incomplete"
bash -s -- --help <"$ROOT/install.sh" >"$W/help" || fail "piped --help"
grep -q 'REX_CONFIG_DIR' "$W/help" || fail "piped --help output"

# init.lua and rc files untouched; snippet and hook line printed.
[ "$(find "$H" -mindepth 1 | wc -l | tr -d ' ')" = 4 ] || fail "extra files in HOME"
[ "$(cksum <"$CFG/init.lua")" = "$init_before" ] || fail "init.lua was modified"
[ "$(rc_sum)" = "$rc_before" ] || fail "a shell rc file was modified"
grep -qF 'require("plugins.rex-ledger").setup(' "$W/out1" || fail "snippet not printed"
grep -qF "source \"$P/hooks/ledger.sh\"" "$W/out1" || fail "hook line not printed"
grep -q '^Next: rex config reload$' "$W/out2" || fail "missing Next line"

# A commented-out line does not count as wired.
echo '-- require("plugins.rex-ledger").setup({})' >>"$CFG/init.lua"
run "$SRC" "" >"$W/out-commented"
grep -q 'already loads rex-ledger' "$W/out-commented" && fail "a comment counted as wired"

# Already-wired init.lua is reported, still unchanged.
echo 'require("plugins.rex-ledger").setup({})' >>"$CFG/init.lua"
before=$(cksum <"$CFG/init.lua")
run "$SRC" "" >"$W/out3"
grep -q 'already loads rex-ledger' "$W/out3" || fail "already-wired not detected"
[ "$(cksum <"$CFG/init.lua")" = "$before" ] || fail "init.lua changed on re-run"

echo INSTALL_SH_OK
