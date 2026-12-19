#!/usr/bin/env bash
#
# Verifies the image before it is published: the security model of the default web
# stack, and the runtime contract a deployment builds on — one image, run either as
# the web stack (the default CMD) or as a single command, with Horizon switchable off
# in the web stack and a healthcheck that follows what runs. No application is
# deployed into it, which is also what proves the healthcheck needs no app code; the
# behaviour tests below drop small PHP fixtures into a container where they need one.
#
#     .github/scripts/verify-image.sh <image>                  everything
#     VERIFY_SCOPE=smoke .github/scripts/verify-image.sh <image>
#                                                              versions, modules, config
#                                                              and a booting web stack —
#                                                              for an emulated architecture
#     PLATFORM=linux/arm64 ...                                 run that platform's image
#     PHP_LINE=8.4 ...                                         assert the image is that line
#
# Called by .github/workflows/build.yml against the exact digest it is about to
# publish, and runnable as-is against a local `./build.sh` result. Uses only docker
# and bash 3.2 builtins on the host, so it runs the same on the CI runner and on a
# Mac; everything else runs inside containers of the image under test.
#
# Every case that runs a container is BOUNDED: a regression that makes a one-shot
# command start the long-running web stack instead must fail here in seconds, not
# hang the job until the workflow timeout with no diagnosis. Every container and
# network this script creates carries its PID in the name and is removed on exit,
# however it exits, and so is the host directory the live-reload check mounts.
set -euo pipefail

IMAGE="${1:?usage: $0 <image>}"
SCOPE="${VERIFY_SCOPE:-full}"
PLATFORM="${PLATFORM:-}"
PREFIX="verify-$$"
WEB="${PREFIX}-web"
NET="${PREFIX}-net"
EXPECTED_LINE="${PHP_LINE:-}"
MOUNT_DIR=""
ONESHOT_SECONDS=60
# Generous: under QEMU emulation the web stack takes several times longer to boot.
READY_SECONDS=90

case "$SCOPE" in full|smoke) ;; *) echo "VERIFY_SCOPE must be full or smoke" >&2; exit 2 ;; esac

cleanup() {
    local ids
    ids="$(docker ps -aq --filter "name=^${PREFIX}-")"
    # shellcheck disable=SC2086 # one container ID per word
    [ -z "$ids" ] || docker rm -f $ids >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
    [ -z "$MOUNT_DIR" ] || rm -rf "$MOUNT_DIR"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
section() { echo "--- $*"; }

# docker run/create, pinned to PLATFORM when one is given.
platform_args=()
[ -z "$PLATFORM" ] || platform_args=(--platform "$PLATFORM")
drun() { docker run ${platform_args[@]+"${platform_args[@]}"} "$@"; }

# The image-config assertions below read the local image, so make sure it is local —
# and, with PLATFORM, that the local copy IS that platform's: a multi-platform ref
# pulled earlier for another architecture would otherwise be inspected (and, with
# the classic image store, run) in its place. A local-only build cannot be pulled,
# so it is accepted when its architecture already matches.
#
# A registry ref is narrowed to that platform's own manifest digest first. Pulling an
# INDEX digest for a second platform fails ("cannot overwrite digest") once another
# platform of the same index is local, as it is after verifying another architecture
# of the same image on one machine.
if [ -n "$PLATFORM" ]; then
    manifest="$(docker buildx imagetools inspect \
        --format '{{range .Manifest.Manifests}}{{if .Platform}}{{.Platform.OS}}/{{.Platform.Architecture}} {{.Digest}}{{"\n"}}{{end}}{{end}}' \
        "$IMAGE" 2>/dev/null | awk -v p="$PLATFORM" '$1 == p { print $2; exit }' || true)"
    if [ -n "$manifest" ]; then
        name="${IMAGE%@*}"
        case "${name##*/}" in *:*) name="${name%:*}" ;; esac
        IMAGE="${name}@${manifest}"
        echo "    ${PLATFORM} manifest: ${IMAGE}"
        docker pull -q --platform "$PLATFORM" "$IMAGE" >/dev/null || fail "cannot pull ${IMAGE}"
    fi
    actual="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$IMAGE" 2>/dev/null || true)"
    [ "$actual" = "$PLATFORM" ] || fail "no ${PLATFORM} image for ${IMAGE} (local copy: ${actual:-none})"
elif ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    docker pull -q "$IMAGE" >/dev/null
fi

# The image's line. CI passes the line it built (PHP_LINE), and the image must BE
# that line: trusting the image's own environment alone would let an image of one
# line pass as another's.
PHP_VERSION="$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE" \
    | sed -n 's/^PHP_VERSION=//p')"
[[ "$PHP_VERSION" =~ ^[0-9]+\.[0-9]+$ ]] || fail "the image's PHP_VERSION is '${PHP_VERSION}', not a major.minor line"
[ -z "$EXPECTED_LINE" ] || [ "$PHP_VERSION" = "$EXPECTED_LINE" ] \
    || fail "the image is PHP line ${PHP_VERSION}, not the expected ${EXPECTED_LINE}"

# The security floor is written once per line, in the Dockerfile next to the
# build-time assertion; this asserts the same floor against the image as it runs.
DOCKERFILE="$(cd "$(dirname "$0")/../.." && pwd)/Dockerfile"
PHP_MIN_VERSION="$(sed -n "s/^ *${PHP_VERSION//./\\.}) PHP_MIN_VERSION=\([0-9][0-9.]*\) ;;.*/\1/p" "$DOCKERFILE")"
[ -n "$PHP_MIN_VERSION" ] && [ "$(printf '%s\n' "$PHP_MIN_VERSION" | wc -l)" -eq 1 ] \
    || fail "could not read exactly one PHP_MIN_VERSION for ${PHP_VERSION} from $DOCKERFILE"

# Runs a container to completion within ONESHOT_SECONDS. Its stdout and stderr are
# passed through; its exit code is returned, or 124 when it was still running at the
# deadline (the convention of coreutils `timeout`, which macOS does not ship).
run_bounded() {
    local name="${PREFIX}-oneshot-$RANDOM"
    local waited=0
    local code

    drun -d --name "$name" "$@" >/dev/null || return 125

    while [ "$(docker inspect --format '{{.State.Running}}' "$name")" = "true" ]; do
        if [ "$waited" -ge "$ONESHOT_SECONDS" ]; then
            docker logs "$name" || true
            docker rm -f "$name" >/dev/null 2>&1 || true
            return 124
        fi
        sleep 1
        waited=$((waited + 1))
    done

    docker logs "$name"
    code="$(docker inspect --format '{{.State.ExitCode}}' "$name")"
    docker rm -f "$name" >/dev/null 2>&1 || true

    return "$code"
}

# Expects a container start to be refused: exit code 1 and a message naming $1.
expect_refusal() {
    local needle="$1" code=0 output
    shift
    output="$(run_bounded "$@" 2>&1)" || code=$?
    [ "$code" = "1" ] || fail "expected a refusal naming ${needle} (exit 1), got exit ${code}: ${output}"
    case "$output" in
        *"$needle"*) ;;
        *) fail "the refusal does not name ${needle}: ${output}" ;;
    esac
}

# Polls a command until it succeeds, for at most $1 seconds.
wait_for() {
    local seconds="$1" waited=0
    shift
    until "$@" >/dev/null 2>&1; do
        [ "$waited" -lt "$seconds" ] || return 1
        sleep 1
        waited=$((waited + 1))
    done
}

