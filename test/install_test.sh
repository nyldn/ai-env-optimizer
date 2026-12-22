#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")"
DIST_DIR="${AI_ENV_OPTIMIZER_DIST_DIR:-${AI_OPTIMIZER_DIST_DIR:-$ROOT_DIR/dist}}"
ARCHIVE="ai-env-optimizer-${VERSION}.tar.gz"

[ -f "$DIST_DIR/$ARCHIVE" ] || "$ROOT_DIR/scripts/build-release.sh" >/dev/null

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ai-env-optimizer-roundtrip.XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT INT TERM

INSTALL_ROOT="$TEST_ROOT/share/ai-env-optimizer"
BIN_DIR="$TEST_ROOT/bin"
DATA_DIR="$TEST_ROOT/data"
AGENTS_DIR="$TEST_ROOT/LaunchAgents"

OUTPUT="$(env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" AI_ENV_OPTIMIZER_PREFIX="$INSTALL_ROOT" AI_ENV_OPTIMIZER_BIN_DIR="$BIN_DIR" PATH="/usr/bin:/bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION")"

echo "$OUTPUT" | grep -q "Installed AI Environment Optimizer $VERSION"
echo "$OUTPUT" | grep -q "Add AI Environment Optimizer to zsh PATH"
[ -L "$BIN_DIR/ai-env-optimizer" ]
[ -L "$BIN_DIR/ai-optimizer" ]
[ "$("$BIN_DIR/ai-env-optimizer" version)" = "ai-env-optimizer $VERSION" ]
[ "$("$BIN_DIR/ai-optimizer" version)" = "ai-env-optimizer $VERSION" ]

mkdir -p "$TEST_ROOT/workspaces"
env AI_ENV_OPTIMIZER_DATA_DIR="$DATA_DIR" AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR="$AGENTS_DIR" "$BIN_DIR/ai-env-optimizer" setup --workspace-root "$TEST_ROOT/workspaces" >/dev/null

[ -f "$DATA_DIR/state-manifest.json" ]

env AI_ENV_OPTIMIZER_PREFIX="$INSTALL_ROOT" AI_ENV_OPTIMIZER_BIN_DIR="$BIN_DIR" AI_ENV_OPTIMIZER_DATA_DIR="$DATA_DIR" AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR="$AGENTS_DIR" /bin/bash "$INSTALL_ROOT/scripts/uninstall.sh" --force >/dev/null

[ ! -e "$INSTALL_ROOT" ]
[ ! -e "$BIN_DIR/ai-env-optimizer" ]
[ ! -e "$BIN_DIR/ai-optimizer" ]
[ ! -e "$DATA_DIR" ]

TAMPERED_DIR="$TEST_ROOT/tampered"
mkdir -p "$TAMPERED_DIR"
cp "$DIST_DIR/$ARCHIVE" "$DIST_DIR/$ARCHIVE.sha256" "$TAMPERED_DIR/"
printf 'tampered' >> "$TAMPERED_DIR/$ARCHIVE"

if env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$TAMPERED_DIR" AI_ENV_OPTIMIZER_PREFIX="$TEST_ROOT/tampered-install" AI_ENV_OPTIMIZER_BIN_DIR="$TEST_ROOT/tampered-bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" >/dev/null 2>&1; then
  echo "tampered archive was accepted" >&2
  exit 1
fi

[ ! -e "$TEST_ROOT/tampered-install" ]

# A checksum of some other file proves nothing about the archive.
printf 'other\n' > "$TAMPERED_DIR/private-source"
shasum -a 256 "$TAMPERED_DIR/private-source" > "$TAMPERED_DIR/$ARCHIVE.sha256"
if OUTPUT="$(env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$TAMPERED_DIR" AI_ENV_OPTIMIZER_PREFIX="$TEST_ROOT/tampered-install" AI_ENV_OPTIMIZER_BIN_DIR="$TEST_ROOT/tampered-bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" 2>&1)"; then
  echo "a checksum of another file was accepted" >&2
  exit 1
