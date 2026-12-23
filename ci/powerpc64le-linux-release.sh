#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-powerpc64le-linux-musl}"
ARCHIVE_ID="powerpc64le-linux"
. "$(dirname "$0")/common-release.sh"
