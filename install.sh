#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: install.sh --version VERSION" >&2
}

VERSION=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      VERSION="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

case "$VERSION" in
  ''|*[!0-9.]*)
    echo "A numeric dotted --version is required." >&2
    exit 2
    ;;
esac

RELEASE_BASE="${AI_ENV_OPTIMIZER_RELEASE_BASE:-${AI_OPTIMIZER_RELEASE_BASE:-https://github.com/nyldn/ai-env-optimizer/releases/download/v${VERSION}}}"
CANONICAL_INSTALL_ROOT="$HOME/.local/share/ai-env-optimizer"
LEGACY_INSTALL_ROOT="$HOME/.local/share/ai-optimizer"
if [ -n "${AI_ENV_OPTIMIZER_PREFIX:-}" ]; then
  INSTALL_ROOT="$AI_ENV_OPTIMIZER_PREFIX"
elif [ -n "${AI_OPTIMIZER_PREFIX:-}" ]; then
  INSTALL_ROOT="$AI_OPTIMIZER_PREFIX"
elif [ -e "$CANONICAL_INSTALL_ROOT" ]; then
  INSTALL_ROOT="$CANONICAL_INSTALL_ROOT"
elif [ -f "$LEGACY_INSTALL_ROOT/.ai-env-optimizer-install" ] ||
     [ -f "$LEGACY_INSTALL_ROOT/.ai-optimizer-install" ]; then
  INSTALL_ROOT="$LEGACY_INSTALL_ROOT"
else
  INSTALL_ROOT="$CANONICAL_INSTALL_ROOT"
fi
BIN_DIR="${AI_ENV_OPTIMIZER_BIN_DIR:-${AI_OPTIMIZER_BIN_DIR:-$HOME/.local/bin}}"
CANONICAL_DATA_DIR="$HOME/Library/Application Support/io.github.nyldn.ai-env-optimizer"
LEGACY_DATA_DIR="$HOME/Library/Application Support/io.github.nyldn.ai-optimizer"
DATA_DIR="${AI_ENV_OPTIMIZER_DATA_DIR:-${AI_OPTIMIZER_DATA_DIR:-$CANONICAL_DATA_DIR}}"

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
ARCHIVE="ai-env-optimizer-${VERSION}.tar.gz"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ai-env-optimizer-install.XXXXXX" 2>/dev/null)" || {
  echo "A temporary folder could not be created. Check that TMPDIR is a folder you can write to." >&2
  exit 1
}
STAGED_ROOT=""
STAGED_ID=""
BACKUP_ROOT=""
WORK_DIR=""
SWAPPING=0

# Unlike mv, this never moves a folder into one that appeared at the destination.
rename_folder() {
  /usr/bin/ruby -e 'File.rename(ARGV[0], ARGV[1])' "$1" "$2" 2>/dev/null
}
identity() {
  /usr/bin/stat -f '%d:%i' "$1" 2>/dev/null || true
}
restore_link() { # LINK PREVIOUS_TARGET
  if [ -n "$2" ]; then
    /bin/ln -sfn "$2" "$1" 2>/dev/null || true
  else
    rm -f "${1:?}" 2>/dev/null || true
  fi
}
# Undoes an unfinished swap: removes the new version and links, and puts the old version back.
rollback() {
  if [ "$SWAPPING" -eq 1 ]; then
    # The new version goes back to the work folder. Any other folder now there is not ours to delete.
    if [ ! -e "$STAGED_ROOT" ] && [ -e "$INSTALL_ROOT" ]; then
      if [ "$(identity "$INSTALL_ROOT")" != "$STAGED_ID" ] || ! rename_folder "$INSTALL_ROOT" "$STAGED_ROOT"; then
        echo "Another folder is now at the install location. It was left unchanged." >&2
      fi
    fi
    if [ -e "$BACKUP_ROOT" ] && ! rename_folder "$BACKUP_ROOT" "$INSTALL_ROOT"; then
      echo "The previous version could not be put back. It is in a .ai-env-optimizer-install folder next to the install location." >&2
      return 1
    fi
    restore_link "$CANONICAL_LINK" "$CANONICAL_LINK_TARGET"
    restore_link "$LEGACY_LINK" "$LEGACY_LINK_TARGET"
    SWAPPING=0
  fi
}
cleanup() {
  # The work directory holds the previous version, so it stays if that cannot be put back.
  rollback || return
  rm -rf "${TEMP_DIR:?}" 2>/dev/null || true
  [ -z "$WORK_DIR" ] || rm -rf "${WORK_DIR:?}" 2>/dev/null ||
    echo "Old files remain in a .ai-env-optimizer-install folder next to the install location. Check their permissions, then delete it." >&2
}
# Only standard locations are shown; a custom path can contain a private name.
display() {
  case "$1" in
    "$HOME/.local/bin/ai-env-optimizer"|"$HOME/.local/bin/ai-optimizer") printf '~%s' "${1#"$HOME"}" ;;
    *) printf 'the custom location you chose (%s)' "$2" ;;
  esac
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "$INSTALL_ROOT" = / ] || [ "$INSTALL_ROOT" -ef "$HOME" ]; then
  echo "Refusing unsafe install root." >&2
  exit 1
