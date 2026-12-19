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
your longest job timeout — `docker stop` defaults to 10s, Kubernetes to 30s — and the web
service at least 60s (see [Graceful shutdown](#graceful-shutdown)). The platform's restart
policy, not a process manager inside the container, is what keeps it running.

Every command starts in `/var/www/html` (the image's `WORKDIR`), so `php artisan …` resolves
without a child image setting it.

[`examples/compose.production.yml`](examples/compose.production.yml) shows the web and Horizon
services side by side, with the pool, proxy and stop settings below filled in.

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

## Upgrading to this release

Like every change below, these reach a container when it is **re-created from a freshly
pulled `8.5`**; a digest pin picks them up only when the bump is accepted. Check each row
against your deployment before accepting it.

| Change | Who is affected, and what to do |
|---|---|
| **PHP 8.5.12 or newer is required**; the build fails otherwise | Nobody at runtime. A build that cannot get 8.5.12+ from the PPA now fails instead of publishing an older PHP. |
| **`WORKDIR /var/www/html`** (was `/`) | A child Dockerfile with no `WORKDIR` of its own whose `COPY`/`RUN` used paths relative to `/` now resolves them against `/var/www/html`. Set your own `WORKDIR` or use absolute paths. Commands such as `docker run <image> php artisan migrate` now work without one. |
| **Forwarded headers are filtered when `TRUSTED_PROXIES` is set** | X-Forwarded-Proto/Host/Port/Prefix now reach PHP only from a listed proxy, and X-Forwarded-For/Forwarded never do (nginx has already put the client in `REMOTE_ADDR`). With `TRUSTED_PROXIES` **unset** nothing changes. If you set it, configure Laravel as in [Trusted proxies](#trusted-proxies) — this fixes a case where `trustProxies(at: '*')` returned a client-supplied IP. |
| `TRUSTED_PROXIES` is validated | Each entry must be an IP, a CIDR or a hostname (hostnames are resolved once, at start, as nginx did before). A `/0` network or anything else stops the container with a message. Loopback is still skipped with a message — and a value with **only** loopback in it now filters forwarded headers (none pass) instead of passing them all through. Entries may be separated by commas (the form Laravel reads), spaces or line breaks; `EXTRA_WRITABLE_PATHS` takes spaces or line breaks. |
| **Graceful shutdown now drains**: nginx stops before php-fpm, nginx waits up to 30s for in-flight requests, php-fpm then up to 10s | A stop used to cut in-flight requests off with a 502 within about a second. Give the web service a stop grace period of **at least 60s** (plus your longest Horizon job if Horizon runs in the same container), or the platform SIGKILLs part-way. |
| `request_terminate_timeout_track_finished = yes` | Work after the response — terminable middleware, `dispatchAfterResponse()` jobs — is now killed with the request at 120s instead of running unbounded. Move anything longer onto the queue. |
| php-fpm status has its own listener | `/fpm-status` on `127.0.0.1:8080` now answers even when every worker is busy. `/fpm-ping` is unchanged and still reflects saturation. New: `healthcheck.sh liveness`. |
| Pool sizing and slow-request logging are environment variables | Defaults are unchanged (`pm.max_children = 20` …). Invalid values stop the container at start. Slow requests (over 5s) are now logged — see [Slow requests](#slow-requests). A mounted `www.conf` or `[www]` override still wins. |
| `HORIZON_*` tunables are validated | Each must be a whole number of seconds ≥ 1, and `HORIZON_BACKOFF_MAX` ≥ `HORIZON_BACKOFF_START`. Otherwise the container stops at start with a message (was: a broken retry loop). |
| `EXTRA_WRITABLE_PATHS` entries are paths, not glob patterns | `public/*` used to expand; list each directory explicitly. |
| nginx's body limit is 220M (was 200M) | It now equals PHP's `post_max_size`, so a full 200M file plus its multipart encoding is accepted instead of refused by nginx with 413. See [Upload limits](#upload-limits). |
| `org.opencontainers.image.version` is `8.5` (was Ubuntu's `24.04`); `revision`/`created` labels added | Tooling that read the version label as the Ubuntu release. |

## Breaking changes for consumers (previous release)

These change runtime behaviour. An existing container keeps running untouched; each one picks
these up when it is next **re-created from a freshly pulled `8.5`** (`compose pull && up`, a
rescheduled pod) — a plain restart reuses the image it already has. Consumers that pin by digest
pick them up only when they accept the digest bump.

| Change | What breaks |
|---|---|
| Horizon runs as `www-data` (was root) | Queue jobs writing **outside** `storage/` and `bootstrap/cache` — e.g. `public/uploads`, a custom filesystem disk root, a mounted export dir — now fail with permission denied. It surfaces as a job exception in `failed_jobs`, not a container error, so it is easy to miss. |
| `request_terminate_timeout = 120s` (was unset) | A hard kill for any request still executing after 120s of wall clock. nginx answers 504 at 60s but does not stop PHP; this is what frees the worker. See [Request time limits](#request-time-limits). |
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
Every publish's digest is in its run's summary and `promote` job log, and the `build` job
keeps a **release record** artifact (90 days): index and per-architecture digests, source
revision, attestations, and the PHP and package versions each architecture actually runs. So
the last good digest — and what was in it — is always on record.

**The first CI publish is the exception.** Reverting it cannot republish: the workflow it
reverts to has no `docker-hub` environment and pushes before logging in. If that release
is bad, re-point by digest as above to the image `8.5` served before it
(`sha256:62a6b2eb5582de86e4c174375db402bc2e3891dd7dce2c31afc32c570ecdc94a`), disable the
scheduled rebuild on `main` so it does not overwrite the re-point, and fix forward on `8.5`.

Consumers pinned by digest are untouched either way; a consumer rolls back by reverting
its own digest bump.

## Health

Four different questions, answered in different places. Wire each to the thing that acts on it.

| Question | Probe | Answered by | Fails when |
|---|---|---|---|
| **Liveness** — is the web stack alive at all? | `healthcheck.sh liveness` | php-fpm's status page, from its own socket and pool | nginx or the php-fpm master is down. Not when workers are merely busy. |
| **Readiness / saturation** — can it take a request now? | `healthcheck.sh` (the image `HEALTHCHECK`) | php-fpm's ping, answered by an **application** worker | as above, **or** every worker is busy for 4s |
| **Application health** — does the app work? | your route, e.g. Laravel's `/up` | your code | database, cache, config… — your call |
| **Queue-worker health** — is Horizon working the queue? | your command (`horizon:status` or similar) | your code | — |

The first two need no application, which is why the image ships them: a base image that probed
`/up` would mark every consumer lacking that route permanently unhealthy, blocking
`depends_on: condition: service_healthy`. The last two only the application can answer.

**Docker only reports health.** The Engine and Compose record `unhealthy` but restart a
container only when its main process **exits** (restart policies are defined in terms of
exits). A Swarm service does replace a task that fails its health check. Kubernetes ignores
the image `HEALTHCHECK` entirely and runs the probes you define:

```yaml
livenessProbe:            # restart only if the stack is really dead
  exec: { command: ["/usr/local/bin/healthcheck.sh", "liveness"] }
  periodSeconds: 10
  failureThreshold: 3
readinessProbe:           # stop routing to a saturated pod, without restarting it
  exec: { command: ["/usr/local/bin/healthcheck.sh"] }
  periodSeconds: 5
  failureThreshold: 2
```

Using the readiness probe for liveness restarts a container for being busy, which drops every
in-flight request and moves the load onto fewer replicas.

For a **passed command** (`php artisan horizon`, …) both probes report healthy: the command is
PID 1, so if it dies the container exits and the restart policy takes over. Probing php-fpm
there would mark every worker unhealthy.

`/fpm-ping` and `/fpm-status` are served by a listener **bound to the loopback interface**
(`127.0.0.1:8080`), not by an `allow 127.0.0.1` ACL on port 80. An ACL would be bypassable:
nginx rewrites `$remote_addr` via realip before the access module runs, so any trusted proxy
could forge `X-Forwarded-For: 127.0.0.1` and be admitted. A loopback bind is not reachable from
outside the container at all. Read the status page from inside:

    docker exec <container> curl -s 'http://127.0.0.1:8080/fpm-status?full'

`listen queue` above 0 and a rising `max children reached` mean requests are waiting for a
worker.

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

Each is a whole number of seconds, at least 1, and `HORIZON_BACKOFF_MAX` must not be below
`HORIZON_BACKOFF_START`; the container stops at start, naming the variable, otherwise.

On a container stop the wrapper forwards SIGTERM to Horizon, **waits** for it to finish its
in-flight jobs, and does not restart it. In the web stack Horizon is stopped first, before
nginx and php-fpm, so it is not picking up new jobs while the web side drains.

`entrypoint.sh` and supervisord read these:

| Variable | Default | Meaning |
|---|---|---|
| `HORIZON_ENABLED` | `true` | Whether the web stack starts Horizon. Set `false` on the web service when Horizon runs as its own service. Only `true`/`false` are accepted. |
| `TRUSTED_PROXIES` | *(empty)* | Comma-separated addresses, CIDRs or hostnames (spaces work too) allowed to set the client IP via `X-Forwarded-For`. **Empty means no proxy is trusted** and `$remote_addr` is the true peer. Loopback is refused even if listed. |
| `EXTRA_WRITABLE_PATHS` | *(empty)* | Space-separated extra paths to give `www-data` at start, alongside `storage/` and `bootstrap/cache`. Use it for anything queue jobs write to — `public/uploads`, a custom disk root, a mounted export directory — since Horizon no longer runs as root. Paths, not glob patterns. |
| `PHP_FPM_PM_MAX_CHILDREN` | `20` | Most requests PHP executes at once. See [Sizing](#sizing). |
| `PHP_FPM_PM_START_SERVERS` | `4` | Workers started with the pool. |
| `PHP_FPM_PM_MIN_SPARE_SERVERS` | `2` | Idle workers kept ready. |
| `PHP_FPM_PM_MAX_SPARE_SERVERS` | `8` | Idle workers beyond this are stopped. |
| `PHP_FPM_PM_MAX_REQUESTS` | `500` | Requests per worker before it is recycled (`0`: never). |
| `PHP_FPM_SLOWLOG_TIMEOUT` | `5` | Seconds before a running request is logged as slow (`0`: off). See [Slow requests](#slow-requests). |

The pool values must satisfy `MIN_SPARE ≤ START ≤ MAX_SPARE ≤ MAX_CHILDREN`, with
`MAX_CHILDREN` and `MIN_SPARE` at least 1, as plain decimal numbers. Anything else stops the
container at start with a message naming the variable, and the whole php-fpm configuration
(including any pool file you mount) is checked with `php-fpm -t` before supervisord starts.
They are read by php-fpm's master only; application code does not see them.

To replace the pool settings wholesale instead, mount a file — it wins over the variables:

    # /etc/php/8.5/fpm/pool.d/zz-override.conf
    [www]
    pm.max_children = 8

## Sizing

`pm.max_children` is how many requests PHP executes at once; the next one waits in php-fpm's
listen queue. The image default is 20 (the Debian package's is 5). **Neither is a
recommendation** — the right number depends on this container's memory limit, what else runs in
it, and how much memory *your* application's workers actually use. Set it with
`PHP_FPM_PM_MAX_CHILDREN` per deployment;
[`examples/compose.production.yml`](examples/compose.production.yml) is a worked example
with 8.

Budget the container's memory, not just the workers:

    memory for workers = container memory limit
                       − OPcache shared memory      (opcache.memory_consumption 128M
                                                     + interned strings 16M, shared once)
                       − php-fpm master, nginx, supervisord
                       − Horizon, if HORIZON_ENABLED=true here (its master, supervisors and
                         every worker process — each a full PHP CLI process)
                       − headroom for spikes, temporary files and page cache (10–20%)

    pm.max_children = memory for workers ÷ per-worker memory at p95

**Measure per-worker memory; don't assume it.** `memory_limit` (512M) is a per-request ceiling,
not a typical figure. Measure under representative traffic — a load test replaying real routes,
or production during a busy period — from the inside:

    # PHP's peak memory for each worker's last request (no extra privileges needed)
    docker exec <container> curl -s 'http://127.0.0.1:8080/fpm-status?full' | grep 'last request memory'
    # each worker's resident memory — an UPPER bound: it counts the shared OPcache pages too
    docker exec <container> ps -o pid,rss,comm -u www-data
    # the whole container, which is what the memory limit actually applies to
    docker stats --no-stream <container>

The most honest figure is the container total at peak with every worker busy: watch
`docker stats` while load holds `active processes` at `pm.max_children`, and compare with the
same container idle. Per-process *proportional* memory (PSS, with shared pages divided out) is
in `/proc/<pid>/smaps_rollup`, but reading another process's memory map needs the same
`SYS_PTRACE` capability as slowlog traces (see [Slow requests](#slow-requests)); without it the
read is refused, even for root.

Take a high percentile, not the mean — one report route can be several times the median —
and remember `pm.max_requests` recycles workers, so a slow leak shows as growth between
recycles. Then check the result under the same load: `max children reached` and `listen
queue` on the status page say whether requests are waiting for workers, and CPU says whether
more workers would help at all (for CPU-bound requests, workers beyond the core count mostly
add contention).

### Request time limits

Three limits, governing three different things — raise the right one:

| Limit | Value | Governs | When it fires |
|---|---|---|---|
| `max_execution_time` (`custom-php.ini`) | 30s | **CPU time** the PHP process consumes. Time spent waiting — on the database, an HTTP call, Redis, `sleep()` — does not count. | A fatal "Maximum execution time exceeded" inside PHP. |
| `fastcgi_read_timeout` (`default.conf`) | 60s | How long **nginx** waits between reads of PHP's response — for a script that sends nothing until it is done, the whole run. | nginx answers **504**. PHP is **not** stopped; the worker keeps running. |
| `request_terminate_timeout` (`www.conf`) | 120s | **Wall clock** a worker may spend on one request, including after-response work (`track_finished`). | php-fpm kills the worker. This is what frees it after a 504. |

So an I/O-bound request (a slow query) can occupy a worker for up to 120s while its client got a
504 at 60s — a reason slow requests eat into `pm.max_children` capacity. Queue jobs are
unaffected by all three: they run in the CLI (no `max_execution_time`) under Horizon's own
`timeout`, configured in `config/horizon.php`.

## Slow requests

A request still executing after `PHP_FPM_SLOWLOG_TIMEOUT` seconds (default **5**) produces a
warning in `docker logs`, naming the worker, script, method and URI:

    WARNING: [pool www] child 31, script '/var/www/html/public/index.php' (request: "GET /index.php?…") executing too slow (5.01 sec), logging

That needs nothing extra. php-fpm also tries to attach the PHP **stack trace** of where the
request is, which it reads with `ptrace`. The root php-fpm master can only do that with the
`SYS_PTRACE` capability, which Docker does not grant by default; without it the warning is
followed by `failed to ptrace(ATTACH) child …: Operation not permitted`. To get traces for a
diagnosis window:

    docker run --cap-add SYS_PTRACE …        # compose: cap_add: [SYS_PTRACE]

The capability lands on the root processes (supervisord and the masters), not on php-fpm or
nginx workers, which run with no capabilities. Still, it lets root inside the container inspect
any process there, so prefer granting it while diagnosing rather than permanently. Note that
for Laravel the script is always `public/index.php` — the request URI is what identifies the
route.

## Graceful shutdown

On `docker stop` (SIGTERM to supervisord) the web stack stops **one program at a time**:

| Step | Program | Signal | Budget | What happens |
|---|---|---|---|---|
| 1 | Horizon (if enabled here) | TERM | until it exits | Finishes in-flight jobs; the wrapper waits and does not restart it. |
| 2 | nginx | QUIT | 30s (`worker_shutdown_timeout`) | Stops accepting connections at once; waits for in-flight requests. |
| 3 | php-fpm | QUIT | 10s (`process_control_timeout`) + 1s | Still serving while nginx drains; then lets any remaining work finish before TERM/KILL. |

The **platform's stop grace period must cover the whole sequence**, or it SIGKILLs the container
part-way:

- web service with `HORIZON_ENABLED=false`: at least **45s** — use **60s**;
- web stack with Horizon inside: 60s **plus** your longest job's timeout;
- separate `php artisan horizon` service: longest job timeout plus margin.

`docker stop` defaults to 10s and Kubernetes to 30s, both too short for the web stack. Set
`stop_grace_period` (compose), `--stop-timeout`/`docker stop -t` or
`terminationGracePeriodSeconds`. A request that needs longer than 30s to finish is cut off at
a stop; behind a load balancer, also deregister the container before it is stopped so no new
requests arrive (a Kubernetes `preStop` sleep of a few seconds covers endpoint propagation).

## Upload limits

| Limit | Value | Applies to |
|---|---|---|
| `upload_max_filesize` (`custom-php.ini`) | 200M | **each** uploaded file |
| `post_max_size` (`custom-php.ini`) | 220M | the **whole** request body: every file, every field, and the multipart encoding |
| `client_max_body_size` (nginx) | = `post_max_size` | the whole request body, checked before PHP sees it |

nginx's limit is **generated from `post_max_size` at build time**, so they cannot drift; change
the ini file only. The 20M margin is for multipart encoding and ordinary form fields — it is
not room for a second large file: two 150M files are each under the per-file limit but together
exceed the request limit. What a client sees:

- body over 220M → **413** from nginx, before PHP runs;
- one file over 200M (body under 220M) → the request reaches Laravel with that file's error
  `UPLOAD_ERR_INI_SIZE`; validate it (`'file' => 'max:…'`) to return a useful message;
- more than `max_file_uploads` (20) files → the extra files are dropped.

**The edge in front has its own limit**, and the smallest one along the path wins. Common ones
are much lower than 220M — the Kubernetes ingress-nginx default (`proxy-body-size`) is 1m, and
CDNs cap request bodies by plan. Set the edge to at least `post_max_size`, or lower these to
match the edge so the error comes from one predictable place.

## Trusted proxies

Two layers decide who the client is and whether the request was HTTPS: nginx in this image,
then Laravel's own trusted-proxy configuration. They have to agree.

**nginx.** `Request::ip()`, the access log and anything keyed on the client address come from
`REMOTE_ADDR`, which is nginx's `$remote_addr`. nginx rebuilds it from `X-Forwarded-For` only
for connections from an address in `TRUSTED_PROXIES` (empty by default), taking the rightmost
entry that is not itself a listed proxy.

    TRUSTED_PROXIES="10.0.1.5"            # the edge, by address
    TRUSTED_PROXIES="10.0.1.0/24,10.0.2.7" # comma-separated, as Laravel reads it; spaces work too
    TRUSTED_PROXIES="traefik"             # a hostname, resolved once at start

A forwarded header is a **claim made by whoever connected**, not evidence that a trusted proxy
sent it — any client can send `X-Forwarded-Proto: https` or `X-Forwarded-Host: evil.example`.
What reaches PHP therefore depends on the setting:

| | `TRUSTED_PROXIES` set | `TRUSTED_PROXIES` unset (default) |
|---|---|---|
| `REMOTE_ADDR` | the client, resolved by nginx (connection from a listed proxy), else the peer | the peer |
| `X-Forwarded-For`, `Forwarded` | **never passed** — already resolved into `REMOTE_ADDR` | passed; X-Forwarded-For with the peer appended, Forwarded as received |
| `X-Forwarded-Proto/Host/Port/Prefix` | passed **only** on connections from a listed proxy | passed from **every** peer, unfiltered |

**Laravel**, to match:

- **`TRUSTED_PROXIES` set** — trust what nginx passes: `->withMiddleware(fn ($m) =>
  $m->trustProxies(at: '*'))` (Laravel 11+; `$proxies = '*'` in older `TrustProxies`). This is
  safe *because* nginx strips forwarded headers from everyone but the listed proxy, and it is
  needed because `REMOTE_ADDR` is the resolved client, not the proxy's address, so listing the
  proxy's IP in Laravel would match nothing and HTTPS detection would fail.
- **`TRUSTED_PROXIES` unset** — Laravel is the only filter, so list the edge's exact address
  (`trustProxies(at: ['10.0.1.5'])`). `'*'` here believes any peer's headers: any client that can
  reach the container directly can then choose its IP, scheme and host.

**The edge must sanitize.** Whatever a listed proxy forwards is believed, including
`X-Forwarded-Host` — so the edge must overwrite these headers rather than pass a client's
through: set `X-Forwarded-Proto`/`-Host`/`-Port` from the connection, and *append* the client to
`X-Forwarded-For`. Set Laravel's `APP_URL` and, if the edge cannot be trusted with the host,
leave `HEADER_X_FORWARDED_HOST` out of `trustProxies(headers: …)`.

Do not widen `TRUSTED_PROXIES` to a whole private range. Every address trusted here can set its
own client address simply by sending the header, so trusting `10.0.0.0/8` on a shared
Kubernetes pod CIDR lets every pod in the cluster impersonate any client — defeating IP
allowlists and per-IP throttles. A `/0` network is refused; loopback is skipped with a message
(nothing inside the container proxies to nginx); anything that is not an IP, CIDR or hostname
stops the container at start with a clear message rather than leaving nginx crash-looping.
If every entry is skipped, forwarded headers are still filtered (none pass), not passed
through: setting `TRUSTED_PROXIES` always means "filter".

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
2. `Dockerfile` — `PHP_MIN_VERSION`, the security floor: the oldest patch release the build
   accepts, in both the CLI and php-fpm. Set it to the new branch's current release. Raise
   it on existing branches when PHP announces a security release, so a stale package source
   fails the build instead of publishing; `verify-image.sh` reads the same line.
3. On `main`: add a job for the new branch to `.github/workflows/scheduled-rebuild.yml`
   (it calls that branch's `build.yml` by reference), and an update entry with its
   `target-branch` to `.github/dependabot.yml`.

`build.sh` derives its tag from the current branch, so it needs no edit.

    grep -nE '^ *(PHP_VERSION|PHP_MIN_VERSION)=' Dockerfile    # the two values to change

## Local build

`build.sh` builds for this machine's architecture and loads the result locally as
`laravel-php:<branch>-local`. It never pushes and never touches git. Like CI it builds with
`--pull --no-cache`, so a local rebuild re-runs `apt-get upgrade` and gets the current
packages instead of a cached layer, and it labels the image with the commit (`-dirty` when the
working tree has uncommitted changes) and build time. For quick iteration on configuration,
run `docker build` directly.

**Only CI publishes.** Push the version branch and `build.yml` builds once, stages it in
GHCR, scans the Dockerfile and the image with Trivy, boots it to verify the runtime model,
and only then — in a separate `promote` job, the one place the Docker Hub credential
exists — copies that exact digest onto `<branch>` and `<branch>-YYYYMMDD`. Nothing reaches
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