fi
case "$OUTPUT" in *private-source*) echo "the checksum file was printed" >&2; exit 1 ;; esac
[ ! -e "$TEST_ROOT/tampered-install" ]

UNOWNED_ROOT="$TEST_ROOT/unowned-install"
mkdir -p "$UNOWNED_ROOT"
printf 'owner=someone-else\n' > "$UNOWNED_ROOT/.ai-env-optimizer-install"
printf 'preserve\n' > "$UNOWNED_ROOT/sentinel"
if env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" AI_ENV_OPTIMIZER_PREFIX="$UNOWNED_ROOT" AI_ENV_OPTIMIZER_BIN_DIR="$TEST_ROOT/unowned-bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" >/dev/null 2>&1; then
  echo "unowned install root was accepted" >&2
  exit 1
fi
[ "$(cat "$UNOWNED_ROOT/sentinel")" = "preserve" ]

LEGACY_HOME="$TEST_ROOT/legacy-home"
LEGACY_ROOT="$LEGACY_HOME/.local/share/ai-optimizer"
LEGACY_BIN_DIR="$LEGACY_HOME/.local/bin"
mkdir -p "$LEGACY_ROOT/bin" "$LEGACY_BIN_DIR"
printf 'owner=ai-optimizer\nversion=0.1.8\n' > "$LEGACY_ROOT/.ai-optimizer-install"
printf '#!/bin/sh\nexit 0\n' > "$LEGACY_ROOT/bin/ai-optimizer"
chmod +x "$LEGACY_ROOT/bin/ai-optimizer"
ln -s "$LEGACY_ROOT/bin/ai-optimizer" "$LEGACY_BIN_DIR/ai-optimizer"

env HOME="$LEGACY_HOME" AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" PATH="/usr/bin:/bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" >/dev/null

[ ! -e "$LEGACY_HOME/.local/share/ai-env-optimizer" ]
[ -f "$LEGACY_ROOT/.ai-env-optimizer-install" ]
[ -L "$LEGACY_BIN_DIR/ai-env-optimizer" ]
[ "$(readlink "$LEGACY_BIN_DIR/ai-optimizer")" = "$LEGACY_ROOT/bin/ai-env-optimizer" ]
[ "$("$LEGACY_BIN_DIR/ai-env-optimizer" version)" = "ai-env-optimizer $VERSION" ]
[ "$("$LEGACY_BIN_DIR/ai-optimizer" version)" = "ai-env-optimizer $VERSION" ]

env HOME="$LEGACY_HOME" AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" PATH="/usr/bin:/bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" >/dev/null

[ ! -e "$LEGACY_HOME/.local/share/ai-env-optimizer" ]
[ -f "$LEGACY_ROOT/.ai-env-optimizer-install" ]
[ "$("$LEGACY_BIN_DIR/ai-env-optimizer" version)" = "ai-env-optimizer $VERSION" ]

env HOME="$LEGACY_HOME" AI_ENV_OPTIMIZER_DATA_DIR="$TEST_ROOT/legacy-data" AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR="$TEST_ROOT/legacy-agents" /bin/bash "$LEGACY_ROOT/scripts/uninstall.sh" --force >/dev/null

[ ! -e "$LEGACY_ROOT" ]
[ ! -e "$LEGACY_BIN_DIR/ai-env-optimizer" ]
[ ! -e "$LEGACY_BIN_DIR/ai-optimizer" ]

install_into() { # ROOT BIN_DIR PATH
  env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" AI_ENV_OPTIMIZER_PREFIX="$1" AI_ENV_OPTIMIZER_BIN_DIR="$2" PATH="$3" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" >/dev/null 2>&1
}
uninstall_from() { # ROOT BIN_DIR DATA_DIR AGENTS_DIR
  env AI_ENV_OPTIMIZER_PREFIX="$1" AI_ENV_OPTIMIZER_BIN_DIR="$2" AI_ENV_OPTIMIZER_DATA_DIR="$3" AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR="$4" /bin/bash "$ROOT_DIR/scripts/uninstall.sh" --force >/dev/null 2>&1
}
fail() { echo "$1" >&2; exit 1; }

