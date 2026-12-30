#!/bin/bash

# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/bin"
export PATH="$TEST_ROOT/bin:$PATH" CALL_LOG="$TEST_ROOT/calls"
export CLOUD_LOG="$TEST_ROOT/cloud" GROUP_STATE="$TEST_ROOT/group.json"
export GITHUB_ACTIONS=true GITHUB_REPOSITORY=radius-project/resource-types-contrib
export GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=2 AZURE_LOCATION=westus3
export AZURE_SUBSCRIPTION_ID=11111111-2222-3333-4444-555555555555
export AZURE_RESOURCE_GROUP=rrttest-123-2-openai RTC_PURGE_OPENAI_ACCOUNTS=true
GROUP_ID="/subscriptions/$AZURE_SUBSCRIPTION_ID/resourceGroups/$AZURE_RESOURCE_GROUP"
export GROUP_JSON
GROUP_JSON="$(jq -cn --arg id "$GROUP_ID" '{id:$id,tags:{
    rtcRepository:"radius-project/resource-types-contrib",rtcRunId:"123",
    rtcRunAttempt:"2",rtcPurpose:"azure-openai-test"}}')"
export ACTIVE_JSON DELETED_JSON
ACTIVE_JSON="$(jq -cn --arg id "$GROUP_ID/providers/Microsoft.CognitiveServices/accounts/live" \
    '[{id:$id,name:"live",kind:"OpenAI",location:"westus3"}]')"
DELETED_JSON="$(jq -cn --arg prefix "/subscriptions/$AZURE_SUBSCRIPTION_ID/providers/Microsoft.CognitiveServices/locations/westus3/resourceGroups/" \
    --arg group "$AZURE_RESOURCE_GROUP" '[
    {id:($prefix+$group+"/deletedAccounts/soft"),name:"soft",kind:"OpenAI",location:"westus3"},
    {id:($prefix+"unrelated/deletedAccounts/other"),name:"other",kind:"OpenAI",location:"westus3"},
    {id:("/subscriptions/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee/providers/Microsoft.CognitiveServices/locations/westus3/resourceGroups/"+$group+"/deletedAccounts/foreign"),name:"foreign",kind:"OpenAI",location:"westus3"},
    {id:($prefix+$group+"-other/deletedAccounts/lookalike"),name:"lookalike",kind:"OpenAI",location:"westus3"},
    {id:($prefix+$group+"/deletedAccounts/speech"),name:"speech",kind:"SpeechServices",location:"westus3"}
]')"

cat >"$TEST_ROOT/bin/az" <<'EOF'
#!/bin/bash
set -euo pipefail
echo "az $*" >>"$CALL_LOG"
echo "az $*" >>"$CLOUD_LOG"
case "$1 $2 $3" in
    "group exists "*)
        if [[ "${EXISTS_FAIL:-0}" == 1 ]]; then exit 1; fi
        if grep -q '^az group delete ' "$CLOUD_LOG"; then
            echo "${EXISTS_AFTER:-false}"
        else echo "${GROUP_EXISTS:-true}"; fi ;;
    "group show "*)
        [[ "${OWNERSHIP_FAIL:-0}" == 0 ]] || exit 1
        if [[ ( "${OWNERSHIP_LOST:-0}" == 1 &&
            "$(grep -c '^az group show ' "$CLOUD_LOG")" -gt 1 ) ]] ||
            { [[ "${RETAG_AFTER_PURGE:-0}" == 1 ]] && grep -q '^az cognitiveservices account purge ' "$CLOUD_LOG"; }; then
            jq '.tags.rtcRunId = "other"' "$GROUP_STATE"
            exit
        fi
        cat "$GROUP_STATE" ;;
    "lock list "*)
        if [[ "${SECOND_LOCK_READ_FAIL:-0}" == 1 &&
            "$(grep -c '^az lock list ' "$CLOUD_LOG")" -ge 2 ]]; then exit 1; fi ;;
    "tag update "*)
        [[ "${TAG_FAIL:-0}" == 0 ]] || exit 1
        while [[ "$1" != --tags ]]; do shift; done
        state="${2#rtcOpenaiCleanup=}"
        if [[ "${FAIL_UNVERIFIED_WRITE:-0}" == 1 ]] &&
            jq -e '.unverifiedAccount == true' <<<"$state" >/dev/null; then exit 1; fi
        if [[ "${FAIL_PROVISIONAL_WRITE:-0}" == 1 ]] &&
            jq -e '.checkingAccounts == true' <<<"$state" >/dev/null; then exit 1; fi
        if [[ "${FAIL_PROVISIONAL_CLEAR:-0}" == 1 ]] &&
            jq -e '.checkingAccounts == true' <<<"$(jq -r '.tags.rtcOpenaiCleanup' "$GROUP_STATE")" >/dev/null &&
            jq -e 'has("checkingAccounts") | not' <<<"$state" >/dev/null; then exit 1; fi
        if [[ "${SLOW_PREPARE:-0}" == 1 ]] &&
            jq -e '.requested and .recording and (.completed == false)' <<<"$state" >/dev/null; then
            echo 1060 >"$CLOCK_FILE"
        fi
        if [[ "${INTERRUPT_PENDING_WRITE:-0}" == 1 ]] &&
            jq -e '.requested and .recording and (.completed == false) and .accounts == {}' <<<"$state" >/dev/null; then
            if [[ "${PENDING_WRITE_MISSING:-0}" == 0 ]]; then
                jq --arg state "$state" '.tags.rtcOpenaiCleanup = $state' "$GROUP_STATE" >"$GROUP_STATE.next"
                mv "$GROUP_STATE.next" "$GROUP_STATE"
            fi
            exit 1
        fi
        if [[ "${FAIL_IDENTITY_WRITE:-0}" == 1 ]] &&
            jq -e '.accounts | has("live")' <<<"$state" >/dev/null; then exit 1; fi
        group="$(jq -c --arg state "$state" '.tags.rtcOpenaiCleanup = $state' "$GROUP_STATE")"
        echo "$group" >"$GROUP_STATE"
        if [[ "${INTERRUPT_IDENTITY_WRITE:-0}" == 1 ]] &&
            jq -e '.accounts | has("live")' <<<"$state" >/dev/null; then exit 1; fi
        jq '{properties:{tags:.tags}}' <<<"$group" ;;
    "group delete "*) exit "${GROUP_DELETE_FAIL:-0}" ;;
    "group create "*) exit "${GROUP_CREATE_FAIL:-0}" ;;
    "deployment group list")
        [[ "${DEPLOYMENT_LIST_FAIL:-0}" == 0 ]] || exit 1
        if [[ -n "${DEPLOYMENTS_FILE:-}" ]]; then cat "$DEPLOYMENTS_FILE"; exit; fi
        echo "${DEPLOYMENTS_JSON:-[]}" ;;
    "resource list "*)
        [[ "${RESOURCE_LIST_FAIL:-0}" == 0 ]] || exit 1
        echo "${RESOURCES_JSON:-[]}" ;;
    "cognitiveservices account list")
        [[ "${ACTIVE_FAIL:-0}" == 0 ]] || exit 1
        reads="$(grep -c '^az cognitiveservices account list ' "$CLOUD_LOG")"
        [[ "$reads" != "${ACTIVE_FAIL_READ:-0}" ]] || exit 1
        if [[ "${REREAD_ACCOUNT:-0}" == 1 && "$reads" != 4 && "$reads" -lt 9 ]]; then
            echo '[]'
        elif [[ "${ACTIVE_ONLY_READ:-0}" != 0 && "$reads" != "$ACTIVE_ONLY_READ" ]]; then
            echo '[]'
        elif [[ "$reads" -le "${ACTIVE_DELAY_READS:-0}" ]]; then
            echo '[]'
        elif [[ "${NO_ACTIVE_BEFORE_DEPLOY:-0}" == 1 ]] && ! grep -q '^rad deploy ' "$CLOUD_LOG"; then
            echo '[]'
        elif grep -Eq '^(az cognitiveservices account delete|rad app delete) ' "$CLOUD_LOG" && [[ "${ACTIVE_STUCK:-0}" == 0 ]]; then
            echo '[]'
        elif [[ -n "${ACTIVE_FILE:-}" ]]; then cat "$ACTIVE_FILE"
        else echo "$ACTIVE_JSON"; fi ;;
    "cognitiveservices account list-deleted")
        [[ "${DELETED_FAIL:-0}" == 0 ]] || exit 1
        [[ "$(grep -c '^az cognitiveservices account list-deleted ' "$CLOUD_LOG")" != "${DELETED_FAIL_READ:-0}" ]] ||
            exit 1
        data="$DELETED_JSON"
        if [[ "${DELAY_DELETED:-0}" == 1 && "$(grep -c '^az cognitiveservices account list-deleted ' "$CLOUD_LOG")" == 1 ]]; then
            data='[]'
        fi
        if grep -Eq '^(az cognitiveservices account delete|rad app delete) ' "$CLOUD_LOG" && [[ "${TOMBSTONE_MISSING:-0}" == 0 ]]; then
            data="$(jq -cn --argjson deleted "$data" --argjson active "$ACTIVE_JSON" '$deleted + $active')"
        fi
        if [[ "${PURGE_STUCK:-0}" == 0 ]]; then
            while read -r name; do data="$(jq -c --arg name "$name" 'map(select(.name != $name))' <<<"$data")"; done \
                < <(sed -n 's/^az cognitiveservices account purge --name \([^ ]*\).*/\1/p' "$CLOUD_LOG")
        fi
        echo "$data" ;;
    "cognitiveservices account delete") exit "${DELETE_FAIL:-0}" ;;
    "cognitiveservices account purge") exit "${PURGE_FAIL:-0}" ;;
    "cognitiveservices usage list")
        [[ "${USAGE_FAIL:-0}" == 0 ]] || exit 1
        if [[ -n "${USAGE_JSON:-}" ]]; then echo "$USAGE_JSON"; exit; fi
        value="${QUOTA_START:-30}"
        if [[ "${NO_ACTIVE_BEFORE_DEPLOY:-0}" == 1 ]] && grep -q '^rad deploy ' "$CLOUD_LOG"; then
            value=$((value + 1))
        fi
        purges="$(grep -c '^az cognitiveservices account purge ' "$CLOUD_LOG" || true)"
        if [[ "${QUOTA_STUCK:-0}" == 0 ]]; then value=$((value - purges)); fi
        printf '[{"name":{"value":"OpenAI.S0.AccountCount"},"currentValue":%s,"limit":30}]\n' "$value" ;;
    *) echo "Unexpected az command: $*" >&2; exit 1 ;;
