# Contributing

How this image is built, published and released. What the image does, and how to run it, is
in the [README](README.md).

## Branches and tags

| Branch | Image tags | How it is published |
|---|---|---|
| `main` | `8.5`, `8.4`, `8.3`, each also as `<line>-YYYYMMDD` | CI: on every merge to `main`, and weekly |

Every supported PHP line is built from `main`: the Dockerfile has one stage per line, and
CI builds, scans and verifies each one separately and publishes them together. There are no
version branches. The [`8.4`](../../tree/8.4), [`8.3`](../../tree/8.3) and
[`8.0`](../../tree/8.0) branches are the old Ubuntu builds, kept for history; nothing
publishes from them. Their last images are `8.4-legacy`, `8.3-legacy` and `8.0`.

## Changelog

A change that alters what a consumer of the image sees (runtime behaviour, configuration,
installed packages, defaults) adds a row to [CHANGELOG.md](CHANGELOG.md) in the same pull
request, under that day's date, saying what changed and what a consumer has to do. Routine
rebuilds and CI-only changes do not.

## Rebuild cadence

Each line's official base image is pinned by digest, and a pinned base is a **snapshot**.
The Dockerfile runs `apt-get upgrade`, but that only makes an image current *as of the moment
it was built*. An image published once and never rebuilt accumulates HIGH CVEs (openssl,
nginx, ...) that surface in the image scan of every downstream application, even though
nothing in the application changed.

Rebuild cadence, not the Dockerfile, is the control:

- `.github/workflows/build.yml` builds, scans and publishes every line on every merge to
  `main`, and rebuilds them every Monday, which picks up Debian's security updates.
- Dependabot proposes each line's new base digest weekly — a PHP patch release, or the
  official image's own Debian rebuild — grouped in one pull request that runs the whole
  build and verification. Merging it publishes the new PHP.
- The build also has a **security floor** per line (`PHP_MIN_VERSION` in the Dockerfile): a
  base older than it fails the build instead of publishing.

Two things are required for this to actually work, both in the repository settings:

1. **A `docker-hub` environment** holding `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` as
   *environment* secrets (not repository secrets, which every job could read), with its
   deployment branches restricted to exactly `main`. Only the `promote` job runs in it. Use a CI-only Docker Hub access token for it, and rotate any token
   that was previously stored as a repository secret.
   No required reviewer: the weekly rebuild exists to publish OS security updates
   unattended, and a reviewer would hold every one of them until someone approves.
2. **GitHub Packages enabled** for the repository: every build is staged in
   `ghcr.io/<owner>/laravel-php` with the workflow's own `GITHUB_TOKEN`.

Consuming applications must also build with `--pull` (or `pull: true` in
`docker/build-push-action`). Without it a cached `FROM jaylordibe/laravel-php:<line>` layer
means a refreshed base never reaches their build or their scan.

The required status check is `Build, scan and stage`: one job that passes only when every
`Build, scan and verify (<line>, <arch>)` and `Stage the multi-arch image (<line>)` leg
passed, so adding or removing a line never changes the ruleset.

## Rolling back a bad release

Revert the offending commit on `main` and let CI publish again. That is the rollback that
holds: the weekly rebuild republishes `main`'s head onto every line's tag.

To bridge the gap until then, re-point the tag at the last good image **by digest** —
a dated tag (`8.5-YYYYMMDD`) is re-pushed by a second build on the same day, a digest
never changes:

```bash
docker buildx imagetools create --tag jaylordibe/laravel-php:8.5 \
    jaylordibe/laravel-php@sha256:<last good digest>
```

This needs a Docker Hub push credential, and lasts only until the next scheduled run.
Every publish's digests are in its run's summary and `promote` job log, and each line's
`build` job keeps a **release record** artifact (90 days): index and per-architecture
digests, source revision, the official base image, attestations, and the PHP, PECL extension
and package versions each architecture actually runs. So
the last good digest — and what was in it — is always on record.