# A marker that is only a link proves nothing.
LINKED_ROOT="$TEST_ROOT/linked-marker"
mkdir -p "$LINKED_ROOT"
printf 'owner=ai-env-optimizer\n' > "$TEST_ROOT/marker"
ln -s "$TEST_ROOT/marker" "$LINKED_ROOT/.ai-env-optimizer-install"
printf 'preserve\n' > "$LINKED_ROOT/sentinel"
! install_into "$LINKED_ROOT" "$TEST_ROOT/linked-bin" "/usr/bin:/bin" || fail "symlinked marker was accepted by install"
! uninstall_from "$LINKED_ROOT" "$TEST_ROOT/linked-bin" "$TEST_ROOT/none" "$TEST_ROOT/none-agents" || fail "symlinked marker was accepted by uninstall"
[ -f "$LINKED_ROOT/sentinel" ] || fail "unowned install root was changed"

# The second command link fails: a fresh install leaves nothing behind.
SHIM_DIR="$TEST_ROOT/shim"
mkdir -p "$SHIM_DIR"
printf '#!/bin/sh\ncase "$*" in */ai-optimizer) exit 1 ;; esac\nexec /bin/ln "$@"\n' > "$SHIM_DIR/ln"
chmod +x "$SHIM_DIR/ln"
! install_into "$TEST_ROOT/shim-root" "$TEST_ROOT/shim-bin" "$SHIM_DIR:/usr/bin:/bin" || fail "failed link was not reported"
[ ! -e "$TEST_ROOT/shim-root" ] && [ ! -L "$TEST_ROOT/shim-bin/ai-env-optimizer" ] || fail "failed install left files behind"

# An unowned launch agent stops the uninstall before anything is removed.
STOP_ROOT="$TEST_ROOT/stop-root"
install_into "$STOP_ROOT" "$TEST_ROOT/stop-bin" "/usr/bin:/bin"
mkdir -p "$TEST_ROOT/stop-agents"
printf 'someone else\n' > "$TEST_ROOT/stop-agents/io.github.nyldn.ai-optimizer.daily.plist"
! uninstall_from "$STOP_ROOT" "$TEST_ROOT/stop-bin" "$TEST_ROOT/stop-data" "$TEST_ROOT/stop-agents" || fail "uninstall ignored a failed unschedule"
[ -x "$STOP_ROOT/bin/ai-env-optimizer" ] && [ -L "$TEST_ROOT/stop-bin/ai-env-optimizer" ] || fail "uninstall removed files after a failed unschedule"

# An owner value nested in someone else's manifest does not mark the directory as ours.
mkdir -p "$TEST_ROOT/nested-data"
printf '{"other": {"owner": "ai-env-optimizer"}}\n' > "$TEST_ROOT/nested-data/state-manifest.json"
uninstall_from "$STOP_ROOT" "$TEST_ROOT/stop-bin" "$TEST_ROOT/nested-data" "$TEST_ROOT/no-agents" || fail "uninstall failed"
[ ! -e "$STOP_ROOT" ] && [ -f "$TEST_ROOT/nested-data/state-manifest.json" ] || fail "unowned data directory was removed"

# Existing files that look like old staging or backup names are not ours to remove.
SAFE_ROOT="$TEST_ROOT/safe-root"
mkdir -p "$TEST_ROOT/.ai-env-optimizer-install.unrelated"
install_into "$SAFE_ROOT" "$TEST_ROOT/safe-bin" "/usr/bin:/bin"
# Before 0.4 these names contained the installer's process ID, which exec keeps.
env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" AI_ENV_OPTIMIZER_PREFIX="$SAFE_ROOT" AI_ENV_OPTIMIZER_BIN_DIR="$TEST_ROOT/safe-bin" PATH="/usr/bin:/bin" \
  /bin/bash -c 'mkdir "$1.backup.$$" "$1.staged.$$" && exec /bin/bash "$2" --version "$3"' test "$SAFE_ROOT" "$ROOT_DIR/install.sh" "$VERSION" >/dev/null
