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
# Every image is checked before the first write (recipe-oci.sh
# bootstrap-latest): a failed tag listing or a missing SOURCE_SHA tag fails the
# run with nothing tagged.
#
# Inputs (environment variables):
#   RECIPE_PACK          required, e.g. aws-eks
#   SOURCE_SHA           required, full commit SHA being released
#   DRY_RUN              report what would be tagged without writing (default: false)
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
DRY_RUN="${DRY_RUN:-false}"

if [[ -z "$RECIPE_PACK" || -z "$SOURCE_SHA" ]]; then
    echo "Error: RECIPE_PACK and SOURCE_SHA are required" >&2
    exit 1
fi

if ! rtc_is_recipe_pack "$RECIPE_PACK"; then
    echo "Error: '$RECIPE_PACK' is not a releasable recipe pack" >&2
    exit 1
fi

repositories=()
while IFS= read -r source; do
    if [[ "$source" == *:latest ]] && rtc_is_repo_recipe_image "${source%:latest}"; then
        repositories+=("${source%:latest}")
    fi
done < <(rtc_recipe_pack_oci_sources "$RECIPE_PACK")

if [[ "${#repositories[@]}" -eq 0 ]]; then
    echo "The '$RECIPE_PACK' pack references no in-repo Recipe images as :latest." >&2
    exit 0
fi

args=()
if [[ "$DRY_RUN" == "true" ]]; then
    args+=(--dry-run)
fi

status=0
result="$(bash "$SCRIPT_DIR/../recipe-oci.sh" bootstrap-latest "${args[@]}" "$SOURCE_SHA" "${repositories[@]}")" ||
    status=$?
if [[ -n "$result" ]]; then
    printf '%s\n' "$result" >&2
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
