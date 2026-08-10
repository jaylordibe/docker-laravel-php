# DOCKER + NGINX + LARAVEL + PHP 8.5

Base image for Laravel APIs: Ubuntu 24.04 + nginx + PHP-FPM + Horizon under supervisord.
Published as `jaylordibe/laravel-php:<php-version>`, one branch per PHP version.

## Breaking changes for consumers

These change runtime behaviour. An existing container keeps running untouched, but each one
picks these up on its **next pull or restart** — including an unplanned restart, since `8.5`
is a mutable tag.

| Change | What breaks |
|---|---|
| Horizon runs as `www-data` (was root) | Queue jobs writing **outside** `storage/` and `bootstrap/cache` — e.g. `public/uploads`, a custom filesystem disk root, a mounted export dir — now fail with permission denied. It surfaces as a job exception in `failed_jobs`, not a container error, so it is easy to miss. |
| `request_terminate_timeout = 120s` (was unset) | A hard kill for a wedged worker. Note this is **not** the limit most requests hit: the packaged `max_execution_time = 30` already caps PHP **CPU** time, and nginx's `fastcgi_read_timeout` caps the wall clock at 60s. The 120s only applies to a worker stuck in neither. |
| `imagemagick` CLI removed (extension kept) | `exec('convert …')` / `shell_exec('magick …')` fail. `Imagick` in PHP is unaffected. |
| ImageMagick policy hardened | `Imagick` reading/writing PS, EPS, PDF, XPS, MSL or MVG is denied. SVG still works. |
| `pm.max_children` 5 → 20 | Up to 4× the concurrent PHP processes, so 4× peak memory. Check the container's memory limit before deploying. |
| Client-IP reconstruction is now opt-in | Unchanged by default: `Request::ip()` still reports the direct peer. Set `TRUSTED_PROXIES` to your edge's address to get real client IPs — see below. |
| `add-apt-repository`, `lsb-release` removed | Consumer Dockerfiles calling them fail at build time (loud, not silent). |

## Rebuild cadence — read this first

`FROM ubuntu:24.04` is a **snapshot**. The Dockerfile runs `apt-get upgrade`, but that only
makes an image current *as of the moment it was built*. An image published once and never
rebuilt accumulates HIGH CVEs (openssl, nginx, ...) that surface in the image scan of every
downstream application, even though nothing in the application changed.

Rebuild cadence, not the Dockerfile, is the control:

- `.github/workflows/build.yml` builds, scans and publishes on every push to a version branch.
- `.github/workflows/scheduled-rebuild.yml` re-runs that weekly for every supported branch.

Two things are required for this to actually work:

1. **Repository secrets** `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` must be set.
2. **`scheduled-rebuild.yml` must exist on the default branch (`main`).** GitHub only runs
   `schedule` triggers there, so while it lives only on a version branch it will never fire.

Consuming applications must also build with `--pull` (or `pull: true` in
`docker/build-push-action`). Without it a cached `FROM jaylordibe/laravel-php:8.5` layer
means a refreshed base never reaches their build or their scan.

## Healthcheck

The image healthcheck hits `127.0.0.1:8080/fpm-ping`, which is answered by **php-fpm itself** via the
pool's `ping.path` — no application code involved. A green check therefore proves nginx and
php-fpm are both serving, and the image reports healthy even with no application deployed
into it.

It deliberately does *not* probe an application route such as Laravel's `/up`: a base image
that depends on app code marks every consumer lacking that route permanently unhealthy,
which blocks `depends_on: condition: service_healthy`.

`/fpm-ping` and `/fpm-status` are served by a listener **bound to the loopback interface**
(`127.0.0.1:8080`), not by an `allow 127.0.0.1` ACL on port 80. An ACL would be bypassable:
nginx rewrites `$remote_addr` via realip before the access module runs, so with private
ranges trusted any peer container could forge `X-Forwarded-For: 127.0.0.1` and be admitted.
A loopback bind is not reachable from outside the container at all.

> `conf/nginx/default.conf` passes `SCRIPT_FILENAME` in those two locations even though no
> file is executed. `cgi.fix_pathinfo=0` sends php-fpm down a code path that needs it;
> without it the request is rejected as "File not found." before reaching the ping handler.

## Horizon

`start-horizon-if-present.sh` supervises Horizon itself rather than delegating that to
supervisord, and the reason is a failure mode worth knowing about:

supervisord's `startretries` bounds *start* failures — a process that exits before
`startsecs` elapses. Horizon dies in roughly 130ms when Redis is unreachable, so with the
previous `startsecs=5` every attempt counted as a failed start and the 3-retry budget was
spent about six seconds after boot. A container that started before Redis was ready went
**FATAL permanently** and did not recover when Redis appeared: queue processing stopped
silently until someone ran `supervisorctl start horizon` by hand.

