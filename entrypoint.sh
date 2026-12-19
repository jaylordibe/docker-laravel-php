#!/usr/bin/env bash
#
# Prepares the container, then runs its command.
#
# The default command (the Dockerfile's CMD) is the web stack: supervisord running
# nginx, php-fpm and (unless HORIZON_ENABLED=false) Horizon. Any other command — `php
# artisan horizon`, `php artisan schedule:run`, `php artisan migrate --force` —
# runs as www-data and becomes PID 1, so SIGTERM from the container runtime reaches
# it directly. That is what lets one image run as separate web, worker, scheduler
# and migration services, each supervised and scaled by the platform rather than by
# a process manager inside the container.
#
#     docker run <image>                              web stack (CMD)
#     docker run -e HORIZON_ENABLED=false <image>     web stack without Horizon
#     docker run <image> php artisan horizon          queue worker only
#
# A root shell for debugging bypasses all of this: `docker run --entrypoint bash`.
set -euo pipefail

APP_DIR="/var/www/html"
APP_USER="www-data"
# Shared with healthcheck.sh: present only in a container whose command is the web stack.
WEB_STACK_MARKER="/run/laravel-php/web-stack"

log() { echo "entrypoint: $*" >&2; }
fatal() { log "FATAL: $*"; exit 1; }

# php-fpm workers and the horizon process both run as www-data, so Laravel's two
# runtime-writable paths must be owned by www-data. Fixing it here (as root, at
# start) rather than at build time keeps it correct however the consuming app
# COPYed its source in — and for bind-mounted volumes, where build-time ownership
# does not survive at all. It runs BEFORE anything executes as www-data.
#
# One traversal, and it writes only the inodes that are actually wrong: on a tree of
# 10^4-10^6 cache/session files an unconditional recursive chown costs tens of seconds
# before the service starts.
#
# These trees are writable by www-data, so the root walk must not be steerable from
# inside them: `-execdir` runs chown from the directory find actually walked, so no
# parent is re-resolved by path; `chown -h` changes a symlink itself, never its
# target; and a regular file with more than one link is skipped — it may be a hard
# link to a file outside the tree. (Creating such a link to a file you do not own is
# what the kernel's fs.protected_hardlinks, on by default, already forbids.)
#
# EXTRA_WRITABLE_PATHS extends the list, for anything queue jobs write outside these
# paths — public/uploads, a custom disk root, a mounted export dir. It is operator
# configuration: whatever it names becomes www-data's.
#
# A failure is a WARNING, not fatal. Being unable to chown is normal on a read-only
# bind mount, an SMB/CIFS/NFS-backed volume, or a uid-mapped rootless mount, and on
# several of those the application still works. Refusing to start would convert a
# working deployment into a container that never boots, which is a worse failure
# than the one it guards against.
#
# Skipped when the container already runs unprivileged (`--user`): there is nothing
# it could change, and the warning would be noise on every start.
ensure_writable() {
    local path
    local -a extra=()

    [ "$(id -u)" = "0" ] || return 0

    # Split on whitespace without glob expansion: a path is a path, not a pattern.
    # -d '' reads the whole value, so one path per line works as well as spaces.
    read -r -d '' -a extra <<< "${EXTRA_WRITABLE_PATHS:-}" || true

    for path in "${APP_DIR}/storage" "${APP_DIR}/bootstrap/cache" ${extra[@]+"${extra[@]}"}; do
        [ -d "$path" ] || continue

        if ! find "$path" ! -user "$APP_USER" ! \( -type f -links +1 \) \
            -execdir chown -h "${APP_USER}:${APP_USER}" {} + 2>/dev/null; then
            log "WARNING: could not take ownership of ${path} for ${APP_USER}."
            log "php-fpm and horizon run as ${APP_USER} and need to write there;"
            log "expect permission errors if this mount is not already writable."
        fi
    done
}

