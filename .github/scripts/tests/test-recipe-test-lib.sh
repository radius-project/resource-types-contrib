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

# Unit tests for lib-recipe-test.sh. Uses fake rad/kubectl stand-ins on
# PATH (no live cluster) to exercise environment resolution and the
# deploy/assert/cleanup flow shared by test-recipe.sh and
# test-direct-module-recipe.sh.

set -euo pipefail

command -v jq >/dev/null || { echo "Error: jq is required for these tests." >&2; exit 1; }
REAL_SLEEP="$(command -v sleep)"
export REAL_SLEEP

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rtc-recipe-test-lib-tests-XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

MOCK_BIN="$TEST_ROOT/bin"
mkdir -p "$MOCK_BIN"
CALL_LOG="$TEST_ROOT/calls.log"

cat >"$MOCK_BIN/rad" <<'EOF'
#!/bin/bash
echo "rad $*" >>"$CALL_LOG"
case "$1 $2" in
    "workspace switch")
        exit "${WORKSPACE_EXIT_CODE:-0}"
        ;;
    "env show")
        if [[ "${ENV_SHOW_FAIL:-}" == "1" ]]; then
            exit 1
        fi
        if [[ -n "${ENV_JSON:-}" ]]; then
            echo "$ENV_JSON"
        else
            echo "{\"id\":\"/planes/radius/local/resourceGroups/default/providers/Applications.Core/environments/${3:-default}\",\"properties\":{\"providers\":{\"kubernetes\":{\"namespace\":\"${ENV_NAMESPACE:-default-ns}\"}}}}"
        fi
        ;;
    "deploy "*)
        if [[ -n "${EXPECTED_POSTGRES_HARNESS_DIRECTORY:-}" &&
            "$(cd "$(dirname "$2")" && pwd)" != "$EXPECTED_POSTGRES_HARNESS_DIRECTORY" ]]; then
            echo 'Error BCP204: Extension "radius" is not recognized outside the source configuration.' >&2
            exit 1
        fi
        deploy_attempt=$(grep -c '^rad deploy ' "$CALL_LOG")
        deploy_exit_code="${DEPLOY_EXIT_CODE:-0}"
        if (( deploy_attempt <= ${DEPLOY_FAILURES:-0} )); then
            deploy_exit_code=1
        fi
        if [[ "$deploy_exit_code" -ne 0 ]]; then
            if [[ "$deploy_attempt" -gt 1 && -n "${DEPLOY_ERROR_AFTER_FIRST:-}" ]]; then
                printf '%s\n' "$DEPLOY_ERROR_AFTER_FIRST" >&2
            else
                printf '%s\n' "${DEPLOY_ERROR:-}" >&2
            fi
        fi
        exit "$deploy_exit_code"
        ;;
    "resource show")
        # Used by the containers/postgresql assertion helpers.
        case "$3" in
            "Radius.Compute/containers")
                if [[ "$4" == web || "$4" == worker ]] && [[ -n "${ACA_HOSTS_JSON:-}" ]]; then
                    jq -c --arg name "$4" '{properties: {hosts: .[$name]}}' <<<"$ACA_HOSTS_JSON"
                    exit 0
                fi
                if [[ -n "${CONTAINERS_JSON:-}" ]]; then
                    echo "$CONTAINERS_JSON"
                    exit 0
                fi
                if [[ "$4" == "myApp" ]]; then
                    echo '{"properties":{"hosts":{"orderProcessor":"host-a"}}}'
                else
                    echo "{\"properties\":{\"hosts\":{\"simple\":\"${PEER_HOST:-host-b}\"}}}"
                fi
                ;;
            "Radius.Compute/routes")
                if [[ -n "${ROUTES_JSON:-}" ]]; then
                    echo "$ROUTES_JSON"
                else
                    echo '{"properties":{"listener":{"hostname":"route.example.invalid"}}}'
                fi
                ;;
            "Radius.Data/postgreSqlDatabases")
                if [[ -n "${POSTGRES_JSON:-}" ]]; then
                    echo "$POSTGRES_JSON"
                else
                    echo '{"properties":{"host":"pg-host","port":5432,"database":"appdb"}}'
                fi
                ;;
        esac
        ;;
    "resource list")
        printf '%s\n' "${RESOURCE_LIST_JSON:-[]}"
        ;;
    "app delete")
        if [[ -n "${APP_DELETE_DELAY_SECONDS:-}" ]]; then
            sleep "$APP_DELETE_DELAY_SECONDS"
        fi
        if [[ "${APP_DELETE_FAILED_RECIPE_REQUIRES_FORCE:-0}" == 1 ]] &&
            grep -q '^rad deploy ' "$CALL_LOG" &&
            [[ "$(grep -c '^rad deploy ' "$CALL_LOG")" == 1 && " $* " != *" --force "* ]]; then
            echo "RecipeCleanupInventoryUnavailable: delete again with force" >&2
            exit 1
        fi
        [[ -n "${APP_DELETE_OUTPUT:-}" ]] && echo "$APP_DELETE_OUTPUT" >&2
        exit "${APP_DELETE_EXIT_CODE:-0}"
        ;;
esac
EOF
chmod +x "$MOCK_BIN/rad"

cat >"$MOCK_BIN/kubectl" <<'EOF'
#!/bin/bash
echo "kubectl $*" >>"$CALL_LOG"
if [[ "$1" == "wait" && -n "${KUBECTL_WAIT_EXIT_CODE:-}" ]]; then
    exit "$KUBECTL_WAIT_EXIT_CODE"
fi
if [[ "$1" == "get" ]]; then
    printf '%s' "${KUBECTL_GET_OUTPUT:-}"
fi
if [[ "$1" == exec ]]; then
    # Real kubectl reads stdin only when asked to forward it with -i.
    case " $* " in *" -i "*) cat >/dev/null ;; esac
    exit "${KUBECTL_EXEC_EXIT_CODE:-0}"
fi
exit "${KUBECTL_EXIT_CODE:-0}"
EOF
chmod +x "$MOCK_BIN/kubectl"

cat >"$MOCK_BIN/az" <<'EOF'
#!/bin/bash
echo "az $*" >>"$CALL_LOG"
case "$1 $2" in
    "containerapp env")
        if [[ "$3" == show ]]; then
            jq -n --arg id "$MOCK_ACA_ENVIRONMENT_ID" \
                --arg state "${MOCK_ACA_ENVIRONMENT_STATE:-Succeeded}" \
                '{id: $id, properties: {provisioningState: $state}}'
        fi
        ;;
    "group show")
        printf '%s\n' "${AZ_GROUP_LOCATION:-centralus}"
        exit "${AZ_GROUP_SHOW_EXIT_CODE:-0}"
        ;;
    "resource list")
        if [[ "${AZ_RESOURCE_LIST_FAIL:-0}" == 1 ]]; then exit 1; fi
        if [[ -n "${AZ_RESOURCE_LIST_DELAY_SECONDS:-}" ]]; then sleep "$AZ_RESOURCE_LIST_DELAY_SECONDS"; fi
        if grep -q '^rad app delete' "$CALL_LOG"; then
            if [[ "${AZ_RESOURCE_LIST_AFTER_FAIL:-0}" == 1 ]]; then exit 1; fi
            after_calls=$(awk '/^rad app delete / { count=0 }
                /^az resource list / { count++ } END { print count }' "$CALL_LOG")
            if ((after_calls <= ${AZ_STALE_RESOURCE_LIST_COUNT:-0})); then
                printf '%s\n' "$AZ_STALE_RESOURCES"
            else
                printf '%s\n' "${AZ_RESOURCES_AFTER:-[]}"
            fi
        else
            echo '[]'
        fi
        ;;
    "lock list")
        lock_list_calls=0
        if [[ -f "$AZ_LOCK_STATE_FILE" ]]; then
            lock_list_calls="$(cat "$AZ_LOCK_STATE_FILE")"
        fi
        if [[ "$lock_list_calls" -eq 0 ]]; then
            printf '%s\n' "${AZ_LOCKS_BEFORE:-}"
        else
            printf '%s\n' "${AZ_LOCKS_AFTER:-}"
        fi
        echo $((lock_list_calls + 1)) >"$AZ_LOCK_STATE_FILE"
        ;;
    "lock delete")
        if [[ "${AZ_LOCK_DELETE_EXIT_CODE:-0}" -ne 0 ]]; then
            echo "AuthorizationFailed: Microsoft.Authorization/locks/delete is not allowed." >&2
            exit "$AZ_LOCK_DELETE_EXIT_CODE"
        fi
        ;;
esac
EOF
chmod +x "$MOCK_BIN/az"

# The ACA route assertion reads each path's marker and status. CURL_SWAP_MARKERS
# serves both paths from one app, CURL_STATUS replaces 200, and CURL_FAIL=1
# fails the request like a transport error.
cat >"$MOCK_BIN/curl" <<'EOF'
#!/bin/bash
echo "curl $*" >>"$CALL_LOG"
if [[ "${CURL_FAIL:-0}" == 1 ]]; then echo "curl: (6) Could not resolve host" >&2; exit 6; fi
url="${*: -1}"
if [[ "$url" == */b && "${CURL_SWAP_MARKERS:-0}" != 1 ]]; then echo -n marker-b; else echo -n marker-a; fi
printf '\n%s' "${CURL_STATUS:-200}"
EOF
chmod +x "$MOCK_BIN/curl"

cat >"$MOCK_BIN/openssl" <<'EOF'
#!/bin/bash
echo "mock-generated-password"
EOF
chmod +x "$MOCK_BIN/openssl"

cat >"$MOCK_BIN/sleep" <<'EOF'
#!/bin/bash
echo "sleep $*" >>"$CALL_LOG"
case "$*" in
    5|10|20) ;;
    *) exec "$REAL_SLEEP" "$@" ;;
esac
EOF
chmod +x "$MOCK_BIN/sleep"

run_lib() {
    (
        # shellcheck disable=SC2030 # PATH is intentionally scoped to this fixture subshell.
        export PATH="$MOCK_BIN:$PATH"
        export CALL_LOG
        unset RTC_LIB_RECIPE_TEST_SOURCED
        # shellcheck source=/dev/null
        source "$REPO_ROOT/.github/scripts/lib-recipe-test.sh"
        "$@"
    )
}

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    [[ "$expected" == "$actual" ]] || fail "$label: expected [$expected] got [$actual]"
}

# rtc_resolve_environment_path returns "<path>\t<namespace>" on success.
: >"$CALL_LOG"
actual="$(ENV_NAMESPACE="my-ns" run_lib rtc_resolve_environment_path myenv myws)"
expected=$'/planes/radius/local/resourceGroups/default/providers/Applications.Core/environments/myenv\tmy-ns'
assert_eq "$expected" "$actual" "rtc_resolve_environment_path success"

# rtc_resolve_environment_path surfaces a failure from `rad env show`.
if ENV_SHOW_FAIL=1 run_lib rtc_resolve_environment_path myenv myws >/dev/null 2>&1; then
    fail "rtc_resolve_environment_path should fail when rad env show fails"
fi

# rtc_cleanup_kubernetes_resources is a no-op for an empty namespace, and
# invokes kubectl delete for each resource kind otherwise.
: >"$CALL_LOG"
run_lib rtc_cleanup_kubernetes_resources "" testapp
[[ -s "$CALL_LOG" ]] && fail "rtc_cleanup_kubernetes_resources should not call kubectl for an empty namespace"

: >"$CALL_LOG"
run_lib rtc_cleanup_kubernetes_resources "my-ns" testapp
kubectl_calls="$(grep -c '^kubectl delete' "$CALL_LOG" || true)"
assert_eq "3" "$kubectl_calls" "rtc_cleanup_kubernetes_resources kubectl delete call count"
grep -q -- '-l radapp.io/application=testapp -n my-ns' "$CALL_LOG" ||
    fail "cleanup must select only the test app"
if grep -q -- '--all' "$CALL_LOG"; then
    fail "cleanup must not delete shared namespace resources"
fi

# rtc_assert_recipe_result dispatches to the containers-specific assertion
# and detects two distinct hosts as success.
run_lib rtc_assert_recipe_result "Radius.Compute/containers" testapp myws >/dev/null \
    || fail "rtc_assert_recipe_result should pass when containers hosts differ"

# ... and to the postgresql-specific assertion.
run_lib rtc_assert_recipe_result "Radius.Data/postgreSqlDatabases" testapp myws >/dev/null \
    || fail "rtc_assert_recipe_result should pass for a valid postgresql result"

if PEER_HOST=host-a run_lib rtc_assert_recipe_result "Radius.Compute/containers" testapp myws >/dev/null; then
    fail "equal container hosts must fail"
fi
for invalid_result in \
    '{"properties":{}}' \
    '{"properties":{"hosts":{}}}' \
    '{"properties":{"hosts":{"orderProcessor":"","simple":""}}}'; do
    if CONTAINERS_JSON="$invalid_result" run_lib rtc_assert_recipe_result "Radius.Compute/containers" testapp myws >/dev/null; then
        fail "missing or empty container hosts must fail"
    fi
