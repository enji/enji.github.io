#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SITE_REPO="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"

DEFAULT_JEKT_REPO="${HOME:-}/ai/jekt"
DEFAULT_BOOK_DIR="${SITE_REPO}/books/jekt"

JEKT_REPO=""
BOOK_DIR=""
BUILD_DIR=""
SKIP_BUILD=0
ALLOW_DIRTY=0
DRY_RUN=0

STAGE_DIR=""
BACKUP_PARENT=""
COMMIT_STAGE=""
TARGET_SRC=""
MOVED_OLD=0
MOVED_NEW=0
COMMITTED=0

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

usage() {
  cat <<EOF
Usage: $(basename -- "${BASH_SOURCE[0]}") [OPTIONS] [JEKT_REPO]

Sync <JEKT_REPO>/docs into <BOOK_DIR>/src, run mdbook build, and update
.jekt-docs-commit. Rolls back src/ if replacement or mdbook build fails.

Options:
  -j, --jekt-repo PATH   Path to the jekt repository (default: ${DEFAULT_JEKT_REPO})
  -b, --book-dir PATH    Path to the mdBook directory containing book.toml
                         (default: ${DEFAULT_BOOK_DIR})
  -d, --build-dir PATH   Override mdBook output directory (passed to mdbook -d)
      --skip-build       Sync files and .jekt-docs-commit without running mdbook build
      --allow-dirty      Allow uncommitted changes under <JEKT_REPO>/docs
                         (appends "-dirty" to .jekt-docs-commit)
  -n, --dry-run          Validate inputs and show planned actions without changes
  -h, --help             Show this help and exit

Arguments:
  JEKT_REPO              Optional shortcut for --jekt-repo
EOF
}

require_value() {
  local opt="$1"
  if [[ $# -lt 2 || -z "$2" ]]; then
    die "option ${opt} requires a non-empty argument"
  fi
}

cleanup() {
  local rc=$?
  set +e

  if [[ "$COMMITTED" -eq 0 && ("$MOVED_OLD" -eq 1 || "$MOVED_NEW" -eq 1) ]]; then
    warn "Sync failed (exit ${rc}); rolling back ${TARGET_SRC}."
    if [[ "$MOVED_NEW" -eq 1 && -n "$TARGET_SRC" && (-e "$TARGET_SRC" || -L "$TARGET_SRC") ]]; then
      rm -rf -- "$TARGET_SRC"
    fi
    if [[ "$MOVED_OLD" -eq 1 && -n "$BACKUP_PARENT" && -e "$BACKUP_PARENT/src" ]]; then
      if ! mv -- "$BACKUP_PARENT/src" "$TARGET_SRC"; then
        warn "Rollback failed; previous src preserved at ${BACKUP_PARENT}/src"
        BACKUP_PARENT=""
      fi
    fi
  fi

  if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
    rm -rf -- "$STAGE_DIR"
  fi
  if [[ -n "$COMMIT_STAGE" && -e "$COMMIT_STAGE" ]]; then
    rm -f -- "$COMMIT_STAGE"
  fi
  if [[ -n "$BACKUP_PARENT" && -d "$BACKUP_PARENT" ]]; then
    rm -rf -- "$BACKUP_PARENT"
  fi

  exit "$rc"
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
  -j | --jekt-repo)
    require_value "$@"
    [[ -z "$JEKT_REPO" ]] || die "JEKT_REPO specified more than once"
    JEKT_REPO="$2"
    shift 2
    ;;
  -b | --book-dir)
    require_value "$@"
    [[ -z "$BOOK_DIR" ]] || die "--book-dir specified more than once"
    BOOK_DIR="$2"
    shift 2
    ;;
  -d | --build-dir)
    require_value "$@"
    [[ -z "$BUILD_DIR" ]] || die "--build-dir specified more than once"
    BUILD_DIR="$2"
    shift 2
    ;;
  --skip-build)
    SKIP_BUILD=1
    shift
    ;;
  --allow-dirty)
    ALLOW_DIRTY=1
    shift
    ;;
  -n | --dry-run)
    DRY_RUN=1
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  --)
    shift
    while [[ $# -gt 0 ]]; do
      [[ -z "$JEKT_REPO" ]] || die "unexpected extra argument: $1"
      JEKT_REPO="$1"
      shift
    done
    ;;
  -*)
    die "unknown option: $1 (use --help for usage)"
    ;;
  *)
    [[ -z "$JEKT_REPO" ]] || die "unexpected extra argument: $1"
    JEKT_REPO="$1"
    shift
    ;;
  esac
done

JEKT_REPO="${JEKT_REPO:-$DEFAULT_JEKT_REPO}"
BOOK_DIR="${BOOK_DIR:-$DEFAULT_BOOK_DIR}"

[[ -n "$JEKT_REPO" ]] || die "JEKT_REPO path is empty"
[[ -d "$JEKT_REPO" ]] || die "jekt repository not found: ${JEKT_REPO}"
[[ -d "$BOOK_DIR" ]] || die "mdBook directory not found: ${BOOK_DIR}"

JEKT_REPO="$(cd -- "$JEKT_REPO" && pwd -P)"
BOOK_DIR="$(cd -- "$BOOK_DIR" && pwd -P)"

DOCS_SRC="${JEKT_REPO}/docs"
TARGET_SRC="${BOOK_DIR}/src"
COMMIT_FILE="${BOOK_DIR}/.jekt-docs-commit"