# --- Trusted proxies ------------------------------------------------------------
# nginx cannot read environment variables, so the realip configuration — and which
# peers may send forwarded headers through to PHP — is rendered here, before
# supervisord starts nginx. default.conf consumes the variables defined below.
#
# The default is EMPTY, and that is the security decision: every address trusted as
# a real-IP source can set its own $remote_addr just by sending X-Forwarded-For, and
# therefore controls what Laravel's Request::ip() returns and what any IP allowlist
# or throttle sees. Trusting the whole RFC1918 space — the obvious default for a
# container image — makes every other container on the network a trusted source,
# which on a shared Kubernetes pod CIDR means every pod in the cluster.
#
# So it is opt-in. Set it to the edge proxy's actual address:
#
#     TRUSTED_PROXIES="10.0.1.5"
#     TRUSTED_PROXIES="10.0.1.0/24,192.168.1.7"
#
# Entries are comma-separated, as Laravel reads the same variable;
# spaces separate them too, so a list written for an earlier image still works.
#
# Set: realip resolves the client from X-Forwarded-For (skipping listed proxies from
# the right), and only a connection FROM a listed proxy may pass X-Forwarded-Proto/
# Host/Port/Prefix to PHP. Unset: realip stays inert, $remote_addr is the true peer,
# and forwarded headers reach PHP from any peer unfiltered — the behaviour this image
# has always had, kept so a deployment that never set this keeps its HTTPS detection.
# README "Trusted proxies" has the matching Laravel configuration for each.
#
# A hostname (a compose service name such as `traefik`) is resolved here, once, at
# start — what nginx's set_real_ip_from did with one — because the geo block below
# needs addresses. If the proxy's address changes, restart the container.
#
# Loopback is skipped with a message: nothing inside this container proxies to
# nginx, so trusting it would only let a local process — application code included —
# choose its own client address. A /0 network (trust everyone) stops the container.
render_realip_config() {
    local entry proxy
    local -a entries=() proxies=() resolved=()
    local realip_conf=/etc/nginx/conf.d/00-realip.conf

    IFS=$', \t\n' read -r -d '' -a entries <<< "${TRUSTED_PROXIES:-}" || true
    for entry in ${entries[@]+"${entries[@]}"}; do
        [ -n "$entry" ] || continue  # `a,,b` or a trailing comma
        # IPv4 is digits and dots; IPv6 always has a colon. A name made only of hex
        # letters (`cafe`) is a hostname, not an address.
        # The prefix length is plain decimal, so `/00` cannot slip past the /0 check.
        if [[ "$entry" =~ ^[0-9.]+(/(0|[1-9][0-9]?))?$ ]] \
            || [[ "$entry" =~ ^[0-9A-Fa-f.]*:[0-9A-Fa-f:.]*(/(0|[1-9][0-9]{0,2}))?$ ]]; then
            resolved=("$entry")
        elif [[ "$entry" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
            mapfile -t resolved < <(getent ahosts "$entry" | awk '{ print $1 }' | sort -u)
            [ "${#resolved[@]}" -gt 0 ] || fatal "TRUSTED_PROXIES entry '${entry}' does not resolve."
        else
            fatal "TRUSTED_PROXIES entry '${entry}' is not an IP address, CIDR or hostname."
        fi

        for proxy in "${resolved[@]}"; do
            case "$proxy" in
                127.*|::1|::1/*|::ffff:127.*)
                    log "refusing to trust loopback proxy '${proxy}' (from '${entry}')."
                    continue ;;
                */0)
                    fatal "TRUSTED_PROXIES must not include a /0 network ('${entry}'); list the edge proxy itself." ;;
            esac
            proxies+=("$proxy")
        done
    done

    {
        echo "# Generated by entrypoint.sh from TRUSTED_PROXIES. Do not edit."
        # Filtered whenever TRUSTED_PROXIES was SET — even if every entry was
        # skipped as loopback. Falling back to pass-through there would hand every
        # peer the trust the operator meant for one proxy.
        if [ "${#entries[@]}" -gt 0 ]; then
            for proxy in ${proxies[@]+"${proxies[@]}"}; do
                echo "set_real_ip_from ${proxy};"
            done
            echo "real_ip_header X-Forwarded-For;"
            echo "real_ip_recursive on;"
            # The peer as it connected, before realip rewrote $remote_addr.
            echo 'geo $realip_remote_addr $forwarded_headers_trusted {'
            echo "    default 0;"
            for proxy in ${proxies[@]+"${proxies[@]}"}; do
                echo "    ${proxy} 1;"
            done
            echo "}"
            echo 'map $forwarded_headers_trusted $fastcgi_x_forwarded_for { default ""; }'
            echo 'map $forwarded_headers_trusted $fastcgi_forwarded { default ""; }'
        else
            echo "# TRUSTED_PROXIES unset: realip disabled, \$remote_addr is the true peer,"
            echo "# and forwarded headers pass through from every peer, unfiltered."
            echo 'geo $forwarded_headers_trusted { default 1; }'
            echo 'map $forwarded_headers_trusted $fastcgi_x_forwarded_for { default $proxy_add_x_forwarded_for; }'
            echo 'map $forwarded_headers_trusted $fastcgi_forwarded { default $http_forwarded; }'
        fi
    } > "$realip_conf"

    # Anything the checks above let through still has to satisfy nginx, here rather
    # than as a supervisord crash loop with the real error buried in nginx's output.
    if ! nginx -t >/dev/null 2>&1; then
        log "FATAL: nginx rejected the generated realip config."
        log "check TRUSTED_PROXIES='${TRUSTED_PROXIES:-}'"
        nginx -t >&2 || true
        exit 1
    fi
}

# --- php-fpm pool -----------------------------------------------------------------
# www.conf reads the PHP_FPM_* variables (defaults in the Dockerfile's ENV). php-fpm
# would reject most bad values itself, but as a supervisord crash loop, and it
# silently replaces a missing pm.start_servers with a computed one; checking here
# stops the container with a message naming the variable. The relationships are
# php-fpm's own rules for pm = dynamic, made explicit.
#
# Plain decimal only: a leading zero would be read as octal by both shell arithmetic
# and php-fpm's ini parser, so `08` is refused rather than reinterpreted.
check_fpm_pool() {
    local name value
    for name in PHP_FPM_PM_MAX_CHILDREN PHP_FPM_PM_START_SERVERS PHP_FPM_PM_MIN_SPARE_SERVERS \
                PHP_FPM_PM_MAX_SPARE_SERVERS PHP_FPM_PM_MAX_REQUESTS PHP_FPM_SLOWLOG_TIMEOUT; do
        value="${!name:-}"
        [[ "$value" =~ ^(0|[1-9][0-9]{0,5})$ ]] \
            || fatal "${name} must be a whole number (0-999999), got '${value}'."
    done

    local max="$PHP_FPM_PM_MAX_CHILDREN" start="$PHP_FPM_PM_START_SERVERS"
    local min_spare="$PHP_FPM_PM_MIN_SPARE_SERVERS" max_spare="$PHP_FPM_PM_MAX_SPARE_SERVERS"

    [ "$max" -ge 1 ] || fatal "PHP_FPM_PM_MAX_CHILDREN must be at least 1."
    [ "$min_spare" -ge 1 ] || fatal "PHP_FPM_PM_MIN_SPARE_SERVERS must be at least 1."
    [ "$max_spare" -ge "$min_spare" ] \
        || fatal "PHP_FPM_PM_MAX_SPARE_SERVERS (${max_spare}) must not be below PHP_FPM_PM_MIN_SPARE_SERVERS (${min_spare})."
    [ "$max_spare" -le "$max" ] \
        || fatal "PHP_FPM_PM_MAX_SPARE_SERVERS (${max_spare}) must not exceed PHP_FPM_PM_MAX_CHILDREN (${max})."
    [ "$start" -ge "$min_spare" ] && [ "$start" -le "$max_spare" ] \
        || fatal "PHP_FPM_PM_START_SERVERS (${start}) must be between PHP_FPM_PM_MIN_SPARE_SERVERS (${min_spare}) and PHP_FPM_PM_MAX_SPARE_SERVERS (${max_spare})."

    # The whole php-fpm configuration — including any pool file a deployment mounted
    # over or beside www.conf — must parse, for the same reason as nginx -t above.
    local output
    if ! output="$(php-fpm -t 2>&1)"; then
        log "FATAL: php-fpm rejected its configuration:"
        printf '%s\n' "$output" >&2
        exit 1
    fi
}

# --- PHP configuration paths ----------------------------------------------------
# PHP here is the official image's build, which reads $PHP_INI_DIR (php.ini,
# php-cli.ini, conf.d/) and /usr/local/etc/php-fpm.d/ — not the Debian/Ubuntu
# package layout under /etc/php/<version>/, which this image used before. A file a
# deployment mounts or a child image copies there would be silently ignored, and a
# pool size or memory limit quietly not applied is worse than not starting, so
# any file there stops the container with the path to use instead. Nothing in the
# image creates /etc/php, so ANY file under it (php.ini, php-fpm.conf, conf.d/,
# pool.d/) was put there for a PHP that no longer reads it.
check_retired_php_paths() {
    local file
    file="$(find /etc/php -mindepth 1 ! -type d -print -quit 2>/dev/null || true)"
    [ -z "$file" ] \
        || fatal "${file} is not read by this image's PHP. Put ini settings in ${PHP_INI_DIR}/conf.d/ and php-fpm pool settings in /usr/local/etc/php-fpm.d/ (README \"PHP configuration\")."
}

# supervisord reads HORIZON_ENABLED through `autostart=%(ENV_HORIZON_ENABLED)s`. Its
# default lives in the Dockerfile's ENV. Only the literals `true` and `false` are
# accepted — stricter than supervisord, which would also take yes/no/1/0 — so the
# documented contract is the whole contract, and a typo stops the container with a
# message naming the variable instead of a config-parse error naming neither.
check_horizon_enabled() {
    case "${HORIZON_ENABLED:-}" in
        true|false) ;;
        *)
            log "FATAL: HORIZON_ENABLED must be 'true' or 'false', got '${HORIZON_ENABLED:-}'."
            exit 1
            ;;
    esac
}

