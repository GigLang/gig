#!/usr/bin/env sh
# Master release builder for Gig.
# Builds cross-platform binary release archives via ci/*-release.sh, runs native
# verification suites, builds all OS installer packages & package-manager manifests,
# and stages all artifacts in release/v<version>/ ready for GitHub Releases.
set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
VERSION="${GIG_VERSION:-$(sed -n 's/.*\.version *= *"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.gig.zon" | head -n 1)}"
export GIG_VERSION="$VERSION"
RELEASE_DIR="${RELEASE_DIR:-$REPO_ROOT/release/v$VERSION}"
export RELEASE_DIR

mkdir -p "$RELEASE_DIR"

TOTAL_CPUS="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 8)"
PARALLEL_TARGETS="${PARALLEL_TARGETS:-3}"
PER_JOB_CPUS=$(( TOTAL_CPUS / PARALLEL_TARGETS ))
if [ "$PER_JOB_CPUS" -lt 2 ]; then
  PER_JOB_CPUS=2
fi

echo "=================================================================="
echo " Gig v$VERSION Release Pipeline"
echo " Output directory: $RELEASE_DIR"
echo "=================================================================="

# Wave 1: Linux (x86_64 + gigc, aarch64) + Apple Silicon macOS
echo "==> Wave 1/2: Building x86_64-linux, aarch64-linux, aarch64-macos..."
JOBS="$PER_JOB_CPUS" RUN_TESTS=0 sh "$REPO_ROOT/ci/x86_64-linux-release.sh" &
pid1=$!
JOBS="$PER_JOB_CPUS" sh "$REPO_ROOT/ci/aarch64-linux-release.sh" &
pid2=$!
JOBS="$PER_JOB_CPUS" sh "$REPO_ROOT/ci/aarch64-macos-release.sh" &
pid3=$!
wait "$pid1"
wait "$pid2"
wait "$pid3"

# Wave 2: Intel macOS + Windows (x86_64, aarch64)
echo "==> Wave 2/2: Building x86_64-macos, x86_64-windows, aarch64-windows..."
JOBS="$PER_JOB_CPUS" sh "$REPO_ROOT/ci/x86_64-macos-release.sh" &
pid4=$!
JOBS="$PER_JOB_CPUS" sh "$REPO_ROOT/ci/x86_64-windows-release.sh" &
pid5=$!
JOBS="$PER_JOB_CPUS" sh "$REPO_ROOT/ci/aarch64-windows-release.sh" &
pid6=$!
wait "$pid4"
wait "$pid5"
wait "$pid6"

if [ "${SKIP_TESTS:-0}" != "1" ]; then
  echo "==> Running Gig C-only bootstrap & CTest verification suites..."
  (
    cd "$REPO_ROOT"
    cmake -B build-release-verify
    cmake --build build-release-verify -j"$TOTAL_CPUS"
    ctest --test-dir build-release-verify --output-on-failure -j"$TOTAL_CPUS"
  )
fi

if [ "${SKIP_PACKAGES:-0}" != "1" ]; then
  sh "$REPO_ROOT/packaging/build-packages.sh"
fi

cat > "$RELEASE_DIR/RELEASE_NOTES.md" <<EOF
# Gig v${VERSION}

## Highlights
- **Checked Local \`var\` Bindings (Proposal 2):** Function-local and \`comptime\` \`var\` bindings with static loan/exclusivity verification, zero \`&mut\`, and zero global mutable state.
- **Language Ergonomics (Proposal 1):** Array-producing \`for\` comprehensions (\`F1\`), array spreads (\`F2\`), stateful folds (\`F3\`), aggregate \`join\` (\`F6\`), update-first \`with\` (\`F7\`), \`unsafe(expr)\` (\`F8\`), tuple type sugar (\`F9\`), \`frozen\` receiver auto-borrow (\`F10\`), \`.wipe_on_drop\` (\`F11\`), single-source \`region(...)\` function-pointer coercion (\`F12\`), and container header options (\`F14\`).
- **Pure-Gig Self-Hosted Compiler (\`gigc\`):** 79 pure-Gig compiler modules (~115K lines, \`0\` global \`var\`s) shipped alongside \`gig\` on Linux \`x86_64\`.
- **Standard Library & Runtime:** ~69K lines across 171 \`.gig\` modules verified by 700 end-to-end test cases and ~1,160 \`std\` unit test blocks.

## Release Artifacts
- **Binary Archives:**
  - \`gig-x86_64-linux-${VERSION}.tar.xz\` (static \`gig\` + \`gigc\` + \`lib/\`)
  - \`gig-aarch64-linux-${VERSION}.tar.xz\` (static \`gig\` + \`lib/\`)
  - \`gig-aarch64-macos-${VERSION}.tar.xz\` (Apple Silicon \`gig\` + \`lib/\`)
  - \`gig-x86_64-macos-${VERSION}.tar.xz\` (Intel macOS \`gig\` + \`lib/\`)
  - \`gig-x86_64-windows-${VERSION}.zip\` (\`gig.exe\` + \`lib/\`)
  - \`gig-aarch64-windows-${VERSION}.zip\` (\`gig.exe\` + \`lib/\`)
- **System Packages & Installers:**
  - **Debian / Ubuntu:** \`gig_${VERSION}-1_amd64.deb\`, \`gig_${VERSION}-1_arm64.deb\`
  - **Red Hat / Fedora / RHEL:** \`gig-${VERSION}-1.x86_64.rpm\`, \`gig-${VERSION}-1.aarch64.rpm\`
  - **Snap:** \`gig_${VERSION}_amd64.snap\`, \`gig_${VERSION}_arm64.snap\`
  - **Flatpak:** \`gig-${VERSION}-x86_64.flatpak\`, \`gig-${VERSION}-aarch64.flatpak\`, \`org.giglang.Gig.yml\`
  - **Windows MSI:** \`gig-${VERSION}-x86_64.msi\`, \`gig-${VERSION}-arm64.msi\`
  - **Windows WinGet:** \`GigLang.Gig.yaml\`, \`GigLang.Gig.installer.yaml\`, \`GigLang.Gig.locale.en-US.yaml\`
  - **macOS Installer:** \`gig-${VERSION}-aarch64-macos.pkg\`, \`gig-${VERSION}-x86_64-macos.pkg\`
  - **Homebrew (macOS & Linux):** \`gig.rb\`
- **Checksums:** \`SHA256SUMS\` (and individual \`.sha256\` sidecars)
EOF

echo "==> Release v$VERSION complete! Artifacts staged in: $RELEASE_DIR"