# Captured, then matched. `docker logs ... | grep -q` under pipefail fails at random:
# grep exits at its first match, and a writer with output left dies of SIGPIPE.
logs_contain() { local logs; logs="$(docker logs "$1" 2>&1)"; grep -q -- "$2" <<<"$logs"; }
status_contains() {
    local status
    status="$(docker exec "$1" curl -fsS --max-time 2 http://127.0.0.1:8080/fpm-status)" || return 1
    grep -q -- "$2" <<<"$status"
}
restart_count_at_least() { local logs; logs="$(docker logs "$1" 2>&1)"; [ "$(grep -c 'restarting in' <<<"$logs")" -ge "$2" ]; }

ping_ok() { docker exec "$1" curl -fsS -o /dev/null --connect-timeout 2 --max-time 4 http://127.0.0.1:8080/fpm-ping; }

# Starts a detached web-stack container named $1 and waits until php-fpm answers
# through nginx. Arguments before `--` are docker options; after it, the command.
start_container() {
    local name="$1"
    local -a opts=() cmd=()
    shift
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do opts+=("$1"); shift; done
    [ "$#" -eq 0 ] || { shift; cmd=("$@"); }

    docker rm -f "$name" >/dev/null 2>&1 || true
    drun -d --name "$name" ${opts[@]+"${opts[@]}"} "$IMAGE" ${cmd[@]+"${cmd[@]}"} >/dev/null
    if ! wait_for "$READY_SECONDS" ping_ok "$name"; then
        docker logs "$name" >&2 || true
        fail "the web stack in ${name} did not start serving"
    fi
}
start_web() { start_container "$WEB" "$@"; }

# Writes stdin to a file inside a running container.
put_file() { docker exec -i "$1" sh -c "mkdir -p \"\$(dirname '$2')\" && cat > '$2'"; }

# `supervisorctl status <name>` exits 3 for any non-RUNNING state, so its output is
# captured rather than piped, or the pipeline would inherit that 3 under pipefail.
horizon_status() {
    docker exec "${1:-$WEB}" supervisorctl status horizon || true
}

# One php-fpm setting as php-fpm itself resolves it (`-tt` dumps the parsed config).
fpm_setting() {
    docker exec "$1" sh -c 'php-fpm -tt 2>&1' \
        | sed -n "s/.*NOTICE: [[:space:]]*$2 = //p" | head -1
}

# --- PHP fixtures -------------------------------------------------------------
# Reports the runtime it executes in. Shared by both SAPIs: the CLI runs the body
# with `php -r`, php-fpm serves it as a file.
INFO_BODY='
echo "version=", PHP_VERSION, "\n";
echo "extra=", PHP_EXTRA_VERSION, "\n";
echo "sapi=", PHP_SAPI, "\n";
echo "extensions=", implode(",", array_merge(get_loaded_extensions(), get_loaded_extensions(true))), "\n";
foreach (["memory_limit", "max_execution_time", "upload_max_filesize", "post_max_size", "opcache.enable",
          "zend.assertions", "zend.exception_ignore_args", "variables_order", "expose_php",
          "display_errors", "short_open_tag", "opcache.validate_timestamps"] as $k) {
    echo $k, "=", ini_get($k), "\n";
}
$r = new ReflectionExtension("redis");
echo "redis_serializers=", implode(",", array_filter(["igbinary"], fn ($s) => defined("Redis::SERIALIZER_" . strtoupper($s)))), "\n";
echo "redis_compression=", implode(",", array_filter(["lzf", "zstd", "lz4"], fn ($c) => defined("Redis::COMPRESSION_" . strtoupper($c)))), "\n";
$gd = gd_info();
echo "gd=", implode(",", array_keys(array_filter([
    "freetype" => $gd["FreeType Support"], "jpeg" => $gd["JPEG Support"], "png" => $gd["PNG Support"],
    "webp" => $gd["WebP Support"], "avif" => $gd["AVIF Support"], "xpm" => $gd["XPM Support"]]))), "\n";
foreach (["MSL", "MVG", "PS", "PDF", "XPS"] as $coder) {
    try { (new Imagick())->readImage(strtolower($coder) . ":/dev/null"); $result = "read"; }
    catch (ImagickException $e) { $result = stripos($e->getMessage(), "security policy") !== false ? "denied" : "error"; }
    echo "imagick_", $coder, "=", $result, "\n";
}
echo "env_canary=", var_export([getenv("VERIFY_CANARY"), $_SERVER["VERIFY_CANARY"] ?? false, $_ENV["VERIFY_CANARY"] ?? false], true) === var_export([false, false, false], true) ? "hidden" : "visible", "\n";'

# Holds a worker for ?s= seconds of wall clock, two frames deep so a slowlog stack
# trace has something recognisable to show.
SLEEP_PHP='<?php
function verify_inner_wait($s) { $t = microtime(true); while (microtime(true) - $t < $s) { usleep(100000); } }
function verify_outer_wait($s) { verify_inner_wait($s); }
verify_outer_wait((float) ($_GET["s"] ?? 1));
echo "done\n";'

DUMP_PHP='<?php
foreach (["REMOTE_ADDR", "HTTP_X_FORWARDED_FOR", "HTTP_FORWARDED", "HTTP_X_FORWARDED_PROTO",
          "HTTP_X_FORWARDED_HOST", "HTTP_X_FORWARDED_PORT", "HTTP_X_FORWARDED_PREFIX"] as $k) {
    echo $k, "=", $_SERVER[$k] ?? "(absent)", "\n";
}'

UPLOAD_PHP='<?php
echo "fields=", count($_POST), "\n";
foreach ($_FILES as $name => $f) { echo "file=", $name, " error=", $f["error"], " size=", $f["size"], "\n"; }
if (!$_FILES) { echo "file=none\n"; }'

# A stand-in for `php artisan horizon`: fails at once while storage/redis-down
# exists (what Horizon does when Redis is unreachable), otherwise runs until SIGTERM
# and then takes 3s of wall clock to "drain" before exiting, as Horizon finishing
# its in-flight jobs does.
FAKE_ARTISAN='<?php
$log = function ($m) { fwrite(STDOUT, "fake-horizon: $m\n"); };
if (file_exists(__DIR__ . "/storage/redis-down")) { $log("redis unreachable"); exit(1); }
$stop = false;
pcntl_async_signals(true);
pcntl_signal(SIGTERM, function () use (&$stop) { $stop = true; });
$log("started");
while (!$stop) { usleep(100000); }
$log("draining");
$t = microtime(true); while (microtime(true) - $t < 3) { usleep(100000); }
$log("drained");'

# Runs before the entrypoint, as root: installs the fake Horizon so the web stack's
# wrapper finds an application with Horizon in vendor/.
FAKE_APP_SETUP='
mkdir -p /var/www/html/vendor/laravel/horizon /var/www/html/storage
printf "%s" "$FAKE_ARTISAN" > /var/www/html/artisan
echo "<?php" > /var/www/html/vendor/autoload.php
[ -z "${REDIS_DOWN:-}" ] || touch /var/www/html/storage/redis-down
exec /entrypoint.sh /usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf'

# Size strings as PHP and nginx write them (200M) to bytes.
to_bytes() {
    local n="${1%[KkMmGg]}"
    case "$1" in
        *[Kk]) echo $((n * 1024)) ;;
        *[Mm]) echo $((n * 1024 * 1024)) ;;
        *[Gg]) echo $((n * 1024 * 1024 * 1024)) ;;
        *) echo "$n" ;;
    esac
}

field() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

# ==============================================================================
section 'image metadata and the default command'
[ "$(docker image inspect --format '{{json .Config.Cmd}}' "$IMAGE")" = '["/usr/bin/supervisord","-c","/etc/supervisor/conf.d/supervisord.conf"]' ] \
    || fail "the image CMD is not the web stack"
[ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "$IMAGE")" = "$PHP_VERSION" ] \
    || fail "the version label is not the PHP version ($PHP_VERSION)"
revision="$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$IMAGE")"
[ -n "$revision" ] || fail "the image has no revision label"
echo "    revision label: $revision"
[ "$(docker image inspect --format '{{.Config.WorkingDir}}' "$IMAGE")" = "/var/www/html" ] \
    || fail "the working directory is not the application root"
# The official base sets SIGQUIT; Horizon drains only on SIGTERM. Asserted on the
# image config, which is what `docker stop` and every orchestrator read.
[ "$(docker image inspect --format '{{.Config.StopSignal}}' "$IMAGE")" = "SIGTERM" ] \
    || fail "the image stop signal is not SIGTERM"
# 80 is declared next to the base's inherited 9000, so a port picked from the
# image's metadata is the one nginx serves.
docker image inspect --format '{{json .Config.ExposedPorts}}' "$IMAGE" | grep -q '"80/tcp"' \
    || fail "the image does not declare port 80"

section "PHP is a stable ${PHP_VERSION}.x at or above the ${PHP_MIN_VERSION} floor, in both SAPIs"
# VERIFY_CANARY is set on the container, so both probes can show it does not reach PHP.
start_web -e VERIFY_CANARY=leaked
printf '%s' "<?php $INFO_BODY" | put_file "$WEB" /var/www/html/public/verify-info.php
fpm_info="$(docker exec "$WEB" curl -fsS --max-time 10 http://127.0.0.1/verify-info.php)" \
    || fail "the FPM info fixture did not answer: $fpm_info"
cli_info="$(run_bounded "$IMAGE" php -r "$INFO_BODY" 2>&1)" || fail "the CLI info probe failed: $cli_info"
[ "$(field "$fpm_info" sapi)" = "fpm-fcgi" ] || fail "the FPM fixture did not run under php-fpm: $fpm_info"
[ "$(field "$cli_info" sapi)" = "cli" ] || fail "the CLI probe did not run under the CLI: $cli_info"
for info in "$cli_info" "$fpm_info"; do
    v="$(field "$info" version)"
    sapi="$(field "$info" sapi)"
    echo "    $sapi: PHP $v"
    [ -z "$(field "$info" extra)" ] || fail "$sapi runs a pre-release build ($v)"
    case "$v" in "${PHP_VERSION}".*) ;; *) fail "$sapi runs PHP $v, not ${PHP_VERSION}.x" ;; esac
    run_bounded --entrypoint dpkg "$IMAGE" --compare-versions "$v" ge "$PHP_MIN_VERSION" >/dev/null \
        || fail "$sapi runs PHP $v, below the security floor $PHP_MIN_VERSION"
done
[ "$(field "$cli_info" version)" = "$(field "$fpm_info" version)" ] || fail "the CLI and php-fpm run different PHP versions"

section 'required extensions load in both SAPIs'
# The extensions the Dockerfile installs, by the name PHP reports, plus what Laravel
# itself requires from the core build. A package that stops shipping a module — or
# a module that fails to load in one SAPI only — fails here, not in production.
REQUIRED_EXTENSIONS="bcmath bz2 calendar ctype curl date dom exif FFI fileinfo filter ftp gd gettext gmp hash iconv igbinary imagick intl json libxml mbstring mysqli mysqlnd openssl pcntl pcre PDO pdo_mysql pdo_pgsql pdo_sqlite pgsql posix random readline Reflection redis session shmop SimpleXML sockets sodium SPL sqlite3 standard sysvmsg sysvsem sysvshm tokenizer xml xmlreader xmlwriter xsl zip zlib Zend OPcache"
for info in "$cli_info" "$fpm_info"; do
    sapi="$(field "$info" sapi)"
    loaded=",$(field "$info" extensions),"
    missing=""
    # `Zend OPcache` is one name with a space; restore it after word splitting.
    for ext in $REQUIRED_EXTENSIONS; do
        case "$ext" in Zend) continue ;; OPcache) ext="Zend OPcache" ;; esac
        case "$loaded" in *",$ext,"*) ;; *) missing="$missing $ext" ;; esac
    done
    [ -z "$missing" ] || fail "$sapi is missing extensions:$missing"
    # What the extensions were built WITH, not only that they load.
    [ "$(field "$info" redis_serializers)" = "igbinary" ] || fail "$sapi: redis has no igbinary serializer"
    [ "$(field "$info" redis_compression)" = "lzf,zstd,lz4" ] \
        || fail "$sapi: redis compression is '$(field "$info" redis_compression)', expected lzf,zstd,lz4"
    [ "$(field "$info" gd)" = "freetype,jpeg,png,webp,avif,xpm" ] \
        || fail "$sapi: gd supports '$(field "$info" gd)', expected freetype,jpeg,png,webp,avif,xpm"
done

section 'production ini baseline and ImageMagick policy, in both SAPIs'
# The official base ships no php.ini; without php.ini-production, assertions run,
# exception traces carry argument values (passwords, tokens) and the container's
# environment lands in $_ENV. The coders are the ImageTragick family, which the
# Dockerfile denies in ImageMagick's policy.
for info in "$cli_info" "$fpm_info"; do
    sapi="$(field "$info" sapi)"
    for expected in zend.assertions=-1 zend.exception_ignore_args=1 variables_order=GPCS expose_php= \
                    display_errors= short_open_tag= opcache.validate_timestamps=1 \
                    imagick_MSL=denied imagick_MVG=denied imagick_PS=denied imagick_PDF=denied imagick_XPS=denied; do
        actual="$(field "$info" "${expected%%=*}")"
        [ "$actual" = "${expected#*=}" ] || fail "$sapi: ${expected%%=*} is '${actual}', expected '${expected#*=}'"
    done
done
# php-fpm clears the environment for its workers (clear_env = yes): a container
# variable — a database password meant for the entrypoint — is not readable by
# request-serving code through getenv(), $_SERVER or $_ENV. (The CLI sees its
# environment by design: that is how artisan is configured.)
[ "$(field "$fpm_info" env_canary)" = "hidden" ] || fail "a container environment variable is visible to php-fpm"

section 'the CLI and php-fpm keep their intended differences'
# php.ini (php-fpm) and php-cli.ini (the CLI) keep these apart: the CLI has no
# memory or time limit for artisan and Horizon, and OPcache serves php-fpm.
[ "$(field "$cli_info" memory_limit)" = "-1" ] || fail "the CLI memory_limit is not unlimited: $(field "$cli_info" memory_limit)"
[ "$(field "$cli_info" max_execution_time)" = "0" ] || fail "the CLI has an execution time limit"
[ "$(field "$fpm_info" memory_limit)" = "512M" ] || fail "php-fpm memory_limit is not 512M"
[ "$(field "$fpm_info" max_execution_time)" = "30" ] || fail "php-fpm max_execution_time is not 30"
[ "$(field "$fpm_info" opcache.enable)" = "1" ] || fail "OPcache is not enabled for php-fpm"
case ",$(field "$cli_info" extensions)," in *,pcntl,*) ;; *) fail "pcntl (Horizon's signal handling) is missing from the CLI" ;; esac

section 'a conf.d file overrides the image in both SAPIs'
# The override path README "PHP configuration" gives consumers: a file in conf.d
# that sorts after the image's wins over php.ini and php-cli.ini alike.
override="$(run_bounded --entrypoint sh "$IMAGE" -c '
    echo "memory_limit = 256M" > "$PHP_INI_DIR/conf.d/zz-app.ini"
    echo "cli=$(php -r "echo ini_get(\"memory_limit\");")"
    echo "fpm=$(php-fpm -i | sed -n "s/^memory_limit => \([^ ]*\) .*/\1/p")"' 2>&1)" \
    || fail "the conf.d override probe failed: $override"
