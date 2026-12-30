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
# Delete leftover ACA test resource groups: rrttest-*-aca groups whose
# creationTime tag is older than RTC_ACA_SWEEP_MAX_AGE_HOURS (default 6) and
# whose rtcAcaRun tag matches the name, as test-azure-aca.yaml creates them. A
# run cleans up its own group; this catches groups that a cancelled run or a
# lost runner left behind, and retries purge for old orphaned vaults.
#
# Required: AZURE_SUBSCRIPTION_ID
# =============================================================================

set -euo pipefail

: "${AZURE_SUBSCRIPTION_ID:?Set AZURE_SUBSCRIPTION_ID}"
max_age_hours="${RTC_ACA_SWEEP_MAX_AGE_HOURS:-6}"
[[ "$max_age_hours" =~ ^[1-9][0-9]*$ ]] || {
    echo "Error: RTC_ACA_SWEEP_MAX_AGE_HOURS must be a positive whole number." >&2
    exit 1
}
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
cutoff=$(($(date +%s) - max_age_hours * 3600))

groups="$(timeout 60s az group list --subscription "$AZURE_SUBSCRIPTION_ID" \
    --query "[?starts_with(name, 'rrttest-') && ends_with(name, '-aca')].{name: name, created: tags.creationTime, owner: tags.rtcAcaRun}" \
    --output json)"
jq -e 'type == "array"' <<<"$groups" >/dev/null || {
    echo "Error: az group list did not return a JSON array." >&2
    exit 1
}
# Join with "|", which tags and group names don't contain; a tab separator
# would collapse an empty field.
rows="$(jq -r '.[] | [.name, (.created // ""), (.owner // "")] | join("|")' <<<"$groups")"

status=0
swept=0
while IFS='|' read -r name created owner; do
    [[ -n "$name" ]] || continue
    # A CI run names its group rrttest-<run id>-<attempt>-aca and tags it
    # rtcAcaRun=<run id>-<attempt>. An empty or malformed tag isn't ownership.
    if [[ ! "$owner" =~ ^[0-9]+-[0-9]+$ || "$name" != "rrttest-$owner-aca" ]]; then
        echo "Warning: keeping $name; its rtcAcaRun tag does not match its name." >&2
        continue
    fi
    if [[ ! "$created" =~ ^[0-9]+$ ]]; then
        echo "Warning: keeping $name; it has no valid creationTime tag." >&2
        continue
    fi
    ((created < cutoff)) || continue
    echo "==> Deleting leftover ACA test group $name (creationTime $created)"
    if AZURE_RESOURCE_GROUP="$name" RTC_ACA_RUN_OWNER="$owner" \
        bash "$SCRIPT_DIR/cleanup-aca-test-group.sh"; then
        swept=$((swept + 1))
    else
        status=1
    fi
done <<<"$rows"

echo "Deleted $swept leftover ACA test group(s)."

# Deleted vaults retain the original group ID and owner tag even if group
# cleanup finished but purge did not. Never delete a group from this pass.
orphaned_runs="$(timeout 60s az keyvault list-deleted --subscription "$AZURE_SUBSCRIPTION_ID" --output json |
    jq -r --arg subscription "${AZURE_SUBSCRIPTION_ID,,}" --argjson cutoff "$cutoff" '
        if type != "array" then error("Expected an array of deleted vaults") else
            [.[] | .properties
                | (.tags.rtcAcaRun // "") as $owner
                | select($owner | test("^[0-9]+-[0-9]+$"))
                | select((.vaultId // "" | ascii_downcase) | startswith(
                    "/subscriptions/\($subscription)/resourcegroups/rrttest-\($owner)-aca/providers/microsoft.keyvault/vaults/"))
                | select((.deletionDate // "" | sub("\\.[0-9]+(Z|\\+00:00)$|\\+00:00$"; "Z")
                    | fromdateiso8601?) < $cutoff)
                | $owner] | unique[]
        end')"
while IFS= read -r owner; do
    [[ -n "$owner" ]] || continue
    if ! AZURE_RESOURCE_GROUP="rrttest-$owner-aca" RTC_ACA_RUN_OWNER="$owner" \
        bash "$SCRIPT_DIR/cleanup-aca-test-group.sh" --orphaned; then
        status=1
    fi
done <<<"$orphaned_runs"

exit "$status"
