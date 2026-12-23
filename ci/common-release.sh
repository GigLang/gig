#!/usr/bin/env sh
# Shared release build helper for Gig target archives.
# Expects GIG_TARGET (e.g. x86_64-linux-musl) and ARCHIVE_ID (e.g. x86_64-linux).

set -eu

if [ -z "${GIG_TARGET:-}" ] || [ -z "${ARCHIVE_ID:-}" ]; then
  echo "error: GIG_TARGET and ARCHIVE_ID must be set before sourcing common-release.sh" >&2
  exit 1
fi

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
ZIG="${ZIG:-$(command -v zig || true)}"
if [ -z "$ZIG" ]; then
  echo "error: host 'zig' compiler (0.17.1+) not found in PATH" >&2
  exit 1
fi

if [ -z "${GIG_VERSION:-}" ]; then
  GIG_VERSION="$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1)"
fi
if [ -z "$GIG_VERSION" ]; then
  echo "error: unable to determine GIG_VERSION from build.zig.zon" >&2
  exit 1
fi

MCPU="${MCPU:-baseline}"
OPTIMIZE="${OPTIMIZE:-ReleaseFast}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$GIG_VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
STAGE_ROOT="$BUILD_ROOT/$ARCHIVE_ID"
BUNDLE_NAME="gig-$ARCHIVE_ID-$GIG_VERSION"
PREFIX_DIR="$STAGE_ROOT/$BUNDLE_NAME"
LOCAL_CACHE_DIR="$STAGE_ROOT/.zig-cache"
GLOBAL_CACHE_DIR="${GIG_ZIG_GLOBAL_CACHE_DIR:-$STAGE_ROOT/.zig-global-cache}"

if [ -z "${JOBS:-}" ]; then
  JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
fi

mkdir -p "$RELEASE_DIR" "$STAGE_ROOT"
rm -rf "$PREFIX_DIR"

HOST_OS="$(uname -s 2>/dev/null || echo unknown)"
HOST_ARCH="$(uname -m 2>/dev/null || echo unknown)"

EXTRA_STEPS=""
if [ "$ARCHIVE_ID" = "x86_64-linux" ] && [ "$HOST_OS" = "Linux" ] && [ "$HOST_ARCH" = "x86_64" ]; then
  EXTRA_STEPS="gigc"
fi

echo "==> Building $BUNDLE_NAME (target=$GIG_TARGET, cpu=$MCPU, optimize=$OPTIMIZE)..."
export ZIG_GLOBAL_CACHE_DIR="$GLOBAL_CACHE_DIR"
# shellcheck disable=SC2086
"$ZIG" build install $EXTRA_STEPS \
  --prefix "$PREFIX_DIR" \
  --cache-dir "$LOCAL_CACHE_DIR" \
  -Dtarget="$GIG_TARGET" \
  -Dcpu="$MCPU" \
  -Doptimize="$OPTIMIZE" \
  -Dstrip \
  -Dflat \
  -Dversion-string="$GIG_VERSION" \
  -j"$JOBS"

if [ -f "$PREFIX_DIR/gigc" ] && command -v strip >/dev/null 2>&1; then
  strip "$PREFIX_DIR/gigc" || true
fi

# Native smoke-verification when building for the current host
if [ "$ARCHIVE_ID" = "x86_64-linux" ] && [ "$HOST_OS" = "Linux" ] && [ "$HOST_ARCH" = "x86_64" ]; then
  GOT_VER="$("$PREFIX_DIR/gig" version)"
  if [ "$GOT_VER" != "$GIG_VERSION" ]; then
    echo "error: built gig reported version '$GOT_VER', expected '$GIG_VERSION'" >&2
    exit 1
  fi
  if [ -x "$PREFIX_DIR/gigc" ]; then
    GOT_GIGC_VER="$("$PREFIX_DIR/gigc" version)"
    if [ "$GOT_GIGC_VER" != "$GIG_VERSION" ]; then
      echo "error: built gigc reported version '$GOT_GIGC_VER', expected '$GIG_VERSION'" >&2
      exit 1
    fi
  fi
  if [ "${RUN_TESTS:-0}" = "1" ]; then
    echo "==> Running native compiler & language verification suites..."
    (cd "$REPO_ROOT" && "$ZIG" build test-compiler-gig test-gig -Dno-lib -Dversion-string="$GIG_VERSION" -j"$JOBS")
  fi
fi

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$(dirname "$1")" && sha256sum "$(basename "$1")" > "$(basename "$1").sha256")
  elif command -v shasum >/dev/null 2>&1; then
    (cd "$(dirname "$1")" && shasum -a 256 "$(basename "$1")" > "$(basename "$1").sha256")
  fi
}

case "$ARCHIVE_ID" in
  *-windows)
    ARCHIVE_PATH="$RELEASE_DIR/$BUNDLE_NAME.zip"
    rm -f "$ARCHIVE_PATH" "$ARCHIVE_PATH.sha256"
    (cd "$STAGE_ROOT" && zip -rq "$ARCHIVE_PATH" "$BUNDLE_NAME")
    ;;
  *)
    ARCHIVE_PATH="$RELEASE_DIR/$BUNDLE_NAME.tar.xz"
    rm -f "$ARCHIVE_PATH" "$ARCHIVE_PATH.sha256"
    if tar --version 2>/dev/null | grep -q "GNU tar"; then
      tar -C "$STAGE_ROOT" --sort=name --owner=0 --group=0 --numeric-owner -cf - "$BUNDLE_NAME" \
        | xz -T0 -6 > "$ARCHIVE_PATH"
    else
      tar -C "$STAGE_ROOT" -cf - "$BUNDLE_NAME" | xz -T0 -6 > "$ARCHIVE_PATH"
    fi
    ;;
esac

sha256_file "$ARCHIVE_PATH"
echo "==> Produced $ARCHIVE_PATH"
