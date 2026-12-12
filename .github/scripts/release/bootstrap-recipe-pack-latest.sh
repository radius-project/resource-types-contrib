#!/bin/bash

# ------------------------------------------------------------
# Copyright 2026 The Radius Authors.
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
# bootstrap-recipe-pack-latest.sh
# -----------------------------------------------------------------------------
# Create `latest` for in-repo Recipe images a recipe pack references as
# `:latest` but that have never had a `latest` tag.
#
# `latest` normally moves only when a stable Radius release promotes it, but
# packs are released before that, so a new image has no `latest` at its first
# pack release. For each such image this points `latest` at the image's
# SOURCE_SHA tag, which publish-bicep-recipes.yaml publishes for every main
# commit. Images that already have `latest` are left alone, and the next
# stable Radius publication moves `latest` as usual.
#
# Nothing is written until every check passes: each tag listing succeeds, each
# SOURCE_SHA tag matches the digest Publish Bicep Recipes signed for that
# commit (verify-recipe-inventory.sh), and every Recipe source in the pack
# resolves anonymously, using the SOURCE_SHA tag for the images about to get
# `latest` (verify-recipe-pack-sources.sh).
#
# Inputs (environment variables):
#   RECIPE_PACK          required, e.g. aws-eks
#   SOURCE_SHA           required, full commit SHA being released
#   DRY_RUN              true to run every check and report what would be
#                        tagged without writing; true or false (default: false)
#   GH_TOKEN             token for `gh attestation verify`
#   REPO_ROOT            repository root (default: git toplevel, else CWD)
#   GITHUB_STEP_SUMMARY  optional; when set, the result is appended there
#
# Usage:
#   RECIPE_PACK=aws-eks SOURCE_SHA=<sha> DRY_RUN=true ./.github/scripts/release/bootstrap-recipe-pack-latest.sh
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/release/lib.sh
source "$SCRIPT_DIR/lib.sh"

RECIPE_PACK="${RECIPE_PACK:-}"
SOURCE_SHA="${SOURCE_SHA:-}"
DRY_RUN="${DRY_RUN-false}"

if [[ -z "$RECIPE_PACK" || ! "$SOURCE_SHA" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Error: RECIPE_PACK and a full commit SHA in SOURCE_SHA are required" >&2
    exit 1
fi

case "$DRY_RUN" in
    true | false) ;;
    *)
        echo "Error: DRY_RUN must be true or false, got '$DRY_RUN'" >&2
        exit 1
        ;;
esac

if ! rtc_is_recipe_pack "$RECIPE_PACK"; then
    echo "Error: '$RECIPE_PACK' is not a releasable recipe pack" >&2
    exit 1
fi

OCI="$SCRIPT_DIR/../recipe-oci.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/rtc-bootstrap-latest-XXXXXX")"
trap 'rm -rf "$work"' EXIT

if ! sources="$(rtc_recipe_pack_oci_sources "$RECIPE_PACK")"; then
    echo "Error: could not read the Recipe sources of the '$RECIPE_PACK' pack. No latest tags were created." >&2
    exit 1
fi

repositories=()
while IFS= read -r source; do
    if [[ "$source" == *:latest ]] && rtc_is_repo_recipe_image "${source%:latest}"; then
        repositories+=("${source%:latest}")
    fi
done <<<"$sources"

missing=""
if [[ "${#repositories[@]}" -gt 0 ]]; then
    missing="$(bash "$OCI" missing-latest "${repositories[@]}")"
fi

status=0
result=""
if [[ -n "$missing" ]]; then
    mapfile -t planned <<<"$missing"
    bash "$SCRIPT_DIR/../verify-recipe-inventory.sh" "$SOURCE_SHA" >"$work/subjects"
    PLANNED_LATEST_SHA="$SOURCE_SHA" PLANNED_REPOSITORIES="$missing" bash "$SCRIPT_DIR/verify-recipe-pack-sources.sh"
    args=()
    if [[ "$DRY_RUN" == "true" ]]; then
        args+=(--dry-run)
    fi
    result="$(bash "$OCI" bootstrap-latest "${args[@]}" "$SOURCE_SHA" "$work/subjects" "${planned[@]}")" ||
        status=$?
    if [[ -n "$result" ]]; then
        printf '%s\n' "$result" >&2
    fi
else
    echo "Every in-repo :latest image in the '$RECIPE_PACK' pack already has latest." >&2
    bash "$SCRIPT_DIR/verify-recipe-pack-sources.sh"
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    # shellcheck disable=SC2016 # Backticks are Markdown code spans.
    changes="$(sed -nE 's/^(created|would create) +([^ ]+) .*/* \1 `\2`/p' <<<"$result")"
    {
        echo "## \`latest\` for first-release Recipe images"
        echo ""
        if [[ -n "$changes" ]]; then
            echo "From \`${SOURCE_SHA}\`:"
            echo ""
            echo "$changes"
            echo ""
        fi
        if [[ "$status" -ne 0 ]]; then
            echo "Failed; see the step log. Rerun this workflow run rather than dispatching a new one, so every image's \`latest\` comes from the same commit."
        elif [[ -z "$changes" ]]; then
            echo "Every in-repo \`:latest\` image already has \`latest\`; nothing to create."
        fi
    } >>"$GITHUB_STEP_SUMMARY"
fi

exit "$status"
