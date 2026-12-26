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

# The dofile form that init.lua's header documents is wired too.
: >"$CFG/init.lua"
echo 'dofile(os.getenv("HOME") .. "/.config/rex/plugins/rex-ledger/init.lua").setup{}' >>"$CFG/init.lua"
run "$SRC" "" >"$W/out-dofile"
grep -q 'already loads rex-ledger' "$W/out-dofile" || fail "dofile form not detected as already wired"

# The cases below each install into their own config dir from their own real upstream repo.
g() { git -C "$1" -c user.name=t -c user.email=t@example.invalid "${@:2}"; }
mkup() { git clone -q "$SRC" "$W/$1" && git -C "$W/$1" checkout -q -B main && echo "$W/$1"; }
inst() { env HOME="$H" REX_CONFIG_DIR="$1" REPO_URL="$2" ${3:+REF="$3"} bash "$ROOT/install.sh"; }
at() { git -C "$1/plugins/rex-ledger" rev-parse HEAD; }
sha() { git -C "$1" rev-parse "$2^{commit}"; }

# Version order, annotated tags, a tag moved upstream, and a v* tag that is not a release.
T=$(mkup up-tags)
g "$T" tag v0.9.0
g "$T" commit -q --allow-empty -m ten
g "$T" tag -a -m release v0.10.0
g "$T" commit -q --allow-empty -m "not a release"
g "$T" tag vnext
inst "$W/c-tags" "$T" >/dev/null 2>&1 || fail "install with a non-release v* tag present"
[ "$(at "$W/c-tags")" = "$(sha "$T" v0.10.0)" ] || fail "latest release is v0.10.0, not v0.9.0 or vnext"
g "$T" tag -f -a -m release v0.10.0 >/dev/null
inst "$W/c-tags" "$T" >/dev/null 2>&1 || fail "re-install after a moved tag"
[ "$(at "$W/c-tags")" = "$(sha "$T" v0.10.0)" ] || fail "moved tag not followed"

# A release tag deleted upstream is no longer the default on an existing install.
g "$T" tag -d vnext v0.10.0 >/dev/null
inst "$W/c-tags" "$T" >/dev/null 2>&1 || fail "re-install after a deleted tag"
[ "$(at "$W/c-tags")" = "$(sha "$T" v0.9.0)" ] || fail "still on a release tag that upstream deleted"

# A long tag list must not kill the tag pipeline (pipefail + early-exiting head).
M=$(mkup up-many)
old=$(sha "$M" HEAD)
for i in $(seq 1 2999); do echo "create refs/tags/v0.0.$i $old"; done | git -C "$M" update-ref --stdin
g "$M" commit -q --allow-empty -m newest
g "$M" tag v0.0.3000
inst "$W/c-many" "$M" >/dev/null 2>&1 || fail "install from a repo with 3000 tags exited $?"
[ "$(at "$W/c-many")" = "$(sha "$M" v0.0.3000)" ] || fail "newest of 3000 tags not installed"

# A REF that does not resolve fails clearly and leaves no other revision installed.
B=$(mkup up-badref)
g "$B" tag v0.1.0
g "$B" commit -q --allow-empty -m unreleased
if inst "$W/c-badref" "$B" v9.9.9 >"$W/badref.out" 2>"$W/badref.err"; then fail "unknown REF succeeded"; fi
grep -q 'ref not found: v9.9.9' "$W/badref.err" || fail "unknown REF error: $(cat "$W/badref.err")"
[ ! -e "$W/c-badref/plugins/rex-ledger/init.lua" ] || fail "failed install left the default branch checked out"
inst "$W/c-badref" "$B" >/dev/null 2>&1 || fail "install after a failed one"
[ "$(at "$W/c-badref")" = "$(sha "$B" v0.1.0)" ] || fail "recovery install is not at the release tag"
if inst "$W/c-badref" "$B" v9.9.9 >/dev/null 2>&1; then fail "unknown REF succeeded on an existing install"; fi
[ "$(at "$W/c-badref")" = "$(sha "$B" v0.1.0)" ] || fail "failed update moved the existing install"

# A branch deleted upstream is an error, not a stale install.
g "$B" checkout -q -b feature
g "$B" commit -q --allow-empty -m feature
g "$B" checkout -q main
inst "$W/c-badref" "$B" feature >/dev/null 2>&1 || fail "branch REF"
[ "$(at "$W/c-badref")" = "$(sha "$B" feature)" ] || fail "branch REF not installed"
g "$B" branch -q -D feature
if inst "$W/c-badref" "$B" feature >/dev/null 2>&1; then fail "installed a branch that upstream deleted"; fi

# No tags and a renamed default branch: the fallback follows the new default branch.
N=$(mkup up-rename)
inst "$W/c-rename" "$N" >/dev/null 2>&1 || fail "default-branch install"
g "$N" branch -q -m main trunk
g "$N" commit -q --allow-empty -m "on trunk"
inst "$W/c-rename" "$N" >/dev/null 2>&1 || fail "re-install after a default-branch rename"
[ "$(at "$W/c-rename")" = "$(sha "$N" trunk)" ] || fail "stale default branch installed after a rename"