[ "$(find "$TEST_ROOT" -maxdepth 1 -name 'safe-root.*' | wc -l | tr -d ' ')" = 2 ] && [ "$(find "$TEST_ROOT" -maxdepth 1 -name '.ai-env-optimizer-install.*' | wc -l | tr -d ' ')" = 1 ] || fail "install removed or left work directories"

# Uninstall removes its own state and keeps files somebody else added.
SAFE_DATA="$TEST_ROOT/safe-data"
env AI_ENV_OPTIMIZER_DATA_DIR="$SAFE_DATA" "$TEST_ROOT/safe-bin/ai-env-optimizer" setup --workspace-root "$TEST_ROOT/workspaces" >/dev/null
mkdir -p "$SAFE_DATA/sessions" "$SAFE_DATA/reports"
printf 'keep\n' > "$SAFE_DATA/sessions/mine"
printf '{}\n' > "$SAFE_DATA/reports/latest-run.json"
printf '[\n{"previewed_at":"2026-12-22T00:00:00Z","nonce":"x"}\n]\n' > "$SAFE_DATA/disk-preview.json"
RECEIPT='{"schema_version":1,"product":"ai-env-optimizer","generated_at":"2026-08-01T01:00:00Z","status":"passed","exit_code":0,"summary":{},"problems":{},"changes":null}'
mkdir -p "$SAFE_DATA/reports/history"
printf '%s\n' "$RECEIPT" > "$SAFE_DATA/reports/history/run-20260801T010000Z.json"
chmod -x "$SAFE_ROOT/bin/ai-env-optimizer"
mkdir -p "$TEST_ROOT/orphan-agents"
printf 'x\n' > "$TEST_ROOT/orphan-agents/io.github.nyldn.ai-optimizer.daily.plist"
! uninstall_from "$SAFE_ROOT" "$TEST_ROOT/safe-bin" "$SAFE_DATA" "$TEST_ROOT/orphan-agents" || fail "uninstall ignored a job it could not remove"
[ -d "$SAFE_ROOT" ] || fail "uninstall removed the installation without its command"
chmod +x "$SAFE_ROOT/bin/ai-env-optimizer"
uninstall_from "$SAFE_ROOT" "$TEST_ROOT/safe-bin" "$SAFE_DATA" "$TEST_ROOT/no-agents" || fail "uninstall failed"
[ "$(cat "$SAFE_DATA/sessions/mine")" = keep ] && [ ! -e "$SAFE_DATA/config.json" ] && [ ! -e "$SAFE_DATA/disk-preview.json" ] && [ ! -e "$SAFE_DATA/reports" ] || fail "uninstall kept its own state or removed other files"

# A terminated upgrade puts the previous version back and leaves nothing extra.
TERM_ROOT="$TEST_ROOT/term-root"
install_into "$TERM_ROOT" "$TEST_ROOT/term-bin" "/usr/bin:/bin"
printf 'previous\n' > "$TERM_ROOT/previous-version"
printf '#!/bin/sh\nkill -TERM $PPID\nexit 0\n' > "$SHIM_DIR/ln"
! install_into "$TERM_ROOT" "$TEST_ROOT/term-bin" "$SHIM_DIR:/usr/bin:/bin" || fail "terminated install reported success"
[ -f "$TERM_ROOT/previous-version" ] && [ -L "$TEST_ROOT/term-bin/ai-env-optimizer" ] || fail "terminated upgrade lost the previous version"
! install_into "$TEST_ROOT/term-fresh" "$TEST_ROOT/term-fresh-bin" "$SHIM_DIR:/usr/bin:/bin" || fail "terminated install reported success"
[ ! -e "$TEST_ROOT/term-fresh" ] || fail "terminated fresh install left files behind"
[ "$(find "$TEST_ROOT" -maxdepth 1 -name '.ai-env-optimizer-install.*' | wc -l | tr -d ' ')" = 1 ] || fail "terminated install left a work directory"

