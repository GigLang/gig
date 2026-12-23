#!/usr/bin/env sh
# Build all OS packages and package-manager manifests from prebuilt Gig target bundles:
#   1. Debian/Ubuntu (.deb)
#   2. Canonical Snap (.snap)
#   3. Flatpak (.flatpak + Flathub manifest)
#   4. Red Hat / Fedora / RHEL (.rpm)
#   5. Windows Installer (.msi)
#   6. Windows Package Manager / WinGet (GigLang.Gig*.yaml)
#   7. macOS Installer (.pkg)
#   8. Homebrew Formula (gig.rb)
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1)}"
export GIG_VERSION="$VERSION"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
export RELEASE_DIR

mkdir -p "$RELEASE_DIR"

echo "==> [1/8] Building Debian (.deb) packages..."
sh "$REPO_ROOT/packaging/debian/build-deb.sh"

echo "==> [2/8] Building Snap (.snap) packages..."
sh "$REPO_ROOT/packaging/snap/build-snap.sh"

echo "==> [3/8] Building Flatpak (.flatpak) bundles..."
sh "$REPO_ROOT/packaging/flatpak/build-flatpak.sh"

echo "==> [4/8] Building Red Hat (.rpm) packages..."
sh "$REPO_ROOT/packaging/redhat/build-rpm.sh"

echo "==> [5/8] Building Windows (.msi) installers..."
sh "$REPO_ROOT/packaging/windows/msi/build-msi.sh"

echo "==> [6/8] Generating WinGet (Windows Package Manager) manifests..."
sh "$REPO_ROOT/packaging/winget/generate-manifests.sh"

echo "==> [7/8] Building macOS (.pkg) installers..."
sh "$REPO_ROOT/packaging/macos/build-pkg.sh"

echo "==> [8/8] Generating Homebrew formula (gig.rb)..."
sh "$REPO_ROOT/packaging/homebrew/generate-formula.sh"

echo "==> Writing consolidated SHA256SUMS..."
(
  cd "$RELEASE_DIR"
  rm -f SHA256SUMS
  if command -v sha256sum >/dev/null 2>&1; then
    find . -maxdepth 1 -type f \
      ! -name '*.sha256' \
      ! -name 'SHA256SUMS' \
      ! -name 'RELEASE_NOTES.md' \
      -printf '%f\n' | LC_ALL=C sort | xargs sha256sum > SHA256SUMS
  else
    find . -maxdepth 1 -type f \
      ! -name '*.sha256' \
      ! -name 'SHA256SUMS' \
      ! -name 'RELEASE_NOTES.md' \
      | sed 's|^\./||' | LC_ALL=C sort | xargs shasum -a 256 > SHA256SUMS
  fi
)

echo "==> All release packages and manifests are ready in $RELEASE_DIR"
