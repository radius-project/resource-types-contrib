# Experimental Azure Container Apps Recipe Pack

`azure-aca` runs a [portable Radius app](app.bicep) on an **existing** Azure Container Apps (ACA) managed environment. The [pack](azure-aca.bicep) uses native HTTPS ingress, a Key Vault reference and a writable Azure Files mount. This is a subset of [radius-project/radius#13377](https://github.com/radius-project/radius/issues/13377) and the [core resource mappings](https://github.com/radius-project/radius/blob/main/eng/design-notes/extensibility/2026-10-ecs-aca-core-resource-mappings.md). It is outside automatic pack discovery and publication. It does not replace the ACI or default packs.

## Scope

- [Containers](modules/containers.bicep): one public Linux image, one HTTP listener on a TCP port, one replica, optional command, arguments and plain environment variables. Use an ACA-compatible container name. Omit requests for 0.25 CPU and 512 MiB, or request matching multiples through 2 CPU and 4096 MiB (`'0.25'`, `'0.5'`, `'0.75'`, `'1'`, etc.). No limits, probes, working directory, init containers, autoscaling, platform options, Dapr or Radius routes.
- [Secrets](modules/secrets.bicep): one generic, nonempty string key. A user-assigned identity has **Key Vault Secrets User** only on this secret's dedicated vault. ACA resolves the versionless URL. No base64, secret volumes or registry credentials.
- [Persistent volumes](modules/persistentvolumes.bicep): one positive `sizeInGib`, one `ReadWriteMany` SMB share and one mount. The storage account key goes directly to the environment storage binding. The app receives only a mount. Other workloads in that environment can reference the binding; use a trusted test environment.

Declare dependencies in `connections`. Match `secretKeyRef` by secret resource name and key, and `persistentVolume.resourceId` by connection source, not alias. Unless disabled, `CONNECTION_<ALIAS>_<KEY>` references the secret and volume defaults expose the declared size and access mode. Explicit variables take precedence. Both connections are optional.

## Prerequisites

Use Bash on Linux with `jq`, OpenSSL, curl, Azure CLI with `containerapp`, and a configured `rad` workspace with the Azure provider credential. Use a matching Radius CLI and control plane with Recipe Packs, `context.azure.resourceNameHash` and the three `2025-08-01-preview` types from this repository. Check `rad resource-type list` and [register any missing types](../../docs/contributing/testing-resource-types-recipes.md) before continuing.

Use an existing Consumption-capable environment in the **same subscription and Azure resource group** as the provider. Allow public image pulls, Key Vault access and SMB to Azure Files (TCP 445). The Radius provisioning identity needs rights to create and delete the resources, write secrets and environment storage, list storage keys, assign the identity and manage the vault's role assignment. Shared key access must be permitted. Use disposable data; Azure charges apply.

From the repository root, prepare the ignored Bicep configuration. The optional local test uses Node.js 24 and cached Radius types. It compiles all five templates and evaluates synthetic snapshots, not Azure resources.

```bash
cd experimental/azure-aca
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep download
"$HOME/.rad/bin/bicep" restore azure-aca.bicep
node --test test.js
```

## Opt-in lifecycle smoke test

Use [smoke.js](smoke.js) instead of the manual registration, deployment and cleanup steps below. It requires Node.js 24 or later on Linux, the prerequisites above and **all three modules already published** at the same tag. It never publishes modules. The signed-in Azure CLI user needs read access to the resource group, Container Apps environment, apps and storage bindings. The named Radius workspace must allow listing, creating and deleting groups and managing their contents.

From `experimental/azure-aca`, export `WORKSPACE` (Radius workspace name), `SUBSCRIPTION` (Azure subscription ID), `AZURE_RG`, `ACA_ENV`, `REPO` and `TAG` as described below. **This creates billable resources and deletes the test data.** By default, run from a host that can resolve and reach the internal HTTPS endpoint inside the same ACA environment. For a deliberately public, unauthenticated demo on an internet-facing environment only, append `--external`. The runner ignores `EXTERNAL` and never changes ingress on a failed probe.

```bash
node smoke.js --live
```

The runner checks that its random Radius group name is unused before creating it. Do not add anything to this group. It deploys the pack and sample, passes a new disposable token on stdin for each release and checks HTTPS 200 with `secret=present current=v1 first=v1`, then `secret=present current=v2 first=v1` on the same app and storage binding. It retries each readiness and inventory check up to 30 times, five seconds apart, with a ten-second HTTPS timeout.

After success or a failed probe, the runner deletes the container first and waits up to 600 seconds for Azure to remove it before deleting the Radius application. It checks that the app, storage account, vault, identity and environment storage binding are gone, removes the Radius environment, pack and group, then verifies that the group is gone and the original ACA environment still has the same ID and location. It never deletes the Azure resource group or managed environment.

If a deployment leaves ownership uncertain or a cleanup step fails, the runner exits nonzero without forcing deletion. Use the printed group name, error code and correlation ID when available to [diagnose](#diagnose-before-cleanup) and [finish cleanup](#clean-up) manually. To exercise only the stubbed lifecycle checks without any cloud access or Bicep cache, run `node --test --test-name-pattern=smoke test.js`.

## Publish and register

Set `SUBSCRIPTION`, `AZURE_RG`, `ACA_ENV` (existing environment name), `REPO` (registry host and repository prefix without `br:` or trailing slash) and `TAG` (a fresh immutable tag). Sign in to Azure and your OCI registry first. Radius must be able to pull all three modules; use a registry readable by the control plane, not a workstation-only registry. No prepublished ACA modules are assumed.

```bash
set -euo pipefail
azure=(--subscription "$SUBSCRIPTION" --resource-group "$AZURE_RG")
env_info=$(az containerapp env show "${azure[@]}" --name "$ACA_ENV" -o json)
env_id=$(jq -er .id <<<"$env_info")
location=$(jq -er .location <<<"$env_info")
for module in containers secrets persistentvolumes; do
  rad bicep publish --file "modules/$module.bicep" --target "br:$REPO/$module:$TAG"
done
```

Create a fresh **Radius** group and environment. The pack list is replaced, not merged. Ingress defaults to internal. For a public demo only, set `EXTERNAL=true` before this step on an internet-facing environment. That exposes every app using this pack without authentication.

```bash
group="aca-demo-$(openssl rand -hex 4)"
rad group create "$group"
rad env create demo -g "$group" --azure-subscription-id "$SUBSCRIPTION" --azure-resource-group "$AZURE_RG"
rad deploy azure-aca.bicep -g "$group" -e demo \
  -p recipeRepository="$REPO" -p recipeTag="$TAG" \
  -p acaEnvironmentId="$env_id" -p acaLocation="$location" \
  -p externalIngress=@/dev/stdin <<<"${EXTERNAL:-false}"
rad env update demo -g "$group" --recipe-packs azure-aca
```

## Deploy, verify and update

Keep the same shell and group. Generate a disposable value for each deployment and pipe it as a JSON string into the secure parameter. Never put credentials in pack or environment parameters, arguments, logs or source control.

```bash
deploy_demo() {
  openssl rand -hex 32 | jq -R . | rad deploy app.bicep -g "$group" -e demo \
    -p token=@/dev/stdin -p release="$1"
}
deploy_demo v1
host=$(rad resource show Radius.Compute/containers demo-web -g "$group" -o json | jq -er '.properties.hosts.web')
app_id=$(az containerapp show "${azure[@]}" -n "${host%%.*}" --query id -o tsv)
printf 'https://%s/\n' "$host"
```

Run `curl -fsS "https://$host/"` from another app **inside the same ACA environment** for internal ingress, or from your workstation for a public demo. Expect `secret=present current=v1 first=v1`. The server starts only after checking that the secret is nonempty. It serves a status page, not the mount or secret.

Run `deploy_demo v2` and repeat the HTTPS request after the new revision is ready. Expect `secret=present current=v2 first=v1`: the new process read the original marker from the share. This does not prove immediate secret rotation; ACA refreshes versionless references asynchronously.

## Diagnose before cleanup

On failure, preserve the Radius error code and correlation ID before deleting anything. Inspect failed ARM operations in the resource group's Activity Log, following the correlation ID to the innermost error. Do not dump request bodies, secret resources or storage keys.

```bash
az monitor activity-log list "${azure[@]}" --offset 1h --status Failed \
  --query '[].{time:eventTimestamp,operation:operationName.value,resource:resourceId,correlation:correlationId}' -o table
```

Check the environment ID and region, role assignment permissions, vault reachability, storage policy and SMB connectivity. A new vault role can take time to propagate; retry `deploy_demo v1` in the same group after it takes effect. If deployment failed before `app_id` was saved, identify the specific app from the failed operation and confirm its ID before cleanup. Skip checks only for resources confirmed never created. If Radius requires `--force` after a failed deployment, inventory the Azure resources first: forced deletion can leave orphans.

## Clean up

Remove the workload **first** and wait for Azure deletion before removing the identity or binding. Deleting the volume destroys its share and data. Do not delete the Azure resource group or managed environment.

```bash
rad resource delete Radius.Compute/containers demo-web -g "$group" --yes
az resource wait --deleted --ids "$app_id" --api-version 2025-01-01 --timeout 600
rad app delete files-demo -g "$group" --yes
rad env delete demo -g "$group" --yes
rad recipe-pack delete azure-aca -g "$group" --yes
rad group delete "$group" --yes
az containerapp list "${azure[@]}" --query "[?id=='$app_id'].id" -o json | jq -e 'length == 0'
test "$(az containerapp env show "${azure[@]}" --name "$ACA_ENV" --query id -o tsv)" = "$env_id"
az containerapp env storage list "${azure[@]}" --name "$ACA_ENV" --query '[].name' -o tsv
```

Expect `true`, a successful environment ID comparison and no leftover binding from this run. A soft-deleted vault reserves its name; use a fresh Radius group for another run. The published modules remain in your registry.
