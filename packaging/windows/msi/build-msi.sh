#!/usr/bin/env sh
# Build Windows .msi installers (x86_64 and/or arm64) using wixl (msitools).
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1)}"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
BUILD_ROOT="${BUILD_ROOT:-$REPO_ROOT/build-release}"
ARCHES="${MSI_ARCHES:-x86_64 arm64}"

WIXL_EXTRA_ARGS=""
if [ -n "${PKGTOOLS_ROOT:-}" ] && [ -d "$PKGTOOLS_ROOT/usr/bin" ]; then
  export PATH="$PKGTOOLS_ROOT/usr/bin:$PATH"
  export LD_LIBRARY_PATH="$PKGTOOLS_ROOT/usr/lib/x86_64-linux-gnu:$PKGTOOLS_ROOT/usr/lib:${LD_LIBRARY_PATH:-}"
  wixl_share="$(find "$PKGTOOLS_ROOT/usr/share" -maxdepth 1 -type d -name 'wixl-*' 2>/dev/null | head -n 1 || true)"
  if [ -n "$wixl_share" ] && [ -d "$wixl_share/include" ]; then
    WIXL_EXTRA_ARGS="--wxidir $wixl_share/include --extdir $wixl_share/ext"
  fi
fi

if ! command -v wixl >/dev/null 2>&1; then
  echo "error: 'wixl' (from msitools) not found in PATH" >&2
  exit 1
fi

mkdir -p "$RELEASE_DIR"

build_one_msi() {
  msi_arch="$1"
  case "$msi_arch" in
    x86_64)
      archive_id="x86_64-windows"
      wix_arch="x64"
      ;;
    arm64|aarch64)
      msi_arch="arm64"
      archive_id="aarch64-windows"
      wix_arch="arm64"
      ;;
    *)
      echo "error: unsupported MSI architecture '$msi_arch'" >&2
      exit 1
      ;;
  esac

  bundle_dir="$BUILD_ROOT/$archive_id/gig-$archive_id-$VERSION"
  if [ ! -f "$bundle_dir/gig.exe" ]; then
    echo "error: expected prebuilt Windows bundle at $bundle_dir (run ci/$archive_id-release.sh first)" >&2
    exit 1
  fi

  work_dir="$BUILD_ROOT/pkg-msi-$msi_arch"
  rm -rf "$work_dir"
  mkdir -p "$work_dir"

  wxs_file="$work_dir/gig-$msi_arch.wxs"
  python3 "$REPO_ROOT/packaging/windows/msi/generate-wixl.py" \
    "$bundle_dir" "$VERSION" "$wix_arch" "$wxs_file"

  out_msi="$RELEASE_DIR/gig-${VERSION}-${msi_arch}.msi"
  rm -f "$out_msi" "$out_msi.sha256"
  if [ "$wix_arch" = "arm64" ] && ! wixl --help 2>&1 | grep -qi "arm64"; then
    # wixl <= 0.106 builds 64-bit MSI tables via -a x64; update OLEPS PIDSI_TEMPLATE
    # from "x64;1033" to "Arm64;1033" (identical 20-byte 4-byte-aligned VT_LPSTR slot).
    # shellcheck disable=SC2086
    wixl -a x64 $WIXL_EXTRA_ARGS -o "$out_msi" "$wxs_file"
    python3 - "$out_msi" <<'PY'
import sys
p = sys.argv[1]
data = bytearray(open(p, "rb").read())
needle = b"\x1e\x00\x00\x00\x09\x00\x00\x00x64;1033\x00\x00\x00\x00"
repl   = b"\x1e\x00\x00\x00\x0b\x00\x00\x00Arm64;1033\x00\x00"
assert len(needle) == len(repl)
idx = data.find(needle)
if idx < 0:
    raise SystemExit("error: PIDSI_TEMPLATE 'x64;1033' not found in MSI SummaryInformation stream")
data[idx:idx + len(needle)] = repl
open(p, "wb").write(data)
PY
  else
    # shellcheck disable=SC2086
    wixl -a "$wix_arch" $WIXL_EXTRA_ARGS -o "$out_msi" "$wxs_file"
  fi
  (cd "$RELEASE_DIR" && sha256sum "$(basename "$out_msi")" > "$(basename "$out_msi").sha256")
  echo "==> Produced $out_msi"
}

for arch in $ARCHES; do
  build_one_msi "$arch"
done
