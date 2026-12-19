#!/usr/bin/env bash
#
# Prints the PHP version this checkout's image is built for (e.g. `8.5`), read from
# the Dockerfile's `PHP_VERSION`, the one place it is written. It is also the image
# tag, so CI (build.yml) and the local build (build.sh) both take it from here.
set -euo pipefail

dockerfile="${1:-Dockerfile}"
version="$(sed -nE 's/^[[:space:]]*PHP_VERSION=([0-9]+\.[0-9]+)([[:space:]\\].*)?$/\1/p' "$dockerfile")"

if [ "$(printf '%s\n' "$version" | grep -c .)" -ne 1 ]; then
    echo "Expected exactly one PHP_VERSION=<major>.<minor> line in ${dockerfile}." >&2
    exit 1
fi

printf '%s\n' "$version"
