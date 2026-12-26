#!/usr/bin/env sh
# Build macOS .pkg installers (aarch64-macos and/or x86_64-macos).
# Uses native pkgbuild + productbuild on macOS, or mkflatpkg.py + xar on Linux cross-hosts.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.gig.zon" | head -n 1)}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
ARCHES="${MACOS_PKG_ARCHES:-aarch64 x86_64}"

if [ -n "${PKGTOOLS_ROOT:-}" ] && [ -d "$PKGTOOLS_ROOT/usr/bin" ]; then
  export PATH="$PKGTOOLS_ROOT/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$PKGTOOLS_ROOT/usr/lib/x86_64-linux-gnu:$PKGTOOLS_ROOT/usr/lib:${LD_LIBRARY_PATH:-}"
fi

mkdir -p "$RELEASE_DIR"

sha256_sidecar() {
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$(dirname "$1")" && sha256sum "$(basename "$1")" > "$(basename "$1").sha256")
  else
    (cd "$(dirname "$1")" && shasum -a 256 "$(basename "$1")" > "$(basename "$1").sha256")
  fi
}

build_one_pkg() {
  mac_arch="$1"
  case "$mac_arch" in
    aarch64|arm64)
      mac_arch="aarch64"
      archive_id="aarch64-macos"
      host_arch="arm64"
      ;;
    x86_64)
      archive_id="x86_64-macos"
      host_arch="x86_64"
      ;;
    *)
      echo "error: unsupported macOS architecture '$mac_arch'" >&2
      exit 1
      ;;
  esac

  bundle_dir="$BUILD_ROOT/$archive_id/gig-$archive_id-$VERSION"
  if [ ! -f "$bundle_dir/gig" ]; then
    echo "error: expected prebuilt macOS bundle at $bundle_dir (run ci/$archive_id-release.sh first)" >&2
    exit 1
  fi

  stage_dir="$BUILD_ROOT/pkg-macos-$mac_arch"
  payload_root="$stage_dir/root"
  scripts_dir="$stage_dir/scripts"
  resources_dir="$stage_dir/Resources"
  flat_dir="$stage_dir/flat"
  rm -rf "$stage_dir"
  mkdir -p \
    "$payload_root/usr/local/bin" \
    "$payload_root/usr/local/lib/gig" \
    "$payload_root/usr/local/share/man/man1" \
    "$payload_root/usr/local/share/doc/gig" \
    "$payload_root/private/etc/paths.d" \
    "$scripts_dir" \
    "$resources_dir" \
    "$flat_dir/Resources/en.lproj"

  install -m 0755 "$bundle_dir/gig" "$payload_root/usr/local/bin/gig"
  cp -a "$bundle_dir/lib/." "$payload_root/usr/local/lib/gig/"
  find "$payload_root/usr/local/lib/gig" -type d -exec chmod 0755 {} +
  find "$payload_root/usr/local/lib/gig" -type f -exec chmod 0644 {} +

  install -m 0644 "$REPO_ROOT/packaging/common/gig.1" "$payload_root/usr/local/share/man/man1/gig.1"
  install -m 0644 "$REPO_ROOT/LICENSE" "$payload_root/usr/local/share/doc/gig/LICENSE"
  install -m 0644 "$REPO_ROOT/README.md" "$payload_root/usr/local/share/doc/gig/README.md"
  printf '/usr/local/bin\n' > "$payload_root/private/etc/paths.d/gig"
  chmod 0644 "$payload_root/private/etc/paths.d/gig"

  install -m 0755 "$REPO_ROOT/packaging/macos/scripts/postinstall" "$scripts_dir/postinstall"
  sed "s/@VERSION@/$VERSION/g" "$REPO_ROOT/packaging/macos/welcome.html.in" > "$resources_dir/welcome.html"
  sed "s/@VERSION@/$VERSION/g" "$REPO_ROOT/packaging/macos/conclusion.html.in" > "$resources_dir/conclusion.html"
  install -m 0644 "$REPO_ROOT/LICENSE" "$resources_dir/LICENSE"

  out_pkg="$RELEASE_DIR/gig-${VERSION}-${mac_arch}-macos.pkg"
  rm -f "$out_pkg" "$out_pkg.sha256"

  if command -v pkgbuild >/dev/null 2>&1 && command -v productbuild >/dev/null 2>&1; then
    comp_pkg="$stage_dir/gig-component.pkg"
    pkgbuild \
      --root "$payload_root" \
      --scripts "$scripts_dir" \
      --identifier "org.giglang.pkg.gig" \
      --version "$VERSION" \
      --install-location "/" \
      "$comp_pkg"

    install_kb="$(du -sk "$payload_root" | awk '{print $1}')"
    sed \
      -e "s/@VERSION@/$VERSION/g" \
      -e "s/@HOST_ARCH@/$host_arch/g" \
      -e "s/@INSTALL_KB@/$install_kb/g" \
      "$REPO_ROOT/packaging/macos/Distribution.xml.in" > "$stage_dir/Distribution.xml"

    if [ -n "${MACOS_INSTALLER_SIGN_IDENTITY:-}" ]; then
      productbuild \
        --distribution "$stage_dir/Distribution.xml" \
        --resources "$resources_dir" \
        --package-path "$stage_dir" \
        --sign "$MACOS_INSTALLER_SIGN_IDENTITY" \
        "$out_pkg"
    else
      productbuild \
        --distribution "$stage_dir/Distribution.xml" \
        --resources "$resources_dir" \
        --package-path "$stage_dir" \
        "$out_pkg"
    fi
  else
    if ! command -v xar >/dev/null 2>&1; then
      echo "error: neither macOS pkgbuild/productbuild nor 'xar' is available" >&2
      exit 1
    fi
    cp -f "$resources_dir/welcome.html" "$flat_dir/Resources/en.lproj/welcome.html"
    cp -f "$resources_dir/conclusion.html" "$flat_dir/Resources/en.lproj/conclusion.html"
    cp -f "$resources_dir/LICENSE" "$flat_dir/Resources/en.lproj/LICENSE"

    python3 "$REPO_ROOT/packaging/macos/mkflatpkg.py" \
      "$payload_root" \
      "$scripts_dir" \
      "$REPO_ROOT/packaging/macos/Distribution.xml.in" \
      "$VERSION" \
      "$host_arch" \
      "$flat_dir"

    (
      cd "$flat_dir"
      xar --compression=none --toc-cksum sha1 -cf "$out_pkg" \
        Distribution Resources gig-component.pkg
    )
  fi

  sha256_sidecar "$out_pkg"
  echo "==> Produced $out_pkg"
}

for arch in $ARCHES; do
  build_one_pkg "$arch"
done
