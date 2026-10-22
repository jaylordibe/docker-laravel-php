#!/usr/bin/env bash
#
# Builds the image LOCALLY, for this machine's architecture, and loads it into the
# local Docker daemon. It never pushes and never touches git.
#
# Publishing is CI's job alone (.github/workflows/build.yml): push the version
# branch and that workflow builds once, scans with Trivy, boots the image to verify
# the runtime security model, and only then promotes the verified digest onto the
# release tags — so every published image passed those gates and traces back to a
# commit. A push from here would skip all of them.
#
# To try a consuming application against the result:
#
#     ./build.sh
#     docker run --rm laravel-php:8.5-local
set -euo pipefail

# Derived from the branch: this repo keeps one branch per PHP version and the
# version is the tag.
IMAGE_TAG="$(git rev-parse --abbrev-ref HEAD)"

# No registry namespace, so the result cannot be pushed to Docker Hub by accident.
IMAGE="laravel-php:${IMAGE_TAG}-local"

# --pull re-resolves `FROM ubuntu:24.04`, so a local build sees the same base CI does.
# --no-cache makes `apt-get upgrade` and the PHP install actually run again, as they
# do in CI: a cached package layer would otherwise give a "security rebuild" the same
# packages as the last one (the reasoning is in build.yml's header). For quick
# iteration on configuration, run `docker build` directly instead.
#
# The revision label records the commit; with uncommitted changes it is marked
# `-dirty` (untracked files included), because the image then contains code no
# commit has.
VCS_REF="$(git rev-parse HEAD)"
[ -z "$(git status --porcelain)" ] || VCS_REF="${VCS_REF}-dirty"

docker build --pull --no-cache \
    --build-arg VCS_REF="$VCS_REF" \
    --build-arg BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    -t "$IMAGE" .

echo "Built ${IMAGE}"
