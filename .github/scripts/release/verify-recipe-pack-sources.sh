#!/bin/bash

# ------------------------------------------------------------
# Copyright 2025 The Radius Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ------------------------------------------------------------

# =============================================================================
# verify-recipe-pack-sources.sh
# -----------------------------------------------------------------------------
# Fail a recipe pack release when any supported Recipe source the pack references
# cannot be pulled anonymously. Registering a pack only records the source
# strings; Radius pulls them when a resource is deployed. Without this check a
# pack could be released while a referenced tag does not exist, or while its
# GHCR package is still private.
#
# Pushes to `main` publish `edge`. `latest` is promoted by a stable Radius
# publication, and Release Recipe Pack creates it for an in-repo image's first
# release (bootstrap-recipe-pack-latest.sh). Monitoring callers may set
# ALLOW_EDGE_FALLBACK=true to report an unresolved `:latest` with a resolvable
# `:edge` as pending. Release callers remain strict by default, since the
# authored pack still references `:latest`.
#
# Checks literal OCI references and full-commit-pinned GitHub Git modules.
# Git checks inspect the public archive for the referenced module's main.tf;
# they do not execute Terraform or prove that a deployment succeeds.
#
# Only literal `source: '<registry>/<repository>:<tag>'` (or `@<digest>`)
# values in the pack's top-level Bicep templates are checked; interpolated
# values and non-OCI strings are skipped (rtc_recipe_pack_oci_sources).
#
# Inputs (environment variables):
#   RECIPE_PACK         required, e.g. azure-aci
#   REPO_ROOT           repository root (default: git toplevel, else CWD)
#   ALLOW_EDGE_FALLBACK optionally tolerate a missing `:latest` when `:edge`
#                       resolves; intended for monitoring only (default: false)
#   PLANNED_LATEST_SHA  set by bootstrap-recipe-pack-latest.sh before it writes:
#                       the commit whose SHA tag becomes `latest` for the images
#                       in PLANNED_REPOSITORIES. A missing `:latest` for one of
#                       them passes when `<repository>:<sha>` resolves, and is
#                       reported as PLANNED (default: unset)
#   PLANNED_REPOSITORIES newline-separated repositories that will get `latest`
#   CHECK_SOURCE_CMD    optional command run as `$CHECK_SOURCE_CMD <reference>`
#                       instead of the built-in anonymous registry check
#                       (used by tests)
#
# Usage:
#   RECIPE_PACK=azure-aci ./.github/scripts/release/verify-recipe-pack-sources.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/release/lib.sh
source "$SCRIPT_DIR/lib.sh"

RECIPE_PACK="${RECIPE_PACK:-}"
CHECK_SOURCE_CMD="${CHECK_SOURCE_CMD:-}"
ALLOW_EDGE_FALLBACK="${ALLOW_EDGE_FALLBACK:-false}"
PLANNED_LATEST_SHA="${PLANNED_LATEST_SHA:-}"
PLANNED_REPOSITORIES="${PLANNED_REPOSITORIES:-}"

if [[ -z "$RECIPE_PACK" ]]; then
    echo "Error: RECIPE_PACK is required" >&2
    exit 1
fi

if ! rtc_is_recipe_pack "$RECIPE_PACK"; then
    echo "Error: '$RECIPE_PACK' is not a releasable recipe pack" >&2
    exit 1
fi