# Only launchers with a generated name and the generated content are removed.
mkdir -p "$TEST_ROOT/term-data/bin"
printf '{"owner": "ai-env-optimizer"}\n' > "$TEST_ROOT/term-data/state-manifest.json"
mkdir -p "$TEST_ROOT/term-data/reports/history"
printf 'keep\n' > "$TEST_ROOT/term-data/reports/history/run-notes.json"
printf '%s\n' "$RECEIPT" > "$TEST_ROOT/term-data/reports/history/run-20260801T010000Z.json"
printf 'keep\n' > "$TEST_ROOT/term-data/reports/history/run-20260802T010000Z.json"
printf '%s\n' "${RECEIPT%\}},\"note\":\"mine\"}" > "$TEST_ROOT/term-data/reports/history/run-20260803T010000Z.json"
printf 'keep\n' > "$TEST_ROOT/term-data/bin/ai-optimizer-maintenance-v1-notes"
printf 'keep\n' > "$TEST_ROOT/term-data/bin/ai-optimizer-maintenance-v1-ffffffffffff"
printf "#!/bin/sh\nexec '/opt/ai-optimizer' run-maintenance\n" > "$TEST_ROOT/term-data/bin/ai-optimizer-maintenance-v1-0123456789ab"
printf '#!/bin/sh\nexec "$AI_OPTIMIZER_EXECUTABLE" run-maintenance\n' > "$TEST_ROOT/term-data/bin/ai-optimizer-maintenance"
uninstall_from "$TERM_ROOT" "$TEST_ROOT/term-bin" "$TEST_ROOT/term-data" "$TEST_ROOT/no-agents" || fail "uninstall failed"
[ "$(ls "$TEST_ROOT/term-data/bin" | tr '\n' ' ')" = "ai-optimizer-maintenance-v1-ffffffffffff ai-optimizer-maintenance-v1-notes " ] || fail "uninstall removed the wrong launcher files"
[ "$(ls "$TEST_ROOT/term-data/reports/history" | tr '\n' ' ')" = "run-20260802T010000Z.json run-20260803T010000Z.json run-notes.json " ] || fail "uninstall removed the wrong receipts"

# A symlinked install or data folder is refused however its path is written.
LINK_ROOT="$TEST_ROOT/link-target"
install_into "$LINK_ROOT" "$TEST_ROOT/link-bin" "/usr/bin:/bin"
ln -s "$LINK_ROOT" "$TEST_ROOT/link"
mkdir -p "$TEST_ROOT/link-data-target"
printf '{"owner": "ai-env-optimizer"}\n' > "$TEST_ROOT/link-data-target/state-manifest.json"
ln -s "$TEST_ROOT/link-data-target" "$TEST_ROOT/link-data"
for suffix in "" / // /.; do
  ! install_into "$TEST_ROOT/link$suffix" "$TEST_ROOT/link-bin2" "/usr/bin:/bin" || fail "install replaced a symlinked root"
  ! uninstall_from "$TEST_ROOT/link$suffix" "$TEST_ROOT/link-bin2" "$TEST_ROOT/none" "$TEST_ROOT/no-agents" || fail "uninstall removed a symlinked root"
