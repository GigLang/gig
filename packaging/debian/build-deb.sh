#!/usr/bin/env sh
# Build Debian/Ubuntu .deb packages (amd64 and/or arm64) from Gig release bundles.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1)}"
DEB_REVISION="${DEB_REVISION:-1}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
ARCHES="${DEB_ARCHES:-amd64 arm64}"

mkdir -p "$RELEASE_DIR"

build_one_deb() {
  deb_arch="$1"
  case "$deb_arch" in
    amd64) archive_id="x86_64-linux" ;;
    arm64) archive_id="aarch64-linux" ;;
    *)
      echo "error: unsupported Debian architecture '$deb_arch'" >&2
      exit 1
      ;;
  esac

  bundle_dir="$BUILD_ROOT/$archive_id/gig-$archive_id-$VERSION"
  if [ ! -x "$bundle_dir/gig" ]; then
    echo "error: expected prebuilt bundle at $bundle_dir (run ci/$archive_id-release.sh first)" >&2
    exit 1
  fi

  pkg_root="$BUILD_ROOT/pkg-deb-$deb_arch/gig_${VERSION}-${DEB_REVISION}_${deb_arch}"
  rm -rf "$pkg_root"
  mkdir -p \
    "$pkg_root/DEBIAN" \
    "$pkg_root/usr/bin" \
    "$pkg_root/usr/lib/gig" \
    "$pkg_root/usr/share/doc/gig" \
    "$pkg_root/usr/share/man/man1"

  install -m 0755 "$bundle_dir/gig" "$pkg_root/usr/bin/gig"
  if [ -f "$bundle_dir/gigc" ]; then
    install -m 0755 "$bundle_dir/gigc" "$pkg_root/usr/bin/gigc"
  fi

  cp -a "$bundle_dir/lib/." "$pkg_root/usr/lib/gig/"
  find "$pkg_root/usr/lib/gig" -type d -exec chmod 0755 {} +
  find "$pkg_root/usr/lib/gig" -type f -exec chmod 0644 {} +

  install -m 0644 "$REPO_ROOT/packaging/debian/copyright" "$pkg_root/usr/share/doc/gig/copyright"
  install -m 0644 "$REPO_ROOT/README.md" "$pkg_root/usr/share/doc/gig/README.md"
  gzip -n -9 -c "$REPO_ROOT/packaging/debian/changelog" > "$pkg_root/usr/share/doc/gig/changelog.Debian.gz"
  chmod 0644 "$pkg_root/usr/share/doc/gig/changelog.Debian.gz"

  gzip -n -9 -c "$REPO_ROOT/packaging/common/gig.1" > "$pkg_root/usr/share/man/man1/gig.1.gz"
  chmod 0644 "$pkg_root/usr/share/man/man1/gig.1.gz"
  if [ -f "$pkg_root/usr/bin/gigc" ]; then
    ln -sf gig.1.gz "$pkg_root/usr/share/man/man1/gigc.1.gz"
  fi

  installed_kb="$(du -sk "$pkg_root/usr" | awk '{print $1}')"
  cat > "$pkg_root/DEBIAN/control" <<EOF
Package: gig
Version: ${VERSION}-${DEB_REVISION}
Section: devel
Priority: optional
Architecture: ${deb_arch}
Maintainer: Gig Contributors <maintainers@gig-lang.org>
Installed-Size: ${installed_kb}
Recommends: gcc | clang, libc6-dev
Homepage: https://gig-lang.org
Description: Memory-safe runtime-less systems programming language with coroutines
 Gig is a native, memory-safe systems programming language combining Zig's
 explicit comptime-driven design and zero runtime/GC overhead with compile-time
 verified affine/linear ownership (unique, move, with), deep immutability
 (freeze / frozen), lexical regions, checked local var bindings, structured
 stackful coroutines (scope / spawn / join), and guaranteed tail calls.
EOF
  chmod 0644 "$pkg_root/DEBIAN/control"

  (
    cd "$pkg_root"
    find usr -type f | LC_ALL=C sort | xargs md5sum > DEBIAN/md5sums
  )
  chmod 0644 "$pkg_root/DEBIAN/md5sums"

  out_deb="$RELEASE_DIR/gig_${VERSION}-${DEB_REVISION}_${deb_arch}.deb"
  rm -f "$out_deb" "$out_deb.sha256"
  dpkg-deb --root-owner-group -Zxz --build "$pkg_root" "$out_deb" >/dev/null
  (cd "$RELEASE_DIR" && sha256sum "$(basename "$out_deb")" > "$(basename "$out_deb").sha256")
  echo "==> Produced $out_deb"
}

for arch in $ARCHES; do
  build_one_deb "$arch"
done
