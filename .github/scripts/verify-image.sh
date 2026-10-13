#!/usr/bin/env bash
#
# Verifies the image before it is published: the security model of the default web
# stack, and the runtime contract a deployment builds on — one image, run either as
# the web stack (the default CMD) or as a single command, with Horizon switchable off
# in the web stack and a healthcheck that follows what runs. No application is
# deployed into it, which is also what proves the healthcheck needs no app code.
#
#     .github/scripts/verify-image.sh <image>
#
# Called by .github/workflows/build.yml against the exact digest it is about to
# publish, and runnable as-is against a local `./build.sh` result. Uses only docker
# and bash 3.2 builtins, so it runs the same on the CI runner and on a Mac.
#
# Every case that runs a container is BOUNDED: a regression that makes a one-shot
# command start the long-running web stack instead must fail here in seconds, not
# hang the job until the workflow timeout with no diagnosis.
set -euo pipefail

IMAGE="${1:?usage: $0 <image>}"
WEB="verify-modes-web-$$"
ONESHOT_SECONDS=60

cleanup() {
    docker rm -f "$WEB" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

# The image-config assertions below read the local image, so make sure it is local.
docker image inspect "$IMAGE" >/dev/null 2>&1 || docker pull -q "$IMAGE" >/dev/null

# Runs a container to completion within ONESHOT_SECONDS. Its stdout and stderr are
# passed through; its exit code is returned, or 124 when it was still running at the
# deadline (the convention of coreutils `timeout`, which macOS does not ship).
run_bounded() {
    local name="verify-oneshot-$$-$RANDOM"
    local waited=0
    local code

    docker run -d --name "$name" "$@" >/dev/null || return 125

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

# Starts the web stack detached and waits until php-fpm answers through nginx.
start_web() {
    docker rm -f "$WEB" >/dev/null 2>&1 || true
    docker run -d --name "$WEB" "$@" "$IMAGE" >/dev/null
    for _ in $(seq 1 30); do
        docker exec "$WEB" curl -fsS -o /dev/null http://127.0.0.1:8080/fpm-ping 2>/dev/null && return 0
        sleep 1
    done
    docker logs "$WEB" >&2 || true
    fail "the web stack did not start serving"
}

# `supervisorctl status <name>` exits 3 for any non-RUNNING state, so its output is
# captured rather than piped, or the pipeline would inherit that 3 under pipefail.
horizon_status() {
    docker exec "$WEB" supervisorctl status horizon || true
}

echo '--- the default command is the web stack'
[ "$(docker image inspect --format '{{json .Config.Cmd}}' "$IMAGE")" = '["/usr/bin/supervisord","-c","/etc/supervisor/conf.d/supervisord.conf"]' ] \
    || fail "the image CMD is not the web stack"

echo '--- the default web stack reports healthy through the image HEALTHCHECK'
start_web
health=''
for _ in $(seq 1 90); do
    health="$(docker inspect --format '{{.State.Health.Status}}' "$WEB")"
    [ "$health" = "healthy" ] && break
    [ "$health" = "unhealthy" ] && fail "the default web stack went unhealthy"
    sleep 1
done
[ "$health" = "healthy" ] || fail "the default web stack never became healthy (last: $health)"
[ "$(docker exec "$WEB" curl -fsS http://127.0.0.1:8080/fpm-ping)" = "pong" ] || fail "fpm-ping did not answer pong"

echo '--- no request-handling worker runs as root'
# nginx and php-fpm keep a root master by design; every WORKER must have dropped to
# www-data. Captured first, then matched, so the pattern cannot find its own process.
procs="$(docker exec "$WEB" ps -eo user,args --no-headers)"
workers="$(printf '%s\n' "$procs" | grep -E 'nginx: worker|php-fpm: pool' || true)"
[ -n "$workers" ] || fail "no nginx or php-fpm worker found — the check below would pass vacuously"
if grep -q '^root' <<<"$workers"; then
    fail "a request-handling worker is running as root: $workers"
fi

echo '--- configuration files parse'
docker exec "$WEB" nginx -t >/dev/null 2>&1 || fail "nginx -t failed"
# Globbed, not hardcoded: the PHP version is the branch's.
docker exec "$WEB" sh -c '/usr/sbin/php-fpm* -t' >/dev/null 2>&1 || fail "php-fpm -t failed"

echo '--- hardening holds'
# packagekit was the source of several HIGH CVEs and must never come back (python3
# itself stays: supervisor is a Python program). The imagick EXTENSION stays; the
# ImageMagick CLI binaries do not.
[ "$(docker exec "$WEB" sh -c 'dpkg -l | grep -ci -e packagekit -e software-properties || true')" = "0" ] \
    || fail "packagekit or software-properties is installed"
# Captured, not piped: `grep -q` exits at the first match, and under pipefail the
# writer's broken pipe would fail the check at random.
modules="$(docker exec "$WEB" php -m)" || fail "php -m failed: $modules"
grep -qx imagick <<<"$modules" || fail "the imagick extension is missing"
if docker exec "$WEB" sh -c 'command -v convert || command -v magick' >/dev/null 2>&1; then
    fail "an ImageMagick CLI binary is installed"
fi

echo '--- by default the web stack starts Horizon'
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

echo '--- the web-stack healthcheck fails when php-fpm is down'
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "web stack is not healthy before the negative check"
docker exec "$WEB" supervisorctl stop php-fpm >/dev/null
if docker exec "$WEB" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    fail "healthcheck passed with php-fpm stopped"
fi
docker rm -f "$WEB" >/dev/null

echo '--- HORIZON_ENABLED=false keeps Horizon out of the web stack'
start_web -e HORIZON_ENABLED=false
status="$(horizon_status)"
echo "    $status"
case "$status" in
    *STOPPED*"Not started"*) ;;
    *) fail "horizon was started despite HORIZON_ENABLED=false" ;;
