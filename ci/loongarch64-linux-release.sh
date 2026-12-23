#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-loongarch64-linux-musl}"
ARCHIVE_ID="loongarch64-linux"
. "$(dirname "$0")/common-release.sh"
