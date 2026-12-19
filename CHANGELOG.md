# Changelog

What changed in `jaylordibe/laravel-php` that a consumer has to know about, newest first.
The weekly rebuilds that only bring OS and PHP security updates are not listed.

A change reaches a container when it is **re-created from a freshly pulled image**
(`compose pull && up`, a rescheduled pod); a plain restart keeps the image it already has. A
deployment pinned by digest gets it only when it accepts the digest bump, so check each row
against your deployment before accepting one.

## Unreleased — PHP from the official image; 8.5, 8.4 and 8.3 from `main`

Every line is now built on the official `php:<line>-fpm-trixie` image (Debian 13) instead of
Ubuntu 24.04 with Ondřej Surý's packages. The entrypoint, supervisord, nginx, `as-app`,
`HORIZON_ENABLED`, every environment variable and the web root are unchanged.

| Change | What to do |
|---|---|
| **PHP's configuration moved to `$PHP_INI_DIR`** (`/usr/local/etc/php`); pool files to `/usr/local/etc/php-fpm.d/` | Any file a child Dockerfile or mount puts under `/etc/php/` now stops the container at start with a message — it is never silently ignored. Move it: an ini file that applied to both SAPIs (`cli/conf.d` and `fpm/conf.d`) goes to `$PHP_INI_DIR/conf.d/`, which both read; a php-fpm-only setting (`fpm/conf.d`, `fpm/php.ini`) goes in a pool file, `/usr/local/etc/php-fpm.d/zz-app.conf`, under a `[www]` line, as `php_value[memory_limit] = 256M` — in `conf.d` it would also limit artisan and Horizon; a pool file (`fpm/pool.d`) goes to `/usr/local/etc/php-fpm.d/`. See [PHP configuration](README.md#php-configuration). |
| The OS is **Debian 13** (was Ubuntu 24.04) | A child Dockerfile that installs packages by Ubuntu-only names, or reads `/etc/lsb-release`, must use the Debian equivalents. `apt-get` itself is unchanged. `gpg` is no longer installed (install `gnupg` to add an apt repository) and the Ubuntu `ubuntu` user (uid 1000) does not exist. |
| The image declares `EXPOSE 80` and, inherited from the official image, `EXPOSE 9000` (it declared none before) | Nothing listens on 9000. nginx-proxy without `VIRTUAL_PORT` uses 80 when several ports are exposed, so it routes as before; `docker run -P` now also publishes 9000, where nothing answers. Publish 80 explicitly. |
| PHP's own binaries are `/usr/local/bin/php` and `/usr/local/sbin/php-fpm` | `php`, `php<line>` and `php-fpm<line>` still resolve. `phpenmod`/`phpdismod` are gone: use `docker-php-ext-enable` or a `conf.d` file. |
| php-fpm clears its workers' environment (`clear_env = yes`, now explicit) | Unchanged from the Ubuntu images. Container variables are not visible to request-serving PHP; Laravel reads `.env` or its cached config. |
| The image stop signal is **SIGTERM** (the official image's is SIGQUIT) | Nothing to do: `docker stop` drains Horizon and the web stack as before. A platform that overrides the stop signal should send SIGTERM. |
| ImageMagick is **7** (was 6) | `Imagick` and the hardened policy are unchanged; the policy lives in `/etc/ImageMagick-7/`. |
| Every extension the images had is still there, built the same way (redis with the igbinary serializer and lzf, zstd and lz4 compression). New: `pdo_sqlite` and `sqlite3` in every line, and `bz2` in 8.5 | Nothing to do. |
| **8.4 and 8.3 are built from `main`** and match `8.5` | Moving from the Ubuntu `8.4`/`8.3` (8.4.10, 8.3.16) brings **every row of this changelog** at once, back to 2026-08-11 — read them all; the ones that change behaviour are commands passed to the container now running, Horizon as `www-data`, `pm.max_children` 5 → 20 and the 120s request limit. Beyond those: **Node, npm, Yarn and redis-server are no longer in the image** — install Node in your own build stage and run Redis as its own service; `wget`, `nano`, `php-cgi`, the compiler toolchain (`gcc`, `make`) and `/etc/nginx/dhparam.pem` are gone; Horizon logs to the container output instead of `storage/logs/horizon.log`; uploads go up to 200M per file and 220M per request (were 100M and 120M). PHP moves to the current patch release. The previous images stay available, unchanged and never rebuilt, as `8.4-legacy` and `8.3-legacy`. |
| The image is larger: about 680 MB uncompressed on arm64 (the Ubuntu `8.5` was about 300 MB) | The official PHP image is about 520 MB of that: it keeps a compiler toolchain and PHP's headers so extensions can be built on it, and a layer built on top cannot remove bytes from the layers below. Plan registry storage and cold-pull time accordingly. |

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
