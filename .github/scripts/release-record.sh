#!/usr/bin/env bash
#
# Records what an image in a registry actually is: the index digest consumers pin,
# each architecture's manifest digest, the commit and build time it was built from,
# the official PHP image it was built on, whether build attestations travel with it,
# and the PHP, PECL extension and package versions OBSERVED by running each
# architecture — not what the Dockerfile asked for.
#
#     .github/scripts/release-record.sh <registry-ref> <out-dir>
#
# Writes <out-dir>/release-record.json and one <out-dir>/packages-<os>-<arch>.txt
# (the full dpkg list) per architecture, and prints a Markdown summary on stdout,
# which CI appends to the job summary. Read-only against the registry; runnable
# locally against any published ref, e.g. `jaylordibe/laravel-php:8.5`. Running a
# foreign architecture needs QEMU (Docker Desktop has it; CI sets it up).
set -euo pipefail

REF="${1:?usage: $0 <registry-ref> <out-dir>}"
OUT="${2:?usage: $0 <registry-ref> <out-dir>}"
mkdir -p "$OUT"

# The repository name without tag or digest, so each manifest can be addressed by
# digest. A registry port (localhost:5000/x) is not a tag: only a colon after the
# last slash is.
name="${REF%@*}"
case "${name##*/}" in *:*) name="${name%:*}" ;; esac

index="$(docker buildx imagetools inspect --raw "$REF")"
index_digest="$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "$REF")"
attestations="$(jq '[.manifests[] | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest")] | length' <<<"$index")"

platforms='[]'
summary_rows=''
while read -r platform digest; do
    pinned="${name}@${digest}"
    file="packages-${platform//\//-}.txt"

    # One container per architecture, asked everything at once. PHP and its PECL
    # extensions are built from source, not dpkg packages, so they are asked of PHP.
    facts="$(docker run --rm --quiet --platform "$platform" --entrypoint bash "$pinned" -c '
        set -euo pipefail
        echo "cli=$(php -r "echo PHP_VERSION;")"
        echo "fpm=$(php-fpm -v | awk "NR == 1 { print \$2 }")"
        php -r "foreach ([\"redis\", \"igbinary\", \"imagick\"] as \$e) { echo \"ext \$e=\", phpversion(\$e), PHP_EOL; }
                echo \"ext ImageMagick=\", Imagick::getVersion()[\"versionString\"], PHP_EOL;"
        dpkg-query -W -f "pkg \${Package}=\${Version}\n"
    ')"
    sed -n 's/^pkg //p' <<<"$facts" | sort > "${OUT}/${file}"
    cli="$(sed -n 's/^cli=//p' <<<"$facts")"
    fpm="$(sed -n 's/^fpm=//p' <<<"$facts")"
    labels="$(docker image inspect --format '{{json .Config.Labels}}' "$pinned")"
    # The packages a security review asks about first.
    key_packages="$(grep -E '^(nginx|supervisor|openssl|libssl3t64|libmagickcore-[^=]*)=' "${OUT}/${file}" \
        | jq -R 'split("=") | {(.[0]): .[1]}' | jq -s 'add // {}')"
    extensions="$(sed -n 's/^ext //p' <<<"$facts" | jq -R 'split("=") | {(.[0]): .[1]}' | jq -s 'add // {}')"

    platforms="$(jq --arg platform "$platform" --arg digest "$digest" --arg cli "$cli" --arg fpm "$fpm" \
        --arg file "$file" --argjson labels "$labels" --argjson packages "$key_packages" \
        --argjson extensions "$extensions" \
        '. + [{platform: $platform, manifest_digest: $digest, php_cli: $cli, php_fpm: $fpm,
               revision: $labels["org.opencontainers.image.revision"],
               created: $labels["org.opencontainers.image.created"],
               base_image: $labels["org.opencontainers.image.base.name"],
               extensions: $extensions, key_packages: $packages, package_list: $file}]' <<<"$platforms")"
    summary_rows="${summary_rows}| ${platform} | \`${digest}\` | ${cli} | ${fpm} | $(jq -r '[to_entries[] | "\(.key) \(.value)"] | join("<br>")' <<<"$extensions")<br>$(jq -r '[to_entries[] | select(.key | test("nginx|openssl$")) | "\(.key) \(.value)"] | join("<br>")' <<<"$key_packages") |
"
done < <(jq -r '.manifests[] | select(.platform.os != "unknown") | "\(.platform.os)/\(.platform.architecture) \(.digest)"' <<<"$index")

[ "$(jq length <<<"$platforms")" -gt 0 ] || { echo "no platform manifests in $REF" >&2; exit 1; }

jq -n --arg ref "$REF" --arg digest "$index_digest" --argjson attestations "$attestations" \
    --argjson platforms "$platforms" \
    '{image: $ref, index_digest: $digest, attestation_manifests: $attestations, platforms: $platforms}' \
    > "${OUT}/release-record.json"

cat <<EOF
### Release record

| | |
|---|---|
| Image | \`${REF}\` |
| Index digest | \`${index_digest}\` |
| Source revision | \`$(jq -r '.platforms[0].revision // "unknown"' "${OUT}/release-record.json")\` |
| Built | $(jq -r '.platforms[0].created // "unknown"' "${OUT}/release-record.json") |
| Base image | \`$(jq -r '.platforms[0].base_image // "unknown"' "${OUT}/release-record.json")\` |
| Attestation manifests | ${attestations} |

| Platform | Manifest digest | PHP CLI | PHP-FPM | Extensions and key packages |
|---|---|---|---|---|
${summary_rows}
EOF
