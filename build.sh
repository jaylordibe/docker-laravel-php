#!/usr/bin/env bash
#
# Builds the image LOCALLY, for this machine's architecture, and loads it into the
# local Docker daemon. It never pushes and never touches git.
#
# Publishing is CI's job alone (.github/workflows/build.yml): merge to `main` and
# that workflow builds each PHP line once, scans with Trivy, boots the image to verify
# the runtime security model, and only then promotes the verified digest onto the
# release tags — so every published image passed those gates and traces back to a
# commit. A push from here would skip all of them.
#
# To try a consuming application against the result:
#
#     ./build.sh            the Dockerfile's default PHP line
#     ./build.sh 8.4        another line (.github/scripts/php-lines.sh lists them)
#     docker run --rm laravel-php:8.5-local
set -euo pipefail

# The PHP line, which is also the tag CI publishes it under, and its pinned base.
IMAGE_TAG="${1:-$(.github/scripts/php-lines.sh --default)}"
BASE_IMAGE="$(.github/scripts/php-lines.sh --base "$IMAGE_TAG")"

# No registry namespace, so the result cannot be pushed to Docker Hub by accident.
IMAGE="laravel-php:${IMAGE_TAG}-local"

# --pull fetches the pinned base digest if it is not local. --no-cache makes
# `apt-get upgrade` actually run again, as it does in CI: a cached package layer would
# otherwise give a "security rebuild" the same packages as the last one (the
# reasoning is in build.yml's header). For quick iteration on configuration, run
# `docker build --build-arg PHP_LINE=<line>` directly instead.
#
# The revision label records the commit; with uncommitted changes it is marked
# `-dirty` (untracked files included), because the image then contains code no
# commit has.
VCS_REF="$(git rev-parse HEAD)"
[ -z "$(git status --porcelain)" ] || VCS_REF="${VCS_REF}-dirty"

docker build --pull --no-cache \
    --build-arg PHP_LINE="$IMAGE_TAG" \
    --build-arg BASE_IMAGE="$BASE_IMAGE" \
    --build-arg VCS_REF="$VCS_REF" \
    --build-arg BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    -t "$IMAGE" .

echo "Built ${IMAGE}"