done
aca_web_host=ca-abc123.internal.blue-1.eastus2.azurecontainerapps.io
ACA_HOSTS_JSON="{\"web\":{\"web\":\"$aca_web_host\"},\"worker\":{}}" RTC_TEST_PLATFORM=azure-aca \
    run_lib rtc_assert_recipe_result "Radius.Compute/containers" testapp myws >/dev/null ||
    fail "ACA containers assertion should accept an internal web host and a headless worker"
for invalid_result in \
    "{\"web\":{\"web\":\"10.0.0.4\"},\"worker\":{}}" \
    "{\"web\":{},\"worker\":{}}" \
    "{\"web\":{\"web\":\"$aca_web_host\"},\"worker\":{\"worker\":\"$aca_web_host\"}}"; do
    if ACA_HOSTS_JSON="$invalid_result" RTC_TEST_PLATFORM=azure-aca \
        run_lib rtc_assert_recipe_result "Radius.Compute/containers" testapp myws >/dev/null; then
        fail "ACA containers assertion must reject $invalid_result"
    fi
done
: >"$CALL_LOG"
RTC_TEST_PLATFORM=azure-aca run_lib rtc_assert_recipe_result "Radius.Compute/routes" testapp myws >/dev/null ||
    fail "ACA routes assertion should accept a route serving / and /b from different apps"
grep -Fxq "curl -sS --max-time 10 -w \\n%{http_code} https://route.example.invalid/b" "$CALL_LOG" ||
    fail "ACA routes assertion must request /b on the route hostname"
if CURL_SWAP_MARKERS=1 RTC_TEST_PLATFORM=azure-aca \
    run_lib rtc_assert_recipe_result "Radius.Compute/routes" testapp myws >/dev/null; then
    fail "ACA routes assertion must fail when /b is not served by app b"
fi
: >"$CALL_LOG"
if CURL_STATUS=500 RTC_TEST_PLATFORM=azure-aca \
    run_lib rtc_assert_recipe_result "Radius.Compute/routes" testapp myws >"$TEST_ROOT/route.out" 2>&1; then
    fail "ACA routes assertion must fail when the route answers HTTP 500 with the marker"
fi
grep -q 'returned HTTP 500 with' "$TEST_ROOT/route.out" || fail "ACA routes assertion must report the HTTP status"
: >"$CALL_LOG"
if CURL_FAIL=1 RTC_TEST_PLATFORM=azure-aca \
    run_lib rtc_assert_recipe_result "Radius.Compute/routes" testapp myws >"$TEST_ROOT/route.out" 2>&1; then
    fail "ACA routes assertion must fail when the route is unreachable"
fi
grep -q 'Could not resolve host' "$TEST_ROOT/route.out" || fail "ACA routes assertion must keep curl's error"
grep -q 'returned HTTP unreachable' "$TEST_ROOT/route.out" || fail "ACA routes assertion must report an unreachable route"
if ROUTES_JSON='{"properties":{}}' RTC_TEST_PLATFORM=azure-aca \
    run_lib rtc_assert_recipe_result "Radius.Compute/routes" testapp myws >/dev/null; then
    fail "ACA routes assertion must require a listener hostname"
fi
for invalid_result in \
    '{"properties":{"host":"","port":5432,"database":"appdb"}}' \
    '{"properties":{"host":"pg","port":"5432","database":"appdb"}}' \
    '{"properties":{"host":"pg","port":5432,"database":"wrong"}}' \
    '{"properties":{"host":"pg","port":5432,"database":"appdb","secrets":{}}}'; do
    if POSTGRES_JSON="$invalid_result" run_lib rtc_assert_recipe_result "Radius.Data/postgreSqlDatabases" testapp myws >/dev/null; then
        fail "invalid PostgreSQL output must fail the real jq assertion"
    fi
done

if WORKSPACE_EXIT_CODE=1 run_lib rtc_ensure_workspace_context myws >/dev/null 2>&1; then
    fail "workspace errors must not be ignored"
fi
for invalid_env in '{}' '[]' 'not json'; do
    if ENV_JSON="$invalid_env" run_lib rtc_resolve_environment_path myenv myws >/dev/null 2>&1; then
        fail "invalid environment output must fail"
    fi
done
actual="$(ENV_JSON='[{"id":"/envs/array-env"}]' run_lib rtc_resolve_environment_path myenv myws)"
assert_eq $'/envs/array-env\t' "$actual" "array environment output"

# Dapr assertions wait for the runtime clients and need the namespace.
: >"$CALL_LOG"
run_lib rtc_assert_recipe_result "Radius.Dapr/stateStores" testapp myws my-ns >/dev/null \
    || fail "Dapr state store assertion should pass when the clients are ready"
grep -q -- 'kubectl wait deployment -n my-ns -l radapp.io/application=testapp --for=condition=Available' "$CALL_LOG" ||
    fail "Dapr assertion must wait for the test app deployments"
if grep -q -- 'kubectl exec' "$CALL_LOG"; then
    fail "only the configuration store assertion writes to Redis"
fi
if run_lib rtc_assert_recipe_result "Radius.Dapr/stateStores" testapp myws >/dev/null 2>&1; then
    fail "Dapr assertion must fail without a namespace"
fi
if KUBECTL_WAIT_EXIT_CODE=1 run_lib rtc_assert_recipe_result "Radius.Dapr/secretStores" testapp myws my-ns >/dev/null 2>&1; then
    fail "Dapr assertion must fail when a client does not become ready"
fi

# The secret store assertion gives get access to the allowed secret only, and
# deletes the access after the clients finish.
: >"$CALL_LOG"
run_lib rtc_assert_recipe_result "Radius.Dapr/secretStores" testapp myws my-ns >/dev/null \
    || fail "Dapr secret store assertion should pass"
grep -q -- 'kubectl create role dapr-secret-reader-testapp -n my-ns --verb=get --resource=secrets --resource-name=dapr-allowed-secret' "$CALL_LOG" ||
    fail "secret store assertion must give get access to the allowed secret only"
grep -q -- 'kubectl create rolebinding dapr-secret-reader-testapp -n my-ns --role=dapr-secret-reader-testapp --serviceaccount=my-ns:default' "$CALL_LOG" ||
    fail "secret store assertion must bind the Role to the default ServiceAccount"
tail -n 1 "$CALL_LOG" | grep -q -- 'kubectl delete rolebinding,role dapr-secret-reader-testapp -n my-ns' ||
    fail "secret store assertion must delete the Role and RoleBinding last"
: >"$CALL_LOG"
if KUBECTL_WAIT_EXIT_CODE=1 run_lib rtc_assert_recipe_result "Radius.Dapr/secretStores" testapp myws my-ns >/dev/null 2>&1; then
    fail "Dapr secret store assertion must fail when a client does not become ready"
fi
grep -q -- 'kubectl delete rolebinding,role dapr-secret-reader-testapp' "$CALL_LOG" ||
    fail "secret store assertion must delete the Role and RoleBinding after a failure"

# The configuration store assertion writes the expected value to Redis first.
: >"$CALL_LOG"
KUBECTL_GET_OUTPUT=daprconfig-abc run_lib rtc_assert_recipe_result "Radius.Dapr/configurationStores" testapp myws my-ns >/dev/null \
    || fail "Dapr configuration store assertion should pass"
grep -q -- "kubectl exec -n my-ns deployment/daprconfig-abc -- redis-cli SET radius-test-key dapr-config-ok||1" "$CALL_LOG" ||
    fail "configuration store assertion must write the test value"
exec_line="$(grep -n -- 'kubectl exec' "$CALL_LOG" | cut -d: -f1)"
client_wait_line="$(grep -n -- '-l radapp.io/application=testapp --for' "$CALL_LOG" | cut -d: -f1)"
(( exec_line < client_wait_line )) || fail "the test value must be written before the client wait"
if run_lib rtc_assert_recipe_result "Radius.Dapr/configurationStores" testapp myws my-ns >/dev/null 2>&1; then
    fail "configuration store assertion must fail when the Redis deployment is not found"
fi

# ... and is a no-op success for any other Resource Type.
run_lib rtc_assert_recipe_result "Radius.Data/somethingElse" testapp myws \
    || fail "rtc_assert_recipe_result should default to success for an unknown type"

# rtc_deploy_and_assert_test_app: successful deploy path cleans up the app
# and any leftover K8s resources, with no error.
TEST_APP_BICEP="$TEST_ROOT/app.bicep"
printf '%s\n' "param environment string" "param applicationName string" >"$TEST_APP_BICEP"
: >"$CALL_LOG"
DEPLOY_EXIT_CODE=0 run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" "rtc-test" "/envs/myenv" "myws" "my-ns" \
    || fail "rtc_deploy_and_assert_test_app should succeed when rad deploy succeeds"
grep -q '^rad app delete' "$CALL_LOG" || fail "rtc_deploy_and_assert_test_app should delete the app on success"
assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "successful deployment attempt count"
assert_app_name() {
    local deployed_name
    deployed_name="$(sed -nE 's/^rad deploy .*--parameters applicationName=([^ ]+).*/\1/p' "$CALL_LOG")"
    [[ -n "$deployed_name" ]] || fail "deployment must pass the applicationName parameter"
    grep -Fq -- "--application $deployed_name --workspace myws" "$CALL_LOG" || fail "CLI app must match the template parameter"
    grep -Fxq "rad app delete $deployed_name --workspace myws --yes" "$CALL_LOG" || fail "cleanup must delete the deployed app"
    grep -Fq -- "-l radapp.io/application=$deployed_name -n my-ns" "$CALL_LOG" || fail "cleanup selector must match the deployed app"
}
assert_app_name

# ... failed deploy path still cleans up, but returns non-zero.
: >"$CALL_LOG"
if DEPLOY_EXIT_CODE=1 run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" "rtc-test" "/envs/myenv" "myws" "my-ns" >/dev/null 2>&1; then
    fail "rtc_deploy_and_assert_test_app should fail when rad deploy fails"
fi
grep -q '^rad app delete' "$CALL_LOG" || fail "rtc_deploy_and_assert_test_app should still attempt app cleanup after a failed deploy"
assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "ordinary failure attempt count"
assert_app_name

PREEXISTING_LOCK="/subscriptions/sub/resourceGroups/rg/providers/Microsoft.Authorization/locks/existing"
NEW_LOCK="/subscriptions/sub/resourceGroups/rg/providers/Microsoft.Cache/redis/cache/providers/Microsoft.Authorization/locks/new"
UNRELATED_LOCK="/subscriptions/sub/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/unrelated/providers/Microsoft.Authorization/locks/new"
LOCK_INVENTORY_JSON="[{\"properties\":{\"status\":{\"outputResources\":[{\"id\":\"/planes/azure/azurecloud$NEW_LOCK\",\"localID\":\"lock\",\"radiusManaged\":true}]}}}]"
PREEXISTING_LOCK_INVENTORY_JSON="[{\"properties\":{\"status\":{\"outputResources\":[{\"id\":\"/planes/azure/azurecloud$PREEXISTING_LOCK\",\"localID\":\"lock\",\"radiusManaged\":true}]}}}]"
export AZ_LOCK_STATE_FILE="$TEST_ROOT/az-lock-state"

# The Azure Recipe Pack guard ignores locks that existed before the entry.
: >"$CALL_LOG"
rm -f "$AZ_LOCK_STATE_FILE"
AZURE_RESOURCE_GROUP=rg AZURE_SUBSCRIPTION_ID=sub RTC_AZURE_LOCK_GUARD=1 \
    AZ_LOCKS_BEFORE="$PREEXISTING_LOCK" AZ_LOCKS_AFTER="$PREEXISTING_LOCK" RESOURCE_LIST_JSON="$PREEXISTING_LOCK_INVENTORY_JSON" \
    run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" rtc-test /envs/myenv myws my-ns ||
    fail "pre-existing Azure locks must not fail the test"
if grep -q '^az lock delete' "$CALL_LOG"; then
    fail "pre-existing Azure locks must not be deleted"
fi

# A newly created lock that the test identity can delete does not cause a false failure.
: >"$CALL_LOG"
rm -f "$AZ_LOCK_STATE_FILE"
AZURE_RESOURCE_GROUP=rg AZURE_SUBSCRIPTION_ID=sub RTC_AZURE_LOCK_GUARD=1 \
    AZ_LOCKS_BEFORE="$PREEXISTING_LOCK" AZ_LOCKS_AFTER="$PREEXISTING_LOCK"$'\n'"$NEW_LOCK" \
    RESOURCE_LIST_JSON="$LOCK_INVENTORY_JSON" \
    run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" rtc-test /envs/myenv myws my-ns ||
    fail "a deletable new Azure lock must not fail the test"
