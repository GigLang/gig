#!/usr/bin/env sh
# Generate Homebrew formula (Formula/gig.rb) with verified SHA256 hashes
# for macOS (Apple Silicon + Intel) and Linux (ARM64 + x86_64) release archives.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.gig.zon" | head -n 1)}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
RELEASE_BASE_URL="${RELEASE_BASE_URL:-https://github.com/GigLang/gig/releases/download/v$VERSION}"

sha256_of() {
  if [ ! -f "$1" ]; then
    echo "error: missing expected release archive: $1" >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

SHA_MAC_ARM="$(sha256_of "$RELEASE_DIR/gig-aarch64-macos-$VERSION.tar.xz")"
SHA_MAC_X64="$(sha256_of "$RELEASE_DIR/gig-x86_64-macos-$VERSION.tar.xz")"
SHA_LIN_ARM="$(sha256_of "$RELEASE_DIR/gig-aarch64-linux-$VERSION.tar.xz")"
SHA_LIN_X64="$(sha256_of "$RELEASE_DIR/gig-x86_64-linux-$VERSION.tar.xz")"

FORMULA_DIR="$REPO_ROOT/packaging/homebrew/Formula"
mkdir -p "$FORMULA_DIR" "$RELEASE_DIR"

sed \
  -e "s|@VERSION@|$VERSION|g" \
  -e "s|@RELEASE_BASE_URL@|$RELEASE_BASE_URL|g" \
  -e "s|@SHA256_AARCH64_MACOS@|$SHA_MAC_ARM|g" \
  -e "s|@SHA256_X86_64_MACOS@|$SHA_MAC_X64|g" \
  -e "s|@SHA256_AARCH64_LINUX@|$SHA_LIN_ARM|g" \
  -e "s|@SHA256_X86_64_LINUX@|$SHA_LIN_X64|g" \
  "$REPO_ROOT/packaging/homebrew/gig.rb.in" > "$FORMULA_DIR/gig.rb"

cp -f "$FORMULA_DIR/gig.rb" "$RELEASE_DIR/gig.rb"
if command -v sha256sum >/dev/null 2>&1; then
  (cd "$RELEASE_DIR" && sha256sum "gig.rb" > "gig.rb.sha256")
else
  (cd "$RELEASE_DIR" && shasum -a 256 "gig.rb" > "gig.rb.sha256")
fi

echo "==> Generated $FORMULA_DIR/gig.rb and copied to $RELEASE_DIR/gig.rb"
