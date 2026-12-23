#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-aarch64-freebsd-none}"
ARCHIVE_ID="aarch64-freebsd"
. "$(dirname "$0")/common-release.sh"