[ "$(field "$override" cli)" = "256M" ] || fail "a conf.d file did not override the CLI: $override"
[ "$(field "$override" fpm)" = "256M" ] || fail "a conf.d file did not override php-fpm: $override"

section 'configuration files parse'
docker exec "$WEB" nginx -t >/dev/null 2>&1 || fail "nginx -t failed"
# ...and without the entrypoint, as a child image's build step or a `command:`
# override running supervisord directly sees it.
output="$(run_bounded --entrypoint nginx "$IMAGE" -t 2>&1)" || fail "nginx -t fails without the entrypoint: $output"
docker exec "$WEB" php-fpm -t >/dev/null 2>&1 || fail "php-fpm -t failed"
# The pool is this image's alone: the base's docker.conf (clear_env = no, listen =
# 9000) and zz-docker.conf must be gone, not merely sorted after.
[ "$(docker exec "$WEB" ls /usr/local/etc/php-fpm.d | tr '\n' ' ')" = "00-global.conf www.conf " ] \
    || fail "php-fpm.d holds files besides this image's: $(docker exec "$WEB" ls /usr/local/etc/php-fpm.d | tr '\n' ' ')"
[ "$(fpm_setting "$WEB" clear_env)" = "yes" ] || fail "php-fpm clear_env is not yes"
[ "$(fpm_setting "$WEB" listen)" = "/run/php/php${PHP_VERSION}-fpm.sock" ] \
    || fail "php-fpm listens on '$(fpm_setting "$WEB" listen)', not its unix socket"

section 'the default web stack reports healthy through the image HEALTHCHECK'
health=''
for _ in $(seq 1 "$READY_SECONDS"); do
    health="$(docker inspect --format '{{.State.Health.Status}}' "$WEB")"
    [ "$health" = "healthy" ] && break
    [ "$health" = "unhealthy" ] && fail "the default web stack went unhealthy"
    sleep 1
done
[ "$health" = "healthy" ] || fail "the default web stack never became healthy (last: $health)"
[ "$(docker exec "$WEB" curl -fsS --max-time 4 http://127.0.0.1:8080/fpm-ping)" = "pong" ] || fail "fpm-ping did not answer pong"
docker exec "$WEB" /usr/local/bin/healthcheck.sh liveness || fail "the liveness probe failed on a healthy web stack"

section 'no request-handling worker runs as root'
# nginx and php-fpm keep a root master by design; every WORKER must have dropped to
# www-data. Workers are found as the children of the two masters (supervisord's
# children), not by their "nginx: worker" / "php-fpm: pool" titles: under CPU
# emulation the rewritten title is not visible, and the check would find nothing.
workers="$(docker exec "$WEB" ps -eo pid=,ppid=,user=,comm= | awk '
    $2 == 1 && $4 ~ /^(nginx|php-fpm)/ { master[$1] = 1 }
    { pid[NR] = $1; ppid[NR] = $2; line[NR] = $0 }
    END { for (i = 1; i <= NR; i++) if (ppid[i] in master) print line[i] }')"
[ -n "$workers" ] || fail "no nginx or php-fpm worker found — the check below would pass vacuously"
if awk '$3 != "www-data" { bad = 1 } END { exit !bad }' <<<"$workers"; then
    fail "a request-handling worker is not running as www-data: $workers"
fi

if [ "$SCOPE" = smoke ]; then
    docker rm -f "$WEB" >/dev/null
    echo "OK: image smoke-verified${PLATFORM:+ on $PLATFORM}"
    exit 0
fi

section 'hardening holds'
# packagekit was the source of several HIGH CVEs and must never come back (python3
# itself stays: supervisor is a Python program). The imagick EXTENSION stays; the
# ImageMagick CLI binaries do not.
[ "$(docker exec "$WEB" sh -c 'dpkg -l | grep -ci -e packagekit -e software-properties || true')" = "0" ] \
    || fail "packagekit or software-properties is installed"
if docker exec "$WEB" sh -c 'command -v convert || command -v magick' >/dev/null 2>&1; then
    fail "an ImageMagick CLI binary is installed"
fi
# The extensions were compiled in the image; the toolchain and headers were not kept.
tools="$(docker exec "$WEB" sh -c 'for t in gcc cc c++ g++ make autoconf; do command -v $t || true; done')"
[ -z "$tools" ] || fail "a compiler toolchain is installed: $tools"
devs="$(docker exec "$WEB" sh -c "dpkg-query -Wf '\${Package}\n' | grep -- '-dev\$' || true")"
[ -z "$devs" ] || fail "development packages are installed: $devs"
# PHP workers run as www-data and must not be able to create files in the
# application root (the official base makes it 1777).
[ "$(docker exec "$WEB" stat -c '%a %U:%G' /var/www/html)" = "755 root:root" ] \
    || fail "the application root is $(docker exec "$WEB" stat -c '%a %U:%G' /var/www/html), not 755 root:root"
# The paths this image has always had still reach the official binaries.
for link in /usr/bin/php "/usr/bin/php${PHP_VERSION}" "/usr/sbin/php-fpm${PHP_VERSION}"; do
    v="$(docker exec "$WEB" "$link" -v 2>/dev/null | awk 'NR == 1 { print $2 }')"
    [ "$v" = "$(field "$cli_info" version)" ] || fail "${link} does not run this image's PHP (got '${v}')"
done

section 'the php-fpm pool runs the documented defaults'
for setting in "pm.max_children=20" "pm.start_servers=4" "pm.min_spare_servers=2" "pm.max_spare_servers=8" \
               "pm.max_requests=500" "request_slowlog_timeout=5s" "request_terminate_timeout=120s" \
               "request_terminate_timeout_track_finished=yes" "process_control_timeout=10s" \
               "pm.status_listen=/run/php/php${PHP_VERSION}-fpm-status.sock"; do
    actual="$(fpm_setting "$WEB" "${setting%%=*}")"
    [ "$actual" = "${setting#*=}" ] || fail "php-fpm ${setting%%=*} is '$actual', expected '${setting#*=}'"
done

section 'by default the web stack starts Horizon'
# With no application in the image the wrapper exits 0 and supervisord reports
# EXITED. STOPPED / "Not started" would mean autostart resolved to false — every
# consumer on the default command silently losing its queue worker; FATAL would mean
# the wrapper's retry semantics regressed.
status="$(horizon_status)"
echo "    $status"
case "$status" in
    *EXITED*|*RUNNING*|*STARTING*|*BACKOFF*) ;;
    *) fail "horizon was not started by default: $status" ;;
esac

section 'the web-stack healthcheck fails when php-fpm is down'
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "web stack is not healthy before the negative check"
docker exec "$WEB" supervisorctl stop php-fpm >/dev/null
if docker exec "$WEB" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    fail "healthcheck passed with php-fpm stopped"
fi
if docker exec "$WEB" /usr/local/bin/healthcheck.sh liveness >/dev/null 2>&1; then
    fail "the liveness probe passed with php-fpm stopped"
fi
docker rm -f "$WEB" >/dev/null

