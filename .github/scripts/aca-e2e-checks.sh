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
# Live lifecycle checks for the Azure Container Apps Recipe Pack. Run against a
# Radius environment whose active pack is azure-aca, with routes enabled, and
# whose Azure provider targets AZURE_RESOURCE_GROUP. test-aca-e2e.sh sets that
# up; you can also run this script directly against the manual setup in the
# ACA design doc.
#
# Required: AZURE_SUBSCRIPTION_ID, AZURE_RESOURCE_GROUP, AZURE_ACA_ENVIRONMENT_ID,
#           AZURE_ACA_ACR_LOGIN_SERVER, AZURE_ACA_ACR_PULL_IDENTITY_ID
# Optional: RAD_ENVIRONMENT (default "default"), RTC_ACA_RUN_SUFFIX (app name
#           suffix, default random), RTC_ACA_CHECK_SECRET_ROTATION=true for the
#           longer rotation check, RTC_ACA_CHECK_RESOURCE_SCALING=true for
#           CPU and memory scaling, KEEP_RESOURCES=1 to keep apps on failure.
# =============================================================================

set -euo pipefail

: "${AZURE_SUBSCRIPTION_ID:?Set AZURE_SUBSCRIPTION_ID}"
: "${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP}"
: "${AZURE_ACA_ENVIRONMENT_ID:?Set AZURE_ACA_ENVIRONMENT_ID}"
: "${AZURE_ACA_ACR_LOGIN_SERVER:?Set AZURE_ACA_ACR_LOGIN_SERVER}"
: "${AZURE_ACA_ACR_PULL_IDENTITY_ID:?Set AZURE_ACA_ACR_PULL_IDENTITY_ID}"
for tool in az curl jq openssl rad timeout; do
    command -v "$tool" >/dev/null || { echo "Error: $tool is required." >&2; exit 1; }
done

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly REPO_ROOT
readonly ENVIRONMENT_NAME="${RAD_ENVIRONMENT:-default}"
readonly SUFFIX="${RTC_ACA_RUN_SUFFIX:-$RANDOM}"
readonly ACA_SCOPE=(--resource-group "$AZURE_RESOURCE_GROUP" --subscription "$AZURE_SUBSCRIPTION_ID")
readonly ROUTES_API="api-version=2025-07-01"
deployed_apps=()

# shellcheck source=.github/scripts/lib-aca-dapr-test.sh
source "$REPO_ROOT/.github/scripts/lib-aca-dapr-test.sh"

step() { printf '\n==> %s\n' "$*"; }
fail() { echo "Error: $*" >&2; exit 1; }

delete_app() {
    # Radius requires --force to delete an app after a failed Recipe deployment.
    timeout 10m rad app delete "$1" --yes || timeout 10m rad app delete "$1" --yes --force
}

forget_app() {
    local kept=() item
    for item in ${deployed_apps[@]+"${deployed_apps[@]}"}; do
        [[ "$item" == "$1" ]] || kept+=("$item")
    done
    deployed_apps=(${kept[@]+"${kept[@]}"})
}

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
    local status=$? app
    trap - EXIT
    if ((status != 0)) && [[ "${KEEP_RESOURCES:-0}" != 1 ]]; then
        for app in ${deployed_apps[@]+"${deployed_apps[@]}"}; do
            delete_app "$app" || echo "Warning: could not delete Radius application $app." >&2
        done
    fi
    exit "$status"
}
trap cleanup EXIT

environment_id="$(rad env show "$ENVIRONMENT_NAME" -o json | jq -er '.id')"

deploy() {
    local file="$1" app="$2"
    shift 2
    [[ " ${deployed_apps[*]} " == *" $app "* ]] || deployed_apps+=("$app")
    timeout 15m rad deploy "$REPO_ROOT/$file" --environment "$ENVIRONMENT_NAME" \
        --parameters "environment=$environment_id" --parameters "applicationName=$app" "$@"
}

# Print the one Container App the Recipe created for a Radius resource.
container_app() {
    timeout 60s az containerapp list "${ACA_SCOPE[@]}" --output json |
        jq -er --arg app "$1" --arg resource "$2" '
            [.[] | select(.tags["radapp.io-application"] == $app and .tags["radapp.io-resource"] == $resource)]
            | if length == 1 then .[0].name else error("expected one Container App for \($app)/\($resource), found \(length)") end'
}

