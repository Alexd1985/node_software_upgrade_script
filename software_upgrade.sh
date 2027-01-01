#!/usr/bin/env bash
# Interactive Cardano node/CLI source upgrade for a Guild Operators deployment.
set -Eeuo pipefail
IFS=$'\n\t'

SRC_DIR="${SRC_DIR:-$HOME/git/cardano-node}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/cardano-backup}"
LOG_DIR="${LOG_DIR:-$HOME/cardano-upgrade-logs}"
REPO_URL='https://github.com/IntersectMBO/cardano-node.git'
API_URL='https://api.github.com/repos/IntersectMBO/cardano-node/releases?per_page=15'
JOBS="${JOBS:-4}"
SERVICE=''
CURRENT_STAGE='initialization'
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/upgrade-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1

color() { if [[ -t 1 ]]; then printf '\033[%sm' "$1"; fi; }
reset_color() { if [[ -t 1 ]]; then printf '\033[0m'; fi; }
info() { printf '\n'; color '1;36'; printf '[INFO]'; reset_color; printf ' %s\n' "$*"; }
warn() { color '1;33'; printf '[WARN]'; reset_color; printf ' %s\n' "$*"; }
fail() { color '1;31'; printf '[ERROR]'; reset_color; printf ' %s\n' "$*" >&2; exit 1; }
ask_yes() { local response; read -r -p "$1 [y/N]: " response || return 1; [[ "$response" =~ ^[Yy]([Ee][Ss])?$ ]]; }
require() { command -v "$1" >/dev/null 2>&1 || fail "Missing command: $1"; }
trap 'rc=$?; if (( rc != 0 )); then warn "Stopped during: $CURRENT_STAGE (exit $rc). Log: $LOG_FILE"; fi' EXIT

[[ $EUID -ne 0 ]] || fail 'Run as your_user (regular user), not root.'
for tool in bash git curl cabal ghc jq df free nproc install mktemp stat; do require "$tool"; done
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || fail 'JOBS must be a positive integer.'

info 'Current environment'
printf 'User: %s\nSource: %s\nBinaries: %s\n' "$(id -un)" "$SRC_DIR" "$BIN_DIR"
for tool in ghc cabal git; do "$tool" --version | head -n 2; done
for binary in cardano-node cardano-cli; do
  if [[ -x "$BIN_DIR/$binary" ]]; then
    "$BIN_DIR/$binary" version 2>/dev/null | head -n 2 || true
  else
    warn "$BIN_DIR/$binary not installed"
  fi
done
free -h; df -h "$HOME"; printf 'CPU threads: %s; build jobs: %s\n' "$(nproc)" "$JOBS"
warn 'Build may use significant RAM and disk; a ledger replay may be required after upgrading.'

CURRENT_STAGE='fetching release information'
info 'GitHub releases (release status is informational; verify mainnet approval separately)'
if RELEASE_JSON=$(curl --fail --silent --show-error --location --connect-timeout 10 --max-time 30 "$API_URL"); then
  printf '%s\n' "$RELEASE_JSON" | jq -r '.[] | "  \(.tag_name)  [\(if .prerelease then "PRE-RELEASE" else "release" end)]  \(.published_at // "")"' || warn 'Could not parse GitHub releases.'
else
  warn 'GitHub release list unavailable. You can still enter a tag if Git is reachable.'
fi
printf '\n'
read -r -p 'Version/tag to compile [11.2.4]: ' VERSION || exit 1
VERSION="${VERSION:-11.2.4}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.-]+)?$ ]] || fail 'Invalid tag format.'
info "Selected tag: $VERSION"
if [[ "$VERSION" != '11.2.4' ]]; then warn 'Selected a version other than 11.2.4. Check release notes and mainnet approval.'; fi

CURRENT_STAGE='preparing Git checkout'
if [[ -d "$SRC_DIR/.git" ]]; then
  cd "$SRC_DIR"
  [[ -z "$(git status --porcelain)" ]] || fail "Source tree has local changes. Commit/stash them first: $SRC_DIR"
  git fetch --tags --recurse-submodules origin
else
  [[ ! -e "$SRC_DIR" ]] || fail "Source path exists but is not a Git repository: $SRC_DIR"
  mkdir -p "$(dirname "$SRC_DIR")"
  git clone --recurse-submodules "$REPO_URL" "$SRC_DIR"
  cd "$SRC_DIR"
fi
# Only exact, known tag names are allowed.
git rev-parse --verify --quiet "refs/tags/$VERSION^{commit}" >/dev/null || fail "Tag $VERSION not found."
git checkout --detach "refs/tags/$VERSION"
[[ "$(git describe --tags --exact-match)" == "$VERSION" ]] || fail 'Checkout tag mismatch.'
git submodule update --init --recursive
info "Checked out $(git describe --tags --exact-match) at $(git rev-parse --short HEAD)"

