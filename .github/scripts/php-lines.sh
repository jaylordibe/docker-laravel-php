#!/usr/bin/env bash
#
# The PHP lines this checkout's image is built for, read from the Dockerfile's
# stages — the one place they are written:
#
#     FROM php:8.5-fpm-trixie@sha256:<digest> AS php-8.5
#
# Each line is also its image tag. CI (build.yml) takes its matrix and each line's
# base image from here, and so does the local build (build.sh).
#
#     .github/scripts/php-lines.sh                  the lines, one per row
#     .github/scripts/php-lines.sh --json           the lines as a JSON array
#     .github/scripts/php-lines.sh --base <line>    that line's pinned base image
#     .github/scripts/php-lines.sh --default        the Dockerfile's default line
#
# Fails, naming the problem, unless every stage is pinned by digest and its tag's
# major.minor IS its stage name. The stage name is what every tag, floor and check
# is keyed to; a Dependabot update that moved a stage's tag to another line (8.3 to
# 8.4) would otherwise rename what that line publishes.
set -euo pipefail

dockerfile="${DOCKERFILE:-Dockerfile}"
fail() { echo "php-lines: $*" >&2; exit 1; }

lines=""
bases=""
while IFS= read -r from; do
    re='^FROM php:([0-9]+\.[0-9]+)-fpm-trixie@sha256:[0-9a-f]{64} AS php-([0-9]+\.[0-9]+)$'
    [[ "$from" =~ $re ]] || fail "not a pinned PHP line stage: ${from}"
    [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ] \
        || fail "stage php-${BASH_REMATCH[2]} is built from PHP ${BASH_REMATCH[1]}: ${from}"
    line="${BASH_REMATCH[2]}"
    case " $lines " in *" $line "*) fail "line ${line} has two stages" ;; esac
    grep -qE "^ *${line//./\\.}\) PHP_MIN_VERSION=[0-9.]+ ;;" "$dockerfile" \
        || fail "line ${line} has no security floor in ${dockerfile}"
    lines="${lines:+$lines }${line}"
    bases="${bases}${line} ${from#FROM }"$'\n'
done < <(grep -E '^FROM php:' "$dockerfile")

[ -n "$lines" ] || fail "no PHP line stages in ${dockerfile}"
[ "$(grep -cE '^FROM ' "$dockerfile")" -eq "$(( $(wc -w <<<"$lines") + 1 ))" ] \
    || fail "${dockerfile} has FROM lines besides the PHP line stages and \`FROM php-\${PHP_LINE}\`"
default="$(sed -nE 's/^ARG PHP_LINE=([0-9]+\.[0-9]+)$/\1/p' "$dockerfile")"
case " $lines " in *" $default "*) ;; *) fail "the default PHP_LINE '${default}' is not one of: ${lines}" ;; esac

case "${1:-}" in
    "") tr ' ' '\n' <<<"$lines" ;;
    --json) printf '["%s"]\n' "${lines// /\",\"}" ;;
    --default) echo "$default" ;;
    --base)
        base="$(awk -v l="${2:?--base needs a line}" '$1 == l { print $2 }' <<<"$bases")"
        [ -n "$base" ] || fail "no PHP line ${2}"
        echo "${base% AS *}"
        ;;
    *) fail "unknown option: $1" ;;
esac