show_app() { timeout 60s az containerapp show --name "$1" "${ACA_SCOPE[@]}" --output json; }

latest_revision() { show_app "$1" | jq -er '.properties.latestRevisionName'; }

show_revision() {
    timeout 60s az containerapp revision show --name "$1" --revision "$2" \
        "${ACA_SCOPE[@]}" --output json
}

# Wait until the app's latest revision is ready, Healthy and running, and differs
# from <previous> when given. ACA reports deployment success before that, so a
# successful `rad deploy` alone proves nothing. Prints the revision name.
wait_ready() {
    local name="$1" previous="${2:-}" deadline=$((SECONDS + 600)) state latest="" ready="" revision
    while ((SECONDS < deadline)); do
        state="$(show_app "$name")"
        latest="$(jq -r '.properties.latestRevisionName // ""' <<<"$state")"
        ready="$(jq -r '.properties.latestReadyRevisionName // ""' <<<"$state")"
        if [[ -n "$latest" && "$latest" == "$ready" && "$latest" != "$previous" ]]; then
            revision="$(show_revision "$name" "$latest")"
            if jq -e '.properties.active == true and .properties.healthState == "Healthy"
                and (.properties.replicas // 0) >= 1' <<<"$revision" >/dev/null; then
                printf '%s\n' "$latest"
                return 0
            fi
        fi
        sleep 10
    done
    fail "$name did not reach a new ready, Healthy revision (latest=$latest, ready=$ready, previous=$previous)."
}

wait_replicas() {
    local name="$1" revision="$2" expected="$3" count last=unavailable deadline=$((SECONDS + 720))
    while ((SECONDS < deadline)); do
        if count="$(timeout 60s az containerapp replica list --name "$name" \
            --revision "$revision" "${ACA_SCOPE[@]}" --output json | jq -er '
                if type == "array" then length else error("expected a replica list") end')"; then
            last="$count"
            if [[ "$last" == "$expected" ]]; then
                echo "$revision has $expected replica(s)."
                return 0
            fi
        else
            echo "Could not read replicas for $revision; retrying." >&2
        fi
        sleep 10
    done
    fail "$revision did not reach $expected replica(s); last count: $last."
}

# Poll <url> until it returns HTTP 200 with <expected> as the full body.
wait_body() {
    local url="$1" expected="$2" deadline=$((SECONDS + ${3:-300})) response="" code="" body=""
    while ((SECONDS < deadline)); do
        if response="$(curl -sS --max-time 10 -w '\n%{http_code}' "$url")"; then
            code="${response##*$'\n'}"
            body="${response%$'\n'*}"
            [[ "$code" == 200 && "$body" == "$expected" ]] && return 0
        fi
        sleep 5
    done
    fail "$url did not return HTTP 200 with the expected body (last status: $code)."
}

route_hostname() {
    rad resource show Radius.Compute/routes "$2" --application "$1" -o json |
        jq -er '.properties.listener.hostname | select(type == "string" and length > 0)'
}

route_configs() {
    timeout 60s az rest --method get --url "${AZURE_ACA_ENVIRONMENT_ID}/httpRouteConfigs?${ROUTES_API}" --output json
}

# rad app delete must remove every Container App and route the app created.
delete_and_confirm() {
    local app="$1" route_host="${2:-}" deadline remaining
    delete_app "$app"
    deadline=$((SECONDS + 300))
    while ((SECONDS < deadline)); do
        remaining="$(timeout 60s az containerapp list "${ACA_SCOPE[@]}" --output json |
            jq --arg app "$app" '[.[] | select(.tags["radapp.io-application"] == $app)] | length')"
        if ((remaining == 0)) && { [[ -z "$route_host" ]] ||
            route_configs | jq -e --arg host "$route_host" 'all(.value[]; .properties.fqdn != $host)' >/dev/null; }; then
            forget_app "$app"
            echo "Confirmed: rad app delete removed every Container App${route_host:+ and route} of $app."
            return 0
        fi
        sleep 10
    done
    fail "Azure resources of $app remain after rad app delete."
}

