#!/usr/bin/env sh
# Build (or cross-build) the Gig release archive for aarch64-windows.
set -eu
GIG_TARGET="${GIG_TARGET:-aarch64-windows-gnu}"
ARCHIVE_ID="aarch64-windows"
. "$(dirname "$0")/common-release.sh"
