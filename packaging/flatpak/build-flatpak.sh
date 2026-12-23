#!/usr/bin/env sh
# Build single-file .flatpak bundles (x86_64 and/or aarch64) from Gig release bundles
# using ostree + flatpak build-bundle, and stamp SHA256 hashes into org.giglang.Gig.yml.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1)}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
ARCHES="${FLATPAK_ARCHES:-x86_64 aarch64}"
APP_ID="org.giglang.Gig"
RUNTIME_REF="org.freedesktop.Platform"
SDK_REF="org.freedesktop.Sdk"
RUNTIME_VER="24.08"

if [ -n "${PKGTOOLS_ROOT:-}" ] && [ -d "$PKGTOOLS_ROOT/usr/bin" ]; then
  export PATH="$PKGTOOLS_ROOT/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$PKGTOOLS_ROOT/usr/lib/x86_64-linux-gnu:$PKGTOOLS_ROOT/usr/lib:${LD_LIBRARY_PATH:-}"
fi

for tool in ostree flatpak; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required tool '$tool' not found in PATH" >&2
    exit 1
  fi
done

mkdir -p "$RELEASE_DIR"

ostree_repo="$BUILD_ROOT/pkg-flatpak-repo"
rm -rf "$ostree_repo"
ostree --repo="$ostree_repo" init --mode=archive-z2

build_one_flatpak() {
  fp_arch="$1"
  case "$fp_arch" in
    x86_64) archive_id="x86_64-linux" ;;
    aarch64) archive_id="aarch64-linux" ;;
    *)
      echo "error: unsupported Flatpak architecture '$fp_arch'" >&2
      exit 1
      ;;
  esac

  bundle_dir="$BUILD_ROOT/$archive_id/gig-$archive_id-$VERSION"
  if [ ! -x "$bundle_dir/gig" ]; then
    echo "error: expected prebuilt bundle at $bundle_dir (run ci/$archive_id-release.sh first)" >&2
    exit 1
  fi

  app_dir="$BUILD_ROOT/pkg-flatpak-$fp_arch/app"
  rm -rf "$app_dir"
  mkdir -p \
    "$app_dir/files/bin" \
    "$app_dir/files/lib/gig" \
    "$app_dir/files/share/licenses/$APP_ID" \
    "$app_dir/files/share/metainfo" \
    "$app_dir/files/share/applications" \
    "$app_dir/files/share/icons/hicolor/scalable/apps" \
    "$app_dir/export/share/applications" \
    "$app_dir/export/share/icons/hicolor/scalable/apps"

  install -m 0755 "$bundle_dir/gig" "$app_dir/files/bin/gig"
  if [ -f "$bundle_dir/gigc" ]; then
    install -m 0755 "$bundle_dir/gigc" "$app_dir/files/bin/gigc"
  fi

  cp -a "$bundle_dir/lib/." "$app_dir/files/lib/gig/"
  find "$app_dir/files/lib/gig" -type d -exec chmod 0755 {} +
  find "$app_dir/files/lib/gig" -type f -exec chmod 0644 {} +

  install -m 0644 "$REPO_ROOT/LICENSE" "$app_dir/files/share/licenses/$APP_ID/LICENSE"
  install -m 0644 "$REPO_ROOT/packaging/flatpak/$APP_ID.metainfo.xml" "$app_dir/files/share/metainfo/$APP_ID.metainfo.xml"
  install -m 0644 "$REPO_ROOT/packaging/flatpak/$APP_ID.desktop" "$app_dir/files/share/applications/$APP_ID.desktop"
  install -m 0644 "$REPO_ROOT/packaging/common/icon.svg" "$app_dir/files/share/icons/hicolor/scalable/apps/$APP_ID.svg"
  install -m 0644 "$REPO_ROOT/packaging/flatpak/$APP_ID.desktop" "$app_dir/export/share/applications/$APP_ID.desktop"
  install -m 0644 "$REPO_ROOT/packaging/common/icon.svg" "$app_dir/export/share/icons/hicolor/scalable/apps/$APP_ID.svg"

  cat > "$app_dir/metadata" <<EOF
[Application]
name=${APP_ID}
runtime=${SDK_REF}/${fp_arch}/${RUNTIME_VER}
sdk=${SDK_REF}/${fp_arch}/${RUNTIME_VER}
command=gig

[Context]
shared=network;ipc;
filesystems=host;
EOF
  chmod 0644 "$app_dir/metadata"

  ref="app/${APP_ID}/${fp_arch}/stable"
  ostree --repo="$ostree_repo" commit \
    --branch="$ref" \
    --canonical-permissions \
    --subject="Gig ${VERSION} (${fp_arch})" \
    "$app_dir" >/dev/null

  flatpak build-update-repo "$ostree_repo" >/dev/null 2>&1 || true

  out_flatpak="$RELEASE_DIR/gig-${VERSION}-${fp_arch}.flatpak"
  rm -f "$out_flatpak" "$out_flatpak.sha256"
  flatpak build-bundle \
    --arch="$fp_arch" \
    --runtime-repo=https://dl.flathub.org/repo/flathub.flatpakrepo \
    "$ostree_repo" \
    "$out_flatpak" \
    "$APP_ID" \
    stable

  (cd "$RELEASE_DIR" && sha256sum "$(basename "$out_flatpak")" > "$(basename "$out_flatpak").sha256")
  echo "==> Produced $out_flatpak"
}

for arch in $ARCHES; do
  build_one_flatpak "$arch"
done

# Emit a version-resolved Flathub manifest with actual SHA256 checksums into RELEASE_DIR
x64_tar="$RELEASE_DIR/gig-x86_64-linux-$VERSION.tar.xz"
arm_tar="$RELEASE_DIR/gig-aarch64-linux-$VERSION.tar.xz"
if [ -f "$x64_tar" ] && [ -f "$arm_tar" ]; then
  x64_sha="$(sha256sum "$x64_tar" | awk '{print $1}')"
  arm_sha="$(sha256sum "$arm_tar" | awk '{print $1}')"
  sed \
    -e "s/0\.2\.0/${VERSION}/g" \
    -e "s/REPLACE_WITH_X86_64_LINUX_SHA256/${x64_sha}/g" \
    -e "s/REPLACE_WITH_AARCH64_LINUX_SHA256/${arm_sha}/g" \
    "$REPO_ROOT/packaging/flatpak/org.giglang.Gig.yml" > "$RELEASE_DIR/org.giglang.Gig.yml"
fi