check_http_scaling() {
    local web="$1" host="$2" previous revision
    shift 2
    step "Containers: scale to zero and wake on a routed request"
    previous="$(latest_revision "$web")"
    deploy "$@" --parameters scaleMode=http
    show_app "$web" | jq -e '.properties.template.scale |
        .minReplicas == 0 and .maxReplicas == 2 and
        (.rules | length == 1 and .[0].http.metadata.concurrentRequests == "10")' >/dev/null ||
        fail "web must scale from zero on HTTP concurrency."
    wait_body "https://$host/radius-ready" ready
    revision="$(wait_ready "$web" "$previous")"
    wait_replicas "$web" "$revision" 0
    wait_body "https://$host/radius-ready" ready
    [[ "$(wait_ready "$web")" == "$revision" ]] ||
        fail "waking web from zero must not create a new revision."
}

check_private_image_and_init() {
    local web="$1" host="$2" password="$3" previous revision output
    local image="$AZURE_ACA_ACR_LOGIN_SERVER/aca-test/nginx"
    local -a private_image=(--parameters "webImage=$image:ready" --parameters "initImage=$image:ready")
    shift 3
    step "Containers: pull private images, then run init containers in key order"
    previous="$(latest_revision "$web")"
    deploy "$@" "${private_image[@]}" --parameters initMode=ordered
    revision="$(wait_ready "$web" "$previous")"
    show_app "$web" | jq -e --arg server "$AZURE_ACA_ACR_LOGIN_SERVER" \
        --arg identity "$AZURE_ACA_ACR_PULL_IDENTITY_ID" '
        .properties.configuration as $config |
        ($config.registries | length == 1 and .[0].server == $server and
            (.[0].identity | ascii_downcase) == ($identity | ascii_downcase) and
            .[0].username == null and .[0].passwordSecretRef == null) and
        any($config.identitySettings[];
            (.identity | ascii_downcase) == ($identity | ascii_downcase) and .lifecycle == "None")' >/dev/null ||
        fail "web must use the configured pull identity, without exposing it to containers."
    show_revision "$web" "$revision" | jq -e --arg image "$image:ready" '
        .properties.template |
        .containers[0].image == $image and
        ([.initContainers[].name] == ["init-01", "init-02"]) and
        all(.initContainers[]; .image == $image)' >/dev/null ||
        fail "the ready revision must run the private images for web and both init containers."
    wait_body "https://$host/order" init-01,init-02

    step "Containers: reject a port on an init container"
    if output="$(deploy "$@" "${private_image[@]}" --parameters initMode=invalidPort 2>&1)"; then
        fail "deploying an init container with a port must fail."
    fi
    grep -q 'Init container init-01 cannot declare ports or probes' <<<"$output" ||
        fail "the validation error must name init-01 and its ports."
    [[ "$(latest_revision "$web")" == "$revision" ]] ||
        fail "an invalid init container changed the web revision."

    step "Containers: a missing private tag cannot replace the serving revision"
    local bad_image="$image:missing" deadline state latest ready candidate rejected=false
    if output="$(deploy "$@" --parameters "webImage=$bad_image" \
        --parameters "initImage=$image:ready" --parameters initMode=ordered 2>&1)"; then
        deadline=$((SECONDS + 600))
        while ((SECONDS < deadline)); do
            state="$(show_app "$web")"
            latest="$(jq -er '.properties.latestRevisionName' <<<"$state")"
            ready="$(jq -er '.properties.latestReadyRevisionName' <<<"$state")"
            [[ "$ready" == "$revision" ]] || fail "the missing private tag replaced the ready revision."
            if [[ "$latest" != "$revision" ]]; then
                candidate="$(show_revision "$web" "$latest")"
                if jq -e --arg image "$bad_image" '.properties |
                    .template.containers[0].image == $image and
                    (.healthState == "Unhealthy" or .provisioningState == "Failed" or
                        .runningState == "Failed")' <<<"$candidate" >/dev/null; then
                    rejected=true
                    break
                fi
            fi
            sleep 10
        done
        [[ "$rejected" == true ]] || fail "ACA accepted the update but did not show a failed revision for the missing tag."
    elif ! grep -Fq "$bad_image" <<<"$output" ||
        ! grep -Eiq 'manifest.?unknown|not found|failed to pull|could not be pulled' <<<"$output"; then
        printf '%s\n' "${output//"$password"/[redacted]}" >&2
        fail "the update did not fail for the expected missing image."
    fi
    [[ "$(show_app "$web" | jq -er '.properties.latestReadyRevisionName')" == "$revision" ]] ||
        fail "the previous private revision is no longer ready."
    wait_body "https://$host/order" init-01,init-02
}