grep -Fq "az lock delete --ids $NEW_LOCK --subscription sub" "$CALL_LOG" ||
    fail "the new Azure lock must be deleted"
grep -q '^rad app delete' "$CALL_LOG" ||
    fail "normal Radius app cleanup must continue after deleting the new lock"

# An undeletable new lock fails before the slow Radius app deletion path.
: >"$CALL_LOG"
rm -f "$AZ_LOCK_STATE_FILE"
if output=$(AZURE_RESOURCE_GROUP=rg AZURE_SUBSCRIPTION_ID=sub RTC_AZURE_LOCK_GUARD=1 \
    AZ_LOCKS_BEFORE="$PREEXISTING_LOCK" AZ_LOCKS_AFTER="$PREEXISTING_LOCK"$'\n'"$NEW_LOCK" \
    RESOURCE_LIST_JSON="$LOCK_INVENTORY_JSON" AZ_LOCK_DELETE_EXIT_CODE=1 run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" rtc-test /envs/myenv myws my-ns 2>&1); then
    fail "an undeletable new Azure lock must fail the test"
fi
grep -Fq "New Azure management lock could not be deleted: $NEW_LOCK" <<<"$output" ||
    fail "the failure must identify the new Azure lock"
grep -Fq "Affected Azure resource: ${NEW_LOCK%/providers/Microsoft.Authorization/locks/*}" <<<"$output" ||
    fail "the failure must identify the affected Azure resource"
grep -Fq "Microsoft.Authorization/locks/delete" <<<"$output" ||
    fail "the failure must name the required Azure permission"
if grep -q '^rad app delete' "$CALL_LOG"; then
    fail "the slow Radius app deletion path must not run while a new lock remains"
fi
bounded_cleanup_calls="$(grep -c '^kubectl delete .*--request-timeout=10s --wait=false$' "$CALL_LOG" || true)"
assert_eq "3" "$bounded_cleanup_calls" "undeletable lock bounded Kubernetes cleanup call count"

# A new lock outside the test application's Radius inventory remains untouched.
: >"$CALL_LOG"
rm -f "$AZ_LOCK_STATE_FILE"
AZURE_RESOURCE_GROUP=rg AZURE_SUBSCRIPTION_ID=sub RTC_AZURE_LOCK_GUARD=1 \
    AZ_LOCKS_BEFORE="" AZ_LOCKS_AFTER="$UNRELATED_LOCK" RESOURCE_LIST_JSON="[]" \
    run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" rtc-test /envs/myenv myws my-ns ||
    fail "an unrelated new Azure lock must not fail the test"
if grep -q '^az lock delete' "$CALL_LOG"; then
    fail "an unrelated new Azure lock must not be deleted"
fi
grep -q '^rad app delete' "$CALL_LOG" ||
    fail "normal Radius app cleanup must continue when an unrelated lock is ignored"

# Radius can record a lock output even when Azure does not list the lock.
: >"$CALL_LOG"
rm -f "$AZ_LOCK_STATE_FILE"
if output=$(AZURE_RESOURCE_GROUP=rg AZURE_SUBSCRIPTION_ID=sub RTC_AZURE_LOCK_GUARD=1 \
    AZ_LOCKS_BEFORE="" AZ_LOCKS_AFTER="" RESOURCE_LIST_JSON="$LOCK_INVENTORY_JSON" \
    RTC_AZURE_DIAGNOSTICS_DIR="$TEST_ROOT/lock-diagnostics" \
    run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" rtc-test /envs/myenv myws my-ns 2>&1); then
    fail "an inventory-only Azure lock must fail the test"
fi
grep -Fq "Radius recorded an Azure management lock that Azure did not list" <<<"$output" ||
    fail "the inventory-only failure must explain the Azure mismatch"
grep -Fq "Unexpected Radius output resource: $NEW_LOCK" <<<"$output" ||
    fail "the inventory-only failure must identify the lock"
if grep -q 'Grant the test identity' <<<"$output"; then
    fail "an inventory mismatch must not be reported as a permission failure"
fi
lock_report="$(find "$TEST_ROOT/lock-diagnostics" -name locks.json)"
jq -e --arg lock "$NEW_LOCK" '
    .azureLocksBefore == [] and .azureLocksAfter == [] and
    .radiusLockInventory == [$lock] and (.app | startswith("rtc-test-"))
' "$lock_report" >/dev/null || fail "inventory mismatch evidence must persist"
if grep -q '^rad app delete' "$CALL_LOG"; then
    fail "Radius app deletion must not run for an inventory-only lock"
fi

# Healthy Azure cleanup is not subject to a short harness timeout.
(
    : >"$CALL_LOG"
    if KUBECTL_EXIT_CODE=1 run_lib rtc_cleanup_kubernetes_resources_bounded my-ns testapp >/dev/null 2>&1; then
        fail "bounded Kubernetes cleanup failures must return failure"
    fi
    assert_eq 3 "$(grep -c '^kubectl delete ' "$CALL_LOG")" "bounded cleanup must attempt every kind"
)
: >"$CALL_LOG"
rm -f "$AZ_LOCK_STATE_FILE"
started_at="$(date +%s)"
AZURE_RESOURCE_GROUP=rg AZURE_SUBSCRIPTION_ID=sub RTC_AZURE_LOCK_GUARD=1 \
    AZ_LOCKS_BEFORE="" AZ_LOCKS_AFTER="" RESOURCE_LIST_JSON="[]" \
    APP_DELETE_DELAY_SECONDS=1 \
    run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/somethingElse" rtc-test /envs/myenv myws my-ns ||
    fail "a healthy delayed Azure cleanup must succeed"
elapsed=$(( $(date +%s) - started_at ))
[[ "$elapsed" -ge 1 ]] ||
    fail "the fixture must wait for the delayed Radius application deletion"
grep -q '^rad app delete' "$CALL_LOG" ||
    fail "healthy Azure cleanup must call Radius application deletion directly"
if grep -q '^timeout ' "$CALL_LOG"; then
    fail "healthy Azure cleanup must not use a short timeout"
fi

for failure in APP_DELETE_EXIT_CODE KUBECTL_EXIT_CODE; do
    if (
        export "$failure=1"
        run_lib rtc_deploy_and_assert_test_app \
            "$TEST_APP_BICEP" "Radius.Data/somethingElse" rtc-test /envs/myenv myws my-ns
    ) >/dev/null 2>&1; then
        fail "$failure must cause the test to fail"
    fi
done

: >"$CALL_LOG"
if POSTGRES_JSON='{"properties":{}}' run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" "Radius.Data/postgreSqlDatabases" rtc-test /envs/myenv myws my-ns >/dev/null; then
    fail "post-deploy assertion failure must fail the test"
fi
grep -q '^rad app delete' "$CALL_LOG" || fail "assertion failure must still clean up"
assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "assertion failure deployment attempt count"

# Nightly feature assertions must use the test client and retain shared cleanup.
for probe_status in 0 1; do
    : >"$CALL_LOG"
    status=0
    RTC_TEST_PLATFORM=azure RTC_POSTGRES_FEATURE_TESTS=1 KUBECTL_EXEC_EXIT_CODE="$probe_status" \
        KUBECTL_GET_OUTPUT='{"items":[{"metadata":{"name":"pg-feature-client"}}]}' \
        run_lib rtc_deploy_and_assert_test_app "$TEST_APP_BICEP" \
            Radius.Data/postgreSqlDatabases rtc-test /envs/myenv myws my-ns >/dev/null 2>&1 || status=$?
    assert_eq "$probe_status" "$status" "nightly feature probe failure propagation"
    feature_params_file="$(sed -nE 's/^rad deploy .*--parameters @([^ ]+).*/\1/p' "$CALL_LOG")"
    [[ -n "$feature_params_file" && -f "$feature_params_file" ]] ||
        fail "nightly deployment must pass a JSON parameter file for the feature fixture"
    jq -e '
        (.parameters.verifyFeatures.value | type == "boolean" and . == true) and
        (.parameters.verifyInitialization.value | type == "boolean" and . == true) and
        (.parameters.createExtensionsInInitSql.value | type == "boolean" and . == true)
    ' "$feature_params_file" >/dev/null ||
        fail "nightly feature parameter file must pass JSON boolean true values"
    if grep -qE -- '--parameters (verifyFeatures|verifyInitialization|createExtensionsInInitSql)=' "$CALL_LOG"; then
        fail "nightly deployment must not pass inline string boolean parameters"
    fi
    grep -q 'kubectl exec -i -n my-ns deployment/pg-feature-client -- sh -s -- azure true' "$CALL_LOG" ||
        fail "nightly assertions must query the real test client"
    grep -q '^rad app delete' "$CALL_LOG" || fail "feature failure must retain shared application cleanup"
done
for clients in '{"items":[]}' \
    '{"items":[{"metadata":{"name":"a"}},{"metadata":{"name":"b"}}]}'; do
    : >"$CALL_LOG"
    if RTC_TEST_PLATFORM=azure RTC_POSTGRES_FEATURE_TESTS=1 KUBECTL_GET_OUTPUT="$clients" \
        run_lib rtc_deploy_and_assert_test_app "$TEST_APP_BICEP" \
            Radius.Data/postgreSqlDatabases rtc-test /envs/myenv myws my-ns >/dev/null 2>&1; then
        fail "nightly feature checks need exactly one PostgreSQL client"
    fi
    if grep -q 'kubectl exec' "$CALL_LOG"; then fail "an ambiguous client must not run the probe"; fi
    grep -q '^rad app delete' "$CALL_LOG" || fail "client selection failure must retain cleanup"
done
: >"$CALL_LOG"
RTC_TEST_PLATFORM=azure run_lib rtc_deploy_and_assert_test_app "$TEST_APP_BICEP" \
    Radius.Data/postgreSqlDatabases rtc-test /envs/myenv myws my-ns >/dev/null
if grep -q 'azure-features\.parameters\.json\|verifyFeatures\|kubectl exec' "$CALL_LOG"; then
    fail "ordinary deployments must not enable nightly feature checks"
fi

: >"$CALL_LOG"
if CONTAINERS_JSON='{"properties":{}}' run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" Radius.Compute/containers rtc-test /envs/myenv myws my-ns >/dev/null; then
    fail "a deployed ACI recipe without hosts must fail the test"
fi
assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "missing hosts must not retry deployment"
assert_eq "1" "$(grep -c '^rad app delete ' "$CALL_LOG")" "missing hosts must clean up the application"
assert_app_name

# ... a template with a `password` parameter auto-generates one instead of
# passing a literal "password" placeholder through to `rad deploy`.
TEST_APP_WITH_PASSWORD="$TEST_ROOT/app-with-password.bicep"
printf '%s\n' "param applicationName string" "param password string" >"$TEST_APP_WITH_PASSWORD"
: >"$CALL_LOG"
DEPLOY_EXIT_CODE=0 run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_WITH_PASSWORD" "Radius.Data/somethingElse" "rtc-test" "/envs/myenv" "myws" "my-ns" >/dev/null \
    || fail "rtc_deploy_and_assert_test_app should succeed with an auto-generated password"
grep -Fq -- '--parameters password=Aa1!mock-generated-password' "$CALL_LOG" \
    || fail "rtc_deploy_and_assert_test_app should pass a generated password value to rad deploy"

# Retry only confirmed transient deployment and Terraform provider download failures.
TRANSIENT_DEPLOY_ERROR='Error: {"code":"ResourceDeploymentFailure","message":"System.IO.IOException: Connection reset by peer","target":"/subscriptions/test/resourceGroups/test/providers/Microsoft.KeyVault/vaults/test"}'
ACI_CONTAINER_TRANSITION_MESSAGE=$'Error(s) encountered during update of the Container Scale Set. Please see the individual errors below and take corrective actions. [\r\n  {\r\n    "ErrorCode": "AzureContainerInstance/ContainerGroupTransitioning",\r\n    "SampleErrorMessage": "The container group \'b08c0d27-2ab7-408e-a4bb-51d123603fdb\' is still transitioning, please retry later.",\r\n    "ExceptionType": "AciException",\r\n    "ErrorTargets": "b08c0d27-2ab7-408e-a4bb-51d123603fdb"\r\n  }\r\n]'
ACI_CONTAINER_TRANSITION_JSON="$(jq -cn --arg message "$ACI_CONTAINER_TRANSITION_MESSAGE" \
    '{code:"DeploymentFailed",details:[{
      code:"ResourceDeploymentFailure",target:"/planes/radius/local/resourceGroups/default/providers/Radius.Compute/containers/myApp",
      details:[{code:"RecipeDeploymentFailed",message:"failed to deploy recipe default of type Radius.Compute/containers",
        details:[{code:"DeploymentFailed",details:[{
          code:"ResourceDeploymentFailure",target:"/subscriptions/test/resourceGroups/test/providers/Microsoft.ContainerInstance/ngroups/ngroups-test",
          details:[{code:"AzureContainerInstance/ContainerGroupTransitioning",message:$message,target:"b08c0d27-2ab7-408e-a4bb-51d123603fdb"}]
        }]}]
      }]
    }]}')"
