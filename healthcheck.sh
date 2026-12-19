#!/usr/bin/env bash
#
# Container healthcheck that follows what the container is running.
#
#     healthcheck.sh             the image HEALTHCHECK: can the web stack take a request?
#     healthcheck.sh liveness    is the web stack alive at all, however busy?
#
# The web stack (the default CMD) is checked through php-fpm's own endpoints, routed
# through nginx, so a green check proves BOTH processes are serving. It deliberately
# does NOT probe an application route (e.g. Laravel's /up): a base image that depends
# on app code marks every consumer without that route permanently unhealthy, which
# blocks `depends_on: condition: service_healthy`. Both endpoints are served by a
# listener bound to 127.0.0.1:8080 in default.conf, which no peer container can
# reach regardless of the headers it sends.
#
# The default probe is php-fpm's ping, answered by a worker of the APPLICATION pool.
# When every worker is busy it waits and times out, so it reports a saturated
# container as unhealthy — a signal to stop routing new traffic there, which is a
# readiness question. `liveness` instead asks for the status page, which php-fpm
# serves from a separate socket and pool (pm.status_listen), so it answers however
# busy the workers are and fails only when nginx or the php-fpm master is down.
# Restarting a container because it is busy rarely helps it; README "Health" says
# which probe to wire to what.
#
# Any other command (`php artisan horizon`, a one-shot artisan command) is the
# container's main process, so the container's lifetime IS its lifetime: if it dies the
# container exits and the platform's restart policy takes over. Probing the web
# stack there would mark a healthy worker unhealthy — and get it restarted in a
# loop by any platform that acts on health — so it reports healthy instead.
# Application-level worker health belongs to the consuming image, which knows what
# its workers are.
set -uo pipefail

case "${1:-}" in
    '')       path=/fpm-ping ;;
    liveness) path=/fpm-status ;;
    *)        echo "usage: $0 [liveness]" >&2; exit 2 ;;
esac

# entrypoint.sh decides whether the container runs the web stack and records that
# decision in a root-owned marker; this follows it rather than re-deriving it from
# PID 1, which an init (`docker run --init`, compose `init: true`) would hide.
#
# Bounded inside the HEALTHCHECK's own 5s timeout, so a hung probe reports as a
# failed check from curl rather than as Docker killing it.
if [ -e /run/laravel-php/web-stack ]; then
    exec curl -fsS -o /dev/null --connect-timeout 2 --max-time 4 "http://127.0.0.1:8080${path}"
fi

exit 0