# An explicit REPO_URL replaces the origin of an existing install.
F=$(mkup up-fork)
g "$F" commit -q --allow-empty -m fork
g "$F" tag v0.5.0
inst "$W/c-badref" "$F" >/dev/null 2>&1 || fail "re-install from another REPO_URL"
[ "$(at "$W/c-badref")" = "$(sha "$F" v0.5.0)" ] || fail "REPO_URL ignored on an existing install"

# Local edits: kept with a warning when they do not conflict; a conflict fails and keeps them.
D=$(mkup up-dirty)
g "$D" tag v0.1.0
inst "$W/c-dirty" "$D" >/dev/null 2>"$W/dirty0.err" || fail "clean install"
grep -q 'local changes' "$W/dirty0.err" && fail "clean install warned about local changes"
echo "-- local edit" >>"$W/c-dirty/plugins/rex-ledger/init.lua"
echo change >>"$D/README.md"
g "$D" commit -q -am readme
g "$D" tag v0.2.0
inst "$W/c-dirty" "$D" >/dev/null 2>"$W/dirty1.err" || fail "update over a non-conflicting edit"
[ "$(at "$W/c-dirty")" = "$(sha "$D" v0.2.0)" ] || fail "update over a local edit did not move"
grep -q 'warning: local changes' "$W/dirty1.err" || fail "kept local changes without a warning"
echo "-- upstream edit" >>"$D/init.lua"
g "$D" commit -q -am init
g "$D" tag v0.3.0
if inst "$W/c-dirty" "$D" >/dev/null 2>&1; then fail "update over a conflicting edit succeeded"; fi
[ "$(at "$W/c-dirty")" = "$(sha "$D" v0.2.0)" ] || fail "conflicting update moved the install"
grep -qx -- '-- local edit' "$W/c-dirty/plugins/rex-ledger/init.lua" || fail "conflicting update lost the local edit"

# Something that is not a checkout at the target is left alone.
mkdir -p "$W/c-occupied/plugins/rex-ledger"
echo mine >"$W/c-occupied/plugins/rex-ledger/notes.txt"
if inst "$W/c-occupied" "$D" >/dev/null 2>&1; then fail "installed over a non-git directory"; fi
[ "$(ls -A "$W/c-occupied/plugins/rex-ledger")" = notes.txt ] || fail "non-git target directory was modified"

# A path with spaces, and a relative REX_CONFIG_DIR: the printed lines name real files.
S="$W/with space/my cfg"
inst "$S" "$D" >"$W/space.out" 2>/dev/null || fail "install into a path with spaces"
inst "$S" "$D" >/dev/null 2>&1 || fail "re-install into a path with spaces"
grep -qF "    source \"$S/plugins/rex-ledger/hooks/ledger.sh\"" "$W/space.out" || fail "hook line with spaces"
[ -f "$S/plugins/rex-ledger/hooks/ledger.sh" ] || fail "hook missing under a path with spaces"
mkdir -p "$W/rel"
(cd "$W/rel" && inst relcfg "$D" >"$W/rel.out" 2>/dev/null) || fail "install into a relative REX_CONFIG_DIR"
grep -qF "    source \"$W/rel/relcfg/plugins/rex-ledger/hooks/ledger.sh\"" "$W/rel.out" || fail "relative config dir printed a relative hook path"
grep -qF "    rex do \"$W/rel/relcfg/plugins/rex-ledger/recorder.lua\" --all" "$W/rel.out" || fail "relative recorder path"

# Bad invocations install nothing: unknown argument, git missing, unreachable repository.
if env HOME="$H" REX_CONFIG_DIR="$W/c-arg" REPO_URL="$D" bash "$ROOT/install.sh" v0.1.0 >/dev/null 2>"$W/arg.err"; then fail "unknown argument accepted"; fi
grep -q 'unknown argument' "$W/arg.err" || fail "unknown argument message"
mkdir -p "$W/nogit"
if env -i HOME="$H" PATH="$W/nogit" REX_CONFIG_DIR="$W/c-nogit" REPO_URL="$D" "$BASH" "$ROOT/install.sh" >/dev/null 2>"$W/nogit.err"; then fail "ran without git"; fi
grep -qx 'git is required' "$W/nogit.err" || fail "git-missing message: $(cat "$W/nogit.err")"
if inst "$W/c-nourl" "$W/no-such-repo" >/dev/null 2>&1; then fail "unreachable REPO_URL succeeded"; fi
[ ! -e "$W/c-arg" ] && [ ! -e "$W/c-nogit" ] && [ ! -e "$W/c-nourl/plugins/rex-ledger" ] || fail "a failed invocation left an install behind"