check_resource_scaling() {
    local web="$1" host="$2" metric previous revision
    shift 2
    for metric in cpu memory; do
        step "Containers: $metric autoscaling increases from one replica to two and back"
        previous="$(latest_revision "$web")"
        deploy "$@" --parameters "scaleMode=$metric"
        revision="$(wait_ready "$web" "$previous")"
        wait_body "https://$host/radius-ready" ready
        wait_replicas "$web" "$revision" 2
        wait_replicas "$web" "$revision" 1
        wait_body "https://$host/radius-ready" ready
    done
}

check_containers() {
    local app="aca-ctr-$SUFFIX" web worker web_state fqdn code web_revision updated_revision output
    local password digest host marker vault_before vault_after storage_name secret_name retry=0
    local test_file=Compute/containers/test/azure-aca/app.bicep
    local -a initial_image=(--parameters webImage=docker.io/library/nginx:1.27-alpine)
    local -a updated_image=(--parameters webImage=docker.io/library/nginx:1.28-alpine)
    local -a route=(-p enableRoute=on)
    password="$(openssl rand -hex 24)"
    digest="$(printf '%s' "$password" | openssl dgst -sha256 -r | cut -d ' ' -f 1)"
    step "Containers: internal ingress, headless worker, peer connection"
    deployed_apps+=("$app")
    until output="$(deploy "$test_file" "$app" "${initial_image[@]}" \
        --parameters "password=$password" "${route[@]}" 2>&1)"; do
        if ((retry >= 2)) || ! grep -qi 'unable to get value using managed identity' <<<"$output"; then
            printf '%s\n' "${output//"$password"/[redacted]}" >&2
            fail "Could not deploy the Key Vault-backed ACA test app."
        fi
        retry=$((retry + 1))
        echo "Waiting for the ACA Key Vault reader role to propagate (retry $retry/2)." >&2
        sleep "$((retry * 30))"
    done
    printf '%s\n' "${output//"$password"/[redacted]}"
    web="$(container_app "$app" web)"
    worker="$(container_app "$app" worker)"
    web_state="$(show_app "$web")"
    jq -e --arg env "$AZURE_ACA_ENVIRONMENT_ID" '
        (.properties.environmentId | ascii_downcase) == ($env | ascii_downcase)
        and .properties.configuration.ingress.external == false
        and .properties.configuration.ingress.targetPort == 80' <<<"$web_state" >/dev/null ||
        fail "web must use internal ingress on port 80 in the run's environment."
    fqdn="$(jq -er '.properties.configuration.ingress.fqdn' <<<"$web_state")"
    [[ "$fqdn" == "$web".internal.* ]] || fail "web host '$fqdn' is not an internal Container Apps host."
    show_app "$worker" | jq -e '.properties.configuration.ingress == null' >/dev/null ||
        fail "the headless worker must have no ingress."
    rad resource show Radius.Compute/containers web --application "$app" -o json |
        jq -e --arg fqdn "$fqdn" '.properties.hosts == {web: $fqdn}' >/dev/null ||
        fail "web must publish its internal host in hosts.web."
    show_app "$worker" | jq -e --arg fqdn "$fqdn" '
        any(.properties.template.containers[].env[]?; .name == "CONNECTION_WEB_HOSTS" and (.value | fromjson) == {web: $fqdn})' \
        >/dev/null || fail "the worker must receive CONNECTION_WEB_HOSTS for its peer."
    # From outside, the environment rejects internal hosts (404) or the name
    # doesn't resolve. Any success or redirect means the app is reachable.
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "https://$fqdn/")" || code=unreachable
    [[ "$code" == unreachable || "$code" =~ ^[45][0-9][0-9]$ ]] ||
        fail "the internal web host answered from outside the environment with HTTP $code."
    echo "Outside the environment, https://$fqdn/ returns ${code}."
    web_revision="$(wait_ready "$web")"
    wait_ready "$worker" >/dev/null
    echo "web revision $web_revision and the headless worker are ready and Healthy."

    step "Containers: Key Vault-backed env and secret volume, plus a writable Azure Files mount"
    host="$(route_hostname "$app" route)"
    wait_body "https://$host/digest" "$digest"
    marker="$(curl -fsS --max-time 10 "https://$host/marker")"
    [[ "$marker" =~ ^[0-9a-f-]{36}$ ]] || fail "the volume did not return a UUID marker."
    jq -e '(.properties.configuration.secrets | length == 2 and
        all(.[]; (.keyVaultUrl | test("^https://[^/]+/secrets/[^/]+$")) and
            (.identity | test("/userAssignedIdentities/"; "i"))))
        and (.properties.configuration.identitySettings | all(.[]; .lifecycle == "None"))' \
        <<<"$web_state" >/dev/null || fail "Container App must use versionless Key Vault references."
    secret_name="$(rad resource list Radius.Security/secrets --application "$app" -o json |
        jq -er 'if length == 1 then .[0].name else error("Expected one Radius secret") end')"
    vault_before="$(rad resource show Radius.Security/secrets "$secret_name" --application "$app" -o json |
        jq -ce '.properties.status.computedValues.keyVaultUrls')"
    storage_name="$(rad resource show Radius.Compute/persistentVolumes testvolume --application "$app" -o json |
        jq -er '.properties.status.computedValues.storageName')"

    step "Containers: an image change produces a new revision without losing the volume marker"
    deploy "$test_file" "$app" "${updated_image[@]}" \
        --parameters "password=$password" "${route[@]}"
    updated_revision="$(wait_ready "$web" "$web_revision")"
    timeout 60s az containerapp revision show --name "$web" --revision "$updated_revision" "${ACA_SCOPE[@]}" --output json |
        jq -e '.properties.template.containers[0].image == "docker.io/library/nginx:1.28-alpine"' >/dev/null ||
        fail "the new revision does not run the updated image."
    echo "New revision $updated_revision replaced $web_revision."
    wait_body "https://$host/marker" "$marker"

    step "Containers: an unsupported field is rejected without changing the app"
    if output="$(deploy "$test_file" "$app" "${updated_image[@]}" \
        --parameters "password=$password" "${route[@]}" \
        --parameters webWorkingDir=/tmp 2>&1)"; then
        fail "deploying workingDir must fail."
    fi
    grep -q 'workingDir' <<<"$output" || fail "the error must name workingDir."
    [[ "$(latest_revision "$web")" == "$updated_revision" ]] || fail "a rejected deployment changed the web revision."
    echo "workingDir was rejected; web still runs $updated_revision."
    if output="$(deploy "$test_file" "$app" "${updated_image[@]}" \
        --parameters "password=$password" "${route[@]}" \
        --parameters dataMountPath=/ 2>&1)"; then
        fail "mounting a persistent volume at / must fail."
    fi
    grep -q 'Mount path / must be' <<<"$output" || fail "the error must name the invalid mount path."

    step "Containers: growing a secret keeps existing URLs; renaming a key fails"
    deploy "$test_file" "$app" "${updated_image[@]}" \
        --parameters "password=$password" "${route[@]}" --parameters keySet=expanded
    updated_revision="$(wait_ready "$web" "$updated_revision")"
    wait_body "https://$host/digest" "$digest"
    vault_after="$(rad resource show Radius.Security/secrets "$secret_name" --application "$app" -o json |
        jq -ce '.properties.status.computedValues.keyVaultUrls')"
    jq -e --argjson before "$vault_before" '
        keys == ["password", "token", "username"] and del(.token) == $before' \
        <<<"$vault_after" >/dev/null || fail "adding a key changed existing Key Vault URLs."

    if [[ "${RTC_ACA_CHECK_SECRET_ROTATION:-false}" == true ]]; then
        step "Containers: ACA picks up a rotated value without creating a revision"
        password="$(openssl rand -hex 24)"
        digest="$(printf '%s' "$password" | openssl dgst -sha256 -r | cut -d ' ' -f 1)"
        deploy "$test_file" "$app" "${updated_image[@]}" \
            --parameters "password=$password" "${route[@]}" --parameters keySet=expanded
        wait_body "https://$host/digest" "$digest" 2400
        [[ "$(latest_revision "$web")" == "$updated_revision" ]] || fail "secret rotation created a new app revision."
    fi
    if output="$(deploy "$test_file" "$app" "${updated_image[@]}" \
        --parameters "password=$password" "${route[@]}" \
        --parameters keySet=renamed 2>&1)"; then
        fail "renaming a Key Vault key must fail."
    fi
    grep -q 'Removing or renaming Key Vault keys' <<<"$output" || fail "the error must explain why the rename failed."
    [[ "$(latest_revision "$web")" == "$updated_revision" ]] || fail "the rejected rename changed the web revision."

    local -a extras=("$test_file" "$app" --parameters "password=$password" "${route[@]}" --parameters keySet=expanded)
    check_http_scaling "$web" "$host" "${extras[@]}"
    check_private_image_and_init "$web" "$host" "$password" "${extras[@]}"
    if [[ "${RTC_ACA_CHECK_RESOURCE_SCALING:-false}" == true ]]; then
        check_resource_scaling "$web" "$host" "${extras[@]}"
    fi

    step "Containers: rad app delete"
    delete_and_confirm "$app" "$host"
    timeout 60s az resource list "${ACA_SCOPE[@]}" --tag "radapp.io-application=$app" --output json |
        jq -e 'length == 0' >/dev/null || fail "tagged Azure resources of $app remain after deletion."
    timeout 60s az containerapp env storage list --name "${AZURE_ACA_ENVIRONMENT_ID##*/}" \
        "${ACA_SCOPE[@]}" --output json |
        jq -e --arg name "$storage_name" 'all(.[]; .name != $name)' >/dev/null ||
        fail "the Azure Files binding remains after app deletion."
}

