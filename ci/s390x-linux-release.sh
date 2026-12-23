#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-s390x-linux-musl}"
ARCHIVE_ID="s390x-linux"
. "$(dirname "$0")/common-release.sh"
