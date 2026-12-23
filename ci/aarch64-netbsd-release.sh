#!/usr/bin/env sh
set -eu
GIG_TARGET="${GIG_TARGET:-aarch64-netbsd-none}"
ARCHIVE_ID="aarch64-netbsd"
. "$(dirname "$0")/common-release.sh"
