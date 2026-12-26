#!/usr/bin/env bash
# Install or update rex-ledger into Rex's plugin directory.
# Idempotent: re-running updates the checkout. It never edits init.lua or any
# shell rc file; it prints the init.lua line and the shell hook line to add.
#   bash install.sh              # latest release tag, no prereleases (default branch if none)
#   REF=v0.1.0 bash install.sh   # a specific tag/branch/commit
# Env: REX_CONFIG_DIR (default ${XDG_CONFIG_HOME:-~/.config}/rex), REPO_URL (default the GitHub repo).
set -euo pipefail

usage() {
  cat <<'USAGE'
Install or update rex-ledger into Rex's plugin directory.
Never edits init.lua or shell rc files; prints the lines to add.
  bash install.sh              # latest release tag, no prereleases (default branch if none)
  REF=v0.1.0 bash install.sh   # a specific tag/branch/commit
Env: REX_CONFIG_DIR (default ${XDG_CONFIG_HOME:-~/.config}/rex), REPO_URL (default the GitHub repo).
USAGE
}

# Everything runs inside main, called on the last line, so a truncated
# `curl | bash` download cannot execute a partial script.
main() {
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

REPO_URL_GIVEN="${REPO_URL:-}"
REPO_URL="${REPO_URL:-https://github.com/andrew-bierman/rex-ledger}"
# Rex reads its config from $XDG_CONFIG_HOME/rex when that is set.
CONFIG_DIR="${REX_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/rex}"

command -v git >/dev/null || { echo "git is required" >&2; exit 1; }
command -v rex >/dev/null || echo "warning: rex not found on PATH" >&2

mkdir -p "$CONFIG_DIR/plugins"
# Absolute, so the printed hook and recorder lines work from any directory.
CONFIG_DIR="$(CDPATH= cd -- "$CONFIG_DIR" && pwd)"
PLUGIN_DIR="$CONFIG_DIR/plugins/rex-ledger"
INIT="$CONFIG_DIR/init.lua"
if [ -d "$PLUGIN_DIR/.git" ]; then
  # An explicit REPO_URL replaces the origin an earlier install recorded.
  [ -z "$REPO_URL_GIVEN" ] || git -C "$PLUGIN_DIR" remote set-url origin "$REPO_URL"
  git -C "$PLUGIN_DIR" fetch -q --prune --tags --force origin
else
  # No checkout yet: a REF that does not resolve must not leave the default branch installed.
  git clone -q --no-checkout "$REPO_URL" "$PLUGIN_DIR"
fi

# Release tags are read from the remote (a tag deleted upstream may linger locally) and are
# vX.Y.Z only. No `head`: under pipefail its early exit would kill the pipeline on a long list.
REF="${REF:-$(git -C "$PLUGIN_DIR" ls-remote --tags --refs --sort=-v:refname origin 'refs/tags/v*' | sed -n 's#^.*refs/tags/\(v[0-9][0-9.]*\)$#\1#p' | sed -n 1p)}"
if [ -z "$REF" ]; then
  # The default branch may have been renamed since the clone.
  git -C "$PLUGIN_DIR" remote set-head origin --auto >/dev/null 2>&1 || true
  REF="$(git -C "$PLUGIN_DIR" symbolic-ref --short -q refs/remotes/origin/HEAD | sed 's#^origin/##' || true)"
fi
[ -n "$REF" ] || { echo "cannot determine a ref to install; set REF=" >&2; exit 1; }
# A branch name must track the remote, not a stale local branch.
if git -C "$PLUGIN_DIR" show-ref -q --verify "refs/remotes/origin/$REF"; then
  CHECKOUT="origin/$REF"
else
  CHECKOUT="$REF"
fi
git -C "$PLUGIN_DIR" rev-parse -q --verify "$CHECKOUT^{commit}" >/dev/null ||
  { echo "ref not found: $REF (REF= takes a tag, branch or commit of $(git -C "$PLUGIN_DIR" remote get-url origin))" >&2; exit 1; }
git -C "$PLUGIN_DIR" -c advice.detachedHead=false checkout -q --detach "$CHECKOUT"
[ -z "$(git -C "$PLUGIN_DIR" status --porcelain --untracked-files=no)" ] ||
  echo "warning: local changes in $PLUGIN_DIR were kept on top of $REF" >&2
echo "==> installed rex-ledger $REF ($(git -C "$PLUGIN_DIR" rev-parse --short HEAD)) in $PLUGIN_DIR"

echo
if [ -f "$INIT" ] && grep -Eq '^[[:space:]]*([^-[:space:]]|-[^-]).*plugins[./]rex-ledger' "$INIT"; then
  echo "==> $INIT already loads rex-ledger; left unchanged"
else
  echo "==> Add this to $INIT (create the file if needed; this installer never edits it):"
  echo
  echo '    require("plugins.rex-ledger").setup({ key = "ctrl+alt+h" })'
fi
echo
echo "==> To record commands, add this as the last line of ~/.bashrc (this installer never edits it):"
echo
echo "    source \"$PLUGIN_DIR/hooks/ledger.sh\""
echo
echo "    Open a new pane afterwards. Optional output snippets need the recorder running:"
echo "    rex do \"$PLUGIN_DIR/recorder.lua\" --all"
echo

if command -v rex >/dev/null && [ "$CONFIG_DIR" = "${XDG_CONFIG_HOME:-${HOME:-}/.config}/rex" ]; then
  echo "==> rex config check"
  rex config check >/dev/null && echo "    ok" || echo "    failed: fix the errors above before reloading" >&2
fi
echo "Next: rex config reload"
}

main "$@"