ACI_CONTAINER_TRANSITION_ERROR="Error: $ACI_CONTAINER_TRANSITION_JSON"
ACI_TRACE_ID=a5764c250e7cde5fa61b487e6664e48a
ACI_CONTAINER_TRANSITION_WITH_TRACE="$ACI_CONTAINER_TRANSITION_ERROR"$'\n\nTraceId:  '"$ACI_TRACE_ID"$'\n'
ACI_WRONG_TARGET_ERROR="Error: $(jq -cn --argjson error "$ACI_CONTAINER_TRANSITION_JSON" \
    '$error | .details[0].details[0].details[0].details[0].target |= sub("/ngroups/"; "/other/")')"
TERRAFORM_DOWNLOAD_ERROR='terraform init failure: exit status 1

Error: Failed to install provider

Error while installing hashicorp/kubernetes v3.4.0: releases.hashicorp.com:
Get
"https://releases.hashicorp.com/terraform-provider-kubernetes/3.4.0/terraform-provider-kubernetes_3.4.0_linux_amd64.zip":
read tcp 10.0.0.1:12345->10.0.0.2:443: read: connection reset by peer'
WRAPPED_TERRAFORM_ERROR="Deploying resources...
Error: $(jq -cn --arg message "$TERRAFORM_DOWNLOAD_ERROR" \
    '{code:"DeploymentFailed",details:[{code:"RecipeDeploymentFailed",message:$message}]}')"
DEPLOY_LOG_DIR="$TEST_ROOT/deploy-logs"
mkdir -p "$DEPLOY_LOG_DIR"
for deploy_error in "$TRANSIENT_DEPLOY_ERROR" "$TERRAFORM_DOWNLOAD_ERROR" "$WRAPPED_TERRAFORM_ERROR"; do
    for failures in 1 2 3; do
        : >"$CALL_LOG"
        retry_status=0
        TMPDIR="$DEPLOY_LOG_DIR" DEPLOY_FAILURES="$failures" DEPLOY_ERROR="$deploy_error" \
            run_lib rtc_deploy_and_assert_test_app \
            "$TEST_APP_WITH_PASSWORD" Radius.Security/secrets rtc-test /envs/myenv myws my-ns \
            --parameters location=test-location >"$TEST_ROOT/retry-output" 2>&1 || retry_status=$?
        if [[ "$failures" -lt 3 ]]; then
            assert_eq "0" "$retry_status" "transient failure recovery"
            expected_attempts=$((failures + 1))
        else
            [[ "$retry_status" -ne 0 ]] || fail "exhausted retries must fail"
            expected_attempts=3
        fi
        assert_eq "$expected_attempts" "$(grep -c '^rad deploy ' "$CALL_LOG")" "bounded deployment attempts"
        assert_eq "$((expected_attempts - 1))" "$(grep -c '^sleep ' "$CALL_LOG")" "retry delay count"
        grep -Fxq 'sleep 10' "$CALL_LOG" || fail "first retry must back off for 10 seconds"
        if [[ "$expected_attempts" -eq 3 ]]; then
            grep -Fxq 'sleep 20' "$CALL_LOG" || fail "second retry must back off for 20 seconds"
        fi
        assert_eq "1" "$(grep '^rad deploy ' "$CALL_LOG" | sort -u | wc -l | tr -d ' ')" \
            "retries must preserve all deployment arguments, including generated credentials"
        assert_eq "1" "$(grep -c '^rad app delete ' "$CALL_LOG")" "cleanup after retries"
        awk '/^rad app delete |^kubectl delete / { cleaned = 1 } /^rad deploy / && cleaned { exit 1 }' "$CALL_LOG" ||
            fail "cleanup must not run between deployment attempts"
        grep -Fiq 'connection reset by peer' "$TEST_ROOT/retry-output" || fail "deployment diagnostics must remain visible"
        grep -Fq 'attempt 2/3' "$TEST_ROOT/retry-output" || fail "retry must log the next attempt and limit"
        if [[ "$deploy_error" == "$TRANSIENT_DEPLOY_ERROR" ]]; then
            reason="Azure deployment connection reset"
        else
            reason="Terraform provider download connection reset"
        fi
        grep -Fq "$reason; retrying" "$TEST_ROOT/retry-output" || fail "retry must log the reason"
        [[ -z "$(find "$DEPLOY_LOG_DIR" -type f -print -quit)" ]] || fail "deployment transcripts must be removed"
    done
done

for deploy_error in "$ACI_CONTAINER_TRANSITION_ERROR" "$TRANSIENT_DEPLOY_ERROR" "$WRAPPED_TERRAFORM_ERROR"; do
    if [[ "$deploy_error" == "$ACI_CONTAINER_TRANSITION_ERROR" ]]; then
        reason="Azure Container Instance group is still transitioning"
    elif [[ "$deploy_error" == "$TRANSIENT_DEPLOY_ERROR" ]]; then
        reason="Azure deployment connection reset"
    else
        reason="Terraform provider download connection reset"
    fi
    for trace_line in "TraceId: $ACI_TRACE_ID" "TraceId:  $ACI_TRACE_ID" $'\tTraceId:\t'"${ACI_TRACE_ID^^}"$' \t\r'; do
        printf '%s\n\n%s\n' "$deploy_error" "$trace_line" >"$TEST_ROOT/retry-trace.log"
        assert_eq "$reason" \
            "$(run_lib rtc_deployment_retry_reason "$TEST_ROOT/retry-trace.log")" \
            "$reason with CLI trace metadata whitespace"
    done
done

for failures in 1 2 3; do
    : >"$CALL_LOG"
    retry_status=0
    DEPLOY_FAILURES="$failures" DEPLOY_ERROR="$ACI_CONTAINER_TRANSITION_WITH_TRACE" \
        run_lib rtc_deploy_and_assert_test_app \
        "$TEST_APP_WITH_PASSWORD" Radius.Compute/containers rtc-test /envs/myenv myws my-ns \
        >"$TEST_ROOT/retry-output" 2>&1 || retry_status=$?
    if [[ "$failures" -lt 3 ]]; then
        assert_eq "0" "$retry_status" "ACI transition recovery with CLI trace metadata"
        expected_attempts=$((failures + 1))
    else
        [[ "$retry_status" -ne 0 ]] || fail "exhausted ACI transition retries must fail"
        expected_attempts=3
    fi
    assert_eq "$expected_attempts" "$(grep -c '^rad deploy ' "$CALL_LOG")" "ACI transition retry attempts"
    assert_eq "$((expected_attempts - 1))" "$(grep -c '^sleep ' "$CALL_LOG")" "ACI transition delay count"
    grep -Fxq 'sleep 10' "$CALL_LOG" || fail "ACI transition first retry must wait 10 seconds"
    if [[ "$expected_attempts" -eq 3 ]]; then
        grep -Fxq 'sleep 20' "$CALL_LOG" || fail "ACI transition second retry must wait 20 seconds"
    fi
    assert_eq "1" "$(grep '^rad deploy ' "$CALL_LOG" | sort -u | wc -l | tr -d ' ')" \
        "ACI transition retries must preserve deployment arguments"
    assert_eq "1" "$(grep -c '^rad app delete ' "$CALL_LOG")" "ACI transition cleanup"
    awk '/^rad app delete |^kubectl delete / { cleaned = 1 } /^rad deploy / && cleaned { exit 1 }' "$CALL_LOG" ||
        fail "ACI transition cleanup must not run between attempts"
    grep -Fq 'Azure Container Instance group is still transitioning; retrying' "$TEST_ROOT/retry-output" ||
        fail "ACI transition retry must log its reason"
    grep -Fq "TraceId:  $ACI_TRACE_ID" "$TEST_ROOT/retry-output" ||
        fail "CLI trace metadata must remain visible"
done

for diagnostic in \
    "TraceId:$ACI_TRACE_ID" \
    "TraceId: ${ACI_TRACE_ID:1}" \
    "TraceId: ${ACI_TRACE_ID}0" \
    "TraceId: ${ACI_TRACE_ID:1}g" \
    "TraceId: $ACI_TRACE_ID AuthorizationFailed: access denied" \
    "TraceId: $ACI_TRACE_ID"$'\nAuthorizationFailed: access denied' \
    "TraceId: $ACI_TRACE_ID"$'\nUnknownDiagnostic: unclassified problem' \
    "TraceId: $ACI_TRACE_ID"$'\n{"code":"AuthorizationFailed","message":"access denied"}' \
    "TraceId: $ACI_TRACE_ID"$'\n{"message":"unclassified deployment failure"}'; do
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$ACI_CONTAINER_TRANSITION_ERROR"$'\n'"$diagnostic" \
        run_lib rtc_deploy_with_retry "$TEST_APP_BICEP" >"$TEST_ROOT/retry-output" 2>&1; then
        fail "ACI transition with invalid metadata or mixed failures must fail"
    fi
    assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "invalid or mixed ACI failure attempts: $diagnostic"
    grep -q '^sleep ' "$CALL_LOG" && fail "invalid or mixed ACI failures must not back off"
done

# Permanent diagnostics must not qualify even if a download reset is also present.
for permanent_error in \
    'Failed to query available provider packages: no available releases match the given constraints' \
    'Failed to install provider: checksum list has no SHA-256 hash' \
    'Failed to install provider: authentication signature from unknown issuer' \
    'Failed to install provider: 403 Forbidden' \
    'Invalid resource type'; do
    for deploy_error in "terraform init failure: exit status 1"$'\n\nError: '"$permanent_error" \
        "$TERRAFORM_DOWNLOAD_ERROR"$'\n\nError: '"$permanent_error"; do
        : >"$CALL_LOG"
        wrapped_error="$(jq -cn --arg message "$deploy_error" '{code:"RecipeDeploymentFailed",message:$message}')"
        if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$wrapped_error" run_lib rtc_deploy_with_retry \
            "$TEST_APP_BICEP" >"$TEST_ROOT/retry-output" 2>&1; then
            fail "permanent Terraform errors must fail"
        fi
        assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "permanent Terraform failure attempts"
        grep -q '^sleep ' "$CALL_LOG" && fail "permanent Terraform errors must not back off"
    done
done

for deploy_error in \
    "${TERRAFORM_DOWNLOAD_ERROR/terraform init failure/terraform apply failure}" \
    "${TERRAFORM_DOWNLOAD_ERROR/Failed to install provider/Failed to download module}" \
    "${TERRAFORM_DOWNLOAD_ERROR/releases.hashicorp.com/registry.example.com}" \
    "${TERRAFORM_DOWNLOAD_ERROR/connection reset by peer/403 Forbidden}" \
    "${TERRAFORM_DOWNLOAD_ERROR/connection reset by peer/checksum mismatch}" \
    "${TERRAFORM_DOWNLOAD_ERROR/connection reset by peer/signature verification failed}" \
    "${TERRAFORM_DOWNLOAD_ERROR/connection reset by peer/no available releases match the given constraints}" \
    "${TERRAFORM_DOWNLOAD_ERROR/connection reset by peer/i/o timeout}" \
    "$(jq -cn --arg message "$TERRAFORM_DOWNLOAD_ERROR" \
        '{code:"DeploymentFailed",details:[{code:"RecipeDeploymentFailed",message:$message},
        {code:"RecipeDeploymentFailed",message:"Invalid Terraform configuration"}]}')" \
    "$(jq -cn --arg message "$TERRAFORM_DOWNLOAD_ERROR" '{status:"Succeeded",message:$message}')" \
    '{"code":"RecipeDeploymentFailed","message":"terraform init failure: exit status 1\n\nError: Failed to install provider","details":[{"message":"connection reset by peer"}]}'; do
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$deploy_error" run_lib rtc_deploy_with_retry \
        "$TEST_APP_BICEP" >/dev/null 2>&1; then
        fail "unconfirmed Terraform download errors must fail"
    fi
    assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "unconfirmed Terraform failure attempts"
    grep -q '^sleep ' "$CALL_LOG" && fail "unconfirmed Terraform errors must not back off"
done

: >"$CALL_LOG"
retry_status=0
DEPLOY_EXIT_CODE=17 DEPLOY_ERROR="$WRAPPED_TERRAFORM_ERROR" run_lib rtc_deploy_with_retry \
    "$TEST_APP_BICEP" >/dev/null 2>&1 || retry_status=$?
assert_eq "17" "$retry_status" "retry exhaustion must preserve the deployment exit code"
assert_eq "3" "$(grep -c '^rad deploy ' "$CALL_LOG")" "Terraform exhaustion attempt count"

# A successful Azure operation must not qualify an unrelated failure for retries.
MIXED_DEPLOY_ERROR='Deployment operations:
{"status":"Succeeded","target":"/subscriptions/test/resourceGroups/test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/test"}
Error: {
  "code": "ResourceDeploymentFailure",
  "message": "Connection reset by peer",
  "target": "/planes/radius/local/resourceGroups/test/providers/Radius.Data/widgets/test"
}'