check_routes() {
    local app="aca-rt-$SUFFIX" a b host rev_a rev_b deadline code
    step "Routes: / and /b reach different apps"
    deploy Compute/routes/test/azure-aca/app.bicep "$app"
    a="$(container_app "$app" a)"
    b="$(container_app "$app" b)"
    rev_a="$(wait_ready "$a")"
    rev_b="$(wait_ready "$b")"
    host="$(route_hostname "$app" route)"
    wait_body "https://$host/" marker-a
    wait_body "https://$host/b" marker-b
    # Paths match whole segments, so /bx falls through to /.
    wait_body "https://$host/bx" marker-a
    echo "https://$host serves / from a and /b from b."

    step "Routes: a route change creates no new app revisions"
    deploy Compute/routes/test/azure-aca/app.bicep "$app" --parameters routeToC=true
    wait_body "https://$host/c" marker-b
    [[ "$(latest_revision "$a")" == "$rev_a" && "$(latest_revision "$b")" == "$rev_b" ]] ||
        fail "changing the route created a new app revision."
    echo "/c reaches b; apps still run $rev_a and $rev_b."

    step "Routes: deleting the route stops traffic and leaves the apps running"
    timeout 10m rad resource delete Radius.Compute/routes route --application "$app" --yes
    # The route is gone once the environment no longer lists its config and its
    # host stops serving the app. A transient error alone doesn't prove that.
    deadline=$((SECONDS + 300))
    code=""
    while ((SECONDS < deadline)); do
        if route_configs | jq -e --arg host "$host" 'all(.value[]; .properties.fqdn != $host)' >/dev/null; then
            code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "https://$host/")" || code=unreachable
            [[ "$code" == 404 || "$code" == unreachable ]] && break
        fi
        sleep 10
    done
    [[ "$code" == 404 || "$code" == unreachable ]] ||
        fail "the route config or traffic to https://$host/ remains after the route was deleted (last status: ${code:-config listed})."
    [[ "$(wait_ready "$a")" == "$rev_a" && "$(wait_ready "$b")" == "$rev_b" ]] ||
        fail "the apps changed revision when the route was deleted."
    echo "The route config is gone and https://$host/ returns $code; both apps still run their ready revisions."

    step "Routes: rad app delete"
    delete_and_confirm "$app" "$host"
}

