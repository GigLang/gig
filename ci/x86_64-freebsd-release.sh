#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-x86_64-freebsd-none}"
ARCHIVE_ID="x86_64-freebsd"
. "$(dirname "$0")/common-release.sh"
