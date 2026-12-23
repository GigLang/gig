#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-aarch64-openbsd-none}"
ARCHIVE_ID="aarch64-openbsd"
. "$(dirname "$0")/common-release.sh"