info 'Inspect cabal project constraints before building'
grep -nE '^(with-compiler:|index-state:|compiler:)' cabal.project 2>/dev/null || true
if ! ask_yes "Build cardano-node and cardano-cli from $VERSION with -j$JOBS?"; then info 'Cancelled before build.'; exit 0; fi

CURRENT_STAGE='compiling'
info 'Updating Cabal package index'
cabal update
info "Building node and CLI (jobs=$JOBS). Existing installed binaries remain untouched."
cabal build cardano-node cardano-cli --disable-tests --disable-profiling "-j$JOBS"

CURRENT_STAGE='validating build'
NODE_BUILT="$(cabal list-bin cardano-node)"
CLI_BUILT="$(cabal list-bin cardano-cli)"
[[ -f "$NODE_BUILT" && -x "$NODE_BUILT" ]] || fail 'Built cardano-node not found.'
[[ -f "$CLI_BUILT" && -x "$CLI_BUILT" ]] || fail 'Built cardano-cli not found.'
info 'Compiled binary versions'
"$NODE_BUILT" --version
"$CLI_BUILT" version
NODE_VER="$("$NODE_BUILT" --version | head -n 1)"
[[ "$NODE_VER" == "cardano-node $VERSION "* ]] || fail "Node version mismatch: $NODE_VER"
info "Build passed. Node: $NODE_BUILT"
info "CLI: $CLI_BUILT"
if ! ask_yes 'Install these compiled binaries into ~/.local/bin now?'; then info 'Build complete; binaries NOT installed.'; exit 0; fi

CURRENT_STAGE='preparing installation'
mkdir -p "$BIN_DIR" "$BACKUP_ROOT"
BACKUP_DIR="$BACKUP_ROOT/upgrade-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BACKUP_DIR"
for binary in cardano-node cardano-cli; do
  if [[ -e "$BIN_DIR/$binary" ]]; then
    cp -a "$BIN_DIR/$binary" "$BACKUP_DIR/$binary"
  fi
done
info "Existing binaries backed up to: $BACKUP_DIR"

info 'Detecting systemd service'
if command -v systemctl >/dev/null 2>&1; then
  for candidate in cnode cardano-node; do
    if systemctl cat "$candidate.service" >/dev/null 2>&1; then SERVICE="$candidate"; break; fi
  done
fi
if [[ -n "$SERVICE" ]]; then
  info "Detected service: $SERVICE"
  if systemctl is-active --quiet "$SERVICE"; then
    warn "Service $SERVICE is running. Installation will not proceed while it is active."
    if ask_yes "Stop $SERVICE using sudo systemctl stop?"; then
      sudo systemctl stop "$SERVICE"
      systemctl is-active --quiet "$SERVICE" && fail 'Service still active; refusing to install.'
    else
      fail 'Installation cancelled; existing binaries backed up.'
    fi
  fi
else
  warn 'Could not detect cnode/cardano-node systemd unit. Ensure node is stopped.'
  ask_yes 'Confirm node is stopped and continue?' || fail 'Installation cancelled.'
fi
# Detect a running process independently of the unit name.
if command -v pgrep >/dev/null 2>&1 && pgrep -x cardano-node >/dev/null 2>&1; then
  fail 'cardano-node process still running. Refusing to replace binaries.'
fi

CURRENT_STAGE='installing binaries'
# Stage files on destination filesystem, then atomically rename each into place.
NODE_TMP="$(mktemp "$BIN_DIR/.cardano-node.XXXXXXXX")"
CLI_TMP="$(mktemp "$BIN_DIR/.cardano-cli.XXXXXXXX")"
cleanup_tmp() { rm -f "${NODE_TMP:-}" "${CLI_TMP:-}"; }
trap 'rc=$?; cleanup_tmp; if (( rc != 0 )); then warn "Stopped during: $CURRENT_STAGE (exit $rc). Log: $LOG_FILE"; fi' EXIT
install -m 755 "$NODE_BUILT" "$NODE_TMP"
install -m 755 "$CLI_BUILT" "$CLI_TMP"
mv -f "$NODE_TMP" "$BIN_DIR/cardano-node"
mv -f "$CLI_TMP" "$BIN_DIR/cardano-cli"
info 'Installed versions'
"$BIN_DIR/cardano-node" --version
"$BIN_DIR/cardano-cli" version

info "Rollback files: $BACKUP_DIR"
if [[ -n "$SERVICE" ]]; then
  if ask_yes "Start $SERVICE now?"; then
    sudo systemctl start "$SERVICE"
    sudo systemctl --no-pager --full status "$SERVICE" || warn 'Service status is not healthy; inspect logs.'
    info "Recent logs: sudo journalctl -u $SERVICE -n 80 --no-pager"
  else
    warn "Service $SERVICE remains stopped. Start manually: sudo systemctl start $SERVICE"
  fi
fi
info "Done. Full log: $LOG_FILE"
