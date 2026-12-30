#!/bin/bash

# Verify the environment binding is present without requesting its credentials.
set -euo pipefail

app_name="${1:?Supply the Radius application name}"
workspace_name="${2:?Supply the Radius workspace name}"
values="$(rad resource show Radius.Compute/persistentVolumes testvolume \
    --application "$app_name" --workspace "$workspace_name" -o json |
    jq -e '.properties.status.computedValues')"
storage_name="$(jq -er '.storageName | select(length > 0)' <<<"$values")"

jq -e --arg env "${AZURE_ACA_ENVIRONMENT_ID:?Set AZURE_ACA_ENVIRONMENT_ID}" \
    '(.acaEnvironmentId | ascii_downcase) == ($env | ascii_downcase)' <<<"$values" >/dev/null
timeout 60s az containerapp env storage list --name "${AZURE_ACA_ENVIRONMENT_ID##*/}" \
    --resource-group "${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP}" \
    --subscription "${AZURE_SUBSCRIPTION_ID:?Set AZURE_SUBSCRIPTION_ID}" \
    --output json |
    jq -e --arg name "$storage_name" '
        any(.[]; .name == $name and .properties.azureFile.accessMode == "ReadWrite"
            and .properties.azureFile.shareName == "data")' >/dev/null
echo "==> ACA persistent volume has a read-write Azure Files binding"