if [[ -n "$PLANNED_LATEST_SHA" && ! "$PLANNED_LATEST_SHA" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Error: PLANNED_LATEST_SHA must be a full commit SHA, got '$PLANNED_LATEST_SHA'" >&2
    exit 1
fi

PACK_DIR_ABS="$RTC_REPO_ROOT/$(rtc_recipe_pack_dir "$RECIPE_PACK")"

readonly OCI_REFERENCE='^[a-z0-9.-]+\.[a-z]+(:[0-9]+)?/[a-z0-9._/-]+(:[A-Za-z0-9._-]+|@sha256:[a-f0-9]{64})$'
readonly GIT_REFERENCE='^git::https://github\.com/([A-Za-z0-9_-]+)/([A-Za-z0-9_-]+)\.git//([A-Za-z0-9_/-]+)\?ref=([a-f0-9]{40})$'
readonly MANIFEST_ACCEPT='application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json'

# Anonymously resolve <registry>/<repository>:<tag|@digest> through the OCI
# distribution API, following a Bearer token challenge when the registry
# requires one.
check_source() {
    local reference="$1" registry path repository tag url status challenge realm service token
    if [[ "$reference" =~ $GIT_REFERENCE ]]; then
        local owner="${BASH_REMATCH[1]}" repo="${BASH_REMATCH[2]}"
        local module="${BASH_REMATCH[3]}" revision="${BASH_REMATCH[4]}" files
        files="$(curl --fail --silent --show-error --location --retry 2 --max-time 120 \
            "https://codeload.github.com/$owner/$repo/tar.gz/$revision" | tar -tzf -)" || return 1
        grep -Fxq "$repo-$revision/$module/main.tf" <<<"$files"
        return
    fi
    registry="${reference%%/*}"
    path="${reference#*/}"
    if [[ "$path" == *@* ]]; then
        repository="${path%@*}"
        tag="${path#*@}"
    else
        repository="${path%:*}"
        tag="${path##*:}"
    fi
    url="https://${registry}/v2/${repository}/manifests/${tag}"

    status="$(curl -sS -o /dev/null -w '%{http_code}' -I -H "Accept: ${MANIFEST_ACCEPT}" "$url" || echo 000)"
    if [[ "$status" == "401" ]]; then
        challenge="$(curl -sS -I -H "Accept: ${MANIFEST_ACCEPT}" "$url" | tr -d '\r' | grep -i '^www-authenticate: bearer ' || true)"
        realm="$(sed -nE 's/.*realm="([^"]+)".*/\1/p' <<<"$challenge")"
        service="$(sed -nE 's/.*service="([^"]+)".*/\1/p' <<<"$challenge")"
        [[ -n "$realm" ]] || return 1
        token="$(curl -sS -G "$realm" --data-urlencode "service=${service}" \
            --data-urlencode "scope=repository:${repository}:pull" |
            sed -nE 's/.*"(token|access_token)"[[:space:]]*:[[:space:]]*"([^"]+)".*/\2/p')"
        [[ -n "$token" ]] || return 1
        status="$(curl -sS -o /dev/null -w '%{http_code}' -I -H "Accept: ${MANIFEST_ACCEPT}" \
            -H "Authorization: Bearer ${token}" "$url" || echo 000)"
    fi
    [[ "$status" == "200" ]] && return 0
    [[ "$status" == "404" ]] && return 10
    return 1
}

if ! listing="$(rtc_recipe_pack_oci_sources "$RECIPE_PACK" with-git)"; then
    echo "Error: could not read the Recipe sources of the '$RECIPE_PACK' pack" >&2
    exit 1
fi
sources=()
while IFS= read -r source; do
    [[ -n "$source" ]] && sources+=("$source")
done <<<"$listing"

if [[ "${#sources[@]}" -eq 0 ]]; then
    echo "Error: no supported Recipe sources found under '$PACK_DIR_ABS'" >&2
    exit 1
fi

for source in "${sources[@]}"; do
    if [[ ! "$source" =~ $OCI_REFERENCE && ! "$source" =~ $GIT_REFERENCE ]]; then
        echo "Error: unsupported or unpinned Recipe source '$source'." >&2
        exit 1
    fi
done

resolves() {
    if [[ -n "$CHECK_SOURCE_CMD" ]]; then
        $CHECK_SOURCE_CMD "$1"
    else
        check_source "$1"
    fi
}

missing=()
pending=()
planned=0
resolved=0
for source in "${sources[@]}"; do
    if resolves "$source"; then
        echo "ok       $source" >&2
        ((resolved += 1))
    else
        status=$?
        if [[ -n "$PLANNED_LATEST_SHA" && "$status" == "10" && "$source" == *:latest ]] &&
            grep -Fxq -- "${source%:latest}" <<<"$PLANNED_REPOSITORIES" &&
            resolves "${source%:latest}:$PLANNED_LATEST_SHA"; then
            echo "PLANNED  $source (latest will be created from ${PLANNED_LATEST_SHA})" >&2
            ((planned += 1))
        elif [[ "$ALLOW_EDGE_FALLBACK" == "true" && "$status" == "10" &&
            "$source" == *:latest ]] && resolves "${source%:latest}:edge"; then
            echo "PENDING  $source (latest could not be resolved; edge is available; verify publication status)" >&2
            pending+=("$source")
        else
            echo "MISSING  $source" >&2
            missing+=("$source")
        fi
    fi
done

if [[ "${#pending[@]}" -gt 0 && "${GITHUB_ACTIONS:-}" == "true" ]]; then
    for source in "${pending[@]}"; do
        echo "::warning::$source latest could not be resolved; edge is available; verify publication status."
    done
fi

if [[ "${#missing[@]}" -gt 0 ]]; then
    {
        echo "Error: ${#missing[@]} Recipe source(s) in the '$RECIPE_PACK' pack cannot be pulled anonymously."
        echo "Check the MISSING references above, that Git revisions contain the module paths, and that GHCR packages are public."
        echo "Release Recipe Pack creates :latest only for in-repo Recipe images that have never had one; other :latest tags must be published before the pack is released."
    } >&2
    exit 1
fi

echo "Resolved $resolved of ${#sources[@]} Recipe sources in the '$RECIPE_PACK' pack; ${#pending[@]} have latest unavailable but edge resolves." >&2
if [[ "$planned" -gt 0 ]]; then
    echo "$planned more have no latest yet; it will be created from ${PLANNED_LATEST_SHA}." >&2
fi