Consumers pinned by digest are untouched either way; a consumer rolls back by reverting
its own digest bump.

## PHP upgrade checklist

A **patch release** needs nothing: Dependabot proposes the new base digests (see
[Rebuild cadence](#rebuild-cadence)). A **new line**, or retiring one, is a Dockerfile edit plus
three output keys in `build.yml`; the pull request fails if they disagree.

1. **Add the line's stage**, pinned by digest, beside the others:

       FROM php:8.6-fpm-trixie@sha256:<index digest> AS php-8.6

   Take the digest from `docker buildx imagetools inspect php:8.6-fpm-trixie`. The stage
   name must be `php-<line>` and the tag that line, or `.github/scripts/php-lines.sh` fails
   the build.
2. **Add its security floor**, the `case` arm beside the others:
   `8.6) PHP_MIN_VERSION=8.6.0 ;;` — the oldest patch release the build accepts, in both the
   CLI and php-fpm; `verify-image.sh` reads the same line. Raise a line's floor when PHP
   announces a security release, so a stale base fails the build instead of publishing.
3. **Add its output keys** in `.github/workflows/build.yml`: two to the `build` job
   (`digest_8_6_amd64: ${{ steps.digest.outputs.digest_8_6_amd64 }}` and the same for
   `arm64`) and one to the `stage` job (`ref_8_6: ${{ steps.stage.outputs.ref_8_6 }}`).
   A missing key fails the pull request, and `promote` refuses to publish any line while one
   has none, so a missed step fails loudly.
4. To make it the default for `build.sh` and a plain `docker build`, change `ARG PHP_LINE`.
5. Check the PECL versions in the extension layer build on it (igbinary, redis and imagick
   each have to support the new PHP).

Retiring a line is the reverse: remove its stage, its floor and its output keys. Its tag stays
on Docker Hub, frozen. Say so in [CHANGELOG.md](CHANGELOG.md) either way.

    .github/scripts/php-lines.sh                    # the lines CI will build, validated

## Local build

`build.sh [<line>]` builds one PHP line (the Dockerfile's default when none is given) for
this machine's architecture and loads the result locally as `laravel-php:<line>-local`. It never pushes and never touches git. Like CI it builds with
`--pull --no-cache`, so a local rebuild re-runs `apt-get upgrade` and gets the current
packages instead of a cached layer, and it labels the image with the commit (`-dirty` when the
working tree has uncommitted changes) and build time. For quick iteration on configuration,
run `docker build` directly.

**Only CI publishes.** Merge to `main` and `build.yml` builds each line once per
architecture, each on a native runner (amd64 and arm64), stages it in GHCR, scans the
Dockerfile and each image with Trivy, boots each to verify the runtime model, joins the
two verified images into one multi-arch index, and only then — in a separate `promote` job, the one place the Docker Hub credential
exists — copies each line's exact digest onto `<line>` and `<line>-YYYYMMDD`, only once
every line has passed. Nothing reaches
Docker Hub without passing those gates, and every published image traces back to a commit.

Run the same checks CI does:

    .github/scripts/lint.sh                                   # shell syntax, ShellCheck, actionlint
    ./build.sh 8.4
    PHP_LINE=8.4 .github/scripts/verify-image.sh laravel-php:8.4-local   # the full runtime suite
    VERIFY_SCOPE=smoke PLATFORM=linux/amd64 \
        .github/scripts/verify-image.sh <amd64 image>          # a quick subset, e.g. a foreign architecture under emulation

`verify-image.sh` boots the image many times — to check versions and extensions in both SAPIs,
the production ini baseline, the pool settings, start-up validation, a bind-mounted edit
served without a restart, slow-request logging, behaviour with every worker busy,
draining on stop, Horizon's retry and recovery, forwarded-header filtering and upload limits —
and removes everything it starts. It takes a few minutes. `release-record.sh <registry ref>
<dir>` writes the release record for any published image.