esac
EOF
cat >"$TEST_ROOT/bin/timeout" <<'EOF'
#!/bin/bash
echo "timeout $*" >>"$CALL_LOG"
if [[ "$2" == 16m ]]; then
    shift 2
    exec /usr/bin/timeout --kill-after=1s 12s "$@"
fi
exec /usr/bin/timeout "$@"
EOF
cat >"$TEST_ROOT/bin/sleep" <<'EOF'
#!/bin/bash
# Stop after a complete poll, not during a cleanup state write.
if [[ "${CLEANUP_TIMEOUT_AFTER_POLLS:-0}" != 0 ]]; then
    echo "cleanup poll" >>"$CALL_LOG"
    if [[ "$(grep -c '^cleanup poll$' "$CALL_LOG")" == "$CLEANUP_TIMEOUT_AFTER_POLLS" ]]; then
        echo "cleanup poll timeout" >>"$CALL_LOG"
        exit 124
    fi
fi
/usr/bin/sleep 0.02
EOF
chmod +x "$TEST_ROOT/bin/"*

fail() { echo "FAIL: $*" >&2; cat "$TEST_ROOT/output" >&2; exit 1; }
reset_test() {
    : >"$CLOUD_LOG"
    echo "$GROUP_JSON" >"$GROUP_STATE"
}
invoke_cleanup() {
    : >"$CALL_LOG"
    bash "$REPO_ROOT/.github/scripts/cleanup-azure-resources.sh" >"$TEST_ROOT/output" 2>&1
}
run_test() {
    reset_test
    invoke_cleanup
}
no_mutation() {
    if grep -Eq '^az (group delete|cognitiveservices account (delete|purge)) ' "$CALL_LOG"; then
        fail "unverified ownership must prevent mutation"
    fi
}

for interval in 1 30; do
    : >"$CALL_LOG"
    CLEANUP_TIMEOUT_AFTER_POLLS=2 sleep "$interval" || fail "allow the first cleanup poll"
    poll_status=0
    CLEANUP_TIMEOUT_AFTER_POLLS=2 sleep "$interval" || poll_status=$?
    [[ "$poll_status" == 124 ]] || fail "stop the second cleanup poll regardless of interval"
    grep -q '^cleanup poll timeout$' "$CALL_LOG" || fail "record the cleanup poll timeout"
done

# Cleanup fixtures start from a saved pending request, not just matching group tags.
unrecorded_group="$GROUP_JSON"
reset_test
: >"$CALL_LOG"
if bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true begin >"$TEST_ROOT/output" 2>&1; then
    fail "begin must reject scoped accounts from before the request"