for deploy_error in \
    'InvalidTemplate: invalid property' \
    'AuthorizationFailed: access denied' \
    "$MIXED_DEPLOY_ERROR" \
    '{"code":"ResourceDeploymentFailure","message":"VaultAlreadyExists","target":"/subscriptions/test/resourceGroups/test/providers/Microsoft.KeyVault/vaults/test","details":[{"message":"Connection reset by peer"}]}' \
    '{"code":"ResourceDeploymentFailure","message":"VaultAlreadyExists","target":"/subscriptions/test/resourceGroups/test/providers/Microsoft.KeyVault/vaults/test"}' \
    "${ACI_CONTAINER_TRANSITION_ERROR/please retry later/transitioning failed}" \
    "$ACI_WRONG_TARGET_ERROR" \
    "$(jq -cn --argjson error "$ACI_CONTAINER_TRANSITION_JSON" \
        '{code:"DeploymentFailed",details:[$error,{code:"ResourceDeploymentFailure",message:"AuthorizationFailed: access denied"}]}')" \
    'Connection reset by peer' \
    "TraceId: $ACI_TRACE_ID" \
    '{"code":"ResourceDeploymentFailure","message":"Connection reset by peer","target":"/planes/radius/local/resourceGroups/test/providers/Radius.Data/widgets/test"}'; do
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$deploy_error"$'\nTraceId:  '"$ACI_TRACE_ID" run_lib rtc_deploy_and_assert_test_app \
        "$TEST_APP_BICEP" Radius.Security/secrets rtc-test /envs/myenv myws my-ns >/dev/null 2>&1; then
        fail "non-retryable errors must fail"
    fi
    assert_eq "1" "$(grep -c '^rad deploy ' "$CALL_LOG")" "non-retryable deployment attempt count"
    grep -q '^sleep ' "$CALL_LOG" && fail "non-retryable errors must not back off"
    grep -q '^rad app delete ' "$CALL_LOG" || fail "non-retryable failures must still clean up"
done

: >"$CALL_LOG"
DEPLOY_FAILURES=1 DEPLOY_ERROR='Deploying resources...
Error: {"code":"DeploymentFailed","details":[{
  "target": "/subscriptions/test/resourceGroups/test/providers/Microsoft.KeyVault/vaults/test",
  "message": "System.IO.IOException: Connection reset by peer (\"{transport}\")",
  "code": "ResourceDeploymentFailure",
  "details": []
}]}
Deployment failed.' run_lib rtc_deploy_with_retry "$TEST_APP_BICEP" >/dev/null 2>&1 ||
    fail "nested multiline Azure connection-reset errors must retry"
assert_eq "2" "$(grep -c '^rad deploy ' "$CALL_LOG")" "nested Azure failure attempt count"

for deploy_error in "$TRANSIENT_DEPLOY_ERROR" "$WRAPPED_TERRAFORM_ERROR"; do
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$deploy_error" DEPLOY_ERROR_AFTER_FIRST='InvalidTemplate: invalid property' \
        run_lib rtc_deploy_and_assert_test_app \
        "$TEST_APP_BICEP" Radius.Security/secrets rtc-test /envs/myenv myws my-ns >/dev/null 2>&1; then
        fail "permanent errors after a transient failure must fail"
    fi
    assert_eq "2" "$(grep -c '^rad deploy ' "$CALL_LOG")" "only the latest failure may trigger a retry"
done

: >"$CALL_LOG"
if APP_DELETE_EXIT_CODE=1 DEPLOY_FAILURES=1 DEPLOY_ERROR="$TRANSIENT_DEPLOY_ERROR" \
    run_lib rtc_deploy_and_assert_test_app \
    "$TEST_APP_BICEP" Radius.Security/secrets rtc-test /envs/myenv myws my-ns >/dev/null 2>&1; then
    fail "cleanup failures after recovery must still fail"
fi
assert_eq "2" "$(grep -c '^rad deploy ' "$CALL_LOG")" "cleanup must not trigger deployment retries"

# Exercise the real SQL Server template, not a fixture with fewer parameters.
: >"$CALL_LOG"
run_lib rtc_deploy_and_assert_test_app \
    "$REPO_ROOT/Data/sqlServerDatabases/test/app.bicep" "Radius.Data/sqlServerDatabases" rtc-test /envs/myenv myws my-ns >/dev/null ||
    fail "SQL Server test template must accept generated credentials"
grep -Fq -- '--parameters password=Aa1!mock-generated-password' "$CALL_LOG" ||
    fail "SQL Server must receive a generated password"
assert_app_name
grep -q "^param username string = 'radadmin'$" "$REPO_ROOT/Data/sqlServerDatabases/test/app.bicep" ||
    fail "SQL Server must provide a non-secret username default"
grep -A1 '^@secure()' "$REPO_ROOT/Data/sqlServerDatabases/test/app.bicep" | grep -q '^param password string$' ||
    fail "SQL Server password must remain secure"

# The containers template must encode the runner's plain-text password before
# passing it to a Secret entry marked as base64.
container_password_entry="$(awk '
    /^resource secret / { in_secret = 1 }
    in_secret && /^[[:space:]]*password: \{/ { in_password = 1; next }
    in_password && /^[[:space:]]*\}/ { exit }
    in_password { print }
' "$REPO_ROOT/Compute/containers/test/app.bicep")"
grep -qE '^[[:space:]]*value: base64\(password\)$' <<<"$container_password_entry" ||
    fail "containers test must base64-encode the generated password"
grep -qE "^[[:space:]]*encoding: 'base64'$" <<<"$container_password_entry" ||
    fail "containers test must retain base64 Secret coverage"

# Azure retains deleted Key Vault names, so each secrets test application must
# derive a short, valid resource name from its unique application name.
secrets_resource_name="$(awk '
    /^resource .*Radius.Security\/secrets@/ { in_secret = 1; next }
    in_secret && /^  name:/ { print; exit }
' "$REPO_ROOT/Security/secrets/test/app.bicep")"
[[ "$secrets_resource_name" == "  name: 'dbsecret-\${take(uniqueString(applicationName), 8)}'" ]] ||
    fail "secrets test resource name must use an 8-character applicationName hash"

echo 'param environment string' >"$TEST_ROOT/missing-application-name.bicep"
: >"$CALL_LOG"
if run_lib rtc_deploy_and_assert_test_app "$TEST_ROOT/missing-application-name.bicep" \
    Radius.Data/widgets rtc-test /envs/myenv myws my-ns >/dev/null 2>&1; then
    fail "templates without the applicationName contract must fail before deployment"
fi
[[ ! -s "$CALL_LOG" ]] || fail "invalid template must not deploy or delete an application"

# Guard all current test apps, including the types used only by per-recipe CI.
while IFS= read -r template; do
    grep -q '^param applicationName string' "$template" || fail "$template needs an applicationName parameter"
    awk '
        /^resource .*Radius.Core\/applications@/ { app = 1; next }
        app && /^  name:/ { if ($0 != "  name: applicationName") exit 1; found++; app = 0 }
        END { if (found != 1) exit 1 }
    ' "$template" || fail "$template must use applicationName for its application"
done < <(find "$REPO_ROOT/AI" "$REPO_ROOT/Compute" "$REPO_ROOT/Dapr" "$REPO_ROOT/Data" "$REPO_ROOT/Messaging" \
    "$REPO_ROOT/Security" "$REPO_ROOT/Storage" \( -path '*/test/app.bicep' -o -path '*/test/azure-aca/app.bicep' \) -type f)

# The existing per-recipe caller must preserve failure and cleanup behavior.
mkdir -p "$TEST_ROOT/Data/widgets/recipes/kubernetes/bicep" "$TEST_ROOT/Data/widgets/test"
touch "$TEST_ROOT/Data/widgets/recipes/kubernetes/bicep/main.bicep"
cp "$TEST_APP_BICEP" "$TEST_ROOT/Data/widgets/test/app.bicep"
run_recipe() {
    (
        cd "$TEST_ROOT"
        # shellcheck disable=SC2031 # This fixture creates a new subshell with the mock PATH.
        PATH="$MOCK_BIN:$PATH" CALL_LOG="$CALL_LOG" \
            bash "$REPO_ROOT/.github/scripts/test-recipe.sh" "Data/widgets/recipes/${1:-kubernetes}/bicep"
    )
}
run_recipe >/dev/null || fail "existing per-recipe success path failed"
: >"$CALL_LOG"
if DEPLOY_EXIT_CODE=1 run_recipe >/dev/null; then
    fail "existing per-recipe deploy failure must fail"
fi
grep -q '^rad app delete' "$CALL_LOG" || fail "per-recipe failure must still delete the test app"
if grep -q '^rad recipe ' "$CALL_LOG"; then
    fail "per-recipe failure must not call the removed 'rad recipe' command"
fi

mkdir -p "$TEST_ROOT/Data/widgets/recipes/azure-aca/bicep" "$TEST_ROOT/Data/widgets/test/azure-aca"
touch "$TEST_ROOT/Data/widgets/recipes/azure-aca/bicep/main.bicep"
cp "$TEST_APP_BICEP" "$TEST_ROOT/Data/widgets/test/azure-aca/app.bicep"
: >"$CALL_LOG"
run_recipe azure-aca >/dev/null || fail "ACA per-recipe success path failed"
grep -q '^rad deploy Data/widgets/test/azure-aca/app.bicep ' "$CALL_LOG" ||
    fail "ACA per-recipe tests must use the platform-specific app"
rm "$TEST_ROOT/Data/widgets/test/azure-aca/app.bicep"
: >"$CALL_LOG"
run_recipe azure-aca >/dev/null || fail "ACA per-recipe fallback failed"
grep -q '^rad deploy Data/widgets/test/app.bicep ' "$CALL_LOG" ||
    fail "ACA per-recipe tests must fall back to the shared app"

run_entry() {
    (
        cd "$TEST_ROOT"
        # shellcheck disable=SC2031 # This fixture sets PATH in its own subshell.
        PATH="$MOCK_BIN:$PATH" CALL_LOG="$CALL_LOG" RTC_TEST_PLATFORM="$1" \
            bash "$REPO_ROOT/.github/scripts/test-recipe-pack-entry.sh" Data/widgets myws myenv
    )
}
cp "$TEST_APP_BICEP" "$TEST_ROOT/Data/widgets/test/azure-aca/app.bicep"
for platform in azure-aca azure; do
    : >"$CALL_LOG"
    run_entry "$platform" >/dev/null || fail "$platform Recipe Pack entry success path failed"
    expected=Data/widgets/test/app.bicep
    [[ "$platform" != azure-aca ]] || expected=Data/widgets/test/azure-aca/app.bicep
    grep -q "^rad deploy $expected " "$CALL_LOG" ||
        fail "$platform Recipe Pack entries must deploy $expected"
done
rm "$TEST_ROOT/Data/widgets/test/azure-aca/app.bicep"

run_aca_environment() (
    # shellcheck disable=SC2031 # This fixture sets PATH in its own subshell.
    PATH="$MOCK_BIN:$PATH" CALL_LOG="$CALL_LOG" AZURE_SUBSCRIPTION_ID=sub \
        AZURE_RESOURCE_GROUP=test-rg AZURE_LOCATION=westus2 \
        MOCK_ACA_ENVIRONMENT_ID="$aca_environment_id" \
        bash "$REPO_ROOT/.github/scripts/aca-environment.sh" "$@"
)
aca_environment_id='/subscriptions/sub/resourceGroups/test-rg/providers/Microsoft.App/managedEnvironments/aca-test-env'
: >"$CALL_LOG"
assert_eq "$aca_environment_id" "$(run_aca_environment create)" "ACA environment ID"
run_aca_environment delete
aca_environment_scope='--name aca-test-env --resource-group test-rg --subscription sub'
grep -Fxq "az containerapp env create $aca_environment_scope --location westus2 --enable-workload-profiles true --logs-destination none --output none" "$CALL_LOG" ||
    fail "ACA must create a Consumption environment inside the run's resource group"
grep -Fxq "az containerapp env delete $aca_environment_scope --yes --output none" "$CALL_LOG" ||
    fail "ACA cleanup must use the same resource group and subscription"
if MOCK_ACA_ENVIRONMENT_STATE=Failed run_aca_environment create >/dev/null; then
    fail "ACA create must not return an ID for a failed environment"
fi