# A download cut at any line boundary (curl | bash) runs nothing.
lines=$(wc -l <"$ROOT/install.sh")
n=1
while [ "$n" -lt "$lines" ]; do
  head -n "$n" "$ROOT/install.sh" | env HOME="$H" REX_CONFIG_DIR="$W/c-cut" REPO_URL="$D" bash >/dev/null 2>&1 || :
  [ ! -e "$W/c-cut" ] || fail "install.sh cut after line $n still ran"
  n=$((n + 1))
done

# Default config dir. A stub rex records how the installer calls it, so no real server is involved.
mkdir -p "$W/stub"
printf '#!/bin/sh\necho "$*" >>"%s/stub/calls"\nexit "${STUB_REX_RC:-0}"\n' "$W" >"$W/stub/rex"
chmod +x "$W/stub/rex"
X=$W/xdg
mkdir -p "$X/home"
env -i HOME="$X/home" XDG_CONFIG_HOME="$X/conf" PATH="$W/stub:$PATH" REPO_URL="$D" bash "$ROOT/install.sh" >"$W/xdg.out" 2>&1 || fail "install with XDG_CONFIG_HOME"
[ -f "$X/conf/rex/plugins/rex-ledger/init.lua" ] || fail "XDG_CONFIG_HOME ignored"
[ ! -e "$X/home/.config" ] || fail "installed into ~/.config although XDG_CONFIG_HOME is set"
grep -qx 'config check' "$W/stub/calls" || fail "rex config check not run for the default config dir"
grep -qx '    ok' "$W/xdg.out" || fail "passing rex config check not reported"
env -i HOME="$X/home" PATH="$W/stub:$PATH" REPO_URL="$D" bash "$ROOT/install.sh" >/dev/null 2>&1 || fail "install into ~/.config/rex"
[ -f "$X/home/.config/rex/plugins/rex-ledger/init.lua" ] || fail "default ~/.config/rex not used"
env -i HOME="$X/home" XDG_CONFIG_HOME="$X/conf" STUB_REX_RC=1 PATH="$W/stub:$PATH" REPO_URL="$D" bash "$ROOT/install.sh" >"$W/xdg-fail.out" 2>&1 || fail "a failing rex config check must not fail the install"
grep -q '^    failed' "$W/xdg-fail.out" || fail "failing rex config check not reported"
grep -qx '    ok' "$W/xdg-fail.out" && fail "failing rex config check reported ok"

# HOME unset with an explicit REX_CONFIG_DIR still completes, without a config check.
: >"$W/stub/calls"
env -i PATH="$W/stub:$PATH" REX_CONFIG_DIR="$W/c-nohome" REPO_URL="$D" bash "$ROOT/install.sh" >"$W/nohome.out" 2>&1 || fail "install with HOME unset: $(tail -n 1 "$W/nohome.out")"
grep -q '^Next: rex config reload$' "$W/nohome.out" || fail "HOME-unset run incomplete"
[ ! -s "$W/stub/calls" ] || fail "rex config check ran for a non-default config dir"

# With a real rex on PATH: the installer and rex agree on the config dir, and the printed
# init.lua line loads the installed plugin. `rex config check` only loads the file; the
# wrapper also points the CLI at a socket that does not exist.
if real_rex=$(command -v rex); then
  mkdir -p "$W/realrex" "$W/real/home"
  printf '#!/bin/sh\nexec "%s" --autostart=false --server "unix://%s/none.sock" "$@"\n' "$real_rex" "$W" >"$W/realrex/rex"
  chmod +x "$W/realrex/rex"
  renv() {
    env -i HOME="$W/real/home" XDG_CONFIG_HOME="$W/real/conf" XDG_DATA_HOME="$W/real/data" \
      XDG_STATE_HOME="$W/real/state" XDG_CACHE_HOME="$W/real/cache" PATH="$W/realrex:$PATH" "$@"
  }
  renv REPO_URL="$SRC" bash "$ROOT/install.sh" >"$W/real.out" 2>&1 || fail "install with a real rex: $(cat "$W/real.out")"
  sed -n 's/^    \(require("plugins\.rex-ledger").*\)$/\1/p' "$W/real.out" >"$W/real/conf/rex/init.lua"
  [ -s "$W/real/conf/rex/init.lua" ] || fail "no init.lua line printed"
  renv rex config check --json >"$W/real.json" 2>"$W/real.err" || fail "rex config check of the printed line: $(cat "$W/real.json" "$W/real.err")"
  grep -qF "\"path\": \"$W/real/conf/rex/init.lua\"" "$W/real.json" || fail "rex reads a different init.lua than the installer named"
  for a in forget jump list output prune rerun search; do
    grep -q "\"ledger_$a\"" "$W/real.json" || fail "ledger_$a not registered by the installed plugin"
  done
  echo "install.sh: verified with real $(renv rex version | head -n 1)"
else
  echo "install.sh: rex not on PATH, skipped the real config check"
fi

echo INSTALL_SH_OK