The wrapper now retries with a capped exponential backoff for as long as the outage lasts,
so a dependency being slow or briefly down is survivable. It also restarts Horizon after
`artisan horizon:terminate`, which is how a deploy asks it to pick up new code.

If the application has no Horizon (or no `artisan`), the wrapper exits 0 and supervisord
reports `EXITED` — not `FATAL`.

Tunable via container environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `HORIZON_BACKOFF_START` | `2` | First restart delay, seconds |
| `HORIZON_BACKOFF_MAX` | `60` | Backoff ceiling |
| `HORIZON_HEALTHY_RUN_SECONDS` | `60` | Run length that resets the backoff |
| `HORIZON_DEPENDENCY_TIMEOUT` | `120` | How long to wait for `vendor/autoload.php` |

`entrypoint.sh` reads one more:

| Variable | Default | Meaning |
|---|---|---|
| `TRUSTED_PROXIES` | *(empty)* | Space-separated addresses/CIDRs allowed to set the client IP via `X-Forwarded-For`. **Empty means no proxy is trusted** and `$remote_addr` is the true peer. Loopback is refused even if listed. |
| `EXTRA_WRITABLE_PATHS` | *(empty)* | Space-separated extra paths to give `www-data` at start, alongside `storage/` and `bootstrap/cache`. Use it for anything queue jobs write to — `public/uploads`, a custom disk root, a mounted export directory — since Horizon no longer runs as root. |

## Sizing

`conf/php/www.conf` sets `pm.max_children = 20` (the packaged default is **5**, a hard
ceiling of five concurrent PHP requests). Size it to the container:

    pm.max_children x peak per-process RSS  <=  container memory limit

A Laravel API request typically peaks at 80–150MB. `memory_limit` is 512M, but that is the
per-request *ceiling*, not the typical figure — don't size against it.

### Request time limits

Three different limits, governing three different things — raise the right one:

| Limit | Value | Governs |
|---|---|---|
| `max_execution_time` (`custom-php.ini`) | 30s | CPU time **inside PHP**. Excludes time in system calls, so a slow query or HTTP call does not count toward it. |
| `fastcgi_read_timeout` (`default.conf`) | 60s | Wall clock nginx waits — this is what bounds the IO-bound requests above ignores. |
| `request_terminate_timeout` (`www.conf`) | 120s | Hard kill for a worker wedged in neither of the above. |

Container environment variables are **not** visible to PHP (`clear_env` is left at its
secure default). Applications read configuration from `.env`.

## Trusted proxies

`Request::ip()`, access logs, and anything keyed on the client address come from
`$remote_addr`. nginx will only rebuild that from `X-Forwarded-For` for peers listed in
`TRUSTED_PROXIES`, which is **empty by default**.

    TRUSTED_PROXIES="10.0.1.5"            # the edge, by address
    TRUSTED_PROXIES="10.0.1.0/24 10.0.2.7"

Do not widen this to the whole RFC1918 space. Every address trusted here can set its own
`$remote_addr` simply by sending the header, so trusting `10.0.0.0/8` on a shared
Kubernetes pod CIDR makes every pod in the cluster able to impersonate any client IP —
defeating IP allowlists and letting an attacker claim to be `127.0.0.1`. Loopback is
refused even if you list it explicitly.

A malformed value fails the container at start with a clear message rather than leaving
nginx crash-looping.

## Privilege model

| Process | User |
|---|---|
| supervisord (PID 1) | root — must `setuid` its children |
| nginx master | root — binds `:80` |
| nginx workers | `www-data` |
| php-fpm master | root — creates the socket, opens stderr |
| php-fpm workers | `www-data` (pinned in `conf/php/www.conf`) |
| horizon | `www-data` |

Every process that handles a request or runs application code is unprivileged. This is why
Trivy `DS-0002` is accepted — the reasoning is recorded in `.trivyignore`.

`entrypoint.sh` takes ownership of `storage/` and `bootstrap/cache` for `www-data` at start,
touching only the files that are actually wrongly owned. Extend the list with
`EXTRA_WRITABLE_PATHS`.

## PHP upgrade checklist

1. `Dockerfile` — `PHP_VERSION`. This is the **only** place the version is written.
   The config files carry an `@PHP_VERSION@` placeholder that the build substitutes,
   and the build fails if any placeholder survives, so the fpm socket path and the
   fpm binary name cannot drift out of step.
2. `.github/workflows/scheduled-rebuild.yml` — the branch matrix, when adding a version.
   This lives on `main`, not on the version branch.

`build.sh` derives its tag from the current branch, so it needs no edit.

    grep -rn "8\.5" Dockerfile .github/    # should match PHP_VERSION and the matrix only

## Local build

`build.sh` builds multi-arch and pushes. CI is the canonical path — prefer pushing to the
version branch and letting `build.yml` publish, so nothing reaches Docker Hub without
passing the Trivy gate and the runtime checks.
