#!/usr/bin/env sh
# Generate WinGet (Windows Package Manager) multi-file manifests for Gig.
# WinGet (`winget install GigLang.Gig`) is Microsoft's official built-in
# package manager shipped by default on Windows 10 and Windows 11.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.gig.zon" | head -n 1)}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
RELEASE_BASE_URL="${RELEASE_BASE_URL:-https://github.com/GigLang/gig/releases/download/v$VERSION}"
RELEASE_DATE="${RELEASE_DATE:-$(date -u +%Y-%m-%d)}"

if [ -n "${PKGTOOLS_ROOT:-}" ] && [ -d "$PKGTOOLS_ROOT/usr/bin" ]; then
  export PATH="$PKGTOOLS_ROOT/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$PKGTOOLS_ROOT/usr/lib/x86_64-linux-gnu:$PKGTOOLS_ROOT/usr/lib:${LD_LIBRARY_PATH:-}"
fi

X64_MSI="$RELEASE_DIR/gig-${VERSION}-x86_64.msi"
ARM64_MSI="$RELEASE_DIR/gig-${VERSION}-arm64.msi"

if [ ! -f "$X64_MSI" ] || [ ! -f "$ARM64_MSI" ]; then
  echo "error: expected built MSI installers at $X64_MSI and $ARM64_MSI" >&2
  exit 1
fi

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print toupper($1)}'
  else
    shasum -a 256 "$1" | awk '{print toupper($1)}'
  fi
}

product_code_of() {
  msi_file="$1"
  arch_tag="$2"
  if command -v msiinfo >/dev/null 2>&1; then
    pc="$(msiinfo export "$msi_file" Property 2>/dev/null | awk -F'\t' '$1=="ProductCode" {gsub(/\r/,"",$2); print $2}' | head -n 1 || true)"
    if [ -n "$pc" ]; then
      printf '%s\n' "$pc"
      return
    fi
  fi
  python3 - "$VERSION" "$arch_tag" <<'PY'
import sys, uuid
ns = uuid.UUID("8f6c2b40-5d91-4e2a-9b37-1a4e8c02d9f1")
print("{" + str(uuid.uuid5(ns, f"product:{sys.argv[1]}:{sys.argv[2]}")).upper() + "}")
PY
}

X64_SHA256="$(sha256_of "$X64_MSI")"
ARM64_SHA256="$(sha256_of "$ARM64_MSI")"
X64_PRODUCT_CODE="$(product_code_of "$X64_MSI" "x64")"
ARM64_PRODUCT_CODE="$(product_code_of "$ARM64_MSI" "arm64")"

MANIFEST_DIR="$REPO_ROOT/packaging/winget/manifests/g/GigLang/Gig/$VERSION"
mkdir -p "$MANIFEST_DIR" "$RELEASE_DIR"

cat > "$MANIFEST_DIR/GigLang.Gig.yaml" <<EOF
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.version.1.9.0.schema.json
PackageIdentifier: GigLang.Gig
PackageVersion: ${VERSION}
DefaultLocale: en-US
ManifestType: version
ManifestVersion: 1.9.0
EOF

cat > "$MANIFEST_DIR/GigLang.Gig.locale.en-US.yaml" <<EOF
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.defaultLocale.1.9.0.schema.json
PackageIdentifier: GigLang.Gig
PackageVersion: ${VERSION}
PackageLocale: en-US
Publisher: Gig Contributors
PublisherUrl: https://gig-lang.org
PublisherSupportUrl: https://github.com/GigLang/gig/issues
PackageName: Gig Programming Language
PackageUrl: https://gig-lang.org
License: MIT
LicenseUrl: https://github.com/GigLang/gig/blob/gig/LICENSE
ShortDescription: Memory-safe runtime-less systems programming language with coroutines
Description: >-
  Gig is a native, memory-safe systems programming language combining Zig's
  explicit comptime-driven design and zero runtime/GC overhead with compile-time
  verified affine/linear ownership (unique, move, with), deep immutability
  (freeze / frozen), lexical regions, checked local var bindings, structured
  stackful coroutines (scope / spawn / join), and guaranteed tail calls.
Moniker: gig
Tags:
  - compiler
  - coroutines
  - gig
  - memory-safety
  - programming-language
  - systems-programming
ReleaseNotesUrl: https://github.com/GigLang/gig/releases/tag/v${VERSION}
ManifestType: defaultLocale
ManifestVersion: 1.9.0
EOF

cat > "$MANIFEST_DIR/GigLang.Gig.installer.yaml" <<EOF
# yaml-language-server: \$schema=https://aka.ms/winget-manifest.installer.1.9.0.schema.json
PackageIdentifier: GigLang.Gig
PackageVersion: ${VERSION}
InstallerLocale: en-US
InstallerType: wix
Scope: machine
InstallModes:
  - interactive
  - silent
  - silentWithProgress
UpgradeBehavior: install
Commands:
  - gig
FileExtensions:
  - gig
  - zon
ReleaseDate: ${RELEASE_DATE}
AppsAndFeaturesEntries:
  - DisplayName: Gig Programming Language
    Publisher: Gig Contributors
    UpgradeCode: '{8F6C2B40-5D91-4E2A-9B37-1A4E8C02D9F1}'
Installers:
  - Architecture: x64
    InstallerUrl: ${RELEASE_BASE_URL}/gig-${VERSION}-x86_64.msi
    InstallerSha256: ${X64_SHA256}
    ProductCode: '${X64_PRODUCT_CODE}'
  - Architecture: arm64
    InstallerUrl: ${RELEASE_BASE_URL}/gig-${VERSION}-arm64.msi
    InstallerSha256: ${ARM64_SHA256}
    ProductCode: '${ARM64_PRODUCT_CODE}'
ManifestType: installer
ManifestVersion: 1.9.0
EOF

cp -f \
  "$MANIFEST_DIR/GigLang.Gig.yaml" \
  "$MANIFEST_DIR/GigLang.Gig.locale.en-US.yaml" \
  "$MANIFEST_DIR/GigLang.Gig.installer.yaml" \
  "$RELEASE_DIR/"

for f in GigLang.Gig.yaml GigLang.Gig.locale.en-US.yaml GigLang.Gig.installer.yaml; do
  (cd "$RELEASE_DIR" && sha256sum "$f" > "$f.sha256")
done

echo "==> Generated WinGet manifests in $MANIFEST_DIR and copied to $RELEASE_DIR"