esac
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "web stack is not healthy with HORIZON_ENABLED=false"
docker rm -f "$WEB" >/dev/null

echo '--- an invalid HORIZON_ENABLED fails at start, naming the variable'
# `yes` is a boolean supervisord itself would accept, so this proves the
# entrypoint's own validation runs rather than supervisord's.
# Exit code exactly 1, the entrypoint's own refusal: a validation that only logged
# would let supervisord start, and the bounded run would end at its deadline (124).
code=0
output="$(run_bounded -e HORIZON_ENABLED=yes "$IMAGE" 2>&1)" || code=$?
[ "$code" = "1" ] || fail "an invalid HORIZON_ENABLED did not stop the container (exit $code): $output"
case "$output" in
    *HORIZON_ENABLED*) ;;
    *) fail "the start failure does not name HORIZON_ENABLED: $output" ;;
esac

echo '--- a passed command runs as www-data, as PID 1'
# PID 1 is what receives SIGTERM from the container runtime. A shell or wrapper in
# between would swallow it, and a worker would be SIGKILLed mid-job on every deploy.
# User, group AND supplementary groups: keeping gid 0 would leave application code
# able to write every group-writable root-owned path.
output="$(run_bounded "$IMAGE" id)" || fail "id did not complete: $output"
[ "$output" = "uid=33(www-data) gid=33(www-data) groups=33(www-data)" ] \
    || fail "command did not run as www-data alone: $output"
output="$(run_bounded "$IMAGE" sh -c 'echo $$')" || fail "sh did not complete: $output"
[ "$output" = "1" ] || fail "command is PID $output, not PID 1"

echo '--- a passed command cannot regain privilege, and has its own HOME'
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

echo '--- a passed command does not start the web stack'
procs="$(run_bounded "$IMAGE" sh -c 'ps -eo args --no-headers')" || fail "ps did not complete: $procs"
case "$procs" in
    *supervisord*|*nginx*|*php-fpm*) fail "the web stack started alongside a passed command: $procs" ;;
esac

echo '--- a passed command is healthy through the image HEALTHCHECK'
# Asserted through the HEALTHCHECK Docker actually runs, not by calling the script:
# reverting the instruction to a php-fpm probe would otherwise go unnoticed, and
# every worker container would be marked unhealthy and restarted in a loop.
[ "$(docker image inspect --format '{{json .Config.Healthcheck.Test}}' "$IMAGE")" = '["CMD","/usr/local/bin/healthcheck.sh"]' ] \
    || fail "the image HEALTHCHECK is not healthcheck.sh"
docker rm -f "$WEB" >/dev/null 2>&1 || true
docker run -d --name "$WEB" --health-interval=1s --health-start-period=0s "$IMAGE" sleep 600 >/dev/null
health=''
for _ in $(seq 1 30); do
    health="$(docker inspect --format '{{.State.Health.Status}}' "$WEB")"
    [ "$health" = "healthy" ] && break
    [ "$health" = "unhealthy" ] && fail "a passed command was reported unhealthy"
    sleep 1
done
[ "$health" = "healthy" ] || fail "a passed command never became healthy (last: $health)"
docker rm -f "$WEB" >/dev/null

echo '--- under an init, the web-stack healthcheck still probes php-fpm'
# `--init` puts docker-init at PID 1. The healthcheck must still fail when php-fpm
# is down, and a passed command under an init must still be healthy.
start_web --init
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "the web stack under --init is not healthy"
docker exec "$WEB" supervisorctl stop php-fpm >/dev/null
if docker exec "$WEB" /usr/local/bin/healthcheck.sh >/dev/null 2>&1; then
    fail "under --init the healthcheck passed with php-fpm stopped"
fi
docker rm -f "$WEB" >/dev/null
docker run -d --name "$WEB" --init "$IMAGE" sleep 600 >/dev/null
docker exec "$WEB" /usr/local/bin/healthcheck.sh || fail "a passed command under --init was reported unhealthy"
docker rm -f "$WEB" >/dev/null

echo '--- the entrypoint refuses to run with no command'
# What a child image gets when it sets ENTRYPOINT and forgets CMD (Docker resets it).
code=0
output="$(run_bounded --entrypoint /entrypoint.sh "$IMAGE" 2>&1)" || code=$?
[ "$code" = "1" ] || fail "the entrypoint with no command did not exit 1 (exit $code): $output"
case "$output" in
    *"no command to run"*) ;;
    *) fail "the no-command failure does not explain itself: $output" ;;
esac

echo '--- the ownership fix gives the tree to www-data and nothing outside it'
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

echo 'OK: image verified'
