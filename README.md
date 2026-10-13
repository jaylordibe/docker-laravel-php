# laravel-php

Base images for Laravel applications: Ubuntu 24.04, nginx, PHP-FPM and Horizon under
supervisord. Published as [`jaylordibe/laravel-php`](https://hub.docker.com/r/jaylordibe/laravel-php).

This branch holds no image source. Each PHP version lives on its own branch, and that
branch's README is the documentation for its image.

| Branch | Image tags | How it is published |
|---|---|---|
| [`8.5`](../../tree/8.5) | `8.5`, `8.5-YYYYMMDD` | CI only: on every push to `8.5`, and weekly from this branch |
| [`8.4`](../../tree/8.4), [`8.3`](../../tree/8.3), [`8.0`](../../tree/8.0) | `8.4`, `8.3`, `8.0` | Manual builds; not rebuilt automatically |

**Pin by digest** in anything you deploy — `jaylordibe/laravel-php:8.5@sha256:…`
(`docker buildx imagetools inspect jaylordibe/laravel-php:8.5`). A version tag moves on
every rebuild.

`latest` is no longer published. It stays on Docker Hub, frozen at its last build, so
nothing that still pulls it breaks; use a version tag instead.

## What lives on this branch

GitHub reads both of these only from the default branch:

- `.github/workflows/scheduled-rebuild.yml` — rebuilds each CI-published version weekly
  by calling that branch's `build.yml`. It is the authoritative list of those branches.
- `.github/dependabot.yml` — keeps each version branch's pinned GitHub Actions current.

Adding a version, setting up publishing and rolling back are documented in the `8.5`
README (sections "Rebuild cadence" and "Rolling back a bad release").