check_dapr_client() {
    local app="$1" resource="$2" id="$3" port="$4" previous="${5:-}" name
    name="$(container_app "$app" "$resource")"
    show_app "$name" | jq -e --arg id "$id" --argjson port "$port" '
        .properties.configuration.dapr |
        .enabled == true and .appId == $id and (.appPort // 0) == $port
    ' >/dev/null || fail "Unexpected Dapr sidecar configuration for $resource."
    wait_ready "$name" "$previous"
}

dapr_components() {
    timeout 60s az rest --method get -o json --url \
        "${AZURE_ACA_ENVIRONMENT_ID}/daprComponents?api-version=2025-01-01"
}

check_dapr_component() {
    local app="$1" type="$2" resource="$3" component_type="$4" scopes="$5" name
    name="$(rad resource show "Radius.Dapr/$type" "$resource" --application "$app" \
        -o json | jq -er '.properties.componentName')"
    dapr_components | jq -e --arg name "$name" --arg type "$component_type" \
        --argjson scopes "$scopes" 'any(.value[]; .name == $name
        and .properties.componentType == $type
        and (.properties.scopes | sort) == ($scopes | sort))' >/dev/null ||
        fail "ACA component $name is missing or has the wrong type or scopes."
}

check_dapr() {
    local prefix="$AZURE_RESOURCE_GROUP" previous
    local state="Dapr/stateStores/test/app.bicep"
    local -a aca=(--parameters "aca=@$PWD/aca-dapr-true.json")
    printf 'true\n' >aca-dapr-true.json

    step "Dapr: state survives a read-only client revision"
    deploy "$state" "$prefix-state" --parameters "stateKey=$prefix-state"
    previous="$(check_dapr_client "$prefix-state" daprstateclient dapr-state-client 0)"
    check_dapr_component "$prefix-state" stateStores statestore state.redis \
        '["dapr-state-client"]'
    deploy "$state" "$prefix-state" --parameters "stateKey=$prefix-state" \
        --parameters "readOnly=@$PWD/aca-dapr-true.json"
    check_dapr_client "$prefix-state" daprstateclient dapr-state-client 0 "$previous"
    delete_and_confirm "$prefix-state"

    step "Dapr: read the seeded configuration and check a missing key"
    [[ "$(aca_dapr_redis SET "$prefix-config" 'dapr-config-ok||1' EX 7200)" == OK ]] ||
        fail "Could not seed the shared Redis configuration key."
    deploy "Dapr/configurationStores/test/app.bicep" "$prefix-config" \
        --parameters "configKey=$prefix-config"
    check_dapr_client "$prefix-config" daprconfigclient dapr-config-client 0
    check_dapr_component "$prefix-config" configurationStores configstore configuration.redis \
        '["dapr-config-client"]'
    delete_and_confirm "$prefix-config"

    step "Dapr: Key Vault allows one secret and both RBAC and component scope deny access"
    deploy "Dapr/secretStores/test/app.bicep" "$prefix-secret" "${aca[@]}"
    check_dapr_client "$prefix-secret" daprsecretclient dapr-secret-client 0
    check_dapr_client "$prefix-secret" daprsecretdenied dapr-secret-denied 0
    check_dapr_component "$prefix-secret" secretStores secretstore secretstores.azure.keyvault \
        '["dapr-secret-client"]'
    delete_and_confirm "$prefix-secret"

    step "Dapr: send from the publisher and receive on a separate subscriber"
    deploy "Dapr/pubSubBrokers/test/app.bicep" "$prefix-pubsub" "${aca[@]}"
    check_dapr_client "$prefix-pubsub" daprpublisher dapr-publisher 0
    check_dapr_client "$prefix-pubsub" daprpubsubclient dapr-pubsub-client 3000
    check_dapr_component "$prefix-pubsub" pubSubBrokers pubsub pubsub.azure.servicebus.topics \
        '["dapr-publisher", "dapr-pubsub-client"]'
    delete_and_confirm "$prefix-pubsub"

    dapr_components | jq -e '.value == []' >/dev/null ||
        fail "Dapr components remain in the dedicated ACA environment after rad app delete."
    aca_dapr_cleanup_keys
}

check_containers
check_routes
if [[ "${RTC_ACA_CHECK_DAPR:-false}" == true ]]; then
    check_dapr
fi
step "All ACA live checks passed"
