# Contributing

How this image is built, published and released. What the image does, and how to run it, is
in the [README](README.md).

## Branches and tags

| Branch | Image tags | How it is published |
|---|---|---|
| `main` | `8.5`, `8.5-YYYYMMDD` | CI: on every merge to `main`, and weekly |
| [`8.4`](../../tree/8.4), [`8.3`](../../tree/8.3), [`8.0`](../../tree/8.0) | `8.4`, `8.3`, `8.0` | Frozen; manual builds, not rebuilt automatically |

`main` is the current PHP version. When the next one starts, the current line is branched
off `main` as a frozen version branch (see [PHP upgrade checklist](#php-upgrade-checklist)).

## Changelog

A change that alters what a consumer of the image sees (runtime behaviour, configuration,
installed packages, defaults) adds a row to [CHANGELOG.md](CHANGELOG.md) in the same pull
request, under that day's date, saying what changed and what a consumer has to do. Routine
rebuilds and CI-only changes do not.

## Rebuild cadence

`FROM ubuntu:24.04` is a **snapshot**. The Dockerfile runs `apt-get upgrade`, but that only
makes an image current *as of the moment it was built*. An image published once and never
rebuilt accumulates HIGH CVEs (openssl, nginx, ...) that surface in the image scan of every
downstream application, even though nothing in the application changed.

Rebuild cadence, not the Dockerfile, is the control:

- `.github/workflows/build.yml` builds, scans and publishes on every merge to `main`, and
  rebuilds `main` every Monday (GitHub runs `schedule` only from the default branch).
- A frozen version branch that carries `build.yml` publishes its own version when it is
  pushed, and only when the branch is named for the version its Dockerfile builds.

Two things are required for this to actually work, both in the repository settings:

1. **A `docker-hub` environment** holding `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` as
   *environment* secrets (not repository secrets, which every job could read), with its
   deployment branches restricted to exactly `main` and any frozen version branch you
   still publish — not a `8.*` wildcard, which any new branch would match. Only the `promote`
   job runs in it. Use a CI-only Docker Hub access token for it, and rotate any token
   that was previously stored as a repository secret.
   No required reviewer: the weekly rebuild exists to publish OS security updates
   unattended, and a reviewer would hold every one of them until someone approves.
2. **GitHub Packages enabled** for the repository: every build is staged in
   `ghcr.io/<owner>/laravel-php` with the workflow's own `GITHUB_TOKEN`.

Consuming applications must also build with `--pull` (or `pull: true` in
`docker/build-push-action`). Without it a cached `FROM jaylordibe/laravel-php:8.5` layer
means a refreshed base never reaches their build or their scan.

## Rolling back a bad release

Revert the offending commit on `main` and let CI publish again. That is the rollback that
holds: the weekly rebuild republishes `main`'s head onto the version tag.

To bridge the gap until then, re-point the tag at the last good image **by digest** —
a dated tag (`8.5-YYYYMMDD`) is re-pushed by a second build on the same day, a digest
never changes:

```bash
docker buildx imagetools create --tag jaylordibe/laravel-php:8.5 \
    jaylordibe/laravel-php@sha256:<last good digest>
```

This needs a Docker Hub push credential, and lasts only until the next scheduled run.
Every publish's digest is in its run's summary and `promote` job log, and the `build` job
keeps a **release record** artifact (90 days): index and per-architecture digests, source
revision, attestations, and the PHP and package versions each architecture actually runs. So
the last good digest — and what was in it — is always on record.

Consumers pinned by digest are untouched either way; a consumer rolls back by reverting
its own digest bump.

## PHP upgrade checklist

1. `Dockerfile` — `PHP_VERSION`. This is the **only** place the version is written.
   The config files carry an `@PHP_VERSION@` placeholder that the build substitutes,
   and the build fails if any placeholder survives, so the fpm socket path and the
   fpm binary name cannot drift out of step.
2. `Dockerfile` — `PHP_MIN_VERSION`, the security floor: the oldest patch release the build
   accepts, in both the CLI and php-fpm. Set it to the new branch's current release. Raise
   it on existing branches when PHP announces a security release, so a stale package source
   fails the build instead of publishing; `verify-image.sh` reads the same line.

Then, in this order, so two branches never publish the same tag:

1. Freeze the current line: push a branch named for it from `main`
   (`git push origin main:refs/heads/8.5`). It cannot publish yet: it is not in the
   `docker-hub` environment's deployment branches.
2. Make the two changes on `main` and merge; that publishes the new version tag.
3. Only then, if the frozen line should keep publishing its tag when pushed, add its
   branch to the `docker-hub` environment's deployment branches.

The image tag comes from `PHP_VERSION` (`.github/scripts/image-version.sh`), in CI and in
`build.sh`, so nothing else needs an edit.

    grep -nE '^ *(PHP_VERSION|PHP_MIN_VERSION)=' Dockerfile    # the two values to change

## Local build

`build.sh` builds for this machine's architecture and loads the result locally as
`laravel-php:<php-version>-local`. It never pushes and never touches git. Like CI it builds with
`--pull --no-cache`, so a local rebuild re-runs `apt-get upgrade` and gets the current
packages instead of a cached layer, and it labels the image with the commit (`-dirty` when the
working tree has uncommitted changes) and build time. For quick iteration on configuration,
run `docker build` directly.

**Only CI publishes.** Merge to `main` and `build.yml` builds once, stages it in
GHCR, scans the Dockerfile and the image with Trivy, boots it to verify the runtime model,
and only then — in a separate `promote` job, the one place the Docker Hub credential
exists — copies that exact digest onto `<php-version>` and `<php-version>-YYYYMMDD`. Nothing reaches
Docker Hub without passing those gates, and every published image traces back to a commit.

Run the same checks CI does:

    .github/scripts/lint.sh                                   # shell syntax, ShellCheck, actionlint
    ./build.sh
    .github/scripts/verify-image.sh laravel-php:8.5-local     # the full runtime suite
    VERIFY_SCOPE=smoke PLATFORM=linux/amd64 \
        .github/scripts/verify-image.sh <amd64 image>          # the subset CI runs on arm64

`verify-image.sh` boots the image many times — to check versions and extensions in both SAPIs,
the pool settings, start-up validation, slow-request logging, behaviour with every worker busy,
draining on stop, Horizon's retry and recovery, forwarded-header filtering and upload limits —
and removes everything it starts. It takes a few minutes. `release-record.sh <registry ref>
<dir>` writes the release record for any published image.
