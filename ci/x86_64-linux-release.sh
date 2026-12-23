#!/usr/bin/env sh
# Build the Gig release archive for x86_64-linux (includes both gig and gigc).
set -eu
GIG_TARGET="${GIG_TARGET:-x86_64-linux-musl}"
ARCHIVE_ID="x86_64-linux"
. "$(dirname "$0")/common-release.sh"
