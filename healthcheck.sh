#!/usr/bin/env bash
#
# Container healthcheck that follows what the container is running.
#
# The web stack (the default CMD) is checked through php-fpm's own ping.path,
# routed through nginx, so a green check proves BOTH processes are serving. It
# deliberately does NOT probe an application route (e.g. Laravel's /up): a base
# image that depends on app code marks every consumer without that route
# permanently unhealthy, which blocks `depends_on: condition: service_healthy`. The
# endpoint is served by a listener bound to 127.0.0.1:8080 in default.conf, which no
# peer container can reach regardless of the headers it sends.
#
# Any other command (`php artisan horizon`, a one-shot artisan command) is the
# container's main process, so the container's lifetime IS its lifetime: if it dies the
# container exits and the platform's restart policy takes over. Probing the web
# stack there would mark a healthy worker unhealthy — and get it restarted in a
# loop by any platform that acts on health — so it reports healthy instead.
# Application-level worker health belongs to the consuming image, which knows what
# its workers are.
set -uo pipefail

# entrypoint.sh decides whether the container runs the web stack and records that
# decision in a root-owned marker; this follows it rather than re-deriving it from
# PID 1, which an init (`docker run --init`, compose `init: true`) would hide.
if [ -e /run/laravel-php/web-stack ]; then
    exec curl -fsS -o /dev/null --max-time 4 http://127.0.0.1:8080/fpm-ping
fi

exit 0
