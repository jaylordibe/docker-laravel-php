#!/usr/bin/env bash
#
# Fast static checks that need no image: every shell script parses and passes
# ShellCheck, and every workflow passes actionlint (which also runs ShellCheck over
# the `run:` blocks inside them).
#
#     .github/scripts/lint.sh
#
# Both linters run from container images pinned by digest, so CI and a laptop run
# exactly the same versions — a newer local ShellCheck would otherwise pass what CI
# rejects, or the reverse. Bump a pin by replacing tag and digest together.
set -euo pipefail

SHELLCHECK_IMAGE="koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d"
ACTIONLINT_IMAGE="rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667"

cd "$(dirname "$0")/../.."

scripts=(entrypoint.sh healthcheck.sh start-horizon-if-present.sh as-app build.sh .github/scripts/*.sh)

echo '--- shell syntax'
for script in "${scripts[@]}"; do
    # Parsed by the interpreter its shebang names: as-app is POSIX sh.
    case "$(head -1 "$script")" in
        '#!/bin/sh'*) sh -n "$script" ;;
        *) bash -n "$script" ;;
    esac
done

echo '--- shellcheck'
docker run --rm -v "$PWD:/mnt:ro" -w /mnt "$SHELLCHECK_IMAGE" "${scripts[@]}"

echo '--- actionlint'
docker run --rm -v "$PWD:/repo:ro" -w /repo "$ACTIONLINT_IMAGE" -color=false

echo 'OK: lint passed'
