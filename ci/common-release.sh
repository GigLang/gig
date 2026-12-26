#!/usr/bin/env sh
# Shared release build helper for Gig target archives.
# Expects GIG_TARGET (e.g. x86_64-linux-musl) and ARCHIVE_ID (e.g. x86_64-linux).

set -eu

if [ -z "${GIG_TARGET:-}" ] || [ -z "${ARCHIVE_ID:-}" ]; then
  echo "error: GIG_TARGET and ARCHIVE_ID must be set before sourcing common-release.sh" >&2
  exit 1
fi

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
CC_BIN="${CC:-cc}"

if [ -z "${GIG_VERSION:-}" ]; then
  GIG_VERSION="$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.gig.zon" | head -n 1)"
fi
if [ -z "$GIG_VERSION" ]; then
  echo "error: unable to determine GIG_VERSION from build.gig.zon" >&2
  exit 1
fi

RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$GIG_VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
STAGE_ROOT="$BUILD_ROOT/$ARCHIVE_ID"
BUNDLE_NAME="gig-$ARCHIVE_ID-$GIG_VERSION"
PREFIX_DIR="$STAGE_ROOT/$BUNDLE_NAME"
CMAKE_BUILD_DIR="$STAGE_ROOT/cmake-build"

if [ -z "${JOBS:-}" ]; then
  JOBS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
fi

mkdir -p "$RELEASE_DIR" "$STAGE_ROOT"
rm -rf "$PREFIX_DIR" "$CMAKE_BUILD_DIR"

HOST_OS="$(uname -s 2>/dev/null || echo unknown)"
HOST_ARCH="$(uname -m 2>/dev/null || echo unknown)"

case "$HOST_OS" in
  Linux) HOST_OS_NORM="linux" ;;
  Darwin) HOST_OS_NORM="macos" ;;
  FreeBSD) HOST_OS_NORM="freebsd" ;;
  NetBSD) HOST_OS_NORM="netbsd" ;;
  OpenBSD) HOST_OS_NORM="openbsd" ;;
  MINGW*|MSYS*|CYGWIN*) HOST_OS_NORM="windows" ;;
  *) HOST_OS_NORM="$(printf '%s' "$HOST_OS" | tr '[:upper:]' '[:lower:]')" ;;
esac

case "$HOST_ARCH" in
  amd64|x64) HOST_ARCH_NORM="x86_64" ;;
  arm64) HOST_ARCH_NORM="aarch64" ;;
  *) HOST_ARCH_NORM="$HOST_ARCH" ;;
esac

TARGET_ARCH="${GIG_TARGET%%-*}"
_target_rest="${GIG_TARGET#*-}"
TARGET_OS="${_target_rest%%-*}"
TARGET_ABI="${_target_rest#*-}"

IS_NATIVE=0
if [ "$TARGET_OS" = "$HOST_OS_NORM" ] && [ "$TARGET_ARCH" = "$HOST_ARCH_NORM" ]; then
  IS_NATIVE=1
fi

set -- \
  -B "$CMAKE_BUILD_DIR" \
  -S "$REPO_ROOT" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PREFIX_DIR" \
  -DGIG_HOST_TARGET="$ARCHIVE_ID" \
  -DGIG_FLAT=ON

if [ "$IS_NATIVE" = "0" ]; then
  case "$TARGET_OS" in
    linux) CMAKE_SYS_NAME="Linux" ;;
    macos) CMAKE_SYS_NAME="Darwin" ;;
    windows) CMAKE_SYS_NAME="Windows" ;;
    freebsd) CMAKE_SYS_NAME="FreeBSD" ;;
    netbsd) CMAKE_SYS_NAME="NetBSD" ;;
    openbsd) CMAKE_SYS_NAME="OpenBSD" ;;
    *) CMAKE_SYS_NAME="$TARGET_OS" ;;
  esac
  set -- "$@" \
    -DCMAKE_SYSTEM_NAME="$CMAKE_SYS_NAME" \
    -DCMAKE_SYSTEM_PROCESSOR="$TARGET_ARCH"

  if [ -z "${CC:-}" ]; then
    if [ "$TARGET_OS" = "linux" ] && command -v "${TARGET_ARCH}-linux-musl-gcc" >/dev/null 2>&1; then
      CC_BIN="${TARGET_ARCH}-linux-musl-gcc"
    elif [ "$TARGET_OS" = "linux" ] && command -v "${TARGET_ARCH}-linux-gnu-gcc" >/dev/null 2>&1; then
      CC_BIN="${TARGET_ARCH}-linux-gnu-gcc"
    elif [ "$TARGET_OS" = "windows" ] && command -v "${TARGET_ARCH}-w64-mingw32-gcc" >/dev/null 2>&1; then
      CC_BIN="${TARGET_ARCH}-w64-mingw32-gcc"
    elif [ "$TARGET_OS" = "windows" ] && command -v "${TARGET_ARCH}-w64-mingw32-clang" >/dev/null 2>&1; then
      CC_BIN="${TARGET_ARCH}-w64-mingw32-clang"
    elif command -v clang >/dev/null 2>&1; then
      CC_BIN="clang"
      if [ -n "$TARGET_ABI" ] && [ "$TARGET_ABI" != "none" ]; then
        set -- "$@" -DCMAKE_C_COMPILER_TARGET="${TARGET_ARCH}-${TARGET_OS}-${TARGET_ABI}"
      else
        set -- "$@" -DCMAKE_C_COMPILER_TARGET="${TARGET_ARCH}-${TARGET_OS}"
      fi
    fi
  fi
fi

if [ "$ARCHIVE_ID" = "x86_64-linux" ] && [ "$IS_NATIVE" = "1" ]; then
  set -- "$@" -DGIG_BUILD_GIGC=ON
fi

set -- "$@" -DCMAKE_C_COMPILER="$CC_BIN"

echo "==> Building $BUNDLE_NAME for $GIG_TARGET via C-only 64-shard bootstrap (CC=$CC_BIN, jobs=$JOBS)..."
cmake "$@"
cmake --build "$CMAKE_BUILD_DIR" -j"$JOBS"
cmake --install "$CMAKE_BUILD_DIR"

if command -v strip >/dev/null 2>&1 && [ "$IS_NATIVE" = "1" ]; then
  for _bin in "$PREFIX_DIR/gig" "$PREFIX_DIR/gigc"; do
    if [ -f "$_bin" ]; then
      strip "$_bin" || true
    fi
  done
fi

# Native smoke-verification when building for the current host
if [ "$IS_NATIVE" = "1" ] && [ -x "$PREFIX_DIR/gig" ]; then
  GOT_VER="$("$PREFIX_DIR/gig" version)"
  if [ "$GOT_VER" != "$GIG_VERSION" ]; then
    echo "error: built gig reported version '$GOT_VER', expected '$GIG_VERSION'" >&2
    exit 1
  fi
  if [ "${RUN_TESTS:-0}" = "1" ]; then
    echo "==> Running native CTest verification suites..."
    ctest --test-dir "$CMAKE_BUILD_DIR" --output-on-failure -j"$JOBS"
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
