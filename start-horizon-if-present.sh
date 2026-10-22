#!/usr/bin/env bash
#
# Starts Laravel Horizon if the deployed application actually has it, and keeps it
# running.
#
# Why this script supervises Horizon instead of leaving it to supervisord:
# supervisord's `startretries` bounds START failures — a process that exits before
# `startsecs` elapses. Horizon fails in about 130ms when Redis is unreachable, so
# every attempt is a start failure, and the default budget of 3 retries (a 1s/2s/3s
# backoff) is spent roughly 6 seconds after boot. A container that starts before
# Redis is ready therefore lands in FATAL *permanently* and never recovers when
# Redis appears — queues stop silently until somebody notices and runs
# `supervisorctl start horizon`.
#
# Retrying here instead makes the wait unbounded and the backoff capped, so a
# dependency outage of any length is survivable. supervisord keeps `startsecs=0`
# so it no longer classifies a fast exit as a failed start; see supervisord.conf.
#
# Deliberately NOT `set -e`: non-zero exits from Horizon are the normal input to
# the retry loop below, not a reason to abandon it.
#
#     start-horizon-if-present.sh            run (supervisord's [program:horizon])
#     start-horizon-if-present.sh --check    only validate HORIZON_*; entrypoint.sh
#                                            calls this so a bad value stops the
#                                            container at start
set -uo pipefail

APP_DIR="/var/www/html"

# Seconds to wait for `composer install` to finish in a consuming image.
DEPENDENCY_TIMEOUT="${HORIZON_DEPENDENCY_TIMEOUT:-120}"
# Restart backoff bounds. The cap keeps a long outage at a steady retry rate
# rather than drifting towards hour-long gaps.
BACKOFF_START="${HORIZON_BACKOFF_START:-2}"
BACKOFF_MAX="${HORIZON_BACKOFF_MAX:-60}"
# A run lasting at least this long is treated as healthy, so the backoff resets
# instead of compounding across unrelated failures days apart.
HEALTHY_RUN_SECONDS="${HORIZON_HEALTHY_RUN_SECONDS:-60}"

terminating=0
child=""

# supervisord is configured with stopasgroup/killasgroup, so a stop signals this
# script and Horizon together. The trap exists so the loop does not treat that
# shutdown as a crash and immediately restart what is being stopped.
# shellcheck disable=SC2329 # invoked by the trap below
on_terminate() {
    terminating=1
    if [ -n "$child" ]; then
        kill -TERM "$child" 2>/dev/null || true
    fi
}
trap on_terminate TERM INT

log() { echo "horizon-wrapper: $*"; }

# Every HORIZON_* setting is a whole number of seconds. Validated here, next to the
# loop that uses them, and nowhere else: a value that is not a number would break
# the shell arithmetic below, and a zero delay or an inverted backoff range would
# turn a Redis outage into a tight restart loop.
check_settings() {
    local name value
    for name in DEPENDENCY_TIMEOUT BACKOFF_START BACKOFF_MAX HEALTHY_RUN_SECONDS; do
        value="${!name}"
        if ! [[ "$value" =~ ^[1-9][0-9]{0,5}$ ]]; then
            log "FATAL: HORIZON_${name} must be a whole number of seconds (1-999999), got '${value}'." >&2
            return 1
        fi
    done
    if [ "$BACKOFF_MAX" -lt "$BACKOFF_START" ]; then
        log "FATAL: HORIZON_BACKOFF_MAX (${BACKOFF_MAX}) must not be below HORIZON_BACKOFF_START (${BACKOFF_START})." >&2
        return 1
    fi
}

if [ "${1:-}" = "--check" ]; then
    check_settings
    exit
fi
# Normally already checked by entrypoint.sh. A child image that starts supervisord
# some other way still gets a refusal it can read, instead of arithmetic errors —
# once a minute rather than in a tight loop: with startsecs=0 supervisord restarts
# the wrapper at once and never gives up. Backgrounded so a stop is not delayed.
if ! check_settings; then
    sleep 60 &
    wait $!
    exit 1
fi

# ------------------------------------------------------------
# 1. Ensure Laravel exists
# ------------------------------------------------------------
if [ ! -f "${APP_DIR}/artisan" ]; then
    log "artisan not found. Skipping Horizon startup."
    exit 0
fi

# ------------------------------------------------------------
# 2. Wait for Composer dependencies
# ------------------------------------------------------------
elapsed=0
while [ ! -f "${APP_DIR}/vendor/autoload.php" ]; do
    [ "$terminating" -eq 1 ] && exit 0
    if [ "$elapsed" -ge "$DEPENDENCY_TIMEOUT" ]; then
        log "Timeout: Laravel dependencies not ready after ${DEPENDENCY_TIMEOUT}s."
        exit 1
    fi
    sleep 1
    elapsed=$((elapsed + 1))
done

# ------------------------------------------------------------
# 3. Check if Horizon is actually installed
# ------------------------------------------------------------
if [ ! -d "${APP_DIR}/vendor/laravel/horizon" ]; then
    log "Laravel Horizon not installed in vendor/. Skipping..."
    exit 0
fi

# ------------------------------------------------------------
# 4. Run Horizon, and keep it running
# ------------------------------------------------------------
# `wait` returns a status above 128 when interrupted by a trapped signal, at which
# point Horizon is still draining its jobs — so keep waiting until the child has
# genuinely exited. supervisord allows up to stopwaitsecs for that drain.
run_horizon() {
    local status

    php "${APP_DIR}/artisan" horizon &
    child=$!
    # A stop that arrived after the loop's check but before `child` was set found
    # nothing to signal; pass it on now.
    [ "$terminating" -eq 1 ] && kill -TERM "$child" 2>/dev/null

    while :; do
        wait "$child"
        status=$?
        if [ "$status" -gt 128 ] && kill -0 "$child" 2>/dev/null; then
            continue
        fi
        break
    done

    child=""
    return "$status"
}

backoff="$BACKOFF_START"

while [ "$terminating" -eq 0 ]; do
    log "Starting Laravel Horizon..."
    started_at="$(date +%s)"

    run_horizon
    status=$?

    if [ "$terminating" -eq 1 ]; then
        log "Horizon stopped for shutdown."
        break
    fi

    ran_for=$(( $(date +%s) - started_at ))
    if [ "$ran_for" -ge "$HEALTHY_RUN_SECONDS" ]; then
        backoff="$BACKOFF_START"
    fi

    # Exit code 0 lands here too, and that is intentional: `artisan
    # horizon:terminate` is how a deploy asks Horizon to stop so it can be restarted
    # with the new code. Treating that as "finished" would leave queues unprocessed.
    log "Horizon exited (status ${status}) after ${ran_for}s; restarting in ${backoff}s."

    # Backgrounded so a stop signal interrupts the wait rather than sitting through it.
    # The sleep is killed on the way out, so a shutdown leaves nothing behind.
    sleep "$backoff" &
    sleeper=$!
    wait "$sleeper" 2>/dev/null

    if [ "$terminating" -eq 1 ]; then
        kill "$sleeper" 2>/dev/null
        break
    fi

    backoff=$(( backoff * 2 ))
    [ "$backoff" -gt "$BACKOFF_MAX" ] && backoff="$BACKOFF_MAX"
done

exit 0
