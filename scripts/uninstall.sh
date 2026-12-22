#!/usr/bin/env bash
set -euo pipefail

FORCE=0
KEEP_STATE=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --keep-state) KEEP_STATE=1; shift ;;
    -h|--help)
      echo "Usage: uninstall.sh [--force] [--keep-state]"
      exit 0
      ;;
    *)
      echo "Usage: uninstall.sh [--force] [--keep-state]" >&2
      exit 2
      ;;
  esac
done

CANONICAL_INSTALL_ROOT="$HOME/.local/share/ai-env-optimizer"
LEGACY_INSTALL_ROOT="$HOME/.local/share/ai-optimizer"
if [ -n "${AI_ENV_OPTIMIZER_PREFIX:-}" ]; then
  INSTALL_ROOT="$AI_ENV_OPTIMIZER_PREFIX"
elif [ -n "${AI_OPTIMIZER_PREFIX:-}" ]; then
  INSTALL_ROOT="$AI_OPTIMIZER_PREFIX"
elif [ -f "$CANONICAL_INSTALL_ROOT/.ai-env-optimizer-install" ]; then
  INSTALL_ROOT="$CANONICAL_INSTALL_ROOT"
else
  INSTALL_ROOT="$LEGACY_INSTALL_ROOT"
fi
BIN_DIR="${AI_ENV_OPTIMIZER_BIN_DIR:-${AI_OPTIMIZER_BIN_DIR:-$HOME/.local/bin}}"
CANONICAL_DATA_DIR="$HOME/Library/Application Support/io.github.nyldn.ai-env-optimizer"
LEGACY_DATA_DIR="$HOME/Library/Application Support/io.github.nyldn.ai-optimizer"
if [ -n "${AI_ENV_OPTIMIZER_DATA_DIR:-}" ]; then
  DATA_DIR="$AI_ENV_OPTIMIZER_DATA_DIR"
elif [ -n "${AI_OPTIMIZER_DATA_DIR:-}" ]; then
  DATA_DIR="$AI_OPTIMIZER_DATA_DIR"
elif [ -e "$CANONICAL_DATA_DIR" ]; then
  DATA_DIR="$CANONICAL_DATA_DIR"
else
  DATA_DIR="$LEGACY_DATA_DIR"