done
ln -s "$TEST_ROOT/nowhere" "$TEST_ROOT/dangling"
! install_into "$TEST_ROOT/dangling" "$TEST_ROOT/link-bin2" "/usr/bin:/bin" || fail "install replaced a dangling link"
[ -x "$LINK_ROOT/bin/ai-env-optimizer" ] || fail "the folder behind a link was changed"
uninstall_from "$LINK_ROOT/" "$TEST_ROOT/link-bin/" "$TEST_ROOT/link-data/" "$TEST_ROOT/no-agents" || fail "a trailing slash broke uninstall"
[ ! -e "$LINK_ROOT" ] && [ ! -L "$TEST_ROOT/link-bin/ai-env-optimizer" ] || fail "uninstall left files behind"
[ -f "$TEST_ROOT/link-data-target/state-manifest.json" ] || fail "the data folder behind a link was changed"

# State inside the installation folder would be lost, so neither script continues.
NEST_ROOT="$TEST_ROOT/nest-root"
! install_into "$NEST_ROOT" "$NEST_ROOT/bin" "/usr/bin:/bin" || fail "command folder inside the installation was accepted"
[ ! -e "$NEST_ROOT" ] || fail "refused install left files behind"
install_into "$NEST_ROOT" "$TEST_ROOT/nest-bin" "/usr/bin:/bin"
mkdir -p "$NEST_ROOT/state"
printf 'keep\n' > "$NEST_ROOT/state/config.json"
ln -s "$NEST_ROOT" "$TEST_ROOT/nest-link"
for data in "$NEST_ROOT/state" "$TEST_ROOT/nest-link/state"; do
  ! AI_ENV_OPTIMIZER_DATA_DIR="$data" install_into "$NEST_ROOT" "$TEST_ROOT/nest-bin" "/usr/bin:/bin" || fail "install replaced a nested data folder"
  ! uninstall_from "$NEST_ROOT" "$TEST_ROOT/nest-bin" "$data" "$TEST_ROOT/no-agents" || fail "uninstall removed a nested data folder"
done
[ "$(cat "$NEST_ROOT/state/config.json")" = keep ] || fail "nested state was lost"
! uninstall_from "$NEST_ROOT" "$NEST_ROOT/tools" "$TEST_ROOT/none" "$TEST_ROOT/no-agents" || fail "uninstall removed a nested command folder"
[ -d "$NEST_ROOT" ] || fail "the installation was removed with its command folder"

# If state cannot be removed, the installation stays so that uninstall can be repeated.
LOCK_DATA="$TEST_ROOT/lock-data"
env AI_ENV_OPTIMIZER_DATA_DIR="$LOCK_DATA" "$TEST_ROOT/nest-bin/ai-env-optimizer" setup --workspace-root "$TEST_ROOT/workspaces" >/dev/null
mkdir -p "$LOCK_DATA/reports" "$LOCK_DATA/logs"
printf 'log\n' > "$LOCK_DATA/logs/daily.out.log"
printf '{}\n' > "$LOCK_DATA/reports/latest-run.json"
chmod 500 "$LOCK_DATA/reports"
! uninstall_from "$NEST_ROOT" "$TEST_ROOT/nest-bin" "$LOCK_DATA" "$TEST_ROOT/no-agents" || fail "uninstall ignored state it could not remove"
[ -x "$TEST_ROOT/nest-bin/ai-env-optimizer" ] || fail "uninstall cannot be repeated"
[ -f "$LOCK_DATA/logs/daily.out.log" ] && [ -f "$LOCK_DATA/config.json" ] || fail "a refused uninstall removed state"
chmod 700 "$LOCK_DATA/reports"
uninstall_from "$NEST_ROOT" "$TEST_ROOT/nest-bin" "$LOCK_DATA" "$TEST_ROOT/no-agents" || fail "repeated uninstall failed"
[ ! -e "$NEST_ROOT" ] && [ ! -e "$LOCK_DATA" ] || fail "repeated uninstall left files behind"

