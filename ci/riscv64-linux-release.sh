#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-riscv64-linux-musl}"
ARCHIVE_ID="riscv64-linux"
. "$(dirname "$0")/common-release.sh"
