#!/usr/bin/env sh
# Build the Gig release archive for aarch64-macos (Apple Silicon).
set -eu
GIG_TARGET="${GIG_TARGET:-aarch64-macos-none}"
ARCHIVE_ID="aarch64-macos"
. "$(dirname "$0")/common-release.sh"