# An interrupted upgrade from 0.1 restores the link that version made.
FIRST_ROOT="$TEST_ROOT/first-root"
mkdir -p "$FIRST_ROOT/bin" "$TEST_ROOT/first-bin"
printf 'owner=ai-optimizer\nversion=0.1.8\n' > "$FIRST_ROOT/.ai-optimizer-install"
printf '#!/bin/sh\necho first\n' > "$FIRST_ROOT/bin/ai-optimizer"
chmod +x "$FIRST_ROOT/bin/ai-optimizer"
ln -s "$FIRST_ROOT/bin/ai-optimizer" "$TEST_ROOT/first-bin/ai-optimizer"
printf '#!/bin/sh\n/bin/ln "$@"\ncase "$*" in */ai-optimizer) kill -TERM $PPID ;; esac\n' > "$SHIM_DIR/ln"
! install_into "$FIRST_ROOT" "$TEST_ROOT/first-bin" "$SHIM_DIR:/usr/bin:/bin" || fail "terminated install reported success"
[ "$("$TEST_ROOT/first-bin/ai-optimizer")" = first ] && [ ! -L "$TEST_ROOT/first-bin/ai-env-optimizer" ] || fail "interrupted upgrade broke the previous command"

# A folder that appears after the ownership check is put back, not deleted with the backup.
printf '#!/bin/sh\nfor last; do :; done\nout="$(/usr/bin/mktemp "$@")" || exit 1\ncase "$last" in */.ai-env-optimizer-install.*) mkdir "$LATE_ROOT" && echo keep > "$LATE_ROOT/file" ;; esac\necho "$out"\n' > "$SHIM_DIR/mktemp"
chmod +x "$SHIM_DIR/mktemp"
printf '#!/bin/sh\nexec /bin/ln "$@"\n' > "$SHIM_DIR/ln"
export LATE_ROOT="$TEST_ROOT/late-root"
! install_into "$LATE_ROOT" "$TEST_ROOT/late-bin" "$SHIM_DIR:/usr/bin:/bin" || fail "install replaced a folder it does not own"
[ "$(cat "$LATE_ROOT/file")" = keep ] || fail "a folder created during install was lost"

# A folder that replaces the new version before a failed install is not deleted.
printf '#!/bin/sh\nmv "$SWAP_ROOT" "$SWAP_ROOT.moved" && mkdir "$SWAP_ROOT" && echo keep > "$SWAP_ROOT/file"\nexit 1\n' > "$SHIM_DIR/ln"
rm "$SHIM_DIR/mktemp"
export SWAP_ROOT="$TEST_ROOT/swap-root"
! install_into "$SWAP_ROOT" "$TEST_ROOT/swap-bin" "$SHIM_DIR:/usr/bin:/bin" || fail "failed link was not reported"
[ "$(cat "$SWAP_ROOT/file")" = keep ] || fail "a folder that replaced the new version was deleted"

# Neither script prints a custom location, even when a system tool fails.
OUTPUT="$(env AI_ENV_OPTIMIZER_RELEASE_BASE="https://private-mirror.invalid" AI_ENV_OPTIMIZER_PREFIX="$TEST_ROOT/private-root" AI_ENV_OPTIMIZER_BIN_DIR="$TEST_ROOT/private-bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" 2>&1 || true)"
mkdir -p "$TEST_ROOT/private-locked"
chmod 500 "$TEST_ROOT/private-locked"
OUTPUT="$OUTPUT$(env TMPDIR="$TEST_ROOT/private-locked" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" 2>&1 || true)"
OUTPUT="$OUTPUT$(env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" AI_ENV_OPTIMIZER_PREFIX="$TEST_ROOT/private-locked/a/b" AI_ENV_OPTIMIZER_BIN_DIR="$TEST_ROOT/private-bin" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" 2>&1 || true)"
PRIVATE_HOME="$TEST_ROOT/home"
PRIVATE_ROOT="$PRIVATE_HOME/.local/share/private-client"
env HOME="$PRIVATE_HOME" AI_ENV_OPTIMIZER_RELEASE_BASE="file://$DIST_DIR" AI_ENV_OPTIMIZER_PREFIX="$PRIVATE_ROOT" /bin/bash "$ROOT_DIR/install.sh" --version "$VERSION" >/dev/null
OUTPUT="$OUTPUT$(env HOME="$PRIVATE_HOME" AI_ENV_OPTIMIZER_PREFIX="$PRIVATE_ROOT" /bin/bash "$ROOT_DIR/scripts/uninstall.sh" --force 2>&1)"
case "$OUTPUT" in *private-*) fail "a custom location was printed" ;; esac
[ ! -e "$PRIVATE_ROOT" ] || fail "uninstall left the custom installation"