fi
if [ -L "$INSTALL_ROOT" ]; then
  echo "Refusing to use a symlinked install root." >&2
  exit 1
fi
for state in "$BIN_DIR" "$DATA_DIR" "$CANONICAL_DATA_DIR" "$LEGACY_DATA_DIR"; do
  if inside_install_root "$state"; then
    echo "The command and data folders must be outside the installation folder, which every upgrade replaces." >&2
    echo "Choose another location, or move the data folder first." >&2
    exit 1
  fi
done

# curl names the server in its own errors, and a mirror's name can be private.
for file in "$ARCHIVE" "$ARCHIVE.sha256"; do
  curl -fsL --retry 2 --connect-timeout 10 "$RELEASE_BASE/$file" -o "$TEMP_DIR/$file" || {
    echo "Downloading $file failed (curl exit $?). Check the version number and your connection." >&2
    exit 1
  }
done

# Only the hash is used, because a checksum file can name a file other than the archive.
EXPECTED="$({ head -n 1 "$TEMP_DIR/$ARCHIVE.sha256" | cut -d ' ' -f 1; } 2>/dev/null || true)"
ACTUAL="$({ shasum -a 256 < "$TEMP_DIR/$ARCHIVE" | cut -d ' ' -f 1; } 2>/dev/null || true)"
[ "${#ACTUAL}" -eq 64 ] && [ "$ACTUAL" = "$EXPECTED" ] || {
  echo "The release archive does not match its checksum. Nothing was changed." >&2
  exit 1
}
echo "$ARCHIVE: checksum OK"

while IFS= read -r entry; do
  case "$entry" in
    "ai-env-optimizer-${VERSION}"|"ai-env-optimizer-${VERSION}/"|"ai-env-optimizer-${VERSION}/"*) ;;
    *)
      echo "Release archive contains an unexpected path." >&2
      exit 1
      ;;
  esac
  case "/$entry/" in
    *"/../"*)
      echo "Release archive contains parent traversal." >&2
      exit 1
      ;;
  esac
done < <(tar -tzf "$TEMP_DIR/$ARCHIVE")

tar -xzf "$TEMP_DIR/$ARCHIVE" -C "$TEMP_DIR"
SOURCE_ROOT="$TEMP_DIR/ai-env-optimizer-${VERSION}"
[ ! -L "$SOURCE_ROOT" ] || {
  echo "Release root must not be a symlink." >&2
  exit 1
}
[ -x "$SOURCE_ROOT/bin/ai-env-optimizer" ] || {
  echo "Release archive is missing bin/ai-env-optimizer." >&2
  exit 1
}

ACTUAL_VERSION="$(/usr/bin/ruby "$SOURCE_ROOT/bin/ai-env-optimizer" version)"
[ "$ACTUAL_VERSION" = "ai-env-optimizer $VERSION" ] || {
  echo "Release version validation failed." >&2
  exit 1
}