POSTGRES_CAPACITY_ERROR='Error: {"code":"DeploymentFailed","details":[{"code":"ResourceDeploymentFailure","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg","message":"{\"code\":\"SkuNotAvailable\",\"message\":\"capacity unavailable\"}"}]}'
POSTGRES_ACTUAL_ERROR='Error: {"code":"DeploymentFailed","details":[{"code":"ResourceDeploymentFailure","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg","details":[{"code":"SkuNotAvailable","message":"Specified SKU is not supported in this region. Please choose a different SKU."}]}]}'
POSTGRES_BICEP_WARNING='WARNING: The following experimental Bicep features have been enabled: OCI registry support. Experimental features should be enabled for testing purposes only, as there are no guarantees about the quality or stability of these features. Do not enable these settings for any production usage, or your production environment may be subject to breaking.'
POSTGRES_TEST_APP_BICEP="$REPO_ROOT/Data/postgreSqlDatabases/test/app.bicep"
cat >"$MOCK_BIN/timeout" <<'EOF'
#!/bin/bash
echo "timeout $*" >>"$CALL_LOG"
if [[ "${POSTGRES_DEPLOY_TIMEOUT:-0}" == 1 && " $* " == *" bash -c "* ]]; then exit 124; fi
exec /usr/bin/timeout "$@"
EOF
chmod +x "$MOCK_BIN/timeout"
run_postgres() {
    AZURE_RESOURCE_GROUP=rg RTC_TEST_PLATFORM=azure run_lib rtc_test_azure_postgresql_app \
        "$POSTGRES_TEST_APP_BICEP" /envs/myenv myws my-ns
}

RADIUS_PROGRESS="Building Data/mongoDatabases/test/app.bicep...
WARNING: Radius type compatibility is not verified.
    Configured Radius extension tag(s): latest
    CLI release: edge
    Target control-plane release: edge
    The Radius extension and control-plane versions can differ.
Deploying template 'app.bicep' ...
Deployment In Progress..."
for pure_error in "$WRAPPED_TERRAFORM_ERROR" "$TERRAFORM_DOWNLOAD_ERROR" "$TRANSIENT_DEPLOY_ERROR" "$POSTGRES_CAPACITY_ERROR"; do
    for diagnostic in \
        'AuthorizationFailed: access denied' \
        'InvalidTemplate: invalid property' \
        'UnknownDiagnostic: unclassified problem' \
        '(AuthorizationFailed): access denied' \
        'Forbidden: access denied' \
        'Unauthorized: access denied' \
        'Denied: access denied' \
        'RESOURCE_EXHAUSTED: quota reached' \
        'permission_denied: access denied' \
        'Something: unrecognized diagnostic' \
        'Status: Failed' \
        'Status: Unknown' \
        'WARNING: access denied' \
        'unknown failure during resource deployment'; do
        mixed_error="$pure_error"$'\n'"$diagnostic"
        printf '%s\n' "$mixed_error" >"$TEST_ROOT/bare-failure.log"
        for classifier in rtc_deployment_retry_reason rtc_has_postgresql_capacity_failure; do
            if run_lib "$classifier" "$TEST_ROOT/bare-failure.log" >/dev/null; then
                fail "$classifier must reject independent bare diagnostic: $diagnostic"
            fi
        done
        : >"$CALL_LOG"
        if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$mixed_error" run_postgres >/dev/null 2>&1; then
            fail "bare failure mixtures must fail PostgreSQL"
        fi
        assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "bare failure deployment attempts"
        if grep -q 'postgresSize=M' "$CALL_LOG"; then fail "bare failures must not change size"; fi
    done
    printf 'Deploying resources...\nLocation: westus3\nStatus: Running\nStatus: Accepted\nStatus: Succeeded\n%s\n' \
        "$pure_error" >"$TEST_ROOT/pure-error-progress.log"
    classifier=rtc_deployment_retry_reason
    [[ "$pure_error" != "$POSTGRES_CAPACITY_ERROR" ]] || classifier=rtc_has_postgresql_capacity_failure
    run_lib "$classifier" "$TEST_ROOT/pure-error-progress.log" >/dev/null ||
        fail "$classifier must preserve pure errors with benign progress"
    printf '%s\n%s\n' "$RADIUS_PROGRESS" "$pure_error" >"$TEST_ROOT/pure-error-progress.log"
    run_lib "$classifier" "$TEST_ROOT/pure-error-progress.log" >/dev/null ||
        fail "$classifier must preserve Radius compatibility warnings and progress"
    : >"$CALL_LOG"
    DEPLOY_FAILURES=1 DEPLOY_ERROR="$RADIUS_PROGRESS"$'\n'"$pure_error" \
        run_postgres >/dev/null 2>&1 || fail "pure errors with Radius progress must recover"
    assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "Radius progress recovery attempts"
done

for reset in \
    "$(jq -cn --arg message "$TERRAFORM_DOWNLOAD_ERROR" '{code:"RecipeDeploymentFailed",message:$message}')" \
    "${TRANSIENT_DEPLOY_ERROR#Error: }"; do
    for sibling in \
        '{"code":"AuthorizationFailed","message":"access denied"}' \
        '{"code":"ServerIsBusy","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg","message":"capacity unavailable"}' \
        '{"message":"unclassified deployment failure"}'; do
        mixed_error="$(jq -cn --argjson reset "$reset" --argjson sibling "$sibling" \
            '{code:"DeploymentFailed",details:[$reset,$sibling]}')"
        printf '%s\n' "$mixed_error" >"$TEST_ROOT/mixed-reset.log"
        if run_lib rtc_deployment_retry_reason "$TEST_ROOT/mixed-reset.log" >/dev/null; then
            fail "a reset plus an unrelated or unknown failure must not qualify for retry"
        fi
        : >"$CALL_LOG"
        if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$mixed_error" run_postgres >/dev/null 2>&1; then
            fail "mixed reset failures must fail PostgreSQL"
        fi
        assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "mixed reset deployment attempts"
        if grep -q 'postgresSize=M' "$CALL_LOG"; then fail "mixed resets must not change size"; fi
    done
    for prefix in Error ERROR error eRrOr fatal FaTaL failure fAiLuRe failed fAiLeD; do
        mixed_error="Error: $reset"$'\n'"$prefix: AuthorizationFailed: access denied"
        printf '%s\n' "$mixed_error" >"$TEST_ROOT/mixed-reset.log"
        if run_lib rtc_deployment_retry_reason "$TEST_ROOT/mixed-reset.log" >/dev/null; then
            fail "a reset plus a $prefix line must not qualify for retry"
        fi
        : >"$CALL_LOG"
        if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$mixed_error" run_postgres >/dev/null 2>&1; then
            fail "mixed plain reset failures must fail PostgreSQL"
        fi
        assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "mixed plain reset deployment attempts"
        if grep -q 'postgresSize=M' "$CALL_LOG"; then fail "mixed plain resets must not change size"; fi
    done
done

for mixed_error in \
    "$TERRAFORM_DOWNLOAD_ERROR"$'\nerror: AuthorizationFailed: access denied' \
    $'error: AuthorizationFailed: access denied\n'"$TERRAFORM_DOWNLOAD_ERROR"; do
    printf '%s\n' "$mixed_error" >"$TEST_ROOT/mixed-reset.log"
    if run_lib rtc_deployment_retry_reason "$TEST_ROOT/mixed-reset.log" >/dev/null; then
        fail "plain provider output must not hide an independent error"
    fi
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$mixed_error" run_postgres >/dev/null 2>&1; then
        fail "mixed plain provider errors must fail PostgreSQL"
    fi
    assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "mixed plain provider attempts"
done

for pure_reset in \
    "$(jq -cn --arg message "$TERRAFORM_DOWNLOAD_ERROR" \
        '{code:"DeploymentFailed",details:[{code:"RecipeDeploymentFailed",message:$message},{code:"RecipeDeploymentFailed",message:$message}]}')" \
    "$(jq -cn --arg message "$TERRAFORM_DOWNLOAD_ERROR"$'\n\n'"${TERRAFORM_DOWNLOAD_ERROR#*exit status 1}" \
        '{code:"RecipeDeploymentFailed",message:$message}')" \
    "$TRANSIENT_DEPLOY_ERROR"$'\n'"$WRAPPED_TERRAFORM_ERROR" \
    "$(jq -cn --argjson reset "${TRANSIENT_DEPLOY_ERROR#Error: }" \
        '{code:"DeploymentFailed",details:[$reset,$reset]}')" \
    "$(jq -cn --arg message "${TRANSIENT_DEPLOY_ERROR#Error: }" \
        '{code:"RecipeDeploymentFailed",message:$message}')" \
    $'{"status":"Succeeded","message":"Resource deployment complete"}\n'"$WRAPPED_TERRAFORM_ERROR"; do
    : >"$CALL_LOG"
    DEPLOY_FAILURES=1 DEPLOY_ERROR="Deploying resources..."$'\n'"$pure_reset"$'\n''Deployment failed.' \
        run_postgres >/dev/null || fail "pure reset diagnostics with progress must still retry"
    assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "pure reset diagnostic attempts"
    assert_eq 1 "$(grep '^rad deploy ' "$CALL_LOG" | sort -u | wc -l | tr -d ' ')" \
        "pure resets must preserve the deployment arguments"
done

: >"$CALL_LOG"
DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" run_postgres >/dev/null ||
    fail "PostgreSQL deploy-time capacity loss must recover"
assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "PostgreSQL recovery attempts"
grep -q -- '--parameters postgresSize=S' "$CALL_LOG" || fail "first deployment must use S"
grep -q -- '--parameters postgresSize=M' "$CALL_LOG" || fail "recovery must use M"
assert_eq 2 "$(grep '^rad deploy ' "$CALL_LOG" | sed -E 's/.*applicationName=([^ ]+).*/\1/' | sort -u | wc -l | tr -d ' ')" \
    "recovery application names must be distinct"
awk '/^rad app delete / { cleaned++ } /^az resource list / { snapshots++ }
    /^rad deploy / { attempts++; if (attempts == 2 && (cleaned != 1 || snapshots < 3)) exit 1 }' "$CALL_LOG" ||
    fail "recovery must follow Radius cleanup and Azure deletion verification"

: >"$CALL_LOG"
APP_DELETE_FAILED_RECIPE_REQUIRES_FORCE=1 DEPLOY_FAILURES=1 \
    DEPLOY_ERROR="$POSTGRES_BICEP_WARNING"$'\n'"$POSTGRES_ACTUAL_ERROR"$'\n''TraceId: 408a583df844a9595584800abf3f3685' \
    run_postgres >/dev/null || fail "actual Bicep capacity failure must recover after forced cleanup"
assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "actual Bicep recovery attempts"
grep '^rad app delete ' "$CALL_LOG" | head -1 | grep -q -- ' --force$' ||
    fail "failed capacity deployment must use forced cleanup"
grep '^rad app delete ' "$CALL_LOG" | tail -1 | grep -qv -- ' --force' ||
    fail "successful deployment must use normal cleanup"

(
    export GITHUB_ACTIONS=true RTC_AZURE_TEST_STEP_DEADLINE_EPOCH="$(( $(date +%s) + 2700 ))"
    export RTC_TEST_DIAGNOSTICS_DIR="$TEST_ROOT/capacity-diagnostics"
    : >"$CALL_LOG"
    DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" run_postgres >/dev/null 2>&1 ||
        fail "CI capacity recovery with a step deadline must succeed"
    assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "CI recovery attempts"
    assert_eq 2 "$(grep -c '^timeout --kill-after=5s 12m rad app delete ' "$CALL_LOG")" "CI recovery must preserve twelve-minute cleanup"
    if grep -q -- '--wait=false' "$CALL_LOG"; then fail "CI recovery must wait for Kubernetes cleanup"; fi
    [[ -n "$(find "$RTC_TEST_DIAGNOSTICS_DIR" -name azure.json -print -quit)" ]] ||
        fail "failed capacity attempt must retain diagnostics after recovery"
    for failure in APP_DELETE_EXIT_CODE KUBECTL_EXIT_CODE AZ_RESOURCE_LIST_FAIL; do
        : >"$CALL_LOG"
        if (
            export "$failure=1"
            DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" run_postgres
        ) >/dev/null 2>&1; then fail "CI $failure must block recovery"; fi
        [[ "$(grep -c '^rad deploy ' "$CALL_LOG")" -le 1 ]] || fail "CI cleanup uncertainty must block recovery"
    done
)

RADIUS_POSTGRES_CAPACITY_ERROR='Error: {"code":"RecipeDeploymentFailed","message":"Recipe deployment failed","details":[{"code":"DeploymentFailed","details":[{"code":"ResourceDeploymentFailure","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg","message":"{\"code\":\"SkuNotAvailable\",\"message\":\"capacity unavailable\"}"}]}]}'
: >"$CALL_LOG"
DEPLOY_FAILURES=1 DEPLOY_ERROR="$RADIUS_POSTGRES_CAPACITY_ERROR" run_postgres >/dev/null ||
    fail "Radius RecipeDeploymentFailed wrapper must permit capacity recovery"
assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "Radius wrapper recovery attempts"

