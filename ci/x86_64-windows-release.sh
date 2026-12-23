#!/usr/bin/env sh
# Build (or cross-build) the Gig release archive for x86_64-windows.
set -eu
GIG_TARGET="${GIG_TARGET:-x86_64-windows-gnu}"
ARCHIVE_ID="x86_64-windows"
. "$(dirname "$0")/common-release.sh"
