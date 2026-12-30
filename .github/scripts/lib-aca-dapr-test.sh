#!/bin/bash

# Test dependencies and key cleanup for the ACA Dapr lifecycle checks.

set -euo pipefail

aca_dapr_redis() {
    local token host
    : "${RTC_ACA_REDIS_ID:?Set the shared Azure Managed Redis resource ID}"
    : "${RTC_ACA_REDIS_RUNNER_OBJECT_ID:?Set the object ID of the Redis runner principal}"
    host="$(timeout 60s az resource show --ids "$RTC_ACA_REDIS_ID" \
        --query properties.hostName -o tsv)" || return 1
    if [[ ! "$host" =~ ^[a-z0-9-]+\.[a-z0-9-]+\.redis\.azure\.net$ ]]; then
        echo "Error: expected a shared Azure Managed Redis endpoint." >&2
        return 1
    fi
    token="$(timeout 60s az account get-access-token \
        --resource https://redis.azure.com --query accessToken -o tsv)" || return 1
    REDISCLI_AUTH="$token" timeout 60s redis-cli --tls --raw -e \
        --user "$RTC_ACA_REDIS_RUNNER_OBJECT_ID" -h "$host" -p 10000 "$@"
}

aca_dapr_check_test_group() {
    local group="${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP}"
    if [[ ! "$group" =~ ^(rrttest-[0-9]+-[0-9]+-aca|aca-e2e-[a-z0-9]+)$ ]]; then
        echo "Error: ACA Dapr tests require a dedicated test group, not $group." >&2
        return 1
    fi
}

aca_dapr_cleanup_keys() {
    local group="$AZURE_RESOURCE_GROUP" exists owner status key failed=0
    aca_dapr_check_test_group || return 1
    exists="$(timeout 30s az group exists --name "$group" \
        --subscription "$AZURE_SUBSCRIPTION_ID" --output tsv)" || return 1
    case "$exists" in
        true)
            owner="$(timeout 30s az group show --name "$group" \
                --subscription "$AZURE_SUBSCRIPTION_ID" --query tags.rtcAcaRun --output tsv)" || return 1
            if [[ "$owner" != "${RTC_ACA_RUN_OWNER:?Set RTC_ACA_RUN_OWNER}" ]]; then
                echo "Error: refusing Redis cleanup for $group; the group does not carry this run's tag." >&2
                return 1
            fi
            ;;
        false) ;;
        *) echo "Error: could not determine whether $group exists before Redis cleanup." >&2; return 1 ;;
    esac
    local -a keys=("dapr-state-client||$group-state" "$group-config")
    # Delete one at a time: the two keys need not share a Redis partition.
    for key in "${keys[@]}"; do
        if ! aca_dapr_redis DEL "$key" >/dev/null ||
            ! status="$(aca_dapr_redis EXISTS "$key")" || [[ "$status" != 0 ]]; then
            echo "Error: shared Redis test key $key was not removed or its absence could not be verified." >&2
            failed=1
        fi
    done
    ((failed == 0)) || return 1
    echo "Confirmed: shared Redis test keys for $group are absent."
}