refuse_unowned_root() {
  echo "Refusing to replace a directory not owned by AI Environment Optimizer." >&2
  exit 1
}
if [ -e "$INSTALL_ROOT" ]; then
  owned_root "$INSTALL_ROOT" || refuse_unowned_root
fi

mkdir -p "$(dirname "$INSTALL_ROOT")" "$BIN_DIR" 2>/dev/null || {
  echo "The install or command folder could not be created. Check that you can write to both locations." >&2
  exit 1
}

CANONICAL_LINK="$BIN_DIR/ai-env-optimizer"
LEGACY_LINK="$BIN_DIR/ai-optimizer"
validate_existing_link() {
  link_path="$1"
  shift
  if [ -e "$link_path" ] || [ -L "$link_path" ]; then
    [ -L "$link_path" ] || {
      echo "Refusing to replace unrelated $(display "$link_path" command)." >&2
      exit 1
    }
    link_target="$(readlink "$link_path")"
    for expected_target in "$@"; do
      [ "$link_target" != "$expected_target" ] || return 0
    done
    echo "Refusing to replace unrelated $(display "$link_path" command)." >&2
    exit 1
  fi
}
validate_existing_link "$CANONICAL_LINK" "$INSTALL_ROOT/bin/ai-env-optimizer"
validate_existing_link "$LEGACY_LINK" \
  "$INSTALL_ROOT/bin/ai-env-optimizer" \
  "$INSTALL_ROOT/bin/ai-optimizer"

# Empty when there was no link. An older version's links can have other targets.
CANONICAL_LINK_TARGET="$(readlink "$CANONICAL_LINK" || true)"
LEGACY_LINK_TARGET="$(readlink "$LEGACY_LINK" || true)"

# A new directory next to the install root: nothing that already exists is reused or removed.
stage_failed() {
  echo "The new version could not be prepared next to the install location. Check that you can write there." >&2
  exit 1
}
WORK_DIR="$(mktemp -d "$(dirname "$INSTALL_ROOT")/.ai-env-optimizer-install.XXXXXX" 2>/dev/null)" || stage_failed
STAGED_ROOT="$WORK_DIR/new"
BACKUP_ROOT="$WORK_DIR/previous"
mv "$SOURCE_ROOT" "$STAGED_ROOT" 2>/dev/null || stage_failed
printf 'owner=ai-env-optimizer\nversion=%s\n' "$VERSION" > "$STAGED_ROOT/.ai-env-optimizer-install"
STAGED_ID="$(identity "$STAGED_ROOT")"

SWAPPING=1
if [ -e "$INSTALL_ROOT" ]; then
  rename_folder "$INSTALL_ROOT" "$BACKUP_ROOT" || {
    echo "The previous version could not be moved aside; nothing was changed." >&2
    exit 1
  }
  # Another process may have created or replaced this folder since the first check.
  owned_root "$BACKUP_ROOT" || refuse_unowned_root
fi
if ! rename_folder "$STAGED_ROOT" "$INSTALL_ROOT"; then
  echo "Install swap failed; any previous version was restored." >&2
  exit 1
fi
if ! ln -sfn "$INSTALL_ROOT/bin/ai-env-optimizer" "$CANONICAL_LINK" 2>/dev/null ||
   ! ln -sfn "$INSTALL_ROOT/bin/ai-env-optimizer" "$LEGACY_LINK" 2>/dev/null; then
  echo "Command links failed; any previous version was restored." >&2
  exit 1
fi
SWAPPING=0

echo "Installed AI Environment Optimizer $VERSION."
echo "Run: ai-env-optimizer setup"
case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *)
    echo "Add AI Environment Optimizer to zsh PATH:"
    if [ "$BIN_DIR" = "$HOME/.local/bin" ]; then
      echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zshrc"
    else
      echo "  add the command directory you chose to PATH in ~/.zshrc"
    fi
    ;;
esac
