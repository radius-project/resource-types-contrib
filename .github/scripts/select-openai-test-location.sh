#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#     http://www.apache.org/licenses/LICENSE-2.0
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

# These are the test app's model and the azure-aks pack's version, SKU and capacity.
model=gpt-5-mini
version=2025-08-07
sku=GlobalStandard
capacity=1
regions="${RTC_OPENAI_TEST_REGIONS:-${AZURE_LOCATION:?}}"
if [[ ! "$regions" =~ ^[a-z0-9]+(,[a-z0-9]+)*$ ]]; then
    echo "Expected a comma-separated list of canonical Azure regions; got '$regions'." >&2
    exit 1
fi

IFS=, read -ra candidates <<<"$regions"
for region in "${candidates[@]}"; do
    args=(--subscription "${AZURE_SUBSCRIPTION_ID:?}" --location "$region" --output json)
    models=$(az cognitiveservices model list "${args[@]}")
    metric=$(jq -er --arg model "$model" --arg version "$version" --arg sku "$sku" '
        [.[] | select(.kind == "OpenAI" and .model.format == "OpenAI" and
            .model.name == $model and .model.version == $version) |
            .model.skus[]? | select(.name == $sku) | .usageName] | unique |
        if length == 0 then ""
        elif length == 1 and (.[0] | type == "string" and length > 0) then .[0]
        else error("invalid model SKU usage name") end' <<<"$models")
    if [[ -z "$metric" ]]; then
        echo "$region: $model $version ($sku) is not listed." >&2
        continue
    fi

    usages=$(az cognitiveservices usage list "${args[@]}")
    available=$(jq -er --arg metric "$metric" '
        [.[] | select(.name.value == $metric)] |
        if length == 1 and (.[0].limit | type == "number" and . >= 0)
            and (.[0].currentValue | type == "number" and . >= 0)
        then [0, (.[0].limit - .[0].currentValue)] | max | floor
        else error("missing or invalid quota counters for " + $metric) end' <<<"$usages")
    if [[ ! "$available" =~ ^[0-9]+$ ]]; then
        echo "$region: invalid available quota for $metric." >&2
        exit 1
    fi
    echo "$region: $metric has $available available quota units; need $capacity." >&2
    if (( available >= capacity )); then
        printf '%s\n' "$region"
        exit 0
    fi
done

echo "No configured region can deploy $model $version ($sku). Verify regional model availability and request or free $capacity quota unit, or configure RTC_OPENAI_TEST_REGIONS." >&2
exit 1