aca_dapr_prepare() {
    : "${RTC_ACA_REDIS_ID:?Set the shared Azure Managed Redis resource ID}"
    : "${RTC_ACA_REDIS_IDENTITY_ID:?Set the pre-authorized Redis identity ARM ID}"
    : "${RTC_ACA_REDIS_RUNNER_OBJECT_ID:?Set the object ID of the Redis runner principal}"
    local environment group identity vault_identity bus_identity principal vault bus base
    local name_hash="$1"
    local -a scope=(--resource-group "$AZURE_RESOURCE_GROUP"
        --subscription "$AZURE_SUBSCRIPTION_ID")
    environment="$(rad env show default -o json | jq -er '.id')"
    group="${environment%/providers/*}"
    identity="$(timeout 5m az identity create "${scope[@]}" \
        --name aca-dapr-vault --location "$AZURE_LOCATION" -o json)"
    vault_identity="$(jq -er '.id' <<<"$identity")"
    principal="$(jq -er '.principalId' <<<"$identity")"

    vault="$(timeout 5m az keyvault create "${scope[@]}" \
        --name "acadv$name_hash" --location "$AZURE_LOCATION" \
        --enable-rbac-authorization true --enable-purge-protection false \
        --retention-days 7 --tags "rtcAcaRun=$RTC_ACA_RUN_OWNER" \
        --query id -o tsv)"
    timeout 5m az role assignment create --subscription "$AZURE_SUBSCRIPTION_ID" \
        --assignee-object-id "$RTC_ACA_REDIS_RUNNER_OBJECT_ID" \
        --assignee-principal-type ServicePrincipal --role 'Key Vault Secrets Officer' \
        --scope "$vault" -o none
    local secret value attempt
    for secret in allowed denied; do
        value="dapr-$secret-value"
        for attempt in {1..18}; do
            if timeout 60s az keyvault secret set --vault-name "${vault##*/}" \
                --name "dapr-$secret-secret" --value "$value" -o none; then
                break
            fi
            if ((attempt == 18)); then
                echo "Error: could not seed the ACA Dapr test vault." >&2
                return 1
            fi
            sleep 10
        done
    done
    timeout 5m az role assignment create --subscription "$AZURE_SUBSCRIPTION_ID" \
        --assignee-object-id "$principal" --assignee-principal-type ServicePrincipal \
        --role 'Key Vault Secrets User' --scope "$vault/secrets/dapr-allowed-secret" -o none

    identity="$(timeout 5m az identity create "${scope[@]}" \
        --name aca-dapr-pubsub --location "$AZURE_LOCATION" -o json)"
    bus_identity="$(jq -er '.id' <<<"$identity")"
    principal="$(jq -er '.principalId' <<<"$identity")"
    local namespace="aca-dapr-$name_hash"
    bus="$(timeout 10m az servicebus namespace create "${scope[@]}" \
        --name "$namespace" --location "$AZURE_LOCATION" --sku Standard \
        --disable-local-auth true --query id -o tsv)"
    timeout 5m az servicebus topic create "${scope[@]}" \
        --namespace-name "$namespace" --name radius-test -o none
    timeout 5m az servicebus topic subscription create "${scope[@]}" \
        --namespace-name "$namespace" --topic-name radius-test \
        --name dapr-pubsub-client -o none
    local role
    for role in Sender Receiver; do
        timeout 5m az role assignment create --subscription "$AZURE_SUBSCRIPTION_ID" \
            --assignee-object-id "$principal" --assignee-principal-type ServicePrincipal \
            --role "Azure Service Bus Data $role" --scope "$bus/topics/radius-test" -o none
    done

    base="$(jq -n --arg group "$group" --arg environment "$environment" \
        --arg run "$AZURE_RESOURCE_GROUP" --arg redis "$RTC_ACA_REDIS_ID" \
        --arg redisIdentity "$RTC_ACA_REDIS_IDENTITY_ID" \
        --arg vaultIdentity "$vault_identity" --arg busIdentity "$bus_identity" \
        --arg vault "$vault" --arg bus "$bus" '
        def bind($type; $name; $app; $consumers; $identity):
            {environmentId:$environment, applicationId:"\($group)/providers/Radius.Core/applications/\($run)-\($app)",
             resourceId:"\($group)/providers/Radius.Dapr/\($type)/\($name)", identityId:$identity,
             consumers:($consumers | map_values("\($group)/providers/Radius.Compute/containers/\(.)"))};
        {
            daprStateStore: (bind("stateStores"; "statestore"; "state"; {"dapr-state-client":"daprstateclient"}; $redisIdentity) + {redisId:$redis}),
            daprConfigurationStore: (bind("configurationStores"; "configstore"; "config"; {"dapr-config-client":"daprconfigclient"}; $redisIdentity) + {redisId:$redis}),
            daprVault: (bind("secretStores"; "secretstore"; "secret"; {"dapr-secret-client":"daprsecretclient"}; $vaultIdentity) + {vaultId:$vault}),
            daprPubSub: (bind("pubSubBrokers"; "pubsub"; "pubsub"; {"dapr-publisher":"daprpublisher", "dapr-pubsub-client":"daprpubsubclient"}; $busIdentity) +
                {namespaceId:$bus, topic:"radius-test", publishers:["dapr-publisher"], subscriber:"dapr-pubsub-client"})
        }')"
    export RTC_ACA_DAPR_PARAMS="$base"
}