fi
if invoke_cleanup; then fail "cleanup must not claim accounts rejected by begin"; fi
no_mutation
closed_group="$(jq -c '.tags.rtcOpenaiCleanup = "{\"target\":28,\"accounts\":{},\"recording\":false}"' <<<"$GROUP_JSON")"
reset_test
echo "$closed_group" >"$GROUP_STATE"
if ACTIVE_DELAY_READS=1 DELETED_JSON='[]' invoke_cleanup; then
    fail "a closed snapshot must reject a newly visible account in a poll"
fi
no_mutation
if DELETED_JSON='[]' invoke_cleanup; then fail "fallback first read must also reject the new account"; fi
no_mutation

GROUP_JSON="$(jq -c '.tags.rtcOpenaiCleanup = "{\"target\":28,\"accounts\":{},\"recording\":true}"' <<<"$GROUP_JSON")"
run_test || fail "active and soft-deleted cleanup"
[[ "$(grep -c '^az cognitiveservices account purge ' "$CALL_LOG")" == 2 ]] || fail "purge both owned accounts"
grep -q 'account purge --name soft --resource-group rrttest-123-2-openai --location westus3 --subscription' "$CALL_LOG" ||
    fail "purge must use the exact group, region, and subscription"
if grep -Eq 'account purge --name (other|foreign|lookalike|speech)' "$CALL_LOG"; then fail "unrelated purge"; fi
awk '/^az cognitiveservices account purge / { purges++ }
    /^az cognitiveservices usage list / { if (purges == 2) verified=1 }
    /^az group delete / { if (!verified) exit 1; deleted=1 }
    END { if (!deleted) exit 1 }' "$CALL_LOG" || fail "group deletion must follow purge and quota verification"
[[ "$(grep -c '^az group exists ' "$CALL_LOG")" == 2 ]] || fail "confirm resource-group deletion"
grep -q '^timeout --kill-after=5s 16m bash ' "$CALL_LOG" || fail "bound the whole purge operation"
for operation in delete purge; do
    grep -q "^timeout --kill-after=5s 5m az cognitiveservices account $operation " "$CALL_LOG" ||
        fail "allow five minutes for each account $operation"
done

# Azure has returned both original account IDs and deletedAccounts locators.
original="$(jq -c --arg prefix "$GROUP_ID/providers/Microsoft.CognitiveServices/accounts/" \
    '.[0:1] | map(.id = ($prefix + .name))' <<<"$DELETED_JSON")"
DELETED_JSON="$original" run_test || fail "original account ID tombstones"

for field in rtcRepository rtcRunId rtcRunAttempt rtcPurpose; do
    bad_group="$(jq -c --arg field "$field" '.tags[$field] = "unrelated"' <<<"$GROUP_JSON")"
    if GROUP_JSON="$bad_group" run_test; then fail "mismatched $field"; fi
    no_mutation
done
bad_group="$(jq -c '.id += "-other"' <<<"$GROUP_JSON")"
if GROUP_JSON="$bad_group" run_test; then fail "mismatched group ID"; fi
no_mutation
if GROUP_JSON='{}' run_test; then fail "missing ownership tags"; fi
no_mutation
if GITHUB_REPOSITORY=other/repo run_test; then fail "wrong repository"; fi
no_mutation
if GITHUB_RUN_ATTEMPT=3 run_test; then fail "wrong attempt"; fi
no_mutation
if GITHUB_ACTIONS=false run_test; then fail "local invocation"; fi
no_mutation
if AZURE_RESOURCE_GROUP='' run_test; then fail "missing cleanup group"; fi
no_mutation
if RTC_PURGE_OPENAI_ACCOUNTS=invalid run_test; then fail "invalid purge control"; fi
no_mutation

for control in OWNERSHIP_FAIL ACTIVE_FAIL DELETED_FAIL TAG_FAIL; do
    if (export "$control=1"; run_test); then fail "$control"; fi
    no_mutation
done
for bad in '{}' null '[{}]' '[{"id":"/unexpected","kind":"OpenAI"}]'; do
    if DELETED_JSON="$bad" run_test; then fail "malformed deleted inventory"; fi
    no_mutation
done
bad_active="$(jq -c 'map(.id |= sub("rrttest-123-2-openai"; "other"))' <<<"$ACTIVE_JSON")"
if ACTIVE_JSON="$bad_active" run_test; then fail "active account outside the resource group"; fi
no_mutation
for expression in '.name = "wrong"' '.location = "eastus"' '.id += "/child"'; do
    bad="$(jq -c --argjson account "$(jq -c '.[0]' <<<"$DELETED_JSON")" \
        -n "\$account | $expression | [.]")"
    if DELETED_JSON="$bad" run_test; then fail "invalid deleted account $expression"; fi
    no_mutation
done
for bad in '[]' '{}' '[{"name":{"value":"OpenAI.S0.AccountCount"},"currentValue":"30","limit":30}]'; do
    reset_test
    echo "$unrecorded_group" >"$GROUP_STATE"
    if ACTIVE_JSON='[]' DELETED_JSON='[]' USAGE_JSON="$bad" \
        bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true begin >"$TEST_ROOT/output" 2>&1; then
        fail "invalid quota inventory"
    fi
    no_mutation
done
if USAGE_FAIL=1 run_test; then fail "failed quota read must retain the group"; fi
if grep -q '^az group delete ' "$CALL_LOG"; then fail "failed quota read deleted the group"; fi

for control in DELETE_FAIL PURGE_FAIL; do
    for status in 1 124; do
        if (export "$control=$status"; run_test); then fail "$control=$status"; fi
        if grep -q '^az group delete ' "$CALL_LOG"; then fail "retain group after $control"; fi
    done
done
for control in ACTIVE_STUCK PURGE_STUCK TOMBSTONE_MISSING QUOTA_STUCK; do
    if (export "$control=1" CLEANUP_TIMEOUT_AFTER_POLLS=2; run_test); then fail "$control must time out"; fi
    grep -q '^cleanup poll timeout$' "$CALL_LOG" || fail "$control must reach the cleanup poll timeout"
    if grep -q '^az group delete ' "$CALL_LOG"; then fail "retain group after $control"; fi
    grep -q 'cleanup failed or timed out' "$TEST_ROOT/output" || fail "explicit timeout report"
done
if GROUP_DELETE_FAIL=1 run_test; then fail "group deletion error"; fi
if EXISTS_AFTER=true run_test; then fail "group deletion not confirmed"; fi

if GROUP_EXISTS=false run_test; then fail "absent group with deleted accounts requires operator review"; fi
no_mutation
grep -q 'ownership evidence is absent' "$TEST_ROOT/output" || fail "explain missing ownership"
empty_quota='[{"name":{"value":"OpenAI.S0.AccountCount"},"currentValue":28,"limit":30}]'
GROUP_EXISTS=false DELETED_JSON='[]' USAGE_JSON="$empty_quota" run_test || fail "idempotent absent group"
no_mutation
ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$unrecorded_group" USAGE_JSON="$empty_quota" run_test || fail "idempotent empty group"
ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$unrecorded_group" USAGE_FAIL=1 run_test ||
    fail "empty run must not depend on unrelated regional quota"
if grep -q '^az cognitiveservices usage list ' "$CALL_LOG"; then fail "empty run must skip quota"; fi
grep -q '^az group delete ' "$CALL_LOG" || fail "delete an empty group at full regional quota"
RTC_PURGE_OPENAI_ACCOUNTS=false run_test || fail "ordinary Azure cleanup unchanged"
if grep -q '^az cognitiveservices ' "$CALL_LOG"; then fail "purge is opt-in"; fi

# A fallback must keep the original target after the accounts have been purged.
reset_test
echo "$unrecorded_group" | jq '.tags.rtcOpenaiCleanup = "{\"target\":28,\"accounts\":{\"live\":false},\"recording\":false}"' >"$GROUP_STATE"
if DELETED_JSON='[]' QUOTA_START=29 QUOTA_STUCK=1 CLEANUP_TIMEOUT_AFTER_POLLS=2 invoke_cleanup; then
    fail "first invocation must retain the group while usage is 29, not 28"
fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .target == 28 and .accounts.live == true' "$GROUP_STATE" >/dev/null ||
    fail "save the original target and completed purge"
if DELETED_JSON='[]' QUOTA_START=29 QUOTA_STUCK=1 CLEANUP_TIMEOUT_AFTER_POLLS=1 invoke_cleanup; then
    fail "fallback must not raise the target to 29"
fi
if grep -q '^az group delete ' "$CALL_LOG"; then fail "fallback deleted the group before quota recovery"; fi
DELETED_JSON='[]' QUOTA_START=28 QUOTA_STUCK=1 invoke_cleanup || fail "fallback must finish once usage reaches 28"

# A recorded account can be absent from both lists while Azure publishes its tombstone.
recorded="$(jq -c '.tags.rtcOpenaiCleanup = "{\"target\":28,\"accounts\":{\"soft\":false},\"recording\":false}"' <<<"$GROUP_JSON")"
ACTIVE_JSON='[]' GROUP_JSON="$recorded" DELAY_DELETED=1 QUOTA_START=29 run_test ||
    fail "wait for the known deleted account when the initial inventory is empty"
grep -q '^az cognitiveservices account purge --name soft ' "$CALL_LOG" || fail "known delayed account was not purged"

# Successful release is a quota receipt, not a reservation against the next worker.
reset_test
invoke_cleanup || fail "initial successful capacity release"
RTC_OPENAI_RELEASE_CONFIRMED=true USAGE_JSON='[{"name":{"value":"OpenAI.S0.AccountCount"},"currentValue":30,"limit":30}]' \
    invoke_cleanup || fail "fallback must allow capacity to be reused after a successful release"
if grep -q '^az cognitiveservices usage list ' "$CALL_LOG"; then fail "confirmed release must not recheck quota"; fi
no_mutation
if GROUP_EXISTS=false RTC_OPENAI_RELEASE_CONFIRMED=true run_test; then fail "confirmed release still requires deleted-account absence"; fi
no_mutation
if RTC_OPENAI_RELEASE_CONFIRMED=true run_test; then fail "confirmed release still requires group absence"; fi
no_mutation
if RETAG_AFTER_PURGE=1 run_test; then fail "recheck ownership after the final purge and quota recovery"; fi
grep -q '^az cognitiveservices account purge ' "$CALL_LOG" || fail "retag fixture must reach purge"
if grep -q '^az group delete ' "$CALL_LOG"; then fail "retagged group must not be deleted"; fi
if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$unrecorded_group" OWNERSHIP_LOST=1 run_test; then
    fail "recheck ownership before returning an empty group"
fi
no_mutation

# The deployed identity and pre-deploy quota baseline must survive app teardown.
GROUP_JSON="$unrecorded_group"
cat >"$TEST_ROOT/bin/rad" <<'EOF'
#!/bin/bash
echo "rad $*" >>"$CALL_LOG"
echo "rad $*" >>"$CLOUD_LOG"
if [[ "$1 $2" == "env update" && "${ENV_UPDATE_FAIL:-0}" == 1 ]]; then exit 1; fi
if [[ "$1 $2" == "resource list" ]]; then echo '[]'; fi
if [[ "$1" == deploy && "${DEPLOY_RESET:-0}" == 1 ]]; then
    echo 'Error: {"code":"ResourceDeploymentFailure","message":"System.IO.IOException: Connection reset by peer","target":"/subscriptions/test/resourceGroups/test/providers/Microsoft.KeyVault/vaults/test"}' >&2
    exit 1
fi
if [[ "$1" == deploy && "${DEPLOY_FAIL:-0}" == 1 ]]; then
    echo '{"error":{"code":"InsufficientQuota","message":"Account quota is exhausted"}}' >&2
    exit "${DEPLOY_EXIT:-1}"
fi
EOF
chmod +x "$TEST_ROOT/bin/rad"
printf 'param applicationName string\n' >"$TEST_ROOT/app.bicep"
reset_test
: >"$CALL_LOG"
record_deployment() {
    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true begin || return 1
    local FAIL_IDENTITY_WRITE="${1:-0}"
    export FAIL_IDENTITY_WRITE
    # shellcheck source=.github/scripts/lib-recipe-test.sh
    source "$REPO_ROOT/.github/scripts/lib-recipe-test.sh"
    if [[ "${CAPTURE_DEPLOY_ERROR:-0}" == 1 ]]; then
        rtc_save_deployment_error() { echo "saved-deployment-error" >>"$CALL_LOG"; }
    fi
    if [[ "${SECOND_LOCK_READ_FAIL:-0}" == 1 ]]; then
        rtc_collect_test_diagnostics() { echo "lock-failure-diagnostics" >>"$CALL_LOG"; }
    fi
    rtc_deploy_and_assert_test_app "$TEST_ROOT/app.bicep" Radius.AI/models openai /env default ""
}
NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 record_deployment \
    >"$TEST_ROOT/output" 2>&1 || fail "record deployed identity before app deletion"
jq -e '.tags.rtcOpenaiCleanup | fromjson | .target == 28 and .accounts.live == false and .recording == false' \
    "$GROUP_STATE" >/dev/null || fail "deployed account identity and quota target must be durable"
awk '/^az tag update .*accounts.*live/ { recorded=1 }
    /^rad app delete / { if (!recorded) exit 1; deleted=1 }
    END { if (!deleted) exit 1 }' "$CALL_LOG" || fail "save account identity before test teardown"
reset_test
if NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 TAG_FAIL=1 \
    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true begin >"$TEST_ROOT/output" 2>&1; then
    fail "failed baseline persistence must block deployment"
fi
reset_test
: >"$CALL_LOG"
if NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 record_deployment 1 \
    >"$TEST_ROOT/output" 2>&1; then fail "failed identity persistence must block app deletion"; fi
grep -q '^rad deploy ' "$CALL_LOG" || fail "identity failure test must reach model deployment"
grep -q '^az tag update .*accounts.*live' "$CALL_LOG" || fail "identity failure test must attempt the name write"
if grep -q '^rad app delete ' "$CALL_LOG"; then fail "do not erase an unrecorded identity"; fi

reset_test
: >"$CALL_LOG"
if ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 RTC_AZURE_LOCK_GUARD=1 SECOND_LOCK_READ_FAIL=1 \
    record_deployment >"$TEST_ROOT/output" 2>&1; then fail "second lock read failure must fail the model test"; fi
[[ "$(grep -c '^az lock list ' "$CALL_LOG")" == 2 ]] || fail "reach the post-deploy lock read"
grep -q '^rad deploy ' "$CALL_LOG" || fail "lock fixture must reach deployment"
jq -e '.tags.rtcOpenaiCleanup | fromjson | .completed and (.recording == false)' "$GROUP_STATE" >/dev/null ||
    fail "lock guard failure must not lose successful empty completion"
if grep -q '^rad app delete ' "$CALL_LOG"; then fail "lock guard failure must skip app deletion"; fi
ACTIVE_JSON='[]' DELETED_JSON='[]' USAGE_FAIL=1 invoke_cleanup || fail "saved empty result must remain cleanable"

reset_test
: >"$CALL_LOG"
if DELETED_JSON='[]' QUOTA_START=29 REREAD_ACCOUNT=1 record_deployment \
    >"$TEST_ROOT/output" 2>&1; then fail "reread account must prevent empty settlement"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .completed and .accounts.live == false' "$GROUP_STATE" >/dev/null ||
    fail "save the identity found only on the final reread"
if grep -q '^rad app delete ' "$CALL_LOG"; then fail "reread discovery must retain the app"; fi
DELETED_JSON='[]' QUOTA_START=29 REREAD_ACCOUNT=1 invoke_cleanup ||
    fail "wait through empty cleanup polls for the saved reread identity"
awk '/^az cognitiveservices account purge --name live / { purged=1 }
    /^az group delete / { if (!purged) exit 1; deleted=1 }
    END { if (!deleted) exit 1 }' "$CALL_LOG" || fail "reread identity requires a purge receipt before group deletion"

reset_test
: >"$CALL_LOG"
NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 INTERRUPT_PENDING_WRITE=1 record_deployment \
    >"$TEST_ROOT/output" 2>&1 || fail "confirm a pending tag after its write response is lost"
[[ "$(grep -c '^rad deploy ' "$CALL_LOG")" == 1 ]] || fail "confirmed pending write must submit exactly once"
grep -q 'Pending request state confirmed by readback' "$TEST_ROOT/output" || fail "require explicit readback"
reset_test
: >"$CALL_LOG"
if NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 INTERRUPT_PENDING_WRITE=1 \
    PENDING_WRITE_MISSING=1 record_deployment >"$TEST_ROOT/output" 2>&1; then
    fail "an unconfirmed pending write must prevent deployment"
fi
if grep -q '^rad deploy ' "$CALL_LOG"; then fail "never deploy on a mismatched pending-state readback"; fi

reset_test
: >"$CALL_LOG"
if ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 DEPLOY_RESET=1 CAPTURE_DEPLOY_ERROR=1 \
    record_deployment >"$TEST_ROOT/output" 2>&1; then fail "retryable reset must fail the single submission"; fi
[[ "$(grep -c '^rad deploy ' "$CALL_LOG")" == 1 ]] || fail "purge-enabled models must not retry an accepted request"
grep '^Error: {"code":"ResourceDeploymentFailure"' "$TEST_ROOT/output" >"$TEST_ROOT/reset.json"
bash -c 'source "$1"; rtc_deployment_retry_reason "$2"' \
    bash "$REPO_ROOT/.github/scripts/lib-recipe-test.sh" "$TEST_ROOT/reset.json" |
    grep -q 'Azure deployment connection reset' || fail "reset fixture must otherwise qualify for retry"
grep -q '^saved-deployment-error$' "$CALL_LOG" || fail "single submission must preserve error capture"
jq -e '.tags.rtcOpenaiCleanup | fromjson | .requested and .recording and (.completed == false)' \
    "$GROUP_STATE" >/dev/null || fail "reset must retain the pending request"
if grep -q '^rad app delete ' "$CALL_LOG"; then fail "unknown reset outcome must retain the app"; fi

# Preserve successful command completion even when Azure still reports work.
reset_test
: >"$CALL_LOG"
ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 \
    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true begin >"$TEST_ROOT/output" 2>&1 ||
    fail "begin running-to-terminal case"
ACTIVE_JSON='[]' DELETED_JSON='[]' \
    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true prepare >>"$TEST_ROOT/output" 2>&1 ||
    fail "prepare running-to-terminal case"
if ACTIVE_JSON='[]' DELETED_JSON='[]' DEPLOYMENTS_JSON='[{"properties":{"provisioningState":"Running"}}]' \
    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true record completed \
    >>"$TEST_ROOT/output" 2>&1; then fail "running Azure operations must prevent empty settlement"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .completed and .recording and .accounts == {}' \
    "$GROUP_STATE" >/dev/null || fail "save completion while keeping recording pending"
ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 \
    DEPLOYMENTS_JSON='[{"properties":{"provisioningState":"Succeeded"}}]' invoke_cleanup ||
    fail "fallback must settle after Azure becomes terminal using the saved receipt"

# Full account quota must stop the run before it creates a pending request.
reset_test
: >"$CALL_LOG"
if ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=30 record_deployment \
    >"$TEST_ROOT/output" 2>&1; then fail "full account quota must fail before deployment"; fi
grep -q 'No regional OpenAI.S0.AccountCount slot is free' "$TEST_ROOT/output" || fail "report account capacity"
if grep -q '^rad deploy ' "$CALL_LOG"; then fail "full quota must not send a model deployment"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .recording == false and (.requested != true)' \
    "$GROUP_STATE" >/dev/null || fail "full quota must leave no pending request"
ACTIVE_JSON='[]' DELETED_JSON='[]' USAGE_FAIL=1 invoke_cleanup ||
    fail "full quota must still allow group cleanup"

# A rejected request with a free slot still has an unknown server outcome.
pending="$(jq -c '.tags.rtcOpenaiCleanup = "{\"target\":30,\"accounts\":{},\"recording\":true,\"completed\":true}"' <<<"$GROUP_JSON")"
verified_tombstone="$ACTIVE_JSON"
for operation in record cleanup; do
    reads=2
    if [[ "$operation" == cleanup ]]; then reads=3; fi
    for inventory in ACTIVE DELETED; do
        reset_test
        : >"$CALL_LOG"
        echo "$pending" >"$GROUP_STATE"
        if (
            export "${inventory}_FAIL_READ=$reads"
            if [[ "$operation" == record ]]; then
                ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=30 \
                    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true record completed
            else
                ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=30 \
                    bash "$REPO_ROOT/.github/scripts/cleanup-azure-resources.sh"
            fi
        ) >"$TEST_ROOT/output" 2>&1; then fail "failed final $inventory reread must stop $operation"; fi
        jq -e --argjson before "$pending" \
            '(.tags.rtcOpenaiCleanup | fromjson) == ($before.tags.rtcOpenaiCleanup | fromjson)' \
            "$GROUP_STATE" >/dev/null || fail "failed reread must preserve the complete saved cleanup tag"
        grep -q "Cannot verify final ${inventory,,} account inventory" "$TEST_ROOT/output" ||
            fail "report final reread failure explicitly"
        no_mutation
        pattern='^az cognitiveservices account list '
        if [[ "$inventory" == DELETED ]]; then pattern='^az cognitiveservices account list-deleted '; fi
        count="$(grep -c "$pattern" "$CALL_LOG")"
        [[ "$count" == "$reads" ]] || fail "fail only the final $inventory reread"
    done
done
for operation in record cleanup; do
    reads=2
    if [[ "$operation" == cleanup ]]; then reads=3; fi
    reset_test
    : >"$CALL_LOG"
    echo "$pending" >"$GROUP_STATE"
    if (
        export ACTIVE_ONLY_READ="$reads" DELETED_FAIL_READ="$reads"
        if [[ "$operation" == record ]]; then
            DELETED_JSON='[]' QUOTA_START=30 \
                bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true record completed
        else
            DELETED_JSON='[]' QUOTA_START=30 bash "$REPO_ROOT/.github/scripts/cleanup-azure-resources.sh"
        fi
    ) >"$TEST_ROOT/output" 2>&1; then fail "deleted reread failure must stop $operation after an active observation"; fi
    jq -e '.tags.rtcOpenaiCleanup | fromjson |
        .completed and .target == 30 and .accounts.live == false' \
        "$GROUP_STATE" >/dev/null || fail "keep the verified active identity when the deleted reread fails"
    grep -q 'Cannot verify final deleted account inventory' "$TEST_ROOT/output" ||
        fail "report deleted reread failure after saving the active identity"
    no_mutation
    if ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=30 CLEANUP_TIMEOUT_AFTER_POLLS=1 invoke_cleanup; then
        fail "later empty lists must not release the group before the saved active identity is purged"
    fi
    no_mutation
    ACTIVE_JSON='[]' DELETED_JSON="$verified_tombstone" QUOTA_START=30 invoke_cleanup ||
        fail "recover the verified active identity after its tombstone returns"
    awk '/^az cognitiveservices account purge --name live / { purged=1 }
        /^az group delete / { if (!purged) exit 1; deleted=1 }
        END { if (!deleted) exit 1 }' "$CALL_LOG" ||
        fail "require the saved active identity purge before group deletion"
done
reset_test
: >"$CALL_LOG"
if ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 DEPLOY_FAIL=1 record_deployment \
    >"$TEST_ROOT/output" 2>&1; then fail "quota-rejected test must still fail"; fi
if grep -q '^rad app delete ' "$CALL_LOG"; then fail "unverified rejection must retain app"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .recording and (.completed != true)' \
    "$GROUP_STATE" >/dev/null || fail "a rejected command is not proof of server-side completion"
reset_test
echo "$pending" >"$GROUP_STATE"
ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=30 \
    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true record completed \
    >"$TEST_ROOT/output" 2>&1 || fail "record a settled empty deployment at full quota"
jq -e '.tags.rtcOpenaiCleanup | fromjson | .recording == false and .accounts == {}' \
    "$GROUP_STATE" >/dev/null || fail "persist empty completion before app teardown"
ACTIVE_JSON='[]' DELETED_JSON='[]' USAGE_FAIL=1 invoke_cleanup ||
    fail "recorded empty run must clean up without a quota read"
if grep -q '^az cognitiveservices usage list ' "$CALL_LOG"; then fail "recorded empty cleanup rechecked quota"; fi
ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" QUOTA_START=30 run_test ||
    fail "fallback must settle and remove an empty run at full quota"
terminal_resource="$(jq -cn --arg id "$GROUP_ID/providers/Microsoft.Storage/storageAccounts/test" \
    '[{id:$id,provisioningState:"Succeeded"}]')"
ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" RESOURCES_JSON="$terminal_resource" \
    DEPLOYMENTS_JSON='[{"properties":{"provisioningState":"Failed"}}]' run_test ||
    fail "terminal failed deployment and unrelated completed resource allow empty cleanup"

for status in Accepted Running Creating Updating Deleting; do
    deployments="$(jq -cn --arg status "$status" '[{properties:{provisioningState:$status}}]')"
    if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" DEPLOYMENTS_JSON="$deployments" \
        CLEANUP_TIMEOUT_AFTER_POLLS=1 run_test; then fail "retain empty run with $status deployment"; fi
    no_mutation
done
hidden_account="$(jq -cn --arg id "$GROUP_ID/providers/Microsoft.CognitiveServices/accounts/hidden" \
    '[{id:$id,provisioningState:"Succeeded"}]')"
if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" RESOURCES_JSON="$hidden_account" \
    CLEANUP_TIMEOUT_AFTER_POLLS=1 run_test; then fail "generic inventory account must prevent empty completion"; fi
no_mutation
jq -e '.tags.rtcOpenaiCleanup | fromjson | .unverifiedAccount and .recording and .completed' \
    "$GROUP_STATE" >/dev/null || fail "generic inventory observation must be durable without authorizing purge"
if ACTIVE_JSON='[]' DELETED_JSON='[]' RESOURCES_JSON='[]' invoke_cleanup; then
    fail "a disappeared generic account must not erase the saved blocker"
fi
grep -q 'operator review required' "$TEST_ROOT/output" || fail "explain unresolved generic account evidence"
no_mutation
if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" RESOURCES_JSON="$hidden_account" \
    FAIL_UNVERIFIED_WRITE=1 run_test; then fail "rejected observation write must stop cleanup"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson |
    .checkingAccounts and (.unverifiedAccount != true) and .completed and .recording' \
    "$GROUP_STATE" >/dev/null || fail "rejected blocker write must leave the provisional blocker saved"
grep -q '^az resource list ' "$CALL_LOG" || fail "observe the generic account before rejecting its blocker write"
no_mutation
if ACTIVE_JSON='[]' DELETED_JSON='[]' RESOURCES_JSON='[]' QUOTA_START=30 invoke_cleanup; then
    fail "fallback must not settle empty after a rejected observation write"
fi
grep -q 'inventory check did not finish' "$TEST_ROOT/output" || fail "report the saved provisional blocker"
no_mutation
if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" FAIL_PROVISIONAL_WRITE=1 run_test; then
    fail "do not read generic resources without a confirmed provisional blocker"
fi
if grep -q '^az resource list ' "$CALL_LOG"; then fail "provisional persistence must precede observation"; fi
no_mutation
if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" FAIL_PROVISIONAL_CLEAR=1 run_test; then
    fail "rejected provisional clear must stop cleanup"
fi
no_mutation
if ACTIVE_JSON='[]' DELETED_JSON='[]' invoke_cleanup; then fail "fallback must keep an uncleared provisional blocker"; fi
no_mutation
resources="$(jq -cn --arg id "$GROUP_ID/providers/Microsoft.Storage/storageAccounts/test" \
    '[{id:$id,properties:{provisioningState:"Updating"}}]')"
if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" RESOURCES_JSON="$resources" \
    CLEANUP_TIMEOUT_AFTER_POLLS=1 run_test; then fail "retain empty run with an updating resource"; fi
no_mutation
for control in DEPLOYMENT_LIST_FAIL RESOURCE_LIST_FAIL USAGE_FAIL; do
    if (export "$control=1"; ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" run_test); then
        fail "empty completion must fail closed for $control"
    fi
    no_mutation
done
for bad in '{}' '[{}]'; do
    if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" DEPLOYMENTS_JSON="$bad" \
        CLEANUP_TIMEOUT_AFTER_POLLS=1 run_test; then fail "unknown deployment states cannot prove empty completion"; fi
    no_mutation
    if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" RESOURCES_JSON="$bad" \
        CLEANUP_TIMEOUT_AFTER_POLLS=1 run_test; then fail "unknown resource states cannot prove empty completion"; fi
    no_mutation
done
lower_baseline="$(jq -c '.tags.rtcOpenaiCleanup = "{\"target\":28,\"accounts\":{},\"recording\":true,\"completed\":true}"' <<<"$GROUP_JSON")"
if ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$lower_baseline" QUOTA_START=29 \
    CLEANUP_TIMEOUT_AFTER_POLLS=1 run_test; then fail "empty inventory with elevated usage is not settled"; fi
no_mutation
grep -q '^az cognitiveservices usage list ' "$CALL_LOG" || fail "completed target case must compare usage"
grep -q '^cleanup poll timeout$' "$CALL_LOG" || fail "expire cleanup only after completing a poll"
jq -e '.tags.rtcOpenaiCleanup | fromjson | .checkingAccounts != true' "$GROUP_STATE" >/dev/null ||
    fail "poll timeout must not interrupt the provisional inventory state write"
ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=28 invoke_cleanup || fail "saved target allows empty settlement at 28/30"
grep -q '^az group delete ' "$CALL_LOG" || fail "delete after usage reaches the saved target"

unknown="$(jq -c '.tags.rtcOpenaiCleanup = "{\"target\":30,\"accounts\":{},\"recording\":true}"' <<<"$GROUP_JSON")"
for status in 124 137; do
    reset_test
    : >"$CALL_LOG"
    if ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 DEPLOY_FAIL=1 DEPLOY_EXIT="$status" record_deployment \
        >"$TEST_ROOT/output" 2>&1; then fail "timed-out deployment must fail"; fi
    if grep -q '^rad app delete ' "$CALL_LOG"; then fail "timeout must retain app through empty interval"; fi
    if ACTIVE_JSON='[]' DELETED_JSON='[]' CLEANUP_TIMEOUT_AFTER_POLLS=1 invoke_cleanup; then
        fail "fallback must retain unknown deployment through empty interval"
    fi
    no_mutation
    DELETED_JSON='[]' invoke_cleanup || fail "fallback must recover once the late account appears"
    grep -q '^az cognitiveservices account purge --name live ' "$CALL_LOG" || fail "purge late account"
done
reset_test
echo "$unknown" >"$GROUP_STATE"
: >"$CALL_LOG"
if ACTIVE_JSON='[]' DELETED_JSON='[]' bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true record \
    >"$TEST_ROOT/output" 2>&1; then fail "missing completion evidence must retain unknown empty run"; fi
no_mutation
large="$TEST_ROOT/deployments.json"
jq -n '[{properties:{provisioningState:"Failed"},metadata:("x" * 140000)}]' >"$large"
ACTIVE_JSON='[]' DELETED_JSON='[]' GROUP_JSON="$pending" DEPLOYMENTS_FILE="$large" run_test ||
    fail "settled empty run must accept deployment metadata above the per-argument limit"
reset_test
jq '.tags.rtcOpenaiCleanup |= (fromjson | .recording = false | tojson)' <<<"$pending" >"$GROUP_STATE"
ACTIVE_JSON='[]' DELETED_JSON='[]' bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true prepare \
    >"$TEST_ROOT/output" 2>&1 || fail "prepare another request after a completed deployment"
jq -e '.tags.rtcOpenaiCleanup | fromjson | .recording and (.completed == false)' "$GROUP_STATE" >/dev/null ||
    fail "a prior success must not prove completion of the next request"
if ACTIVE_JSON='[]' DELETED_JSON='[]' bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true record unknown \
    >"$TEST_ROOT/output" 2>&1; then fail "do not reuse a prior completion receipt"; fi

# Completion and observed names must survive the same interrupted write.
reset_test
: >"$CALL_LOG"
echo "$unknown" >"$GROUP_STATE"
if DELETED_JSON='[]' INTERRUPT_IDENTITY_WRITE=1 \
    bash "$REPO_ROOT/.github/scripts/cleanup-openai-accounts.sh" true record completed \
    >"$TEST_ROOT/output" 2>&1; then fail "simulate an interrupted identity-write response"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .completed and .accounts.live == false' \
    "$GROUP_STATE" >/dev/null || fail "first completed write must also contain the observed identity"
[[ "$(grep -c '^az tag update ' "$CALL_LOG")" == 1 ]] || fail "save completion and names atomically"
if ACTIVE_JSON='[]' DELETED_JSON='[]' CLEANUP_TIMEOUT_AFTER_POLLS=1 invoke_cleanup; then
    fail "fallback must wait for the observed identity despite empty inventories and baseline usage"
fi
no_mutation
recorded_tombstone="$(jq -c '[.[] | select(.name == "live")]' <<<"$ACTIVE_JSON")"
ACTIVE_JSON='[]' DELETED_JSON="$recorded_tombstone" invoke_cleanup ||
    fail "fallback must purge the interrupted write's recorded account"

# One pending request may discover its new or saved account during the final fallback.
for saved in false true; do
    late_state="$unknown"
    if [[ "$saved" == true ]]; then
        late_state="$(jq -c '.tags.rtcOpenaiCleanup |=
            (fromjson | .accounts.live = false | .recording = false | tojson)' <<<"$unknown")"
    fi
    ACTIVE_DELAY_READS=1 DELETED_JSON='[]' GROUP_JSON="$late_state" run_test ||
        fail "fallback must delete a late active account (saved=$saved) in the same invocation"
    grep -q '^az cognitiveservices account delete --name live ' "$CALL_LOG" || fail "delete late active account"
    grep -q '^az cognitiveservices account purge --name live ' "$CALL_LOG" || fail "purge late active account"
    jq -e '.tags.rtcOpenaiCleanup | fromjson | .target == 30 and .accounts.live' "$GROUP_STATE" >/dev/null ||
        fail "late capture must retain the saved quota target"
done
if ACTIVE_DELAY_READS=1 DELETED_JSON='[]' GROUP_JSON="$unknown" OWNERSHIP_LOST=1 run_test; then
    fail "late capture must recheck group ownership"
fi
no_mutation

# Do not send a second request that could be confused with the first account.
reset_test
: >"$CALL_LOG"
NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 record_deployment \
    >"$TEST_ROOT/output" 2>&1 || fail "first model entry"
if NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 DEPLOY_FAIL=1 DEPLOY_EXIT=124 \
    bash -c 'source "$1"; rtc_deploy_and_assert_test_app "$2" Radius.AI/models second /env default ""' \
    bash "$REPO_ROOT/.github/scripts/lib-recipe-test.sh" "$TEST_ROOT/app.bicep" \
    >>"$TEST_ROOT/output" 2>&1; then fail "second model entry must be rejected before sending"; fi
[[ "$(grep -c '^rad deploy ' "$CALL_LOG")" == 1 ]] || fail "second entry must not send a deployment"
grep -q 'Only one OpenAI model request' "$TEST_ROOT/output" || fail "explain the group request limit"
NO_ACTIVE_BEFORE_DEPLOY=1 DELETED_JSON='[]' QUOTA_START=28 invoke_cleanup ||
    fail "first account remains cleanable after rejecting the second request"

large_account="$TEST_ROOT/active-account.json"
jq 'map(.metadata = ("x" * 140000))' <<<"$ACTIVE_JSON" >"$large_account"
ACTIVE_FILE="$large_account" DELETED_JSON='[]' GROUP_JSON="$unknown" run_test ||
    fail "cleanup must reduce large account objects to names"

cat >"$TEST_ROOT/bin/date" <<'EOF'
#!/bin/bash
if [[ "${EXPIRE_SECOND_CHECK:-0}" == 1 && "$*" == '+%s' ]]; then
    reads="$(cat "$DATE_READS_FILE" 2>/dev/null || echo 0)"
    reads=$((reads + 1))
    echo "$reads" >"$DATE_READS_FILE"
    if ((reads >= 3)); then echo 2000; else echo 1000; fi
elif [[ -n "${CLOCK_FILE:-}" && "$*" == '+%s' ]]; then
    cat "$CLOCK_FILE"
else
    exec /usr/bin/date "$@"
fi
EOF
chmod +x "$TEST_ROOT/bin/date"
export DATE_READS_FILE="$TEST_ROOT/date-reads"
reset_test
: >"$CALL_LOG"
if NO_ACTIVE_BEFORE_DEPLOY=1 ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 EXPIRE_SECOND_CHECK=1 \
    RTC_TEST_PLATFORM=azure RTC_AZURE_TEST_STEP_DEADLINE_EPOCH=1800 record_deployment \
    >"$TEST_ROOT/output" 2>&1; then fail "expired second deadline check must fail the entry"; fi
grep -q 'budget exhausted before deployment' "$TEST_ROOT/output" || fail "exercise the deadline check"
[[ "$(cat "$DATE_READS_FILE")" == 3 ]] || fail "expire only the second deadline check"
if grep -q '^rad deploy ' "$CALL_LOG"; then fail "deadline failure must not deploy"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .recording == false and (.requested != true)' \
    "$GROUP_STATE" >/dev/null || fail "deadline rejection must leave no pending request"
ACTIVE_JSON='[]' DELETED_JSON='[]' USAGE_FAIL=1 invoke_cleanup ||
    fail "deadline failure before request must allow empty cleanup"

clock="$TEST_ROOT/clock"
echo 1000 >"$clock"
reset_test
: >"$CALL_LOG"
ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 CLOCK_FILE="$clock" SLOW_PREPARE=1 \
    RTC_TEST_PLATFORM=azure RTC_AZURE_TEST_STEP_DEADLINE_EPOCH=2500 record_deployment \
    >"$TEST_ROOT/output" 2>&1 || fail "slow prepare must leave a bounded deployment budget"
grep -q '^timeout --kill-after=5s 840s bash -c .*rtc_deploy_with_retry' "$CALL_LOG" ||
    fail "deployment timeout must use the clock after prepare and preserve the 600-second cleanup reserve"
grep -q '^timeout --kill-after=5s 90s bash .* true prepare' "$CALL_LOG" || fail "bound prepare"
grep -q '^timeout --kill-after=5s 90s bash .* true record' "$CALL_LOG" || fail "bound record"

echo 1000 >"$clock"
reset_test
: >"$CALL_LOG"
if ACTIVE_JSON='[]' DELETED_JSON='[]' QUOTA_START=29 CLOCK_FILE="$clock" \
    RTC_TEST_PLATFORM=azure RTC_AZURE_TEST_STEP_DEADLINE_EPOCH=1650 record_deployment \
    >"$TEST_ROOT/output" 2>&1; then fail "insufficient prepare budget must fail before marking pending"; fi
if grep -q '^rad deploy ' "$CALL_LOG"; then fail "insufficient helper budget must not deploy"; fi
jq -e '.tags.rtcOpenaiCleanup | fromjson | .recording == false and (.requested != true)' \
    "$GROUP_STATE" >/dev/null || fail "reserve both helper calls before marking pending"

reset_test
python3 - "$REPO_ROOT" <<'PY'
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import textwrap

workflow = (pathlib.Path(sys.argv[1]) / ".github/workflows/test-azure-openai.yaml").read_text()
step = workflow.split("- name: Create Azure Resource Group", 1)[1].split("- name:", 1)[0]
command = textwrap.dedent(step.split("        run: |\n", 1)[1])
guard = workflow.split("- name: Require the CI repository before provisioning", 1)[1].split("- name:", 1)[0]
guard = textwrap.dedent(guard.split("        run: |\n", 1)[1])
log = pathlib.Path(os.environ["CALL_LOG"])
for exists, read_fail, create_fail, location in (
    ("false", "0", "0", "westus3"), ("true", "0", "0", "westus3"),
    ("unknown", "0", "0", "westus3"), ("false", "1", "0", "westus3"),
    ("false", "0", "1", "westus3"), ("false", "0", "0", "West US 3"),
):
    log.write_text("")
    result = subprocess.run(
        ["bash", "-c", command], capture_output=True, text=True,
        env={**os.environ, "GROUP_EXISTS": exists, "EXISTS_FAIL": read_fail,
             "GROUP_CREATE_FAIL": create_fail, "AZURE_LOCATION": location},
    )
    allowed = exists == "false" and read_fail == "0" and location == "westus3"
    assert (result.returncode == 0) == (allowed and create_fail == "0"), result.stderr
    calls = log.read_text()
    assert ("az group create " in calls) == allowed, calls
    if allowed:
        for tag in ("rtcRepository=radius-project/resource-types-contrib", "rtcRunId=123",
                    "rtcRunAttempt=2", "rtcPurpose=azure-openai-test"):
            assert tag in calls, calls
log.write_text("")
result = subprocess.run(
    ["bash", "-c", guard + "\n" + command], capture_output=True, text=True,
    env={**os.environ, "GITHUB_REPOSITORY": "copy/resource-types-contrib", "GROUP_EXISTS": "false"},
)
assert result.returncode != 0 and not log.read_text(), "repository copy must fail before Azure provisioning"

cleanup = textwrap.dedent(workflow.split("- name: Release OpenAI capacity before leaving the slot", 1)[1].split(
    "\n  cleanup-openai-resources:", 1)[0].split("        run: |\n", 1)[1])
fallback = textwrap.dedent(workflow.split("- name: Confirm OpenAI purge, quota recovery, and resource-group deletion",
                                        1)[1].split("        run: |\n", 1)[1])
validate_attempt = workflow.split("- name: Validate OpenAI worker attempt", 1)[1].split("- name:", 1)[0]
validate_attempt = textwrap.dedent(validate_attempt.split("        run: |\n", 1)[1])
fallback = validate_attempt + '\necho azure-login >>"$CALL_LOG"\n' + fallback
for attempt, group, deleted, expected_success in (
    ("2", "rrttest-123-2-openai", "[]", True),
    ("2", "rrttest-123-2-openai", os.environ["DELETED_JSON"], False),
    ("", "rrttest-123--openai", "[]", False),
    ("", "rrttest-123-3-openai", "[]", False),
    ("2", "rrttest-123-3-openai", "[]", False),
    ("4", "rrttest-123-4-openai", "[]", False),
):
    log.write_text("")
    pathlib.Path(os.environ["CLOUD_LOG"]).write_text("")
    result = subprocess.run(
        ["bash", "-c", fallback], cwd=pathlib.Path(sys.argv[1]), capture_output=True, text=True,
        env={**os.environ, "GITHUB_RUN_ATTEMPT": "3", "RTC_OPENAI_WORKER_ATTEMPT": attempt,
             "AZURE_RESOURCE_GROUP": group, "RTC_OPENAI_RELEASE_CONFIRMED": "true",
             "GROUP_EXISTS": "false", "DELETED_JSON": deleted},
    )
    assert (result.returncode == 0) == expected_success, (attempt, group, result.stdout, result.stderr)
    if attempt == "2" and group == "rrttest-123-2-openai":
        assert "az group exists --name rrttest-123-2-openai " in log.read_text(), log.read_text()
    else:
        assert not log.read_text(), "unmatched attempt must fail before Azure access"

for owner_attempt in ("2", "3"):
    log.write_text("")
    pathlib.Path(os.environ["CLOUD_LOG"]).write_text("")
    group = json.loads(os.environ["GROUP_JSON"])
    group["tags"]["rtcRunAttempt"] = owner_attempt
    pathlib.Path(os.environ["GROUP_STATE"]).write_text(json.dumps(group))
    result = subprocess.run(
        ["bash", "-c", fallback], cwd=pathlib.Path(sys.argv[1]), capture_output=True, text=True,
        env={**os.environ, "GITHUB_RUN_ATTEMPT": "3", "RTC_OPENAI_WORKER_ATTEMPT": "2",
             "GROUP_EXISTS": "true", "ACTIVE_JSON": "[]", "DELETED_JSON": "[]"},
    )
    assert (result.returncode == 0) == (owner_attempt == "2"), (result.stdout, result.stderr)
    assert ("az group delete " in log.read_text()) == (owner_attempt == "2"), log.read_text()

# A matching current-attempt group cannot identify a worker whose output was lost.
log.write_text("")
pathlib.Path(os.environ["CLOUD_LOG"]).write_text("")
group = json.loads(os.environ["GROUP_JSON"])
group["id"] = group["id"].replace("rrttest-123-2-openai", "rrttest-123-3-openai")
group["tags"]["rtcRunAttempt"] = "3"
pathlib.Path(os.environ["GROUP_STATE"]).write_text(json.dumps(group))
result = subprocess.run(
    ["bash", "-c", fallback], cwd=pathlib.Path(sys.argv[1]), capture_output=True, text=True,
    env={**os.environ, "GITHUB_RUN_ATTEMPT": "3", "RTC_OPENAI_WORKER_ATTEMPT": "",
         "AZURE_RESOURCE_GROUP": "rrttest-123-3-openai", "GROUP_EXISTS": "true",
         "ACTIVE_JSON": "[]", "DELETED_JSON": "[]"},
)
assert result.returncode != 0 and not log.read_text(), "missing worker attempt must not guess current group"

with tempfile.TemporaryDirectory(prefix="rtc-approved-head-") as directory:
    checkout = pathlib.Path(directory)
    old_wrapper = checkout / ".github/scripts/cleanup-azure-resources.sh"
    old_wrapper.parent.mkdir(parents=True)
    old_wrapper.write_text('#!/bin/bash\necho old-wrapper >>"$CALL_LOG"\naz group delete --name "$AZURE_RESOURCE_GROUP" --yes\n')
    recipe = checkout / "AI/models/test/app.bicep"
    recipe.parent.mkdir(parents=True)
    recipe.write_text("// approved PR head recipe\n")
    log.write_text("")
    pathlib.Path(os.environ["CLOUD_LOG"]).write_text("")
    group = json.loads(os.environ["GROUP_JSON"])
    group["tags"]["rtcOpenaiCleanup"] = '{"target":28,"accounts":{},"recording":true}'
    pathlib.Path(os.environ["GROUP_STATE"]).write_text(json.dumps(group))
    result = subprocess.run(
        ["bash", "-c", cleanup], cwd=checkout, capture_output=True, text=True,
        env={**os.environ, "RTC_OPENAI_SCRIPTS_DIR": str(pathlib.Path(sys.argv[1]) / ".github/scripts"),
             "GITHUB_OUTPUT": str(checkout / "outputs")},
    )
    assert result.returncode == 0, (result.stdout, result.stderr)
    calls = log.read_text()
    assert "old-wrapper" not in calls and "account purge --name soft" in calls, calls
    assert recipe.read_text() == "// approved PR head recipe\n", "keep approved recipe sources intact"
    recipe.write_text("param applicationName string\n")

    tools = checkout / ".openai-workflow/.github/scripts"
    shutil.copytree(pathlib.Path(sys.argv[1]) / ".github/scripts", tools)
    head_scripts = checkout / ".github/scripts"
    for name in ("lib-recipe-packs.sh", "lib-namespaces.sh", "lib-recipe-platform-filter.sh"):
        shutil.copy2(tools / name, head_scripts / name)
    library = head_scripts / "lib-recipe-packs.sh"
    library.write_text(library.read_text().replace(
        "aws-eks)", "future-aws)").replace("azure-aks | azure-aci)", "future-azure)"))
    for pack_id in ("future-azure", "future-aws"):
        pack = checkout / "recipe-packs" / pack_id / "main.bicep"
        pack.parent.mkdir(parents=True)
        pack.write_text("""resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'future-pack'
  properties: {
    recipes: {
      'Radius.AI/models': {
        kind: 'bicep'
        source: 'example.com/model:1'
      }
    }
  }
}
""")
    # Keep the driver and recording library pinned, but isolate unrelated CLI setup.
    (tools / "test-recipe-pack-entry.sh").write_text("""#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/lib-recipe-test.sh"
rtc_deploy_and_assert_test_app "$1/test/app.bicep" Radius.AI/models openai /env default ""
""")
    (tools / "test-recipe-pack-entry.sh").chmod(0o755)
    (head_scripts / "cleanup-openai-accounts.sh").write_text(
        '#!/bin/bash\necho unpinned-recording >>"$CALL_LOG"\nexit 99\n')
    (head_scripts / "lib-recipe-test.sh").write_text("exit 99\n")
    log.write_text("")
    pathlib.Path(os.environ["CLOUD_LOG"]).write_text("")
    pathlib.Path(os.environ["GROUP_STATE"]).write_text(os.environ["GROUP_JSON"])
    env = {**os.environ, "RTC_REPO_ROOT": str(checkout),
           "RTC_OPENAI_TEST_SCOPE": "only",
           "RTC_RECIPE_PACK_LIBRARY": str(library),
           "NO_ACTIVE_BEFORE_DEPLOY": "1", "DELETED_JSON": "[]", "QUOTA_START": "28"}
    begin = subprocess.run(["bash", str(tools / "cleanup-openai-accounts.sh"), "true", "begin"],
                           env=env, capture_output=True, text=True)
    assert begin.returncode == 0, (begin.stdout, begin.stderr)
    result = subprocess.run(["bash", str(tools / "test-all-recipe-pack-entries.sh"),
                             "azure", "default", "default"],
                            cwd=checkout, env=env, capture_output=True, text=True)
    assert result.returncode == 0, (result.stdout, result.stderr)
    assert "AI/models (from pack 'future-azure')" in result.stdout, result.stdout
    assert "from pack 'future-aws'" not in result.stdout, result.stdout
    calls = log.read_text()
    assert "unpinned-recording" not in calls, calls
    assert 'true record completed' in calls and "az tag update " in calls, calls

    log.write_text("")
    pathlib.Path(os.environ["CLOUD_LOG"]).write_text("")
    pathlib.Path(os.environ["GROUP_STATE"]).write_text(os.environ["GROUP_JSON"])
    begin = subprocess.run(["bash", str(tools / "cleanup-openai-accounts.sh"), "true", "begin"],
                           env=env, capture_output=True, text=True)
    assert begin.returncode == 0, (begin.stdout, begin.stderr)
    result = subprocess.run(["bash", str(tools / "test-all-recipe-pack-entries.sh"),
                             "azure", "default", "default"],
                            cwd=checkout, env={**env, "ENV_UPDATE_FAIL": "1"},
                            capture_output=True, text=True)
    assert result.returncode != 0, "activation failure must fail the test"
    calls = log.read_text()
    assert "rad env update " in calls and "rad deploy " not in calls, calls
    cleanup_result = subprocess.run(["bash", str(tools / "cleanup-azure-resources.sh")],
                                    cwd=checkout, env={**env, "USAGE_FAIL": "1"},
                                    capture_output=True, text=True)
    assert cleanup_result.returncode == 0, (cleanup_result.stdout, cleanup_result.stderr)
    assert "az group delete " in log.read_text(), "activation failure must allow group cleanup"
PY

echo "OpenAI cleanup tests passed"
