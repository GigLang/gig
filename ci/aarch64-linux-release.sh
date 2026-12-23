#!/usr/bin/env sh
# Build the Gig release archive for aarch64-linux.
set -eu
GIG_TARGET="${GIG_TARGET:-aarch64-linux-musl}"
ARCHIVE_ID="aarch64-linux"
. "$(dirname "$0")/common-release.sh"