section 'pool settings follow the environment, and a mounted pool file still wins'
# The production example: eight workers, everything else at the default.
start_web -e PHP_FPM_PM_MAX_CHILDREN=8
[ "$(fpm_setting "$WEB" pm.max_children)" = "8" ] || fail "PHP_FPM_PM_MAX_CHILDREN=8 did not reach php-fpm"
[ "$(fpm_setting "$WEB" pm.max_spare_servers)" = "8" ] || fail "an unset variable did not keep its default"
docker rm -f "$WEB" >/dev/null
# A deployment that mounts its own [www] settings keeps them over the variables.
start_web --entrypoint sh -- -c '
    printf "[www]\npm.max_children = 3\npm.start_servers = 2\npm.max_spare_servers = 3\n" \
        > /usr/local/etc/php-fpm.d/zz-override.conf
    exec /entrypoint.sh /usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf'
[ "$(fpm_setting "$WEB" pm.max_children)" = "3" ] || fail "a mounted pool override did not take effect"
docker rm -f "$WEB" >/dev/null

section 'HORIZON_ENABLED=false keeps Horizon out of the web stack'
start_web -e HORIZON_ENABLED=false
status="$(horizon_status)"
echo "    $status"
case "$status" in
    *STOPPED*"Not started"*) ;;
    *) fail "horizon was started despite HORIZON_ENABLED=false" ;;
esac
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "web stack is not healthy with HORIZON_ENABLED=false"
docker rm -f "$WEB" >/dev/null

section 'invalid configuration stops the container at start, naming the setting'
# Exit code exactly 1, the entrypoint's own refusal: a validation that only logged
# would let supervisord start, and the bounded run would end at its deadline (124).
# `yes` is a boolean supervisord itself would accept, so this proves the
# entrypoint's own validation runs rather than supervisord's.
expect_refusal HORIZON_ENABLED -e HORIZON_ENABLED=yes "$IMAGE"
expect_refusal PHP_FPM_PM_MAX_CHILDREN -e PHP_FPM_PM_MAX_CHILDREN=0 "$IMAGE"
expect_refusal PHP_FPM_PM_MAX_CHILDREN -e PHP_FPM_PM_MAX_CHILDREN=eight "$IMAGE"
# A leading zero is octal to both the shell and php-fpm; refused, not reinterpreted.
expect_refusal PHP_FPM_PM_MAX_CHILDREN -e PHP_FPM_PM_MAX_CHILDREN=08 "$IMAGE"
expect_refusal PHP_FPM_PM_MAX_SPARE_SERVERS -e PHP_FPM_PM_MAX_CHILDREN=6 "$IMAGE"
expect_refusal PHP_FPM_PM_START_SERVERS -e PHP_FPM_PM_START_SERVERS=1 "$IMAGE"
expect_refusal PHP_FPM_SLOWLOG_TIMEOUT -e PHP_FPM_SLOWLOG_TIMEOUT=-1 "$IMAGE"
expect_refusal HORIZON_BACKOFF_START -e HORIZON_BACKOFF_START=0 "$IMAGE"
expect_refusal HORIZON_BACKOFF_MAX -e HORIZON_BACKOFF_START=30 -e HORIZON_BACKOFF_MAX=10 "$IMAGE"
expect_refusal HORIZON_DEPENDENCY_TIMEOUT -e HORIZON_DEPENDENCY_TIMEOUT=2m "$IMAGE"
expect_refusal TRUSTED_PROXIES -e TRUSTED_PROXIES=0.0.0.0/0 "$IMAGE"
expect_refusal TRUSTED_PROXIES -e TRUSTED_PROXIES=0.0.0.0/00 "$IMAGE"
expect_refusal TRUSTED_PROXIES -e 'TRUSTED_PROXIES=10.0.0.1;include' "$IMAGE"
expect_refusal TRUSTED_PROXIES -e 'TRUSTED_PROXIES=10.0.0.1,0.0.0.0/0' "$IMAGE"
# Anything php-fpm itself rejects, including a broken mounted pool file.
expect_refusal "php-fpm rejected" --entrypoint sh "$IMAGE" -c '
    printf "[www]\npm.max_children = banana\n" > /usr/local/etc/php-fpm.d/zz-broken.conf
    exec /entrypoint.sh /usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf'
# A file at the Debian/Ubuntu package paths this image no longer reads, for the web
# stack and for a passed command alike, rather than silently ignored.
for retired in "/etc/php/${PHP_VERSION}/fpm/conf.d/zz-app.ini" "/etc/php/${PHP_VERSION}/fpm/pool.d/zz-app.conf" \
               "/etc/php/${PHP_VERSION}/cli/conf.d/zz-app.ini" "/etc/php/${PHP_VERSION}/fpm/php.ini" \
               "/etc/php/${PHP_VERSION}/cli/php.ini" "/etc/php/${PHP_VERSION}/fpm/php-fpm.conf"; do
    for cmd in "/usr/bin/supervisord -c /etc/supervisor/conf.d/supervisord.conf" "php -v"; do
        expect_refusal "is not read by this image's PHP" --entrypoint sh "$IMAGE" -c "
            mkdir -p \"\$(dirname '${retired}')\" && echo '; app' > '${retired}'
            exec /entrypoint.sh ${cmd}"
    done
done

section 'a passed command runs as www-data, as PID 1, in the application root'
# PID 1 is what receives SIGTERM from the container runtime. A shell or wrapper in
# between would swallow it, and a worker would be SIGKILLed mid-job on every deploy.
# User, group AND supplementary groups: keeping gid 0 would leave application code
# able to write every group-writable root-owned path.
output="$(run_bounded "$IMAGE" id)" || fail "id did not complete: $output"
[ "$output" = "uid=33(www-data) gid=33(www-data) groups=33(www-data)" ] \
    || fail "command did not run as www-data alone: $output"
output="$(run_bounded "$IMAGE" sh -c 'echo $$')" || fail "sh did not complete: $output"
[ "$output" = "1" ] || fail "command is PID $output, not PID 1"
# `docker run <image> php artisan ...` resolves artisan relative to this.
output="$(run_bounded "$IMAGE" pwd)" || fail "pwd did not complete: $output"
[ "$output" = "/var/www/html" ] || fail "a passed command starts in $output, not the application root"

section 'a passed command cannot regain privilege, and has its own HOME'
# no_new_privs: neither a setuid binary in the image nor file capabilities can take
# a www-data process back up to root.
# Each value is extracted on its own and compared exactly, so the result cannot
# depend on what else the probe happens to print.
nnp="$(run_bounded "$IMAGE" awk '/^NoNewPrivs:/ { print $2 }' /proc/self/status)" \
    || fail "the no_new_privs probe did not complete: $nnp"
[ "$nnp" = "1" ] || fail "no_new_privs is not set for a passed command (NoNewPrivs: $nnp)"
# Hardened deployments drop capabilities; the privilege drop must not depend on any
# beyond SETUID/SETGID (and CHOWN for the ownership fix).
output="$(run_bounded --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add CHOWN "$IMAGE" id)" \
    || fail "a passed command failed under dropped capabilities: $output"
[ "$output" = "uid=33(www-data) gid=33(www-data) groups=33(www-data)" ] \
    || fail "under dropped capabilities the command did not run as www-data alone: $output"
# ...and the ownership fix still works there: a root-owned file in storage/ (as a
# root `docker exec` leaves behind) must be www-data's by the time the command runs.
output="$(run_bounded --cap-drop ALL --cap-add SETUID --cap-add SETGID --cap-add CHOWN \
    --entrypoint sh "$IMAGE" -c '
        mkdir -p /var/www/html/storage && touch /var/www/html/storage/root-file
        chown www-data: /var/www/html/storage
        exec /entrypoint.sh stat -c %U /var/www/html/storage/root-file
    ')" || fail "the ownership probe under dropped capabilities did not complete: $output"