ROLLED_BACK=""
# The published installer of an earlier version can replace this one, as the README describes.
for OLD in 0.3.0 0.5.0; do
  if ! git -C "$ROOT_DIR" cat-file -e "v$OLD^{commit}" 2>/dev/null; then
    echo "skipped the $OLD rollback: this checkout has no v$OLD tag"
    continue
  fi
  mkdir -p "$TEST_ROOT/old-$OLD"
  git -C "$ROOT_DIR" archive --prefix="ai-env-optimizer-$OLD/" "v$OLD" | gzip -n > "$TEST_ROOT/old-$OLD/ai-env-optimizer-$OLD.tar.gz"
  (cd "$TEST_ROOT/old-$OLD" && shasum -a 256 "ai-env-optimizer-$OLD.tar.gz" > "ai-env-optimizer-$OLD.tar.gz.sha256")
  git -C "$ROOT_DIR" show "v$OLD:install.sh" > "$TEST_ROOT/old-$OLD/install.sh"
  ROLL_ROOT="$TEST_ROOT/roll-root-$OLD"
  ROLL_BIN="$TEST_ROOT/roll-bin-$OLD"
  ROLL_DATA="$TEST_ROOT/roll-data-$OLD"
  rolled() { env AI_ENV_OPTIMIZER_DATA_DIR="$ROLL_DATA" "$ROLL_BIN/ai-env-optimizer" "$@"; }
  install_into "$ROLL_ROOT" "$ROLL_BIN" "/usr/bin:/bin"
  rolled setup --workspace-root "$TEST_ROOT/workspaces" --unattended --weekly-disk-preview >/dev/null
  mkdir -p "$ROLL_DATA/reports"
  printf '%s\n' "${RECEIPT%\}},\"disk\":{\"status\":\"unknown\",\"checked_at\":\"2026-08-01T01:00:00Z\"}}" > "$ROLL_DATA/reports/latest-run.json"
  rolled report >/dev/null || fail "this version cannot read its own receipt"
  env AI_ENV_OPTIMIZER_RELEASE_BASE="file://$TEST_ROOT/old-$OLD" AI_ENV_OPTIMIZER_PREFIX="$ROLL_ROOT" AI_ENV_OPTIMIZER_BIN_DIR="$ROLL_BIN" /bin/bash "$TEST_ROOT/old-$OLD/install.sh" --version "$OLD" >/dev/null
  [ "$(rolled version)" = "ai-env-optimizer $OLD" ] || fail "rollback did not install $OLD"
  rolled doctor --json | grep -c '"product.config"' >/dev/null || fail "$OLD cannot read the configuration"
  # The README says that this version's report needs a new evening run first.
  [ "$OLD" != 0.5.0 ] || ! rolled report >/dev/null 2>&1 || fail "$OLD read a receipt with a disk preview"
  install_into "$ROLL_ROOT" "$ROLL_BIN" "/usr/bin:/bin" || fail "upgrade from $OLD failed"
  [ "$(rolled version)" = "ai-env-optimizer $VERSION" ] || fail "upgrade from $OLD did not take effect"
  rolled report >/dev/null || fail "the receipt was lost in the rollback to $OLD"
  ROLLED_BACK="$ROLLED_BACK, rolled back to $OLD and upgraded again"
done
echo "install round trip passed$ROLLED_BACK"