# Validate source repository and target book structure before mutating anything.
[[ -d "$DOCS_SRC" ]] || die "docs directory not found: ${DOCS_SRC}"
[[ -f "${DOCS_SRC}/SUMMARY.md" ]] || die "missing SUMMARY.md in ${DOCS_SRC}"
[[ -f "${BOOK_DIR}/book.toml" ]] || die "missing book.toml in ${BOOK_DIR}"
git -C "$JEKT_REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
  die "not a git repository: ${JEKT_REPO}"

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  command -v mdbook >/dev/null 2>&1 ||
    die "mdbook not found in PATH (install mdbook or pass --skip-build)"
fi

# Guard against dangerous target paths or symlinked src/.
[[ ! -L "$TARGET_SRC" ]] || die "refusing to replace symlink: ${TARGET_SRC}"
[[ "$(basename -- "$TARGET_SRC")" == "src" ]] || die "unexpected target path: ${TARGET_SRC}"
for forbidden in "/" "${HOME:-/}" "$SITE_REPO" "$BOOK_DIR" "$JEKT_REPO" "$DOCS_SRC"; do
  [[ "$TARGET_SRC" != "$forbidden" ]] || die "refusing unsafe target path: ${TARGET_SRC}"
done

# Resolve commit hash and guard against uncommitted changes under docs/.
SHORT_COMMIT="$(git -C "$JEKT_REPO" rev-parse --short HEAD)"
DOCS_DIRTY="$(git -C "$JEKT_REPO" status --porcelain -- docs)"
COMMIT_STAMP="$SHORT_COMMIT"

if [[ -n "$DOCS_DIRTY" ]]; then
  if [[ "$ALLOW_DIRTY" -eq 1 ]]; then
    warn "uncommitted changes detected under ${DOCS_SRC}; recording ${SHORT_COMMIT}-dirty"
    COMMIT_STAMP="${SHORT_COMMIT}-dirty"
  else
    printf '%s\n' "$DOCS_DIRTY" >&2
    die "uncommitted changes under ${DOCS_SRC} (commit them or pass --allow-dirty)"
  fi
fi

SRC_COUNT="$(find "$DOCS_SRC" -type f | wc -l | tr -d '[:space:]')"

printf 'Source docs:  %s (%s files)\n' "$DOCS_SRC" "$SRC_COUNT"
printf 'Source rev:   %s\n' "$COMMIT_STAMP"
printf 'Target src:   %s\n' "$TARGET_SRC"
printf 'Commit file:  %s\n' "$COMMIT_FILE"
if [[ "$SKIP_BUILD" -eq 1 ]]; then
  printf 'mdBook build: skipped\n'
elif [[ -n "$BUILD_DIR" ]]; then
  printf 'mdBook build: mdbook build %s -d %s\n' "$BOOK_DIR" "$BUILD_DIR"
else
  printf 'mdBook build: mdbook build %s\n' "$BOOK_DIR"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  printf '\n[dry-run] Files that would be synced:\n'
  find "$DOCS_SRC" -type f | sed "s|^${DOCS_SRC}/|  |" | LC_ALL=C sort
  printf '[dry-run] No files were modified.\n'
  exit 0
fi

# Stage copy on the same filesystem as TARGET_SRC for atomic swap.
STAGE_DIR="$(mktemp -d "${BOOK_DIR}/.src-stage.XXXXXX")"
cp -a -- "${DOCS_SRC}/." "$STAGE_DIR/"
[[ -f "${STAGE_DIR}/SUMMARY.md" ]] || die "staged copy is missing SUMMARY.md"

# Move existing src/ into a private temp parent so rollback cannot nest directories.
if [[ -e "$TARGET_SRC" ]]; then
  BACKUP_PARENT="$(mktemp -d "${BOOK_DIR}/.src-bak.XXXXXX")"
  mv -- "$TARGET_SRC" "${BACKUP_PARENT}/src"
  MOVED_OLD=1
fi

mv -- "$STAGE_DIR" "$TARGET_SRC"
MOVED_NEW=1
STAGE_DIR=""

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  if [[ -n "$BUILD_DIR" ]]; then
    mdbook build "$BOOK_DIR" -d "$BUILD_DIR"
  else
    mdbook build "$BOOK_DIR"
  fi
fi

# Update .jekt-docs-commit atomically only after build succeeds.
COMMIT_STAGE="$(mktemp "${BOOK_DIR}/.jekt-docs-commit.XXXXXX")"
printf '%s\n' "$COMMIT_STAMP" >"$COMMIT_STAGE"
chmod 0644 -- "$COMMIT_STAGE"
mv -f -- "$COMMIT_STAGE" "$COMMIT_FILE"
COMMIT_STAGE=""
COMMITTED=1

SYNCED_COUNT="$(find "$TARGET_SRC" -type f | wc -l | tr -d '[:space:]')"
printf '\nSynced %s files (rev %s):\n' "$SYNCED_COUNT" "$COMMIT_STAMP"
find "$TARGET_SRC" -type f | sed "s|^${TARGET_SRC}/|  |" | LC_ALL=C sort

if [[ "$SKIP_BUILD" -eq 0 ]]; then
  printf '\nPreview locally (when built to %s/jekt):\n' "$SITE_REPO"
  printf '  cd %q && python3 -m http.server 8000\n' "$SITE_REPO"
  printf '  Open: http://localhost:8000/jekt/\n'
fi