[ "$output" = "www-data" ] || fail "under dropped capabilities a root-owned file in storage was not given to www-data ($output)"

# Already unprivileged (`--user`): as-app has nothing to drop and runs the command as is.
output="$(run_bounded --user 33:33 "$IMAGE" id -u)" || fail "a passed command failed under --user: $output"
[ "$output" = "33" ] || fail "under --user 33 the command ran as uid $output"
home="$(run_bounded "$IMAGE" sh -c 'printf %s "$HOME"')" || fail "the HOME probe did not complete: $home"
[ "$home" = "/var/www" ] || fail "a passed command does not have www-data's HOME ($home)"

section 'a passed command does not start the web stack'
procs="$(run_bounded "$IMAGE" sh -c 'ps -eo args --no-headers')" || fail "ps did not complete: $procs"
case "$procs" in
    *supervisord*|*nginx*|*php-fpm*) fail "the web stack started alongside a passed command: $procs" ;;
esac

section 'a passed command is healthy through the image HEALTHCHECK'
# Asserted through the HEALTHCHECK Docker actually runs, not by calling the script:
# reverting the instruction to a php-fpm probe would otherwise go unnoticed, and
# every worker container would be marked unhealthy and restarted in a loop.
[ "$(docker image inspect --format '{{json .Config.Healthcheck.Test}}' "$IMAGE")" = '["CMD","/usr/local/bin/healthcheck.sh"]' ] \
    || fail "the image HEALTHCHECK is not healthcheck.sh"
docker rm -f "$WEB" >/dev/null 2>&1 || true
drun -d --name "$WEB" --health-interval=1s --health-start-period=0s "$IMAGE" sleep 600 >/dev/null
health=''
for _ in $(seq 1 30); do
    health="$(docker inspect --format '{{.State.Health.Status}}' "$WEB")"
    [ "$health" = "healthy" ] && break
    [ "$health" = "unhealthy" ] && fail "a passed command was reported unhealthy"
    sleep 1
done
[ "$health" = "healthy" ] || fail "a passed command never became healthy (last: $health)"
docker rm -f "$WEB" >/dev/null

section 'under an init, the web-stack healthcheck still probes php-fpm'
# `--init` puts docker-init at PID 1. The healthcheck must still fail when php-fpm
# is down, and a passed command under an init must still be healthy.
start_web --init
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "the web stack under --init is not healthy"
docker exec "$WEB" supervisorctl stop php-fpm >/dev/null
if docker exec "$WEB" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    fail "under --init the healthcheck passed with php-fpm stopped"
fi
docker rm -f "$WEB" >/dev/null
drun -d --name "$WEB" --init "$IMAGE" sleep 600 >/dev/null
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "a passed command under --init was reported unhealthy"
docker rm -f "$WEB" >/dev/null

section 'the entrypoint refuses to run with no command'
# What a child image gets when it sets ENTRYPOINT and forgets CMD (Docker resets it).
expect_refusal "no command to run" --entrypoint /entrypoint.sh "$IMAGE"

section 'the ownership fix gives the tree to www-data and nothing outside it'
# Planted as root before the entrypoint runs, the way leftovers from a root
# `docker exec` look: a root-owned file it must hand over, and a hard link to a
# root file outside the tree and a symlink to /etc it must not follow.
output="$(run_bounded --entrypoint sh "$IMAGE" -c '
    set -e
    S=/var/www/html/storage
    mkdir -p "$S/leftover"
    touch "$S/leftover/root-file"
    ln /etc/passwd "$S/leftover/hard-link"
    ln -s /etc "$S/leftover/etc-link"
    /entrypoint.sh true
    stat -c "%U %n" "$S/leftover/root-file" /etc/passwd /etc /etc/hostname
' 2>&1)" || fail "the ownership probe did not complete: $output"
case "$output" in
    *"www-data /var/www/html/storage/leftover/root-file"*) ;;
    *) fail "a root-owned file in storage was not given to www-data: $output" ;;
esac
case "$output" in
    *"root /etc/passwd"*"root /etc"*"root /etc/hostname"*) ;;
    *) fail "the ownership fix reached outside the tree: $output" ;;
esac
# EXTRA_WRITABLE_PATHS is a list of paths, never of patterns.
output="$(run_bounded -e 'EXTRA_WRITABLE_PATHS=/var/www/html/x*' --entrypoint sh "$IMAGE" -c '
    mkdir -p /var/www/html/xa "/var/www/html/x*"
    /entrypoint.sh true
    stat -c "%U %n" /var/www/html/xa "/var/www/html/x*"
' 2>&1)" || fail "the EXTRA_WRITABLE_PATHS probe did not complete: $output"
case "$output" in
    *"root /var/www/html/xa"*"www-data /var/www/html/x*"*) ;;
    *) fail "EXTRA_WRITABLE_PATHS was glob-expanded: $output" ;;
esac
# One path per line works as well as spaces.
output="$(run_bounded -e "EXTRA_WRITABLE_PATHS=/var/www/html/a
/var/www/html/b" --entrypoint sh "$IMAGE" -c '
    mkdir -p /var/www/html/a /var/www/html/b
    /entrypoint.sh true
    stat -c "%U %n" /var/www/html/a /var/www/html/b
' 2>&1)" || fail "the multi-line EXTRA_WRITABLE_PATHS probe did not complete: $output"
case "$output" in
    *"www-data /var/www/html/a"*"www-data /var/www/html/b"*) ;;
    *) fail "a multi-line EXTRA_WRITABLE_PATHS was not fully applied: $output" ;;
esac

section 'a slow request is reported in the container log'
# The WARNING needs no privilege. The stack trace needs ptrace, which the root
# php-fpm master only has with CAP_SYS_PTRACE — granted in the second run only.
start_web -e PHP_FPM_SLOWLOG_TIMEOUT=1
printf '%s' "$SLEEP_PHP" | put_file "$WEB" /var/www/html/public/verify-sleep.php
docker exec "$WEB" curl -fsS --max-time 10 'http://127.0.0.1/verify-sleep.php?s=2&probe=slowlog' >/dev/null
wait_for 5 logs_contain "$WEB" 'verify-sleep.php?s=2&probe=slowlog.*executing too slow' \
    || fail "a slow request produced no slowlog warning: $(docker logs "$WEB" 2>&1 | tail -20)"
docker rm -f "$WEB" >/dev/null
start_web -e PHP_FPM_SLOWLOG_TIMEOUT=1 --cap-add SYS_PTRACE
printf '%s' "$SLEEP_PHP" | put_file "$WEB" /var/www/html/public/verify-sleep.php
docker exec "$WEB" curl -fsS --max-time 10 'http://127.0.0.1/verify-sleep.php?s=2' >/dev/null
wait_for 5 logs_contain "$WEB" 'verify_outer_wait()' \
    || fail "with SYS_PTRACE the slowlog has no stack trace: $(docker logs "$WEB" 2>&1 | tail -20)"
# The capability belongs to the root master only: workers run with none.
caps="$(docker exec "$WEB" sh -c 'for p in $(pgrep -u www-data php-fpm); do grep ^CapEff: /proc/$p/status; done | sort -u')"
[ "$caps" = "$(printf 'CapEff:\t0000000000000000')" ] || fail "a php-fpm worker holds capabilities: $caps"
docker rm -f "$WEB" >/dev/null

section 'with every worker busy, status still answers and the readiness probe fails'
start_web -e PHP_FPM_PM_MAX_CHILDREN=1 -e PHP_FPM_PM_START_SERVERS=1 \
    -e PHP_FPM_PM_MIN_SPARE_SERVERS=1 -e PHP_FPM_PM_MAX_SPARE_SERVERS=1
