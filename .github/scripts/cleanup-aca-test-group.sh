#!/bin/bash

# Delete the run's tagged group and purge only its tagged, soft-deleted vaults.
set -euo pipefail

: "${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP}"
: "${AZURE_SUBSCRIPTION_ID:?Set AZURE_SUBSCRIPTION_ID}"
: "${RTC_ACA_RUN_OWNER:?Set RTC_ACA_RUN_OWNER}"
if (($# > 1)) || [[ -n "${1:-}" && "$1" != --orphaned ]]; then
    echo "Usage: $0 [--orphaned]" >&2
    exit 1
fi
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly VAULT_PREFIX="/subscriptions/$AZURE_SUBSCRIPTION_ID/resourceGroups/$AZURE_RESOURCE_GROUP/providers/Microsoft.KeyVault/vaults/"

owned_deleted_vaults() {
    timeout 60s az keyvault list-deleted --subscription "$AZURE_SUBSCRIPTION_ID" --output json |
        jq -ce --arg prefix "${VAULT_PREFIX,,}" --arg owner "$RTC_ACA_RUN_OWNER" '
            if type != "array" then error("Expected an array of deleted vaults") else
                [.[] | select((.properties.vaultId | ascii_downcase | startswith($prefix))
                    and .properties.tags.rtcAcaRun == $owner)
                    | {name, location: .properties.location}]
            end'
}

exists="$(timeout 30s az group exists --name "$AZURE_RESOURCE_GROUP" \
    --subscription "$AZURE_SUBSCRIPTION_ID" --output tsv)"
expected='[]'
case "$exists" in
    true)
        if [[ "${1:-}" == --orphaned ]]; then
            echo "Keeping vaults for $AZURE_RESOURCE_GROUP; the group still exists."
            exit 0
        fi
        owner="$(timeout 30s az group show --name "$AZURE_RESOURCE_GROUP" \
            --subscription "$AZURE_SUBSCRIPTION_ID" --query tags.rtcAcaRun --output tsv)"
        if [[ "$owner" != "$RTC_ACA_RUN_OWNER" ]]; then
            echo "Error: refusing to delete $AZURE_RESOURCE_GROUP; it does not carry this run's rtcAcaRun tag." >&2
            exit 1
        fi
        expected="$(timeout 60s az keyvault list --resource-group "$AZURE_RESOURCE_GROUP" \
            --subscription "$AZURE_SUBSCRIPTION_ID" --output json |
            jq -ce --arg owner "$RTC_ACA_RUN_OWNER" '
                if type != "array" then error("Expected an array of live vaults") else
                    [.[] | select(.tags.rtcAcaRun == $owner) | .name]
                end')"
        bash "$SCRIPT_DIR/cleanup-azure-resources.sh"
        ;;
    false) echo "Resource group $AZURE_RESOURCE_GROUP does not exist." ;;
    *)
        echo "Error: could not determine whether $AZURE_RESOURCE_GROUP exists." >&2
        exit 1
        ;;
esac

# Radius may already have soft-deleted vaults before group cleanup starts.
# Their original resource ID and owner tag still prove their origin.
deadline=$((SECONDS + 60))
while :; do
    deleted="$(owned_deleted_vaults)"
    if jq -e --argjson expected "$expected" '($expected - map(.name)) == []' \
        <<<"$deleted" >/dev/null; then
        break
    fi
    if ((SECONDS >= deadline)); then
        echo "Error: not all of the run's Key Vaults reached soft-delete." >&2
        exit 1
    fi
    sleep 5
done

[[ "$deleted" != '[]' ]] || exit 0
rows="$(jq -r '.[] | [.name, .location] | join("\t")' <<<"$deleted")"
while IFS=$'\t' read -r name location; do
    if [[ -z "$name" || -z "$location" ]]; then
        echo "Error: missing name or location for an owned soft-deleted vault." >&2
        exit 1
    fi
    timeout 90s az keyvault purge --name "$name" --location "$location" \
        --subscription "$AZURE_SUBSCRIPTION_ID" --output none
    echo "Purged Key Vault $name."
done <<<"$rows"

deadline=$((SECONDS + 60))
while :; do
    deleted="$(owned_deleted_vaults)"
    [[ "$deleted" != '[]' ]] || break
    if ((SECONDS >= deadline)); then
        echo "Error: owned soft-deleted vaults remain for $AZURE_RESOURCE_GROUP." >&2
        exit 1
    fi
    sleep 5
done
