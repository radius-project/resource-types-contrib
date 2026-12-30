#!/bin/bash

# Check the shared app's Key Vault metadata without reading secret values.
set -euo pipefail

app_name="${1:?Supply the Radius application name}"
workspace_name="${2:?Supply the Radius workspace name}"
secret_name="$(rad resource list Radius.Security/secrets \
    --application "$app_name" --workspace "$workspace_name" -o json |
    jq -er 'if length == 1 then .[0].name else error("Expected one Radius secret") end')"

rad resource show Radius.Security/secrets "$secret_name" \
    --application "$app_name" --workspace "$workspace_name" -o json |
    jq -e '.properties.status.computedValues
        | (.userAssignedIdentityId | test("/userAssignedIdentities/"; "i"))
        and (.keyVaultUrls | keys == ["password", "username"])
        and all(.keyVaultUrls[]; test("^https://[^/]+/secrets/[^/]+$"))' >/dev/null
echo "==> ACA secret publishes a reader identity and versionless Key Vault URLs"