printf '%s' "$SLEEP_PHP" | put_file "$WEB" /var/www/html/public/verify-sleep.php
docker exec -d "$WEB" curl -s -o /dev/null --max-time 30 'http://127.0.0.1/verify-sleep.php?s=15'
wait_for 10 status_contains "$WEB" '^active processes: *1$' \
    || fail "the status page did not report the busy worker"
if docker exec "$WEB" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    fail "the readiness probe passed with every worker busy"
fi
docker exec "$WEB" /usr/local/bin/healthcheck.sh liveness || fail "the liveness probe failed with every worker busy"
docker rm -f "$WEB" >/dev/null

# The remaining sections talk to the web stack from a second container on a private
# network: the way an edge proxy, a peer service or an attacker reaches it.
docker network create "$NET" >/dev/null
CLIENT="${PREFIX}-client"
drun -d --name "$CLIENT" --network "$NET" --entrypoint sleep "$IMAGE" 600 >/dev/null
CLIENT_IP="$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$CLIENT")"
from_client() { docker exec "$CLIENT" "$@"; }

section 'a container stop drains in-flight HTTP requests and Horizon jobs, in order'
start_web --network "$NET" -e FAKE_ARTISAN="$FAKE_ARTISAN" --entrypoint sh -- -c "$FAKE_APP_SETUP"
printf '%s' "$SLEEP_PHP" | put_file "$WEB" /var/www/html/public/verify-sleep.php
wait_for 20 logs_contain "$WEB" 'fake-horizon: started' || fail "the fake Horizon did not start"
# An 8s request that is still running when the stop begins.
docker exec -d "$CLIENT" sh -c "curl -sS -o /tmp/inflight.body -w '%{http_code}' --max-time 60 'http://${WEB}/verify-sleep.php?s=8' > /tmp/inflight.code 2>&1"
wait_for 10 status_contains "$WEB" '^active processes: *[1-9]' \
    || fail "the in-flight request never reached php-fpm"
docker stop -t 60 "$WEB" >/dev/null
wait_for 10 docker exec "$CLIENT" test -s /tmp/inflight.code || fail "the in-flight request never completed"
[ "$(from_client cat /tmp/inflight.code)" = "200" ] && [ "$(from_client cat /tmp/inflight.body)" = "done" ] \
    || fail "the in-flight request was cut off by the stop: $(from_client cat /tmp/inflight.code) $(from_client cat /tmp/inflight.body)"
logs="$(docker logs "$WEB" 2>&1)"
grep -q 'fake-horizon: drained' <<<"$logs" || fail "Horizon was not allowed to finish draining: $logs"
grep -q 'Horizon stopped for shutdown' <<<"$logs" || fail "the Horizon wrapper did not stop cleanly: $logs"
# Nothing restarts Horizon once the stop has begun. Matched on any signal, and
# required to be found: a pattern that matched nothing would make this pass vacuously.
after_term="$(sed -nE '/received SIG[A-Z]+ indicating exit request/,$p' <<<"$logs")"
[ -n "$after_term" ] || fail "supervisord never logged the stop request: $logs"
grep -q 'received SIGTERM indicating exit request' <<<"$after_term" \
    || fail "the web stack was not stopped with SIGTERM: $(head -1 <<<"$after_term")"
if grep -qE 'restarting in|Starting Laravel Horizon' <<<"$after_term"; then
    fail "Horizon was restarted during shutdown: $after_term"
fi
# horizon, then nginx (which waits for the request), then php-fpm.
order="$(grep -oE 'stopped: (horizon|nginx|php-fpm)' <<<"$logs" | tr '\n' ' ')"
[ "$order" = "stopped: horizon stopped: nginx stopped: php-fpm " ] || fail "unexpected stop order: $order"
docker rm -f "$WEB" >/dev/null

section 'a passed `php artisan horizon` drains on `docker stop`'
# The service shape a deployment uses for its queue worker: Horizon as PID 1 through
# the entrypoint. `docker stop` sends the image's stop signal straight to it; a signal
# it does not handle would be ignored by PID 1 until the SIGKILL at the deadline.
docker rm -f "$WEB" >/dev/null 2>&1 || true
drun -d --name "$WEB" -e FAKE_ARTISAN="$FAKE_ARTISAN" --entrypoint sh "$IMAGE" -c '
    printf "%s" "$FAKE_ARTISAN" > /var/www/html/artisan
    exec /entrypoint.sh php artisan horizon' >/dev/null
wait_for 20 logs_contain "$WEB" 'fake-horizon: started' || fail "the passed Horizon did not start: $(docker logs "$WEB" 2>&1)"
started=$SECONDS
docker stop -t 20 "$WEB" >/dev/null
elapsed=$((SECONDS - started))
code="$(docker inspect --format '{{.State.ExitCode}}' "$WEB")"
logs="$(docker logs "$WEB" 2>&1)"
grep -q 'fake-horizon: drained' <<<"$logs" || fail "the passed Horizon did not drain: $logs"
[ "$code" = "0" ] || fail "the passed Horizon exited $code on docker stop (137: killed at the deadline)"
[ "$elapsed" -lt 20 ] || fail "docker stop waited the full ${elapsed}s: the stop signal did not reach Horizon"
docker rm -f "$WEB" >/dev/null

section 'a changed file on a bind mount is served without a restart'
# The development loop this image exists for: code mounted from the host, edited
# there, and served on the next request. OPcache revalidates file timestamps every
# opcache.revalidate_freq (2s by default) unless validate_timestamps is off.
MOUNT_DIR="$(mktemp -d)"
chmod 0755 "$MOUNT_DIR"
printf '<?php echo "version-one\n";' > "$MOUNT_DIR/verify-live.php"
chmod 0644 "$MOUNT_DIR/verify-live.php"
start_web -e HORIZON_ENABLED=false -v "${MOUNT_DIR}:/var/www/html/public:ro"
[ "$(docker exec "$WEB" curl -fsS --max-time 5 http://127.0.0.1/verify-live.php)" = "version-one" ] \
    || fail "the mounted file was not served"
printf '<?php echo "version-two\n";' > "$MOUNT_DIR/verify-live.php"
# The mtime must move on even when the edit lands within the same second.
touch -t "$(date -v+5S +%Y%m%d%H%M.%S 2>/dev/null || date -d '+5 seconds' +%Y%m%d%H%M.%S)" "$MOUNT_DIR/verify-live.php"
served=''
for _ in $(seq 1 10); do
    served="$(docker exec "$WEB" curl -fsS --max-time 5 http://127.0.0.1/verify-live.php || true)"
    [ "$served" = "version-two" ] && break
    sleep 1
done
[ "$served" = "version-two" ] || fail "an edited mounted file was still served as '${served}' after 10s"
docker rm -f "$WEB" >/dev/null

section 'the Horizon wrapper retries while Redis is down and recovers when it returns'
start_web -e FAKE_ARTISAN="$FAKE_ARTISAN" -e REDIS_DOWN=1 \
    -e HORIZON_BACKOFF_START=1 -e HORIZON_BACKOFF_MAX=2 --entrypoint sh -- -c "$FAKE_APP_SETUP"
wait_for 20 restart_count_at_least "$WEB" 3 \
    || fail "the wrapper did not keep retrying: $(docker logs "$WEB" 2>&1 | tail -10)"
case "$(horizon_status)" in *RUNNING*) ;; *) fail "the wrapper gave up: $(horizon_status)" ;; esac
docker exec "$WEB" rm /var/www/html/storage/redis-down
wait_for 10 logs_contain "$WEB" 'fake-horizon: started' \
    || fail "Horizon did not recover once Redis returned: $(docker logs "$WEB" 2>&1 | tail -10)"