for capacity_error in "$POSTGRES_CAPACITY_ERROR" "$RADIUS_POSTGRES_CAPACITY_ERROR"; do
    printf '%s\n' "$capacity_error" >"$TEST_ROOT/capacity-error.log"
    if run_lib rtc_deployment_retry_reason "$TEST_ROOT/capacity-error.log" >/dev/null; then
        fail "capacity errors must not qualify as transport or provider download retries"
    fi
done
printf '%s\n' "$WRAPPED_TERRAFORM_ERROR" >"$TEST_ROOT/provider-error.log"
if run_lib rtc_has_postgresql_capacity_failure "$TEST_ROOT/provider-error.log"; then
    fail "Terraform provider download resets must not qualify as PostgreSQL capacity errors"
fi

: >"$CALL_LOG"
DEPLOY_FAILURES=1 DEPLOY_ERROR="$WRAPPED_TERRAFORM_ERROR" run_postgres >"$TEST_ROOT/postgres-provider-output" ||
    fail "PostgreSQL tests must preserve the Terraform provider download retry"
assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "PostgreSQL provider download retry attempts"
assert_eq 1 "$(grep '^rad deploy ' "$CALL_LOG" | sort -u | wc -l | tr -d ' ')" \
    "provider download retries must preserve the app name and size"
assert_eq 1 "$(grep -c '^rad app delete ' "$CALL_LOG")" "provider retries must share one cleanup"
grep -q 'Terraform provider download connection reset; retrying' "$TEST_ROOT/postgres-provider-output" ||
    fail "PostgreSQL provider retries must log their reason"

: >"$CALL_LOG"
if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$WRAPPED_TERRAFORM_ERROR" run_postgres >/dev/null 2>&1; then
    fail "exhausted Terraform provider retries must fail PostgreSQL"
fi
assert_eq 3 "$(grep -c '^rad deploy ' "$CALL_LOG")" "PostgreSQL provider retry limit"
if grep -q 'postgresSize=M' "$CALL_LOG"; then
    fail "provider download exhaustion must not trigger capacity size recovery"
fi

: >"$CALL_LOG"
DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" RTC_POSTGRES_TEST_SIZE=M run_postgres >/dev/null ||
    fail "an M selection must recover with untried S"
grep '^rad deploy ' "$CALL_LOG" | tail -1 | grep -q 'postgresSize=S' ||
    fail "M recovery must use S, not L (the same SKU)"

: >"$CALL_LOG"
if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" run_postgres >/dev/null 2>&1; then
    fail "capacity recovery exhaustion must fail"
fi
assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "capacity recovery is limited to two attempts"

: >"$CALL_LOG"
DEPLOY_FAILURES=1 DEPLOY_ERROR="${POSTGRES_CAPACITY_ERROR//SkuNotAvailable/ServerIsBusy}" run_postgres >/dev/null ||
    fail "PostgreSQL ServerIsBusy must permit recovery"
assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "ServerIsBusy recovery attempts"

for failure in \
    'SkuNotAvailable' \
    '{"code":"SkuNotAvailable","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm"}' \
    '{"code":"AuthorizationFailed","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg"}' \
    '{"code":"DeploymentFailed","details":[{"code":"ServerIsBusy","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg"},{"code":"AuthorizationFailed"}]}' \
    '{"code":"DeploymentFailed","details":[{"code":"ServerIsBusy","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg"},{"code":"ResourceDeploymentFailure","details":[]}]}' \
    '{"code":"UnknownError","message":"SkuNotAvailable"}'; do
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$failure" run_postgres >/dev/null 2>&1; then
        fail "non-capacity or mixed errors must fail"
    fi
    assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "non-capacity errors must not retry"
done

for failure in \
    "$POSTGRES_CAPACITY_ERROR"$'\n''Error: AuthorizationFailed: access denied' \
    "${POSTGRES_CAPACITY_ERROR} AuthorizationFailed: access denied" \
    'Error: {"code":"DeploymentFailed","details":[{"code":"ResourceDeploymentFailure","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg","message":"{\"code\":\"SkuNotAvailable\",\"message\":\"capacity unavailable\"}"},{"target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg","message":"uncoded deployment failure"}]}' \
    '{"code":"DeploymentFailed","status":"Failed","details":[{"code":"ResourceDeploymentFailure","target":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg","message":"{\"code\":\"SkuNotAvailable\",\"message\":\"capacity unavailable\"}"},{"status":"Failed","message":"uncoded failure detail"}]}'; do
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$failure" run_postgres >/dev/null 2>&1; then
        fail "capacity plus unclassified failure output must not retry"
    fi
    assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "mixed unclassified failure attempt count"
done

for prefix in error eRrOr fatal FaTaL failure fAiLuRe failed fAiLeD; do
    : >"$CALL_LOG"
    if DEPLOY_EXIT_CODE=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR"$'\n'"$prefix: AuthorizationFailed: access denied" \
        run_postgres >/dev/null 2>&1; then
        fail "$prefix must block capacity recovery"
    fi
    assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "$prefix must not trigger a retry"

    : >"$CALL_LOG"
    DEPLOY_FAILURES=1 DEPLOY_ERROR="${POSTGRES_CAPACITY_ERROR/Error:/$prefix:}" run_postgres >/dev/null ||
        fail "$prefix must preserve structured capacity recovery"
    assert_eq 2 "$(grep -c '^rad deploy ' "$CALL_LOG")" "$prefix structured recovery attempt count"
done

for failure in APP_DELETE_EXIT_CODE KUBECTL_EXIT_CODE AZ_RESOURCE_LIST_FAIL; do
    : >"$CALL_LOG"
    if (
        export "$failure=1"
        DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" run_postgres
    ) >/dev/null 2>&1; then fail "$failure must block recovery"; fi
    [[ "$(grep -c '^rad deploy ' "$CALL_LOG")" -le 1 ]] || fail "cleanup uncertainty must block recovery"
done
: >"$CALL_LOG"
if DEPLOY_EXIT_CODE=42 DEPLOY_ERROR='Unknown CLI failure' run_postgres >/dev/null 2>&1; then
    fail "a raw CLI exit code must not grant capacity recovery"
fi
assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "raw exit 42 is not evidence of capacity"
: >"$CALL_LOG"
AZ_STALE_RESOURCE_LIST_COUNT=2 \
    AZ_STALE_RESOURCES='[{"id":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/deleting"}]' \
    run_postgres >/dev/null || fail "successful deployment must tolerate delayed Azure deletion visibility"
assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "delayed cleanup must not redeploy a successful app"
assert_eq 4 "$(grep -c '^az resource list ' "$CALL_LOG")" "cleanup must wait for a fresh empty inventory"

: >"$CALL_LOG"
DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" AZ_STALE_RESOURCE_LIST_COUNT=2 \
    AZ_STALE_RESOURCES='[{"id":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/deleting"}]' \
    run_postgres >/dev/null || fail "capacity recovery must wait for delayed Azure deletion visibility"
awk '/^rad app delete / { after=1; snapshots=0 }
    after && /^az resource list / { snapshots++ }
    /^rad deploy / { attempts++; if (attempts == 2 && snapshots != 4) exit 1 }
    END { if (attempts != 2) exit 1 }' "$CALL_LOG" ||
    fail "capacity recovery must not allocate before the inventory confirms deletion"

: >"$CALL_LOG"
if AZ_RESOURCE_LIST_AFTER_FAIL=1 run_postgres >/dev/null 2>&1; then
    fail "cleanup inventory errors must fail even after a successful deployment"
fi
assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "inventory errors must not permit recovery"

: >"$CALL_LOG"
if DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" \
    AZ_RESOURCES_AFTER='[{"id":"/subscriptions/sub/resourceGroups/rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/leftover"}]' \
    run_postgres >/dev/null 2>&1; then fail "leftover Azure resources must block recovery"; fi
assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "leftover resource must block new allocation"
assert_eq 7 "$(grep -c '^az resource list ' "$CALL_LOG")" "cleanup verification must stop after six checks"

: >"$CALL_LOG"
if POSTGRES_JSON='{"properties":{}}' run_postgres >/dev/null 2>&1; then fail "assertion failure must fail"; fi
assert_eq 1 "$(grep -c '^rad deploy ' "$CALL_LOG")" "assertion failure must not change size"
: >"$CALL_LOG"
if RTC_POSTGRES_TEST_DEADLINE_EPOCH=1 run_postgres >/dev/null 2>&1; then fail "expired deadline must fail"; fi
[[ ! -s "$CALL_LOG" ]] || fail "deadline must stop allocation"

: >"$CALL_LOG"
if POSTGRES_DEPLOY_TIMEOUT=1 run_postgres >/dev/null 2>&1; then fail "deploy timeout must fail"; fi
assert_eq 1 "$(grep -c '^timeout .* bash -c ' "$CALL_LOG")" "timeout must not change size"
assert_eq 1 "$(grep -c '^rad app delete ' "$CALL_LOG")" "timeout must still clean up"
: >"$CALL_LOG"
RTC_POSTGRES_TEST_DEADLINE_EPOCH="$(( $(date +%s) + 45 ))" run_postgres >/dev/null ||
    fail "a remaining deadline must permit a bounded deployment"
limit="$(sed -nE 's/^timeout --kill-after=5s ([0-9]+)s bash .*/\1/p' "$CALL_LOG")"
[[ "$limit" =~ ^[0-9]+$ && "$limit" -gt 0 && "$limit" -le 45 ]] ||
    fail "deployment must respect remaining selection time"

: >"$CALL_LOG"
if RTC_POSTGRES_TEST_DEADLINE_EPOCH="$(( $(date +%s) + 1 ))" AZ_RESOURCE_LIST_DELAY_SECONDS=2 \
    run_postgres >/dev/null 2>&1; then
    fail "an expired deadline after inventory snapshots must prevent deployment"
fi
if grep -q '^rad deploy ' "$CALL_LOG"; then
    fail "deployment must not begin after snapshots consume the deadline"
fi

# Exercise the actual single-entry caller with the same mock cloud commands.
run_postgres_entry() {
    (
        cd "$REPO_ROOT"
        # shellcheck disable=SC2031 # This fixture sets PATH in its own subshell.
        PATH="$MOCK_BIN:$PATH" CALL_LOG="$CALL_LOG" \
            bash .github/scripts/test-recipe-pack-entry.sh Data/postgreSqlDatabases myws myenv
    )
}
: >"$CALL_LOG"
RTC_TEST_PLATFORM=azure AZURE_RESOURCE_GROUP=rg RTC_POSTGRES_TEST_SIZE=M \
    RTC_POSTGRES_TEST_PHASE=recipe-pack:azure-aks RTC_TEST_DIAGNOSTICS_DIR="$TEST_ROOT/entry-events" \
    EXPECTED_POSTGRES_HARNESS_DIRECTORY="$REPO_ROOT/Data/postgreSqlDatabases/test" \
    run_postgres_entry >/dev/null || fail "single-entry Azure runner must retain the source configuration and pass selected M"
grep -q -- '--parameters postgresSize=M' "$CALL_LOG" || fail "single-entry runner must pass M to Bicep"
jq -se 'length == 2 and
    all(.[]; .phase == "recipe-pack:azure-aks" and .location == "centralus" and
        .size == "M" and .skuName == "Standard_D2ds_v5" and .tier == "GeneralPurpose" and .attempt == 1) and
    .[0].event == "mapped-deployment-request" and .[1].event == "deployment-result" and .[1].status == 0
' "$TEST_ROOT/entry-events/postgres-test-events.jsonl" >/dev/null ||
    fail "pack-entry deployment diagnostics must match the effective selected tuple"
deployed_harness="$(sed -n 's/^rad deploy \([^ ]*\) .*/\1/p' "$CALL_LOG")"
[[ -n "$deployed_harness" && ! -e "$REPO_ROOT/$deployed_harness" ]] ||
    fail "successful PostgreSQL deployment must remove its temporary harness"
: >"$CALL_LOG"
if RTC_TEST_PLATFORM=azure AZURE_RESOURCE_GROUP=rg DEPLOY_EXIT_CODE=1 \
    EXPECTED_POSTGRES_HARNESS_DIRECTORY="$REPO_ROOT/Data/postgreSqlDatabases/test" \
    run_postgres_entry >/dev/null 2>&1; then
    fail "failed PostgreSQL deployment must still fail"
fi
deployed_harness="$(sed -n 's/^rad deploy \([^ ]*\) .*/\1/p' "$CALL_LOG")"
[[ -n "$deployed_harness" && ! -e "$REPO_ROOT/$deployed_harness" ]] ||
    fail "failed PostgreSQL deployment must remove its temporary harness"
: >"$CALL_LOG"
RTC_TEST_PLATFORM=kubernetes RTC_POSTGRES_TEST_SIZE=M run_postgres_entry >/dev/null ||
    fail "Kubernetes entry must retain the default template size"
if grep -q 'postgresSize=' "$CALL_LOG"; then fail "Kubernetes must not get an Azure size override"; fi
grep -q "^param postgresSize string = 'S'$" "$REPO_ROOT/Data/postgreSqlDatabases/test/app.bicep" ||
    fail "test template default must remain S"

