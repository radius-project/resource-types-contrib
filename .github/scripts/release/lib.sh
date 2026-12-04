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
# lib.sh
# -----------------------------------------------------------------------------
# Shared helpers for the release tooling. Source this from the other scripts in
# this directory:
#
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$SCRIPT_DIR/lib.sh"
#
# Two kinds of units are released independently, each on its own tag series:
#
#   * namespace    `Radius.<Category>` (e.g. Radius.Data), mapping 1:1 to a
#                  top-level category directory (e.g. Data/).
#                  tag: Radius.<Category>/v<major>.<minor>.<patch>[-<prerelease>]
#   * recipe pack  a directory under recipe-packs/ (e.g. recipe-packs/kubernetes).
#                  tag: recipe-pack/<pack>/v<major>.<minor>.<patch>[-<prerelease>]
#
# In both cases git tags are the single source of truth for the current version
# -- there is no version file to keep in sync -- and a tag is always
# `<prefix>/v<version>`, where the prefix identifies the released unit.
# =============================================================================

# Guard against double-sourcing.
if [[ -n "${RTC_RELEASE_LIB_SOURCED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
RTC_RELEASE_LIB_SOURCED=1

# Namespace and recipe pack enumeration, plus the folder<->unit mapping, are
# shared with the Radius sync tooling so there is a single source of truth.
RTC_RELEASE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib-namespaces.sh
source "$RTC_RELEASE_LIB_DIR/../lib-namespaces.sh"

# Resolve the unit to release from the NAMESPACE / RECIPE_PACK environment
# variables (exactly one must be set) and validate it. Every release script
# takes the same pair, so this is where that contract lives. On success sets:
#   RTC_UNIT_KIND        namespace | recipe-pack
#   RTC_UNIT             the unit name (e.g. Radius.Data, kubernetes)
#   RTC_UNIT_LABEL       label for human-readable summaries
#   RTC_UNIT_TAG_PREFIX  tag prefix; tags are `<prefix>/v<version>`
# shellcheck disable=SC2034 # RTC_UNIT_* are read by the calling scripts
rtc_resolve_unit() {
    local namespace="${NAMESPACE:-}" recipe_pack="${RECIPE_PACK:-}"

    if [[ -n "$namespace" && -n "$recipe_pack" ]]; then
        echo "Error: set either NAMESPACE or RECIPE_PACK, not both" >&2
        return 1
    fi

    if [[ -n "$recipe_pack" ]]; then
        if ! rtc_is_recipe_pack "$recipe_pack"; then
            echo "Error: '$recipe_pack' is not a releasable recipe pack. Known recipe packs:" >&2
            rtc_list_recipe_packs | sed 's/^/  - /' >&2
            return 1
        fi
        RTC_UNIT_KIND="recipe-pack"
        RTC_UNIT="$recipe_pack"
        RTC_UNIT_LABEL="Recipe pack:"
        RTC_UNIT_TAG_PREFIX="$(rtc_recipe_pack_tag_prefix "$recipe_pack")"
        return 0
    fi

    if [[ -n "$namespace" ]]; then
        if ! rtc_is_namespace "$namespace"; then
            echo "Error: '$namespace' is not a releasable namespace. Known namespaces:" >&2
            rtc_list_namespaces | sed 's/^/  - /' >&2
            return 1
        fi
        RTC_UNIT_KIND="namespace"
        RTC_UNIT="$namespace"
        RTC_UNIT_LABEL="Namespace:"
        RTC_UNIT_TAG_PREFIX="$namespace"
        return 0
    fi

    echo "Error: NAMESPACE or RECIPE_PACK is required (e.g. NAMESPACE=Radius.Data or RECIPE_PACK=kubernetes)" >&2
    return 1
}

# Print the highest existing STABLE version (X.Y.Z, no prerelease suffix) for a
# tag series, derived from git tags. `prefix` identifies the released unit (e.g.
# `Radius.Data` or `recipe-pack/kubernetes`) and tags are `<prefix>/v<version>`.
# Empty when the unit has no release yet.
rtc_latest_version() {
    local prefix="$1" tag version
    git -C "$RTC_REPO_ROOT" tag --list "${prefix}/v*" 2>/dev/null |
        while IFS= read -r tag; do
            version="${tag#"${prefix}/v"}"
            if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                echo "$version"
            fi
        done |
        sort -V | tail -n1
}

# Print the tag of the latest stable release for a series, or nothing when the
# unit has never been released. This is the baseline both the change detection
# and the release notes compare against, so they always tell the same story.
rtc_latest_tag() {
    local prefix="$1" version
    version="$(rtc_latest_version "$prefix")"
    [[ -n "$version" ]] || return 0
    echo "${prefix}/v${version}"
}

# Bump a base X.Y.Z version by patch|minor|major. Any prerelease suffix on the
# base is dropped before bumping.
rtc_semver_bump() {
    local base="${1%%-*}" bump="$2" major minor patch
    IFS='.' read -r major minor patch <<<"$base"
    major="${major:-0}"
    minor="${minor:-0}"
    patch="${patch:-0}"
    case "$bump" in
        major)
            major=$((major + 1))
            minor=0
            patch=0
            ;;
        minor)
            minor=$((minor + 1))
            patch=0
            ;;
        patch)
            patch=$((patch + 1))
            ;;
        *)
            echo "Error: invalid bump '$bump' (expected patch|minor|major)" >&2
            return 1
            ;;
    esac
    echo "${major}.${minor}.${patch}"
}

