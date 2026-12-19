# DOCKER + NGINX + LARAVEL + PHP

Base image for Laravel APIs: the [official PHP image](https://hub.docker.com/_/php)
(`php:<line>-fpm-trixie`, Debian 13) + nginx + PHP-FPM + Horizon under supervisord, with
the extensions a Laravel application needs compiled in and a production PHP configuration.
Published as `jaylordibe/laravel-php`.

| Tag | What it is |
|---|---|
| `8.5`, `8.4`, `8.3` | One image per PHP line, all built from `main`. Rebuilt every week and on every change, so each carries the latest PHP patch release and OS security updates. |
| `8.5-YYYYMMDD`, `8.4-YYYYMMDD`, `8.3-YYYYMMDD` | That line's image as built on that day. |
| `8.4-legacy`, `8.3-legacy` | The last `8.4` and `8.3` images built on Ubuntu from the old version branches, kept unchanged for anyone not yet ready to move. Never rebuilt, so they collect unpatched CVEs. |
| `8.0` | Frozen: no longer rebuilt, so it collects unpatched CVEs. |

The three lines are the same image apart from PHP: same extensions, same configuration, same
behaviour.

What changed, and what to do about it, is in [CHANGELOG.md](CHANGELOG.md). How the image is
built, published and released is in [CONTRIBUTING.md](CONTRIBUTING.md).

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
and let Dependabot or Renovate propose the bumps. A line tag moves on every rebuild, so an
unpinned `FROM` makes the same commit build a different image tomorrow.

## Staying current

An image built once and never rebuilt collects HIGH CVEs (openssl, nginx, ...) that show up
in the image scan of every application built on it. So every line is rebuilt every Monday,
whenever the official PHP image publishes a patch release, and on every change — and that
only helps an application that picks the rebuild up:

- **Pin by digest** (`jaylordibe/laravel-php:8.5@sha256:…`) and let Dependabot or Renovate
  propose the bumps, as [Running it](#running-it) says.
- **Build with `--pull`** (`pull: true` in `docker/build-push-action`). Without it a cached
  `FROM jaylordibe/laravel-php:8.5` layer means a refreshed base never reaches your build or
  your scan.
- **Read [CHANGELOG.md](CHANGELOG.md) before accepting a bump.** A change reaches a container
  when it is re-created from the new image; a plain restart keeps the image it has.

To roll back, revert your own digest bump.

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

    # /usr/local/etc/php-fpm.d/zz-override.conf
    [www]
    pm.max_children = 8

Where every other PHP setting lives is in [PHP configuration](#php-configuration).

## Sizing

`pm.max_children` is how many requests PHP executes at once; the next one waits in php-fpm's
listen queue. The image default is 20 (PHP's is 5). **Neither is a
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
| `max_execution_time` (`fpm-php.ini`) | 30s | **CPU time** the PHP process consumes. Time spent waiting — on the database, an HTTP call, Redis, `sleep()` — does not count. | A fatal "Maximum execution time exceeded" inside PHP. |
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
| `upload_max_filesize` (`fpm-php.ini`) | 200M | **each** uploaded file |
| `post_max_size` (`fpm-php.ini`) | 220M | the **whole** request body: every file, every field, and the multipart encoding |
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

## PHP configuration

PHP reads its configuration from `$PHP_INI_DIR` (`/usr/local/etc/php`), as in the official
image. The Ubuntu paths of earlier images (`/etc/php/<line>/…`) are not read: any file found
under `/etc/php` stops the container at start with a message pointing here, rather than
being silently ignored.

| File | Read by | What it holds |
|---|---|---|
| `php.ini` | php-fpm | PHP's `php.ini-production`, then `conf/php/fpm-php.ini` (time, memory and upload limits) |
| `php-cli.ini` | the CLI (artisan, Horizon) | PHP's `php.ini-production`, then `conf/php/cli-php.ini` (no memory or time limit) |
| `conf.d/00-laravel-php.ini` | both | `conf/php/custom-php.ini`: no `X-Powered-By`, errors to stderr and never to the client, session cookie hardening, OPcache sizing |
| `conf.d/docker-php-ext-*.ini` | both | one per compiled extension |
| `/usr/local/etc/php-fpm.d/00-global.conf`, `www.conf` | php-fpm | this image's global settings and its only pool |

**To change a setting**, add a file to `conf.d` that sorts after the image's, e.g.
`$PHP_INI_DIR/conf.d/zz-app.ini` — in a child Dockerfile with `COPY`, or mounted. It applies
to php-fpm and the CLI alike. For a setting meant for php-fpm only — a lower
`memory_limit` that must not also cap artisan and Horizon — use a pool file instead,
`/usr/local/etc/php-fpm.d/zz-app.conf`:

    [www]
    php_value[memory_limit] = 256M

`php_value` behaves like an ini file (the application may still raise it with
`ini_set()`); `php_admin_value` locks it. A php-fpm pool setting goes in
`/usr/local/etc/php-fpm.d/zz-override.conf`; the `PHP_FPM_PM_*` variables cover the
common ones without a file.

The production baseline is PHP's own: assertions are not compiled in, exception traces carry no
argument values, and `$_ENV` is empty (`variables_order = GPCS`; Laravel reads its
environment through `getenv()`). php-fpm workers start with a cleared environment
(`clear_env = yes`), so a variable set on the container — a database password meant for
the entrypoint — is not readable by request-serving code; Laravel reads its configuration
from `.env` or a cached config, not from the process environment of a php-fpm worker.

OPcache revalidates file timestamps, so an edit to a bind-mounted file is served within
two seconds with no restart. A production image built from this one can turn that off
(`opcache.validate_timestamps = 0` in its own `conf.d` file), since its code never changes.

**Extensions.** bcmath, bz2, calendar, exif, ffi, ftp, gd (FreeType, JPEG, PNG, WebP,
AVIF, XPM), gettext, gmp, igbinary, imagick, intl, mysqli, opcache, pcntl, pdo_mysql,
pdo_pgsql, pdo_sqlite, pgsql, redis (igbinary serializer; lzf, zstd and lz4
compression), shmop, sockets, sysvmsg, sysvsem, sysvshm, xsl and zip, plus everything the
official image builds in (ctype, curl, dom, fileinfo, mbstring, openssl, sodium, …). To add
one in a child image, the official image's own tools are there; the compiler is not, so
install it for the build and remove it in the same layer:

```dockerfile
RUN apt-get update \
 && apt-get install -y --no-install-recommends $PHPIZE_DEPS \
 && pecl install <extension> && docker-php-ext-enable <extension> \
 && apt-get purge -y --auto-remove $PHPIZE_DEPS \
 && rm -rf /var/lib/apt/lists/*
```

`php`, `php<line>` (`/usr/bin`) and `php-fpm<line>` (`/usr/sbin`) still resolve, for
scripts written against earlier images; `php` and `php-fpm` on `PATH` are the official
image's.

## ImageMagick

The PHP `imagick` extension is installed, built against Debian's ImageMagick 7; the `imagemagick` command-line tools (`convert`,
`magick`) are not, so `exec()` or `shell_exec()` calls to them fail. The ImageMagick policy
denies the PS, PS2, PS3, EPS, PDF, XPS, MSL, MVG, TEXT, SHOW, WIN and PLT coders, so `Imagick`
cannot read or write those formats. No SVG coder is installed, so SVG cannot be read either
(this was already so in the Ubuntu images); rasterise SVGs before they reach `Imagick`.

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