# Exercise the generated-pack recipe caller, not just the checked-in pack entry.
run_postgres_recipe() {
    (
        cd "$REPO_ROOT"
        # shellcheck disable=SC2031 # This fixture sets PATH in its own subshell.
        PATH="$MOCK_BIN:$PATH" CALL_LOG="$CALL_LOG" \
            bash .github/scripts/test-recipe.sh Data/postgreSqlDatabases/recipes/azure/bicep myenv
    )
}
selection_file="$TEST_ROOT/ci-postgres-selection.json"
jq -n '{version:1,status:"selected",location:"centralus",
    postgres:{size:"M",skuName:"Standard_D2ds_v5",tier:"GeneralPurpose"}}' >"$selection_file"
: >"$CALL_LOG"
RTC_POSTGRES_RECIPE_SELECTION_FILE="$selection_file" AZURE_LOCATION=centralus AZURE_RESOURCE_GROUP=rg \
    RTC_POSTGRES_TEST_SIZE=S run_postgres_recipe >/dev/null ||
    fail "generated-pack recipe must deploy the selection record, not its default S"
grep -q -- '--parameters postgresSize=M' "$CALL_LOG" ||
    fail "selected M must reach the generated-pack rad deployment"
deployed_harness="$(sed -n 's/^rad deploy \([^ ]*\) .*/\1/p' "$CALL_LOG")"
[[ -n "$deployed_harness" && ! -e "$REPO_ROOT/$deployed_harness" ]] ||
    fail "per-recipe runner must remove its temporary harness"
: >"$CALL_LOG"
RTC_POSTGRES_RECIPE_SELECTION_FILE="$selection_file" AZURE_LOCATION=centralus AZURE_RESOURCE_GROUP=rg \
    RTC_TEST_DIAGNOSTICS_DIR="$TEST_ROOT/postgres-events" \
    DEPLOY_FAILURES=1 DEPLOY_ERROR="$POSTGRES_CAPACITY_ERROR" run_postgres_recipe >"$TEST_ROOT/postgres-events.log" ||
    fail "per-recipe runner must use bounded same-region capacity recovery"
[[ "$(grep -c '^rad deploy ' "$CALL_LOG")" == 2 ]] ||
    fail "per-recipe capacity recovery must try at most two deployments"
grep -q -- '--parameters postgresSize=S' "$CALL_LOG" || fail "capacity recovery must try untried S"
jq -se '
    length == 5 and
    all(.[]; .location == "centralus" and
        .phase == "recipe:Data/postgreSqlDatabases/recipes/azure/bicep") and
    .[0].event == "probe-selection-validated" and .[0].size == "M" and
    .[1].event == "mapped-deployment-request" and .[1].size == "M" and
    .[1].skuName == "Standard_D2ds_v5" and .[1].tier == "GeneralPurpose" and .[1].attempt == 1 and
    .[2].event == "deployment-result" and .[2].status == 42 and
    .[3].event == "mapped-deployment-request" and .[3].size == "S" and
    .[3].skuName == "Standard_B1ms" and .[3].tier == "Burstable" and .[3].attempt == 2 and
    .[4].event == "deployment-result" and .[4].status == 0
' "$TEST_ROOT/postgres-events/postgres-test-events.jsonl" >/dev/null ||
    fail "diagnostics must distinguish selected M from the effective M and recovery S requests"
! grep -q 'mock-generated-password' "$TEST_ROOT/postgres-events.log" \
    "$TEST_ROOT/postgres-events/postgres-test-events.jsonl" || fail "SKU diagnostics must not expose passwords"

# Run the callers' real output-to-record step, then the actual per-recipe runner.
python3 - "$REPO_ROOT" "$TEST_ROOT" <<'PY'
import pathlib
import re
import sys
import textwrap

root, output = map(pathlib.Path, sys.argv[1:])
for name in ["nightly", "release-candidate"]:
    workflow = (root / f".github/workflows/{name}-recipe-pack-tests.yaml").read_text(encoding="utf-8")
    record = workflow.split("      - name: Record PostgreSQL preflight result\n", 1)[1]
    record = record.split("\n      - name:", 1)[0]
    script = re.search(r"(?m)^        run: \|\n((?:          .*\n|\n)+)", record)
    assert script, name
    (output / f"{name}-record.sh").write_text(textwrap.dedent(script[1]), encoding="utf-8")
    step_name = "Test Azure Bicep recipes" if name == "nightly" else "Test released Azure Bicep recipes"
    step = workflow.split(f"      - name: {step_name}\n", 1)[1].split("\n      - name:", 1)[0]
    assert "RTC_POSTGRES_RECIPE_SELECTION_FILE: ${{ env.RTC_AZURE_SELECTION_FILE }}" in step, name
PY
for workflow in nightly release-candidate; do
    for selected_size in S M; do
        if [[ "$selected_size" == S ]]; then sku=Standard_B1ms; tier=Burstable
        else sku=Standard_D2ds_v5; tier=GeneralPurpose; fi
        candidate="$TEST_ROOT/$workflow-$selected_size.json"
        SELECTION_STATUS=selected SELECTED_SIZE="$selected_size" SELECTED_SKU="$sku" SELECTED_TIER="$tier" \
            ATTEMPTS='[]' AZURE_LOCATION=centralus RTC_AZURE_SELECTION_FILE="$candidate" \
            bash "$TEST_ROOT/$workflow-record.sh"
        jq -e 'has("deadlineEpochSeconds") | not' "$candidate" >/dev/null ||
            fail "selection evidence must not expire during setup or unrelated test phases"
        : >"$CALL_LOG"
        RTC_POSTGRES_RECIPE_SELECTION_FILE="$candidate" AZURE_LOCATION=centralus AZURE_RESOURCE_GROUP=rg \
            RTC_POSTGRES_TEST_SIZE=S run_postgres_recipe >"$TEST_ROOT/$workflow-$selected_size.log" ||
            fail "$workflow must propagate selected $selected_size through the generated-pack recipe runner"
        grep -q -- "--parameters postgresSize=$selected_size" "$CALL_LOG" ||
            fail "$workflow must deploy selected $selected_size"
        grep -q "\"skuName\":\"$sku\",\"tier\":\"$tier\",\"attempt\":1" "$TEST_ROOT/$workflow-$selected_size.log" ||
            fail "$workflow must log the mapped SKU and tier"
    done
done

: >"$CALL_LOG"
if RTC_POSTGRES_RECIPE_SELECTION_FILE="$selection_file" AZURE_LOCATION=centralus AZURE_RESOURCE_GROUP=rg \
    RTC_TEST_DIAGNOSTICS_DIR="$selection_file" run_postgres_recipe >/dev/null 2>&1; then
    fail "diagnostic write failures must be explicit"
fi
! grep -q '^rad deploy ' "$CALL_LOG" || fail "diagnostic write failure must stop deployment"

for invalid in missing malformed no-selection region sku tier expired configured-region group-read; do
    candidate="$TEST_ROOT/ci-postgres-$invalid.json"
    case "$invalid" in
        missing) ;;
        malformed) echo '{}' >"$candidate" ;;
        no-selection) jq '.status="capacity_exhausted" | del(.postgres)' "$selection_file" >"$candidate" ;;
        region) jq '.location="eastus2"' "$selection_file" >"$candidate" ;;
        sku) jq '.postgres.skuName="Standard_B1ms"' "$selection_file" >"$candidate" ;;
        tier) jq '.postgres.tier="Burstable"' "$selection_file" >"$candidate" ;;
        expired) jq '.deadlineEpochSeconds=1' "$selection_file" >"$candidate" ;;
        *) cp "$selection_file" "$candidate" ;;
    esac
    location=centralus
    group_status=0
    [[ "$invalid" != configured-region ]] || location=eastus2
    [[ "$invalid" != group-read ]] || group_status=1
    : >"$CALL_LOG"
    if RTC_POSTGRES_RECIPE_SELECTION_FILE="$candidate" AZURE_LOCATION="$location" AZURE_RESOURCE_GROUP=rg \
        AZ_GROUP_SHOW_EXIT_CODE="$group_status" run_postgres_recipe >/dev/null 2>&1; then
        fail "per-recipe runner must reject $invalid selection"
    fi
    ! grep -q '^rad deploy ' "$CALL_LOG" || fail "$invalid selection must fail before deployment"
done
: >"$CALL_LOG"
RTC_AZURE_SELECTION_FILE="$selection_file" run_postgres_recipe >/dev/null ||
    fail "pack-entry selection records must not change other per-recipe runs"
! grep -q 'postgresSize=' "$CALL_LOG" || fail "per-recipe selection requires its explicit CI opt-in"

FIXED_POSTGRES_TEST_APP="$REPO_ROOT/.github/scripts/tests/fixtures/postgresql-test-app-fixed-s.bicep"
POSTGRES_TEST_HARNESS="$TEST_ROOT/postgresql-test-harness.bicep"
bash "$REPO_ROOT/.github/scripts/prepare-postgres-test-harness.sh" \
    "$FIXED_POSTGRES_TEST_APP" "$POSTGRES_TEST_HARNESS" ||
    fail "fixed-S pinned test app must produce a parameterized harness"
grep -q "^param postgresSize string = 'S'$" "$POSTGRES_TEST_HARNESS" ||
    fail "generated harness must default to S"
grep -q "^@allowed(\['S', 'M'\])$" "$POSTGRES_TEST_HARNESS" ||
    fail "generated harness must allow only selected S and M sizes"
grep -qE '^[[:space:]]*size: postgresSize$' "$POSTGRES_TEST_HARNESS" ||
    fail "generated harness must pass postgresSize to the PostgreSQL resource"
if grep -q 'postgresSize' "$FIXED_POSTGRES_TEST_APP"; then
    fail "pinned fixed-S fixture must remain unchanged"
fi

if grep -q 'RTC_POSTGRES_TEST_HARNESS' "$REPO_ROOT/.github/workflows/release-candidate-recipe-pack-tests.yaml"; then
    fail "release-candidate workflow must pass the original pinned app to the shared helper"
fi

for selected_size in S M; do
    : >"$CALL_LOG"
    RTC_TEST_PLATFORM=azure AZURE_RESOURCE_GROUP=rg RTC_POSTGRES_TEST_SIZE="$selected_size" \
        EXPECTED_POSTGRES_HARNESS_DIRECTORY="$(dirname "$FIXED_POSTGRES_TEST_APP")" \
        RTC_POSTGRES_TEST_HARNESS="$FIXED_POSTGRES_TEST_APP" run_postgres_entry >/dev/null ||
        fail "pinned fixed-S app must retain source lookup and deploy selected size $selected_size"
    grep -q -- "--parameters postgresSize=$selected_size" "$CALL_LOG" ||
        fail "deployment must pass selected size $selected_size to Bicep"
    if grep '^rad deploy ' "$CALL_LOG" | grep -Fq "$FIXED_POSTGRES_TEST_APP"; then
        fail "deployment must use a temporary parameterized harness, not the pinned test app"
    fi
    deployed_harness="$(sed -n 's/^rad deploy \([^ ]*\) .*/\1/p' "$CALL_LOG")"
    [[ -n "$deployed_harness" && ! -e "$deployed_harness" ]] ||
        fail "successful fixed-S deployment must remove its temporary harness"

    : >"$CALL_LOG"
    if RTC_TEST_PLATFORM=azure AZURE_RESOURCE_GROUP=rg RTC_POSTGRES_TEST_SIZE="$selected_size" \
        DEPLOY_EXIT_CODE=1 EXPECTED_POSTGRES_HARNESS_DIRECTORY="$(dirname "$FIXED_POSTGRES_TEST_APP")" \
        RTC_POSTGRES_TEST_HARNESS="$FIXED_POSTGRES_TEST_APP" run_postgres_entry >/dev/null 2>&1; then
        fail "failed fixed-S deployment must still fail"
    fi
    deployed_harness="$(sed -n 's/^rad deploy \([^ ]*\) .*/\1/p' "$CALL_LOG")"
    [[ -n "$deployed_harness" && ! -e "$deployed_harness" ]] ||
        fail "failed fixed-S deployment must remove its temporary harness"
done
if grep -q 'postgresSize' "$FIXED_POSTGRES_TEST_APP"; then
    fail "deployment must not change the pinned fixed-S fixture"
fi

sed "s/size: 'S'/size: 'L'/" "$FIXED_POSTGRES_TEST_APP" >"$TEST_ROOT/unsupported-postgres-size.bicep"
if bash "$REPO_ROOT/.github/scripts/prepare-postgres-test-harness.sh" \
    "$TEST_ROOT/unsupported-postgres-size.bicep" "$TEST_ROOT/unsupported-harness.bicep" >/dev/null 2>&1; then
    fail "unsupported fixed PostgreSQL sizes must fail closed"
fi

echo "Recipe test library test passed"
