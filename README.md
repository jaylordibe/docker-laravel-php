# DOCKER + NGINX + LARAVEL + PHP 8.5

Base image for Laravel APIs: Ubuntu 24.04 + nginx + PHP-FPM + Horizon under supervisord.
Published as `jaylordibe/laravel-php:<php-version>`, one branch per PHP version.

## Running it

One image, two ways to run it:

| Run | What runs | User | Use it for |
|---|---|---|---|
| `docker run <image>` (default `CMD`) | supervisord → nginx + php-fpm + Horizon | root master, `www-data` workers | Local development; a single-container deployment |
| `docker run -e HORIZON_ENABLED=false <image>` | supervisord → nginx + php-fpm | same | The **web** service when Horizon runs separately |
| `docker run <image> <command>` | `<command>` alone, as **PID 1** | `www-data` | Separate services: `php artisan horizon` (worker), `php artisan schedule:run` (scheduler), `php artisan migrate --force` (migration) |

**For anything that scales, run them as separate services**: web replicas with
`HORIZON_ENABLED=false`, and Horizon as its own `php artisan horizon` service. Left in
the web container, Horizon scales with web traffic — every web replica adds a Horizon
master, so queue concurrency and database connections become a function of HTTP load.

A passed command is PID 1, so the platform's stop signal reaches it directly: Horizon
installs a SIGTERM handler, finishes its in-flight jobs and exits. A command that installs
no handler ignores SIGTERM as PID 1 and is killed at the end of the grace period instead,
and nothing reaps orphaned children — run such commands with the platform's init
(`docker run --init`, compose `init: true`). The web stack works under an init too:
the healthcheck follows the entrypoint's own decision, not what sits at PID 1. Give the worker a stop grace period longer than
your longest job timeout — `docker stop` defaults to 10s, Kubernetes to 30s. The
platform's restart policy, not a process manager inside the container, is what keeps it
running.

A root shell for debugging bypasses the entrypoint: `docker run --rm -it --entrypoint bash <image>`.

