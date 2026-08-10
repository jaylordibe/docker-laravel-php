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
on_terminate() {
    terminating=1
    if [ -n "$child" ]; then
        kill -TERM "$child" 2>/dev/null || true
    fi
}
trap on_terminate TERM INT

log() { echo "horizon-wrapper: $*"; }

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
    sleep "$backoff" &
    wait $! 2>/dev/null

    [ "$terminating" -eq 1 ] && break

    backoff=$(( backoff * 2 ))
    [ "$backoff" -gt "$BACKOFF_MAX" ] && backoff="$BACKOFF_MAX"
done

exit 0