fi
# A trailing slash or dot would make a symlink look like the folder it points to.
plain_path() {
  local path="$1"
  while [ "$path" != "${path%/}" ] && [ "$path" != / ]; do path="${path%/}"; done
  case "$path/" in
    [!/]*|*/./*|*/../*)
      echo "Use absolute paths without . or .. for custom locations." >&2
      return 1
      ;;
  esac
  printf '%s' "$path"
}
# True if PATH is the install root or would be somewhere below it.
inside_install_root() {
  local path="$1"
  case "$path/" in "$INSTALL_ROOT"/*) return 0 ;; esac
  while [ ! -d "$path" ]; do path="$(dirname "$path")"; done
  path="$(cd -P "$path" 2>/dev/null && pwd -P)" || return 1
  while :; do
    [ ! "$path" -ef "$INSTALL_ROOT" ] || return 0
    [ "$path" != / ] || return 1
    path="$(dirname "$path")"
  done
}
# Only a marker file this product wrote proves that a folder is its installation.
owned_root() {
  local name
  for name in ai-env-optimizer ai-optimizer; do
    [ -f "$1/.$name-install" ] && [ ! -L "$1/.$name-install" ] || continue
    ! grep -q "^owner=$name\$" "$1/.$name-install" 2>/dev/null || return 0
  done
  return 1
}
INSTALL_ROOT="$(plain_path "$INSTALL_ROOT")"
BIN_DIR="$(plain_path "$BIN_DIR")"
DATA_DIR="$(plain_path "$DATA_DIR")"
CANONICAL_LINK="$BIN_DIR/ai-env-optimizer"
LEGACY_LINK="$BIN_DIR/ai-optimizer"

if [ "$INSTALL_ROOT" = / ] || [ "$INSTALL_ROOT" -ef "$HOME" ]; then
  echo "Refusing unsafe install root." >&2
  exit 1
fi
if [ -L "$INSTALL_ROOT" ]; then
  echo "Refusing to use a symlinked install root." >&2
  exit 1
fi

if ! owned_root "$INSTALL_ROOT"; then
  echo "Refusing to remove an install root without AI Environment Optimizer provenance." >&2
  exit 1
fi
if inside_install_root "$DATA_DIR" || inside_install_root "$BIN_DIR"; then
  echo "The data or command folder is inside the installation folder, so removing one would remove both." >&2
  echo "Move your files out of the installation folder, then run this script again with the new locations." >&2
  exit 1
fi

LABEL="io.github.nyldn.ai-optimizer.daily"
AGENTS_DIR="${AI_ENV_OPTIMIZER_LAUNCH_AGENTS_DIR:-${AI_OPTIMIZER_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}}"

# Only standard locations are shown; a custom path can contain a private name.
display() {
  case "$1" in
    "$CANONICAL_INSTALL_ROOT"|"$LEGACY_INSTALL_ROOT"|"$CANONICAL_DATA_DIR"|"$LEGACY_DATA_DIR"| \
    "$HOME/.local/bin/ai-env-optimizer"|"$HOME/.local/bin/ai-optimizer") printf '~%s' "${1#"$HOME"}" ;;
    *) printf 'the custom location you chose (%s)' "$2" ;;
  esac
}

# Checks the content too, because the name alone does not prove who wrote the file.
is_launcher() {
  [ -f "$1" ] && [ ! -L "$1" ] && [ "$(wc -l < "$1" | tr -d ' ')" = 2 ] && [ "$(head -n 1 "$1")" = '#!/bin/sh' ] || return 1
  case "$(tail -n 1 "$1")" in
    "exec '"*"' run-maintenance"|'exec "$AI_OPTIMIZER_EXECUTABLE" run-maintenance') return 0 ;;
    *) return 1 ;;
  esac
}

# Removes only files this product writes, so anything else in the directory survives.
remove_state() {
  local folder
  for folder in bin logs reports; do
    [ -d "${DATA_DIR:?}/${folder:?}" ] && [ ! -L "${DATA_DIR:?}/${folder:?}" ] || continue
    case "$folder" in
      bin)
        while IFS= read -r launcher; do
          ! is_launcher "$launcher" || rm -f "${launcher:?}" || return 1
        done < <(find "${DATA_DIR:?}/bin" -maxdepth 1 -type f -name 'ai-optimizer-maintenance*' |
          grep -E '/ai-optimizer-maintenance(-v1-[0-9a-f]{12})?$')
        ;;
      logs) rm -f "${DATA_DIR:?}"/logs/daily.out.log "${DATA_DIR:?}"/logs/daily.err.log || return 1 ;;
      reports)
        rm -f "${DATA_DIR:?}"/reports/latest-run.json "${DATA_DIR:?}"/reports/latest-cleanup.json || return 1
        if [ -d "${DATA_DIR:?}/reports/history" ] && [ ! -L "${DATA_DIR:?}/reports/history" ]; then
          # The product's own check decides which receipts are unchanged; without it, all are kept.
          /usr/bin/ruby -I "$INSTALL_ROOT/lib" -r ai_optimizer -e 'AIOptimizer::Maintenance.remove_history(ARGV.fetch(0))' "$DATA_DIR" || true
          rmdir "${DATA_DIR:?}/reports/history" 2>/dev/null || true
        fi
        ;;
    esac
    rmdir "${DATA_DIR:?}/${folder:?}" 2>/dev/null || true
  done
  rm -f "${DATA_DIR:?}/config.json" || return 1
  if [ -f "${DATA_DIR:?}/disk-preview.json" ] && grep -q '^{"previewed_at":' "${DATA_DIR:?}/disk-preview.json"; then
    rm -f "${DATA_DIR:?}/disk-preview.json" || return 1
  fi
  if [ -n "$(find "${DATA_DIR:?}" -mindepth 1 -maxdepth 1 ! -name state-manifest.json -print -quit)" ]; then
    echo "Kept $(display "$DATA_DIR" data): it contains files AI Environment Optimizer did not create."
  else
    rm -f "${DATA_DIR:?}/state-manifest.json" && rmdir "${DATA_DIR:?}"
  fi
}

# Only the manifest's own top-level owner field proves that the directory is ours.
owns_data_dir() {
  [ -d "$DATA_DIR" ] && [ ! -L "$DATA_DIR" ] || return 1
  [ -f "$DATA_DIR/state-manifest.json" ] && [ ! -L "$DATA_DIR/state-manifest.json" ] || return 1
  case "$(/usr/bin/plutil -extract owner raw -o - "$DATA_DIR/state-manifest.json" 2>/dev/null)" in
    ai-env-optimizer|ai-optimizer) return 0 ;;
    *) return 1 ;;
  esac
}

echo "AI Environment Optimizer will remove:"
echo "  $(display "$INSTALL_ROOT" installation)"
if [ -L "$CANONICAL_LINK" ] && [ "$(readlink "$CANONICAL_LINK")" = "$INSTALL_ROOT/bin/ai-env-optimizer" ]; then
  echo "  $(display "$CANONICAL_LINK" command)"
fi
if [ -L "$LEGACY_LINK" ] &&
   { [ "$(readlink "$LEGACY_LINK")" = "$INSTALL_ROOT/bin/ai-env-optimizer" ] ||
     [ "$(readlink "$LEGACY_LINK")" = "$INSTALL_ROOT/bin/ai-optimizer" ]; }; then
  echo "  $(display "$LEGACY_LINK" command)"
fi
if [ "$KEEP_STATE" -eq 0 ] && owns_data_dir; then
  echo "  its own configuration, reports, and logs in $(display "$DATA_DIR" data)"
fi

if [ "$FORCE" -eq 0 ]; then
  printf "Continue? [y/N] "
  read -r reply
  case "$reply" in
    y|Y|yes|YES) ;;
    *) echo "Aborted."; exit 0 ;;
  esac
fi

unschedule() {
  if [ -x "$INSTALL_ROOT/bin/ai-env-optimizer" ]; then
    env AI_ENV_OPTIMIZER_DATA_DIR="$DATA_DIR" "$INSTALL_ROOT/bin/ai-env-optimizer" unschedule >/dev/null
  elif [ -x "$INSTALL_ROOT/bin/ai-optimizer" ]; then
    env AI_OPTIMIZER_DATA_DIR="$DATA_DIR" "$INSTALL_ROOT/bin/ai-optimizer" unschedule >/dev/null
  else
    # No command left to ask, so launchd itself must say the job is absent (112 or 113).
    local state=0
    /bin/launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || state=$?
    if [ -e "$AGENTS_DIR/$LABEL.plist" ] || { [ "$state" -ne 112 ] && [ "$state" -ne 113 ]; }; then
      echo "The installed command is missing. Reinstall this version, then uninstall it." >&2
      return 1
    fi
  fi
}
link_failed() {
  echo "A command link could not be removed. Make the command folder writable, then run this script again." >&2
  exit 1
}
# Checked before anything is removed, because a partial removal cannot be undone.
if [ "$KEEP_STATE" -eq 0 ] && owns_data_dir; then
  for folder in "$DATA_DIR" "$DATA_DIR/bin" "$DATA_DIR/logs" "$DATA_DIR/reports" "$DATA_DIR/reports/history"; do
    [ -d "$folder" ] && [ ! -L "$folder" ] || continue
    [ -r "$folder" ] && [ -w "$folder" ] && [ -x "$folder" ] || {
      echo "The data folder or a folder in it is not writable, so nothing was removed." >&2
      echo "Make it writable, then run this script again." >&2
      exit 1
    }
  done
fi

if ! unschedule; then
  echo "The evening job could not be removed, so nothing was uninstalled." >&2
  echo "Fix the problem above, then run this script again." >&2
  exit 1
fi

# State goes first, so that a failure leaves this script in place for another try.
if [ "$KEEP_STATE" -eq 0 ] && owns_data_dir; then
  remove_state 2>/dev/null || {
    echo "Some configuration, reports, or logs could not be removed, so the installation was kept." >&2
    echo "Make the data folder writable, then run this script again." >&2
    exit 1
  }
fi

if [ -L "$CANONICAL_LINK" ] && [ "$(readlink "$CANONICAL_LINK")" = "$INSTALL_ROOT/bin/ai-env-optimizer" ]; then
  rm -f "$CANONICAL_LINK" 2>/dev/null || link_failed
fi
if [ -L "$LEGACY_LINK" ] &&
   { [ "$(readlink "$LEGACY_LINK")" = "$INSTALL_ROOT/bin/ai-env-optimizer" ] ||
     [ "$(readlink "$LEGACY_LINK")" = "$INSTALL_ROOT/bin/ai-optimizer" ]; }; then
  rm -f "$LEGACY_LINK" 2>/dev/null || link_failed
fi

rm -rf "${INSTALL_ROOT:?}" 2>/dev/null || {
  echo "Some installed files could not be removed. Check their permissions, then delete the installation folder." >&2
  exit 1
}

echo "AI Environment Optimizer uninstalled."
