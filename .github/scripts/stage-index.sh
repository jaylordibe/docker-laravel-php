#!/usr/bin/env bash
#
# Joins one PHP line's two verified per-architecture images into the multi-arch
# index that is promoted, and proves the index holds exactly what was verified.
# Run by build.yml's `stage` job.
#
#   env: LINE, PUBLISH, STAGING_IMAGE, AMD64, ARM64 (the `build` legs' refs),
#        GITHUB_OUTPUT
#
# A publishing run creates `${STAGING_IMAGE}:ci-staging-${LINE}` from the two
# digests, then checks the index it now points to:
#   - exactly two platforms, linux/amd64 and linux/arm64;
#   - exactly the manifests of the two images the `build` legs scanned and verified
#     (platform and attestation manifests alike), nothing added or missing;
#   - an attestation (provenance, SBOM) for each platform.
# and writes `ref_<line>` and `ref` as ${STAGING_IMAGE}@<index digest>. A run that
# does not publish pushed nothing: it writes the line's key with the local name, so
# a line missing its key still fails the pull request.
set -euo pipefail

: "${LINE:?}" "${PUBLISH:?}" "${STAGING_IMAGE:?}" "${AMD64:?}" "${ARM64:?}" "${GITHUB_OUTPUT:?}"
key="ref_${LINE//./_}"

if [ "$PUBLISH" != "true" ]; then
    echo "${key}=${STAGING_IMAGE}:ci-staging-${LINE}" >> "$GITHUB_OUTPUT"
    exit 0
fi

# Every manifest <ref> holds: the platform manifest and its attestation manifest for
# an index (what a build with provenance or an SBOM pushes), or the image manifest
# itself.
manifests() {
    local ref="$1" raw
    raw="$(docker buildx imagetools inspect --raw "$ref")"
    if jq -e 'has("manifests")' <<<"$raw" >/dev/null; then
        jq -r '.manifests[].digest' <<<"$raw"
    else
        echo "${ref#*@}"
    fi
}

# Only digests in this repository's own staging package: a ref anywhere else is not
# something a `build` leg of this run pushed. The prefix is compared literally (a
# `.` in the name must not match any character).
for ref in "$AMD64" "$ARM64"; do
    [[ "$ref" == "${STAGING_IMAGE}@sha256:"* && "${ref#"${STAGING_IMAGE}"@sha256:}" =~ ^[0-9a-f]{64}$ ]] \
        || { echo "::error::not a verified staged digest for PHP ${LINE}: '${ref}'" >&2; exit 1; }
done

tag="${STAGING_IMAGE}:ci-staging-${LINE}"
docker buildx imagetools create --tag "$tag" "$AMD64" "$ARM64"
# Read back through the tag, then every check below is on the content-addressed
# digest: whatever the tag pointed at in between, what passes is what is promoted.
index_digest="$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "$tag")"
[[ "$index_digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "::error::cannot read the digest of ${tag} (got '${index_digest}')" >&2; exit 1; }
index="${STAGING_IMAGE}@${index_digest}"
raw="$(docker buildx imagetools inspect --raw "$index")"

# Exactly the two platforms consumers pull.
platforms="$(jq -c '[.manifests[] | select(.platform.os != "unknown") | "\(.platform.os)/\(.platform.architecture)"] | sort' <<<"$raw")"
[ "$platforms" = '["linux/amd64","linux/arm64"]' ] \
    || { echo "::error::${index} holds ${platforms}, not exactly linux/amd64 and linux/arm64" >&2; exit 1; }

# Exactly the manifests of the two verified images: no image, attestation or SBOM
# manifest that a `build` leg did not produce, and none of theirs missing.
want="$({ manifests "$AMD64"; manifests "$ARM64"; } | sort -u)"
got="$(jq -r '.manifests[].digest' <<<"$raw" | sort -u)"
[ "$got" = "$want" ] || {
    echo "::error::${index} does not hold exactly the verified manifests" >&2
    diff <(echo "$want") <(echo "$got") >&2 || true
    exit 1
}

# Provenance and the SBOM travel with every platform: one attestation manifest per
# platform manifest, so a consumer can verify either architecture.
missing="$(jq -r '
    [.manifests[] | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest")
        | .annotations["vnd.docker.reference.digest"]] as $attested
    | .manifests[] | select(.platform.os != "unknown") | select(.digest as $d | $attested | index($d) | not)
    | "\(.platform.os)/\(.platform.architecture)"' <<<"$raw")"
[ -z "$missing" ] || { echo "::error::${index} has no attestation for: ${missing//$'\n'/, }" >&2; exit 1; }

jq -r '.manifests[] | select(.platform.os != "unknown") | "'"${LINE}"' \(.platform.architecture): \(.digest)"' <<<"$raw"
echo "${LINE}: ${index}"
{ echo "${key}=${index}"; echo "ref=${index}"; } >> "$GITHUB_OUTPUT"
