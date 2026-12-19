# Changelog

What changed in `jaylordibe/laravel-php:8.5` that a consumer has to know about, newest first.
The weekly rebuilds that only bring OS and PHP security updates are not listed.

A change reaches a container when it is **re-created from a freshly pulled `8.5`**
(`compose pull && up`, a rescheduled pod); a plain restart keeps the image it already has. A
deployment pinned by digest gets it only when it accepts the digest bump, so check each row
against your deployment before accepting one.

## 2026-10-24

| Change | What to do |
|---|---|
| `TRUSTED_PROXIES` accepts commas | Entries may be separated by commas (the form Laravel reads), spaces or line breaks; `EXTRA_WRITABLE_PATHS` takes spaces or line breaks. |

## 2026-10-22

| Change | What to do |
|---|---|
| **PHP 8.5.12 or newer is required**; the build fails otherwise | Nobody at runtime. A build that cannot get 8.5.12+ from the PPA now fails instead of publishing an older PHP. |
| **`WORKDIR /var/www/html`** (was `/`) | A child Dockerfile with no `WORKDIR` of its own whose `COPY`/`RUN` used paths relative to `/` now resolves them against `/var/www/html`. Set your own `WORKDIR` or use absolute paths. Commands such as `docker run <image> php artisan migrate` now work without one. |
| **Forwarded headers are filtered when `TRUSTED_PROXIES` is set** | X-Forwarded-Proto/Host/Port/Prefix now reach PHP only from a listed proxy, and X-Forwarded-For/Forwarded never do (nginx has already put the client in `REMOTE_ADDR`). With `TRUSTED_PROXIES` **unset** nothing changes. If you set it, configure Laravel as in [Trusted proxies](README.md#trusted-proxies) — this fixes a case where `trustProxies(at: '*')` returned a client-supplied IP. |
| `TRUSTED_PROXIES` is validated | Each entry must be an IP, a CIDR or a hostname (hostnames are resolved once, at start, as nginx did before). A `/0` network or anything else stops the container with a message. Loopback is still skipped with a message — and a value with **only** loopback in it now filters forwarded headers (none pass) instead of passing them all through. |
| **Graceful shutdown now drains**: nginx stops before php-fpm, nginx waits up to 30s for in-flight requests, php-fpm then up to 10s | A stop used to cut in-flight requests off with a 502 within about a second. Give the web service a stop grace period of **at least 60s** (plus your longest Horizon job if Horizon runs in the same container), or the platform SIGKILLs part-way. |
| `request_terminate_timeout_track_finished = yes` | Work after the response — terminable middleware, `dispatchAfterResponse()` jobs — is now killed with the request at 120s instead of running unbounded. Move anything longer onto the queue. |
| php-fpm status has its own listener | `/fpm-status` on `127.0.0.1:8080` now answers even when every worker is busy. `/fpm-ping` is unchanged and still reflects saturation. New: `healthcheck.sh liveness`. |
| Pool sizing and slow-request logging are environment variables | Defaults are unchanged (`pm.max_children = 20` …). Invalid values stop the container at start. Slow requests (over 5s) are now logged — see [Slow requests](README.md#slow-requests). A mounted `www.conf` or `[www]` override still wins. |
| `HORIZON_*` tunables are validated | Each must be a whole number of seconds ≥ 1, and `HORIZON_BACKOFF_MAX` ≥ `HORIZON_BACKOFF_START`. Otherwise the container stops at start with a message (was: a broken retry loop). |
| `EXTRA_WRITABLE_PATHS` entries are paths, not glob patterns | `public/*` used to expand; list each directory explicitly. |
| nginx's body limit is 220M (was 200M) | It now equals PHP's `post_max_size`, so a full 200M file plus its multipart encoding is accepted instead of refused by nginx with 413. See [Upload limits](README.md#upload-limits). |
| `org.opencontainers.image.version` is `8.5` (was Ubuntu's `24.04`); `revision`/`created` labels added | Tooling that read the version label as the Ubuntu release. |

## 2026-10-13

| Change | What to do |
|---|---|
| A command passed to the container now **runs** (it used to be ignored, and supervisord started anyway) | A `docker run <image> <args>`, a compose `command:`, an orchestrator `args:`/`command`, or a `CMD` in a child Dockerfile — all silently ignored before — now replaces the web stack and runs as `www-data`. Remove it to keep the web stack. |
| `HORIZON_ENABLED` must be `true` or `false` | For the web stack, any other value stops the container at start, with a message naming the variable. Unset means `true`, as before. |
| The default command is now the image's `CMD`, and `/entrypoint.sh` with **no command** stops the container | A child image that sets its own `ENTRYPOINT` and execs `/entrypoint.sh` with no arguments (Docker resets the inherited `CMD` when a child sets `ENTRYPOINT`) exits at start with `no command to run`. Declare a `CMD` in the child, or pass the web-stack command explicitly. Children that keep the base `ENTRYPOINT` and set no `CMD` of their own are unaffected. |
| Horizon in the web stack is switched by `HORIZON_ENABLED`, not by editing `supervisord.conf` | `[program:horizon]` now reads `autostart=%(ENV_HORIZON_ENABLED)s`. A child image that disabled Horizon by rewriting a literal `autostart=true` no longer matches anything, and Horizon silently runs again. Set `HORIZON_ENABLED=false` instead. |
| The image `HEALTHCHECK` follows the running command | The web stack is still probed through php-fpm. Any other command reports healthy — it is PID 1, so its exit is the failure signal. A child that keeps the base `HEALTHCHECK` for a worker should replace it with an application-level check. |
| The ownership fix no longer follows links | `storage/`, `bootstrap/cache` and `EXTRA_WRITABLE_PATHS` entries are chowned without following symlinks (`chown -h`), and a regular file with more than one hard link is skipped. A symlink into a mounted directory, or a hard-linked file, keeps its owner — give such a target to `www-data` yourself. |

## 2026-08-11

| Change | What to do |
|---|---|
| Horizon runs as `www-data` (was root) | Queue jobs writing **outside** `storage/` and `bootstrap/cache` — e.g. `public/uploads`, a custom filesystem disk root, a mounted export dir — now fail with permission denied. It surfaces as a job exception in `failed_jobs`, not a container error, so it is easy to miss. |
| `request_terminate_timeout = 120s` (was unset) | A hard kill for any request still executing after 120s of wall clock. nginx answers 504 at 60s but does not stop PHP; this is what frees the worker. See [Request time limits](README.md#request-time-limits). |
| `imagemagick` CLI removed (extension kept) | `exec('convert …')` / `shell_exec('magick …')` fail. `Imagick` in PHP is unaffected. |
| ImageMagick policy hardened | `Imagick` reading/writing PS, EPS, PDF, XPS, MSL or MVG is denied. SVG still works. |
| `pm.max_children` 5 → 20 | Up to 4× the concurrent PHP processes, so 4× peak memory. Check the container's memory limit before deploying. |
| Client-IP reconstruction is now opt-in | Unchanged by default: `Request::ip()` still reports the direct peer. Set `TRUSTED_PROXIES` to your edge's address to get real client IPs — see below. |
| `add-apt-repository`, `lsb-release` removed | Consumer Dockerfiles calling them fail at build time (loud, not silent). |
