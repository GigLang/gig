#!/usr/bin/env sh
# Build the Gig release archive for x86_64-macos (Intel Mac).
set -eu
GIG_TARGET="${GIG_TARGET:-x86_64-macos-none}"
ARCHIVE_ID="x86_64-macos"
. "$(dirname "$0")/common-release.sh"