**`docker exec` runs as root** — it bypasses the entrypoint too. Artisan run that way
(`config:cache`, a cron's `schedule:run`, a log line on a new day) leaves root-owned files
in `storage/` and `bootstrap/cache` that php-fpm and Horizon, as `www-data`, then cannot
rewrite. Run one-off commands as the application user:

    docker exec -u www-data <container> php artisan <command>

**Running something as the app from a child image** (a healthcheck, a setup step): use
`/usr/local/bin/as-app <command>`, this image's `gosu`. It is the one place the privilege
drop is written — `www-data`, inheritable capabilities cleared, `no_new_privs`, `HOME` set to
`www-data`'s home (`/var/www`) as `gosu` does — and it runs the command unchanged when already
unprivileged.

**Wrapping the entrypoint in a child image?** Docker resets an inherited `CMD` whenever
a child image sets its own `ENTRYPOINT`, so the child must declare `CMD` too — or pass
a command when it execs `/entrypoint.sh`. With nothing to run, the entrypoint stops
with an error instead of guessing.

**Pin it by digest** in anything you deploy — `jaylordibe/laravel-php:8.5@sha256:…` —
and let Dependabot or Renovate propose the bumps. `8.5` moves on every rebuild, so an
unpinned `FROM` makes the same commit build a different image tomorrow.

## Breaking changes for consumers

These change runtime behaviour. An existing container keeps running untouched; each one picks
these up when it is next **re-created from a freshly pulled `8.5`** (`compose pull && up`, a
rescheduled pod) — a plain restart reuses the image it already has. Consumers that pin by digest
pick them up only when they accept the digest bump.

| Change | What breaks |
|---|---|
| Horizon runs as `www-data` (was root) | Queue jobs writing **outside** `storage/` and `bootstrap/cache` — e.g. `public/uploads`, a custom filesystem disk root, a mounted export dir — now fail with permission denied. It surfaces as a job exception in `failed_jobs`, not a container error, so it is easy to miss. |
| `request_terminate_timeout = 120s` (was unset) | A hard kill for a wedged worker. Note this is **not** the limit most requests hit: the packaged `max_execution_time = 30` already caps PHP **CPU** time, and nginx's `fastcgi_read_timeout` caps the wall clock at 60s. The 120s only applies to a worker stuck in neither. |
| `imagemagick` CLI removed (extension kept) | `exec('convert …')` / `shell_exec('magick …')` fail. `Imagick` in PHP is unaffected. |
| ImageMagick policy hardened | `Imagick` reading/writing PS, EPS, PDF, XPS, MSL or MVG is denied. SVG still works. |
| `pm.max_children` 5 → 20 | Up to 4× the concurrent PHP processes, so 4× peak memory. Check the container's memory limit before deploying. |
| Client-IP reconstruction is now opt-in | Unchanged by default: `Request::ip()` still reports the direct peer. Set `TRUSTED_PROXIES` to your edge's address to get real client IPs — see below. |
| `add-apt-repository`, `lsb-release` removed | Consumer Dockerfiles calling them fail at build time (loud, not silent). |
| A command passed to the container now **runs** (it used to be ignored, and supervisord started anyway) | A `docker run <image> <args>`, a compose `command:`, an orchestrator `args:`/`command`, or a `CMD` in a child Dockerfile — all silently ignored before — now replaces the web stack and runs as `www-data`. Remove it to keep the web stack. |
| `HORIZON_ENABLED` must be `true` or `false` | For the web stack, any other value stops the container at start, with a message naming the variable. Unset means `true`, as before. |
| The default command is now the image's `CMD`, and `/entrypoint.sh` with **no command** stops the container | A child image that sets its own `ENTRYPOINT` and execs `/entrypoint.sh` with no arguments (Docker resets the inherited `CMD` when a child sets `ENTRYPOINT`) exits at start with `no command to run`. Declare a `CMD` in the child, or pass the web-stack command explicitly. Children that keep the base `ENTRYPOINT` and set no `CMD` of their own are unaffected. |
| Horizon in the web stack is switched by `HORIZON_ENABLED`, not by editing `supervisord.conf` | `[program:horizon]` now reads `autostart=%(ENV_HORIZON_ENABLED)s`. A child image that disabled Horizon by rewriting a literal `autostart=true` no longer matches anything, and Horizon silently runs again. Set `HORIZON_ENABLED=false` instead. |
| The image `HEALTHCHECK` follows the running command | The web stack is still probed through php-fpm. Any other command reports healthy — it is PID 1, so its exit is the failure signal. A child that keeps the base `HEALTHCHECK` for a worker should replace it with an application-level check. |
| The ownership fix no longer follows links | `storage/`, `bootstrap/cache` and `EXTRA_WRITABLE_PATHS` entries are chowned without following symlinks (`chown -h`), and a regular file with more than one hard link is skipped. A symlink into a mounted directory, or a hard-linked file, keeps its owner — give such a target to `www-data` yourself. |

## Rebuild cadence — read this first

`FROM ubuntu:24.04` is a **snapshot**. The Dockerfile runs `apt-get upgrade`, but that only
makes an image current *as of the moment it was built*. An image published once and never
rebuilt accumulates HIGH CVEs (openssl, nginx, ...) that surface in the image scan of every
downstream application, even though nothing in the application changed.

Rebuild cadence, not the Dockerfile, is the control:

- `.github/workflows/build.yml` builds, scans and publishes on every push to a version branch.
- `.github/workflows/scheduled-rebuild.yml`, on `main`, re-runs it weekly for each version branch it lists, calling that branch's `build.yml` by reference; that file is the authoritative list of supported branches. A branch joins once it carries the same entrypoint contract and CI scripts; adding one also means adding it to `main`'s `dependabot.yml` and to the `docker-hub` environment's deployment branches (below).

Three things are required for this to actually work, all in the repository settings:

1. **A `docker-hub` environment** holding `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` as
   *environment* secrets (not repository secrets, which every job could read), with its
   deployment branches restricted to exactly `main` and the supported version branches
   — not a `8.*` wildcard, which any new branch would match. Only the `promote`
   job runs in it. Use a CI-only Docker Hub access token for it, and rotate any token
   that was previously stored as a repository secret.
   No required reviewer: the weekly rebuild exists to publish OS security updates
   unattended, and a reviewer would hold every one of them until someone approves.
2. **`main` (the default branch) carries `.github/workflows/scheduled-rebuild.yml` and
   `.github/dependabot.yml`.** GitHub runs `schedule` triggers, and Dependabot reads its
   configuration, only from the default branch; both reference the version branches rather
   than copying their workflows.
3. **GitHub Packages enabled** for the repository: every build is staged in
   `ghcr.io/<owner>/laravel-php` with the workflow's own `GITHUB_TOKEN`.

Consuming applications must also build with `--pull` (or `pull: true` in
`docker/build-push-action`). Without it a cached `FROM jaylordibe/laravel-php:8.5` layer
means a refreshed base never reaches their build or their scan.

## Rolling back a bad release

Revert the offending commit on the version branch and let CI publish again. That is the
rollback that holds: the weekly rebuild republishes the branch head onto the version tag.

To bridge the gap until then, re-point the tag at the last good image **by digest** —
a dated tag (`8.5-YYYYMMDD`) is re-pushed by a second build on the same day, a digest
never changes:

```bash
docker buildx imagetools create --tag jaylordibe/laravel-php:8.5 \
    jaylordibe/laravel-php@sha256:<last good digest>
```

This needs a Docker Hub push credential, and lasts only until the next scheduled run.
Every publish's digest is printed in its `promote` job log, so the last good one is
always on record.

**The first CI publish is the exception.** Reverting it cannot republish: the workflow it
reverts to has no `docker-hub` environment and pushes before logging in. If that release
is bad, re-point by digest as above to the image `8.5` served before it
(`sha256:62a6b2eb5582de86e4c174375db402bc2e3891dd7dce2c31afc32c570ecdc94a`), disable the
scheduled rebuild on `main` so it does not overwrite the re-point, and fix forward on `8.5`.

Consumers pinned by digest are untouched either way; a consumer rolls back by reverting
its own digest bump.

## Healthcheck

`healthcheck.sh` follows what the container runs.

For the **web stack** it hits `127.0.0.1:8080/fpm-ping`, which is answered by **php-fpm itself** via the
pool's `ping.path` — no application code involved. A green check therefore proves nginx and
php-fpm are both serving, and the image reports healthy even with no application deployed
into it.

For a **passed command** it reports healthy: the command is PID 1, so if it dies the
container exits and the restart policy takes over. Probing php-fpm there would mark every
worker unhealthy. Application-level worker health (is Horizon actually working the queue?)
belongs to the consuming image, which knows its workers.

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

This section is about Horizon **inside the web stack** (`HORIZON_ENABLED=true`, the
default). A separate `php artisan horizon` service does not use the wrapper at all — the
platform supervises it.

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

`entrypoint.sh` and supervisord read these:

| Variable | Default | Meaning |
|---|---|---|
| `HORIZON_ENABLED` | `true` | Whether the web stack starts Horizon. Set `false` on the web service when Horizon runs as its own service. Only `true`/`false` are accepted. |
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
before anything runs as `www-data`, touching only the entries that are actually wrongly owned.
Extend the list with `EXTRA_WRITABLE_PATHS` (operator configuration: whatever it names becomes
`www-data`'s). The walk never follows a symlink, never re-resolves a parent directory
(`find -execdir`), and skips a regular file with more than one hard link, so nothing planted in
those writable trees can steer it onto a file outside them. It relies on the kernel's
`fs.protected_hardlinks` (on by default on mainstream distributions) to stop a hard link to
someone else's file being created in the first place — keep it on for hosts running this image.

## PHP upgrade checklist

1. `Dockerfile` — `PHP_VERSION`. This is the **only** place the version is written.
   The config files carry an `@PHP_VERSION@` placeholder that the build substitutes,
   and the build fails if any placeholder survives, so the fpm socket path and the
   fpm binary name cannot drift out of step.
2. On `main`: add a job for the new branch to `.github/workflows/scheduled-rebuild.yml`
   (it calls that branch's `build.yml` by reference), and an update entry with its
   `target-branch` to `.github/dependabot.yml`.

`build.sh` derives its tag from the current branch, so it needs no edit.

    grep -rn "8\.5" Dockerfile .github/    # should match PHP_VERSION and the matrix only

## Local build

`build.sh` builds for this machine's architecture and loads the result locally as
`laravel-php:<branch>-local`. It never pushes and never touches git.

**Only CI publishes.** Push the version branch and `build.yml` builds once, stages it in
GHCR, scans the Dockerfile and the image with Trivy, boots it to verify the runtime model,
and only then — in a separate `promote` job, the one place the Docker Hub credential
exists — copies that exact digest onto `<branch>` and `<branch>-YYYYMMDD`. Nothing reaches
Docker Hub without passing those gates, and every published image traces back to a commit.

Run the image checks against a local build the same way CI does:

    ./build.sh
    .github/scripts/verify-image.sh laravel-php:8.5-local