# True when label is a valid SemVer prerelease value. Identifiers are separated
# by dots, contain only ASCII alphanumerics and hyphens, and numeric identifiers
# must not contain leading zeroes.
rtc_is_valid_prerelease() {
    local label="$1" identifier
    local -a identifiers=()
    [[ -n "$label" ]] || return 1
    [[ "$label" =~ ^[0-9A-Za-z.-]+$ ]] || return 1
    [[ "$label" != .* && "$label" != *. && "$label" != *..* ]] || return 1

    IFS='.' read -r -a identifiers <<<"$label"
    for identifier in "${identifiers[@]}"; do
        [[ "$identifier" =~ ^[0-9A-Za-z-]+$ ]] || return 1
        if [[ "$identifier" =~ ^[0-9]+$ && "$identifier" =~ ^0[0-9]+$ ]]; then
            return 1
        fi
    done
    return 0
}

# Write a `key=value` step output when running under GitHub Actions; a no-op
# locally so the same scripts work in both places.
rtc_emit() {
    local key="$1" value="$2"
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf '%s=%s\n' "$key" "$value" >>"$GITHUB_OUTPUT"
    fi
}

# Lightweight tags inherit GitHub's verification badge from their commit.
# Keep the exact source SHA: annotated tags would break namespace OCI pins.
rtc_verify_release_target() {
    local repository="$1" sha="$2" tag="$3" commit refs
    if [[ ! "$sha" =~ ^[0-9a-f]{40}$ ]]; then
        echo "Error: release target must be a full lowercase commit SHA, not '$sha'." >&2
        return 1
    fi

    if ! commit="$(gh api "repos/${repository}/commits/${sha}")"; then
        echo "Error: cannot read release commit ${repository}@${sha}. Check GitHub API access and retry before creating ${tag}." >&2
        return 1
    fi
    if ! jq -se --arg sha "$sha" '
        length == 1 and (.[0] | .sha == $sha and
            .commit.verification.verified == true and .commit.verification.reason == "valid")
    ' <<<"$commit" >/dev/null; then
        echo "Error: release target ${sha} must match the GitHub response exactly and have verified=true, reason=valid. Resolve commit verification before retrying; never replace a frozen source SHA." >&2
        return 1
    fi

    # --target is ignored by gh release create when the tag already exists.
    # matching-refs returns [] for an absent tag; a failed API call is not absence.
    if ! refs="$(gh api "repos/${repository}/git/matching-refs/tags/${tag}")"; then
        echo "Error: cannot check existing tag ${tag}. Check GitHub API access and retry before creating the release." >&2
        return 1
    fi
    if ! jq -se --arg ref "refs/tags/${tag}" --arg sha "$sha" '
        length == 1 and (.[0] | type == "array" and all(.[];
            (.ref | type == "string") and
            (.ref != $ref or (.object.type == "commit" and .object.sha == $sha))))
    ' <<<"$refs" >/dev/null; then
        echo "Error: cannot confirm ${tag} is absent or points directly to ${sha}. Refusing a conflicting or annotated tag; inspect the GitHub response and do not move existing tags." >&2
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Release bundles
#
# A bundle is a deterministic tarball of repository files laid out under their
# repo-relative paths (so it extracts back into the same tree) plus a
# checksums.txt. Shared by the namespace and recipe pack bundle builders:
#
#   rtc_bundle_begin
#   rtc_bundle_add_file "<absolute path under the repo root>"
#   rtc_bundle_create "$OUT_DIR" "<asset name>.tar.gz"
#
# rtc_bundle_create sets RTC_BUNDLE_ASSET and RTC_BUNDLE_CHECKSUMS.
# rtc_bundle_begin fixes the umask for the rest of the run so staged file modes
# -- and therefore the checksum -- do not depend on the caller's environment.
# -----------------------------------------------------------------------------
RTC_BUNDLE_STAGING=""
RTC_BUNDLE_ASSET=""
RTC_BUNDLE_CHECKSUMS=""

rtc_bundle_begin() {
    # `mkdir` and `cp` mask the mode they create files with, so an unusual
    # caller umask (e.g. 077) would otherwise change the modes recorded in the
    # archive and produce a different checksum for identical content.
    umask 022
    RTC_BUNDLE_STAGING="$(mktemp -d)"
    trap 'rm -rf "$RTC_BUNDLE_STAGING"' EXIT
}

rtc_bundle_add_file() {
    local src="$1" rel
    rel="${src#"$RTC_REPO_ROOT"/}"
    mkdir -p "$RTC_BUNDLE_STAGING/$(dirname "$rel")"
    cp "$src" "$RTC_BUNDLE_STAGING/$rel"
}

rtc_bundle_create() {
    local out_dir="$1" asset_name="$2" out_dir_abs
    mkdir -p "$out_dir"
    out_dir_abs="$(cd "$out_dir" && pwd)"
    RTC_BUNDLE_ASSET="$out_dir_abs/$asset_name"

    # Deterministic archive: fixed order/mtime/ownership so the checksum is
    # stable across rebuilds of the same content.
    tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner \
        -czf "$RTC_BUNDLE_ASSET" -C "$RTC_BUNDLE_STAGING" .

    # shellcheck disable=SC2034 # read by the sourcing bundle script
    RTC_BUNDLE_CHECKSUMS="$out_dir_abs/checksums.txt"
    (cd "$out_dir_abs" && sha256sum "$asset_name" >"checksums.txt")
}