# Sourced rather than run (the Dockerfile does this to render the default realip
# config, so nginx's configuration is complete even where this script never runs):
# stop here, with the functions defined.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

# The default command (the web stack) is the Dockerfile's CMD. A child image that
# sets its own ENTRYPOINT loses that CMD — Docker resets it — and must declare its
# own; reaching here with nothing to run is that mistake, so it fails loudly.
if [ "$#" -eq 0 ]; then
    log "FATAL: no command to run. A child image that sets ENTRYPOINT must also set CMD."
    exit 1
fi

check_retired_php_paths

# The web stack keeps root (supervisord); every other command drops to www-data.
case "$1" in supervisord|/usr/bin/supervisord) WEB_STACK=true ;; *) WEB_STACK=false ;; esac

if [ "$WEB_STACK" = true ]; then
    # Record the decision for healthcheck.sh, so it probes php-fpm exactly when this
    # branch ran — whatever sits at PID 1 (an init such as `docker run --init` puts
    # docker-init there). Written first, so the container is not reported healthy
    # while the setup below is still running. /run is root-owned; www-data cannot
    # create or remove the marker.
    mkdir -p "$(dirname -- "$WEB_STACK_MARKER")"
    : > "$WEB_STACK_MARKER"

    # supervisord stays root: it setuids its children (see .trivyignore).
    check_horizon_enabled
    if [ "$HORIZON_ENABLED" = true ]; then
        # The wrapper owns the HORIZON_* variables; this only asks it to check them,
        # so a typo stops the container instead of a restart loop under supervisord.
        /usr/local/bin/start-horizon-if-present.sh --check || exit 1
    fi
    render_realip_config
    check_fpm_pool
    ensure_writable
    exec "$@"
fi

# Any other command runs application code, so it runs as www-data — the same user
# php-fpm and Horizon use under supervisord — through as-app, which keeps it PID 1.
ensure_writable
exec /usr/local/bin/as-app "$@"
