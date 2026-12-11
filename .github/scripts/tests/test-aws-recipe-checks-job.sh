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

# Checks the "AWS Recipe checks" job in validate-resource-types.yaml: it needs
# every Recipe job in the workflow, and its script fails unless every needed
# job succeeded.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly ROOT
readonly WORKFLOW="$ROOT/.github/workflows/validate-resource-types.yaml"
readonly JOB='.jobs["aws-recipe-checks"]'
# Jobs that are required checks on their own, or aren't Recipe jobs.
readonly NOT_NEEDED='["aws-recipe-checks", "validate-release-automation", "validate-resource-types"]'

fail() { echo "FAIL: $1" >&2; exit 1; }

[[ "$(yq "$JOB.name" "$WORKFLOW")" == "AWS Recipe checks" ]] || fail "job name"
[[ "$(yq "$JOB.if" "$WORKFLOW")" == "always()" ]] || fail "job must run with if: always()"
[[ "$(yq -o=json -I=0 "$JOB.permissions" "$WORKFLOW")" == "{}" ]] || fail "permissions must be {}"
[[ "$(yq "$JOB.timeout-minutes" "$WORKFLOW")" =~ ^[0-9]+$ ]] || fail "timeout-minutes"
[[ "$(yq "[$JOB.steps[] | select(has(\"uses\"))] | length" "$WORKFLOW")" == 0 ]] || fail "job must not use actions or check out"
# shellcheck disable=SC2016 # The expression is literal workflow text.
[[ "$(yq "$JOB.steps[0].env.NEEDS_JSON" "$WORKFLOW")" == '${{ toJSON(needs) }}' ]] || fail "NEEDS_JSON"

needs="$(yq -o=json -I=0 "$JOB.needs | sort" "$WORKFLOW")"
expected="$(yq -o=json -I=0 ".jobs | keys | map(select(. as \$id | $NOT_NEEDED | contains([\$id]) | not)) | sort" "$WORKFLOW")"
[[ "$needs" == "$expected" ]] ||
    fail "needs must list every Recipe job. Got $needs, expected $expected. Add new Recipe jobs to its needs."

script="$(yq "$JOB.steps[0].run" "$WORKFLOW")"

# Runs the job's script with the given needs context and prints its output.
run_check() {
    NEEDS_JSON="$1" bash -c "$script" 2>&1
}

all_success="$(jq -c 'map({key: ., value: {result: "success", outputs: {}}}) | from_entries' <<<"$needs")"
run_check "$all_success" >/dev/null || fail "all jobs succeeded but the check failed"

for job in $(jq -r '.[]' <<<"$needs"); do
    for result in failure cancelled skipped; do
        context="$(jq -c --arg job "$job" --arg result "$result" '.[$job].result = $result' <<<"$all_success")"
        if output="$(run_check "$context")"; then
            fail "$job $result passed the check"
        fi
        grep -qF "$job: $result" <<<"$output" || fail "output doesn't name $job: $result"
    done
done

if run_check '{}' >/dev/null; then fail "no needed jobs passed the check"; fi
if run_check 'not json' >/dev/null; then fail "malformed needs passed the check"; fi

echo "AWS Recipe checks job tests passed"
