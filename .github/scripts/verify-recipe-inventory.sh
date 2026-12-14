#!/bin/bash
# shellcheck disable=SC2016 # jq variables are not shell expansions.

# Read-only. Print "<sha256>  <repository>" for every recipe that
# publish-bicep-recipes.yaml built and signed from a main commit.
# Usage: verify-recipe-inventory.sh <full commit SHA>
set -euo pipefail

fail() { echo "Error: $*" >&2; exit 1; }
contrib='radius-project/resource-types-contrib'
source="${1:-}"
[[ "$source" =~ ^[0-9a-f]{40}$ ]] || fail "A full source commit SHA is required."

locator="$(mktemp)"
trap 'rm -f "$locator"' EXIT
printf '%s\n' "$source" >"$locator"
checksum="$(sha256sum <"$locator")"
# One verified statement covers the locator and the build's entire recipe set.
subjects="$(gh attestation verify "$locator" --repo "$contrib" \
    --signer-workflow "$contrib/.github/workflows/publish-bicep-recipes.yaml" \
    --source-ref refs/heads/main --source-digest "$source" --signer-digest "$source" \
    --deny-self-hosted-runners --format json | jq -er --arg checksum "${checksum%% *}" '
    [.[].verificationResult.statement.subject |
        if [.[] | select(.name == "recipe-source.txt")] != [{name: "recipe-source.txt", digest: {sha256: $checksum}}]
        then error("Invalid recipe source locator") end |
        map(select(.name != "recipe-source.txt")) | sort_by(.name) |
        if length == 0 or length != (unique_by(.name) | length) or
            (all(.[]; (.name | test("^ghcr\\.io/radius-project/[a-z0-9-]+-recipes/[a-z0-9]+(-[a-z0-9]+)*\\z")) and
                (.digest.sha256 | test("^[0-9a-f]{64}\\z"))) | not)
        then error("Invalid signed recipe inventory") end |
        map("\(.digest.sha256)  \(.name)")
    ] | unique | if length == 1 then .[0][] else error("Missing or conflicting signed recipe inventories") end
')" || fail "Could not verify the signed recipe inventory for $source. Check the original main publication."
[[ -n "$subjects" ]] || fail "The verified inventory contains no recipes."
printf '%s\n' "$subjects"
