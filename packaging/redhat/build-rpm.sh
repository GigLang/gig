#!/usr/bin/env sh
# Build Red Hat / Fedora / Enterprise Linux .rpm packages (x86_64 and/or aarch64).
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1)}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
ARCHES="${RPM_ARCHES:-x86_64 aarch64}"

if [ -n "${PKGTOOLS_ROOT:-}" ] && [ -d "$PKGTOOLS_ROOT/usr/bin" ]; then
  export PATH="$PKGTOOLS_ROOT/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$PKGTOOLS_ROOT/usr/lib/x86_64-linux-gnu:$PKGTOOLS_ROOT/usr/lib:${LD_LIBRARY_PATH:-}"
  if [ -d "$PKGTOOLS_ROOT/usr/lib/rpm" ]; then
    export RPM_CONFIGDIR="$PKGTOOLS_ROOT/usr/lib/rpm"
  fi
fi

if ! command -v rpmbuild >/dev/null 2>&1; then
  echo "error: 'rpmbuild' not found in PATH" >&2
  exit 1
fi

mkdir -p "$RELEASE_DIR"

build_one_rpm() {
  rpm_arch="$1"
  case "$rpm_arch" in
    x86_64) archive_id="x86_64-linux" ;;
    aarch64) archive_id="aarch64-linux" ;;
    *)
      echo "error: unsupported RPM architecture '$rpm_arch'" >&2
      exit 1
      ;;
  esac

  bundle_dir="$BUILD_ROOT/$archive_id/gig-$archive_id-$VERSION"
  if [ ! -x "$bundle_dir/gig" ]; then
    echo "error: expected prebuilt bundle at $bundle_dir (run ci/$archive_id-release.sh first)" >&2
    exit 1
  fi

  topdir="$BUILD_ROOT/pkg-rpm-$rpm_arch"
  rm -rf "$topdir"
  mkdir -p "$topdir/BUILD" "$topdir/RPMS" "$topdir/SOURCES" "$topdir/SPECS" "$topdir/SRPMS" "$topdir/TMP" "$topdir/RPMDB"

  rpmbuild -bb \
    --target "${rpm_arch}-linux" \
    --define "_topdir $topdir" \
    --define "_tmppath $topdir/TMP" \
    --define "_dbpath $topdir/RPMDB" \
    --define "_gig_version $VERSION" \
    --define "_bundle_dir $bundle_dir" \
    --define "_repo_root $REPO_ROOT" \
    --define "_binary_payload w6.xzdio" \
    --undefine "dist" \
    "$REPO_ROOT/packaging/redhat/gig.spec"

  built_rpm="$(find "$topdir/RPMS" -name "*.rpm" | head -n 1)"
  if [ -z "$built_rpm" ] || [ ! -f "$built_rpm" ]; then
    echo "error: rpmbuild did not produce an .rpm under $topdir/RPMS" >&2
    exit 1
  fi

  out_rpm="$RELEASE_DIR/gig-${VERSION}-1.${rpm_arch}.rpm"
  cp -f "$built_rpm" "$out_rpm"
  (cd "$RELEASE_DIR" && sha256sum "$(basename "$out_rpm")" > "$(basename "$out_rpm").sha256")
  echo "==> Produced $out_rpm"
}

for arch in $ARCHES; do
  build_one_rpm "$arch"
done
