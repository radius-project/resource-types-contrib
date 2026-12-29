#!/bin/bash

# Create or delete a Consumption environment in an existing test resource group.
set -euo pipefail

: "${AZURE_SUBSCRIPTION_ID:?Set AZURE_SUBSCRIPTION_ID}"
: "${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP}"
name="${AZURE_ACA_ENVIRONMENT_NAME:-ns-aca-env}"
scope=(--name "$name" --resource-group "$AZURE_RESOURCE_GROUP"
    --subscription "$AZURE_SUBSCRIPTION_ID")

case "${1:-}" in
    create)
        : "${AZURE_LOCATION:?Set AZURE_LOCATION}"
        az containerapp env create "${scope[@]}" --location "$AZURE_LOCATION" \
            --enable-workload-profiles true --logs-destination none --output none
        az containerapp env show "${scope[@]}" --output json |
            jq -er 'select(.properties.provisioningState == "Succeeded") |
                .id | select(type == "string" and length > 0)'
        ;;
    delete)
        az containerapp env delete "${scope[@]}" --yes --output none
        ;;
    *)
        echo "Usage: $0 create|delete" >&2
        exit 1
        ;;
esac
