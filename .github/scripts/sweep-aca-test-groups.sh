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
# creationTime tag is older than RTC_ACA_SWEEP_MAX_AGE_HOURS (default 6). A run
# cleans up its own group; this catches groups that a cancelled run or a lost
# runner left behind. Groups without a valid creationTime tag are reported and
# kept, because their age is unknown.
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
    --query "[?starts_with(name, 'rrttest-') && ends_with(name, '-aca')].{name: name, created: tags.creationTime}" \
    --output json)"

status=0
swept=0
while IFS=$'\t' read -r name created; do
    [[ -n "$name" ]] || continue
    if [[ ! "$created" =~ ^[0-9]+$ ]]; then
        echo "Warning: keeping $name; it has no valid creationTime tag." >&2
        continue
    fi
    ((created < cutoff)) || continue
    echo "==> Deleting leftover ACA test group $name (creationTime $created)"
    if AZURE_RESOURCE_GROUP="$name" bash "$SCRIPT_DIR/cleanup-azure-resources.sh"; then
        swept=$((swept + 1))
    else
        status=1
    fi
done < <(jq -r '.[] | [.name, (.created // "")] | @tsv' <<<"$groups")

echo "Deleted $swept leftover ACA test group(s)."
exit "$status"
