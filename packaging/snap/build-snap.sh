#!/usr/bin/env sh
# Build Ubuntu/Canonical .snap packages (amd64 and/or arm64) from Gig release bundles.
# Uses SquashFS (mksquashfs) matching Snap's 'base: bare' + 'confinement: classic' format.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.gig.zon" | head -n 1)}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
ARCHES="${SNAP_ARCHES:-amd64 arm64}"

mkdir -p "$RELEASE_DIR"

build_one_snap() {
  snap_arch="$1"
  case "$snap_arch" in
    amd64) archive_id="x86_64-linux" ;;
    arm64) archive_id="aarch64-linux" ;;
    *)
      echo "error: unsupported Snap architecture '$snap_arch'" >&2
      exit 1
      ;;
  esac

  bundle_dir="$BUILD_ROOT/$archive_id/gig-$archive_id-$VERSION"
  if [ ! -x "$bundle_dir/gig" ]; then
    echo "error: expected prebuilt bundle at $bundle_dir (run ci/$archive_id-release.sh first)" >&2
    exit 1
  fi

  prime_dir="$BUILD_ROOT/pkg-snap-$snap_arch/prime"
  rm -rf "$prime_dir"
  mkdir -p "$prime_dir/meta/gui" "$prime_dir/bin" "$prime_dir/lib/gig"

  install -m 0755 "$bundle_dir/gig" "$prime_dir/bin/gig"
  apps_extra=""
  if [ -f "$bundle_dir/gigc" ]; then
    install -m 0755 "$bundle_dir/gigc" "$prime_dir/bin/gigc"
    apps_extra="  gigc:
    command: bin/gigc
"
  fi

  cp -a "$bundle_dir/lib/." "$prime_dir/lib/gig/"
  find "$prime_dir/lib/gig" -type d -exec chmod 0755 {} +
  find "$prime_dir/lib/gig" -type f -exec chmod 0644 {} +

  install -m 0644 "$REPO_ROOT/LICENSE" "$prime_dir/LICENSE"
  install -m 0644 "$REPO_ROOT/README.md" "$prime_dir/README.md"
  install -m 0644 "$REPO_ROOT/packaging/common/icon.svg" "$prime_dir/meta/gui/icon.svg"

  cat > "$prime_dir/meta/snap.yaml" <<EOF
name: gig
title: Gig Programming Language
version: ${VERSION}
summary: Memory-safe runtime-less systems programming language with coroutines
description: |
  Gig is a native, memory-safe systems programming language with affine/linear
  ownership (unique, move, with), deep immutability (freeze / frozen), lexical
  regions, checked local var bindings with zero &mut and zero global mutable
  state, stackful coroutines (scope / spawn / join), and verified tail calls,
  with no garbage collector or mandatory runtime.
license: MIT
apps:
  gig:
    command: bin/gig
${apps_extra}architectures:
- ${snap_arch}
base: bare
confinement: classic
grade: stable
links:
  website:
  - https://gig-lang.org
  source:
  - https://github.com/GigLang/gig
  issues:
  - https://github.com/GigLang/gig/issues
EOF
  chmod 0644 "$prime_dir/meta/snap.yaml"

  out_snap="$RELEASE_DIR/gig_${VERSION}_${snap_arch}.snap"
  rm -f "$out_snap" "$out_snap.sha256"
  mksquashfs "$prime_dir" "$out_snap" \
    -noappend \
    -comp xz \
    -all-root \
    -no-xattrs \
    -no-fragments >/dev/null

  (cd "$RELEASE_DIR" && sha256sum "$(basename "$out_snap")" > "$(basename "$out_snap").sha256")
  echo "==> Produced $out_snap"
}

for arch in $ARCHES; do
  build_one_snap "$arch"
done