docker rm -f "$WEB" >/dev/null

section 'forwarded headers: untrusted peers cannot spoof, a trusted proxy is believed'
SPOOF=(-H 'X-Forwarded-For: 6.6.6.6, 1.2.3.4' -H 'X-Forwarded-Proto: https'
       -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Port: 443' -H 'Forwarded: for=6.6.6.6')
dump_from_client() {
    printf '%s' "$DUMP_PHP" | put_file "$WEB" /var/www/html/public/verify-dump.php
    from_client curl -fsS --max-time 10 "${SPOOF[@]}" "http://${WEB}/verify-dump.php"
}
expect_server() {
    local dump="$1" key="$2" want="$3"
    [ "$(field "$dump" "$key")" = "$want" ] || fail "${key} is '$(field "$dump" "$key")', expected '${want}' in:
${dump}"
}
# A proxy is configured, but this client is not it.
start_web --network "$NET" -e HORIZON_ENABLED=false -e TRUSTED_PROXIES=192.0.2.10
dump="$(dump_from_client)"
expect_server "$dump" REMOTE_ADDR "$CLIENT_IP"
for key in HTTP_X_FORWARDED_FOR HTTP_FORWARDED HTTP_X_FORWARDED_PROTO HTTP_X_FORWARDED_HOST HTTP_X_FORWARDED_PORT; do
    expect_server "$dump" "$key" "(absent)"
done
docker rm -f "$WEB" >/dev/null
# This client IS a configured proxy (listed second, comma-separated): the client
# address comes from the rightmost untrusted X-Forwarded-For entry, and the chain is
# not passed on to be re-resolved.
start_web --network "$NET" -e HORIZON_ENABLED=false -e TRUSTED_PROXIES="192.0.2.10,${CLIENT_IP}"
dump="$(dump_from_client)"
expect_server "$dump" REMOTE_ADDR 1.2.3.4
expect_server "$dump" HTTP_X_FORWARDED_FOR "(absent)"
expect_server "$dump" HTTP_FORWARDED "(absent)"
expect_server "$dump" HTTP_X_FORWARDED_PROTO https
expect_server "$dump" HTTP_X_FORWARDED_HOST evil.example
# Even a trusted proxy claiming the request came from loopback cannot reach the
# diagnostics: they are not served on port 80 at all.
body="$(from_client curl -sS --max-time 5 -H 'X-Forwarded-For: 127.0.0.1' "http://${WEB}/fpm-status" || true)"
case "$body" in *"accepted conn"*|*"pool:"*) fail "a trusted proxy reached the status page through port 80" ;; esac
docker rm -f "$WEB" >/dev/null
# Unset: unchanged legacy behaviour — the true peer, and headers passed through for
# the application's own trusted-proxy list to judge.
start_web --network "$NET" -e HORIZON_ENABLED=false
dump="$(dump_from_client)"
expect_server "$dump" REMOTE_ADDR "$CLIENT_IP"
expect_server "$dump" HTTP_X_FORWARDED_FOR "6.6.6.6, 1.2.3.4, ${CLIENT_IP}"
expect_server "$dump" HTTP_X_FORWARDED_PROTO https

section 'diagnostics are reachable only from inside the container'
if from_client curl -sS -o /dev/null --connect-timeout 3 --max-time 5 "http://${WEB}:8080/fpm-status" 2>/dev/null; then
    fail "the diagnostics listener answered a peer container"
fi
# FastCGI is a unix socket only. A TCP listener (the official base's `listen = 9000`)
# would let any peer run PHP with its own PHP_VALUE settings. The image still
# declares EXPOSE 9000, inherited and impossible to unset; nothing may listen there.
if from_client bash -c "exec 3<>/dev/tcp/${WEB}/9000" 2>/dev/null; then
    fail "something accepts connections on port 9000"
fi
body="$(from_client curl -sS --max-time 5 "http://${WEB}/fpm-status" || true)"
case "$body" in *"accepted conn"*|*"pool:"*) fail "the status page is served on port 80" ;; esac
body="$(from_client curl -sS --max-time 5 -H 'X-Forwarded-For: 127.0.0.1' "http://${WEB}/fpm-ping" || true)"
[ "$body" != "pong" ] || fail "the ping endpoint is served on port 80"
docker rm -f "$WEB" >/dev/null
# Loopback in TRUSTED_PROXIES is skipped, not trusted — and a setting left with no
# proxy at all still filters, rather than falling back to pass-through.
start_web --network "$NET" -e HORIZON_ENABLED=false -e 'TRUSTED_PROXIES=127.0.0.1'
logs_contain "$WEB" "refusing to trust loopback proxy '127.0.0.1'" || fail "loopback was not refused"
if docker exec "$WEB" grep -q '127\.0\.0\.1' /etc/nginx/conf.d/00-realip.conf; then
    fail "loopback reached the realip configuration"
fi
dump="$(dump_from_client)"
expect_server "$dump" REMOTE_ADDR "$CLIENT_IP"
expect_server "$dump" HTTP_X_FORWARDED_PROTO "(absent)"
expect_server "$dump" HTTP_X_FORWARDED_FOR "(absent)"
docker rm -f "$WEB" >/dev/null

section 'upload limits: nginx and PHP agree, per file and per request'
start_web --network "$NET" -e HORIZON_ENABLED=false
printf '%s' "$UPLOAD_PHP" | put_file "$WEB" /var/www/html/public/verify-upload.php
nginx_limit="$(docker exec "$WEB" nginx -T 2>/dev/null | sed -n 's/^[[:space:]]*client_max_body_size[[:space:]]*\([^;]*\);.*/\1/p')"
[ "$nginx_limit" = "$(field "$fpm_info" post_max_size)" ] \
    || fail "nginx client_max_body_size ($nginx_limit) differs from PHP post_max_size ($(field "$fpm_info" post_max_size))"
file_limit="$(to_bytes "$(field "$fpm_info" upload_max_filesize)")"
body_limit="$(to_bytes "$nginx_limit")"
[ "$body_limit" -gt "$file_limit" ] || fail "post_max_size leaves no room for multipart overhead"
# Streamed from /dev/zero inside the client: no test file is ever written to disk
# outside the containers.
upload() {
    from_client sh -c "head -c $1 /dev/zero | curl -sS --max-time 120 -F 'f=@-;filename=verify.bin' -F 'note=x' http://${WEB}/verify-upload.php"
}
output="$(upload "$file_limit")"
grep -q "^file=f error=0 size=${file_limit}\$" <<<"$output" || fail "a file of exactly upload_max_filesize was not accepted: $output"
output="$(upload $((file_limit + 1)))"
grep -q '^file=f error=1 ' <<<"$output" || fail "a file over upload_max_filesize was not rejected by PHP: $output"
# A body over the limit is refused by nginx from its Content-Length alone, before
# anything is sent — so this needs no oversized payload at all.
status="$(from_client bash -c "exec 3<>/dev/tcp/${WEB}/80
    printf 'POST /verify-upload.php HTTP/1.1\r\nHost: x\r\nContent-Type: application/octet-stream\r\nContent-Length: %d\r\nConnection: close\r\n\r\n' $((body_limit + 1)) >&3
    timeout 10 head -1 <&3" | tr -d '\r')"
case "$status" in *" 413 "*) ;; *) fail "a body over client_max_body_size was not refused with 413: $status" ;; esac
docker rm -f "$WEB" >/dev/null

echo 'OK: image verified'
