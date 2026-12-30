# Azure Container Apps Recipe Pack

This directory contains the **Azure Container Apps (ACA) Recipe Pack**, a collection of Recipes that run Radius Containers as Azure Container Apps in an existing Container Apps environment and expose them through that environment's HTTP routes.

| File | Description |
| --- | --- |
| `azure-aca.bicep` | Recipe Pack wiring the Bicep Recipes for the ACA-provisioned Resource Types. |

The pack declares a single `Radius.Core/recipePacks` resource whose `recipes` map contains an entry per Resource Type. It does not define an Environment or create the Container Apps environment; reference the pack from a Radius Environment configured with the Azure provider.

The pack is in development. It is not yet part of a Recipe Pack release, so its `:latest` Recipe images may not exist yet. Until then, deploy it with Recipes built from this repository, as the [live test](#testing) does.

## Recipes in this pack

| Resource Type | Kind | Source |
| --- | --- | --- |
| `Radius.Compute/containers` | Bicep | `ghcr.io/radius-project/azure-aca-recipes/containers` |
| `Radius.Compute/routes` | Bicep | `ghcr.io/radius-project/azure-aca-recipes/routes` |
| `Radius.Compute/persistentVolumes` | Bicep | `ghcr.io/radius-project/azure-aca-recipes/persistentvolumes` |
| `Radius.Security/secrets` | Bicep | `ghcr.io/radius-project/azure-aca-recipes/secrets` |

The [secrets Recipe](../../Security/secrets/README.md#azure-container-apps-recipe) provisions Key Vault-backed generic secrets. The [persistent volumes Recipe](../../Compute/persistentVolumes/README.md#azure-container-apps-recipe) provisions SMB storage for `ReadWriteMany` mounts. Dapr, autoscaling, init containers, private registries and TCP between apps are not supported yet. See the [containers](../../Compute/containers/README.md#azure-container-apps-recipe) and [routes](../../Compute/routes/README.md#azure-container-apps-recipe) READMEs for the full list.

On the first deployment, ACA can fail to read a newly granted Key Vault secret while the reader role propagates. If ACA reports that it cannot get the value using the managed identity, wait for the role assignment to propagate and retry. After deleting a Radius secret, use a different secret name or have an authorized operator purge its specific soft-deleted vault before recreating the same secret in the same group.

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `acaEnvironmentId` | (required) | Full ARM ID of an existing Container Apps environment. It must be in the resource group of the Radius Environment's Azure provider. |
| `acaLocation` | `''` | Azure region of the Container Apps environment. Empty means the region of the Azure provider resource group. Set it when the two differ. |
| `acrLoginServer` | `''` | Azure Container Registry login server (`<registry>.azurecr.io`) for private workload and init images. Set it together with `acrPullIdentityId`. |
| `acrPullIdentityId` | `''` | Full ARM ID of the existing user-assigned managed identity authorized to pull images from `acrLoginServer`. |
| `allowHttpRoutes` | `false` | Allow `Radius.Compute/routes` to expose apps on the environment's public endpoint. While `false`, deploying a route fails. |

Radius applies a resource's `recipe.parameters` on top of these values, so the Recipes reject any resource that sets one of them. Only the platform engineer controls them, through the pack.

For private images, provision the registry and identity before deploying the pack. Enable [ARM audience tokens for the registry](https://learn.microsoft.com/azure/container-apps/managed-identity-image-pull) and grant the identity pull access, for example `AcrPull` on a registry using registry-level role assignments. The Recipe uses that identity only when an image's registry host matches `acrLoginServer`. It does not create, grant access to, or delete the registry or identity. Allow role assignment propagation before deploying containers. Check the latest revision is Healthy and serves requests; a successful Radius deployment alone does not establish that the image was pulled.

### Exposure model

Every Container App the containers Recipe creates uses **internal** ingress: it is reachable only from inside the Container Apps environment, at the host published in `hosts`. Internal ingress redirects HTTP to HTTPS, so peers should call `https://<host>`. The only way to reach an app from outside is a `Radius.Compute/routes` resource, and routes work only after a platform engineer sets `allowHttpRoutes` to `true`. Each route becomes one `httpRouteConfigs` child of the environment and is served at `https://<route hostname>/` on the environment's public endpoint.

### Migrating from the early-access pack

The early-access ACA Recipes named the environment parameter `containerAppsEnvironmentId` and exposed apps through an `ingressExternal` flag. This pack uses `acaEnvironmentId` instead, and apps are always internal. To migrate, pass the same environment ID as `acaEnvironmentId`, enable `allowHttpRoutes`, and add a `Radius.Compute/routes` resource for each app that was external.

## Deploying

Create a Container Apps environment in the Azure provider resource group (workload profiles enabled, Consumption profile), and configure a Radius Environment with the Azure provider:

```bash
rad env update default \
  --azure-subscription-id <subscription-id> \
  --azure-resource-group <resource-group>
```

Deploy the Recipe Pack into that Environment. `allowHttpRoutes` is a boolean, and `rad deploy --parameters name=value` always sends a string, which the deployment rejects. Pass it from a JSON file instead; `name=@file` sends the file's JSON value:

```bash
echo true > allow-http-routes.json
rad deploy recipe-packs/azure-aca/azure-aca.bicep \
  --environment default \
  --parameters acaEnvironmentId=<container-apps-environment-id> \
  --parameters allowHttpRoutes=@allow-http-routes.json
```

Associate the pack with the Environment. `--recipe-packs` replaces the Environment's pack list, and each Resource Type can have only one Recipe across the associated packs, so do not combine `azure-aca` with another pack that provides `Radius.Compute/containers` or `Radius.Compute/routes`:

```bash
rad env update default --recipe-packs azure-aca
```

## Testing

- `make test-azure-aca` compiles each Recipe, snapshots the ARM output for sample inputs and checks that invalid inputs are rejected. It needs the Radius CLI (for its Bicep) and Node, and no Azure access.
- `make test-aca-e2e` runs the live test from your machine against your own subscription. It creates a new resource group with a Container Apps environment and a local kind cluster with Radius, deploys this pack with Recipes built from your checkout, runs the test applications and checks, and deletes the resource group and cluster when it exits, even on failure. Set `KEEP_RESOURCES=1` to keep them for debugging; the script prints the commands that delete them.

Use a current Azure CLI with `az acr create --role-assignment-mode` and `az acr config authentication-as-arm`. Use `RTC_ACA_USE_PUBLISHED_PACK=true` only when the published containers Recipe already supports the registry parameters in this checkout; the default local mode builds the matching Recipes.

```bash
AZURE_SUBSCRIPTION_ID=<subscription-id> \
AZURE_TENANT_ID=<tenant-id> \
AZURE_CLIENT_ID=<service-principal-app-id> \
AZURE_CLIENT_SECRET=<service-principal-secret> \
AZURE_LOCATION=westus3 \
make test-aca-e2e
```

The test principal needs Contributor on the subscription to create the resource group, plus permission to assign and remove Key Vault Secrets User for its per-vault reader identities and `AcrPull` for the registry identity. It also needs `Microsoft.KeyVault/locations/deletedVaults/read` and `Microsoft.KeyVault/locations/deletedVaults/purge/action` at subscription scope (the Key Vault Purge Operator role supplies vault purge access). The test requires Bash 5, GNU `timeout`, Docker, kind, kubectl, Helm, the Azure CLI, the Radius CLI, jq, OpenSSL and Node (the version in `.node-version`). On macOS, install `bash` and `coreutils` with Homebrew and put `$(brew --prefix coreutils)/libexec/gnubin` on your `PATH` so that `timeout` is found. `AZURE_RESOURCE_GROUP` optionally names the new group (default `aca-e2e-<random>`); the test refuses to use a group that already exists and only deletes a group that carries its own `rtcAcaRun` tag.

In CI, `test-azure-aca.yaml` runs the same test on pull requests to `main` that touch ACA paths (after the approval gate for external pull requests), nightly, and for Radius release candidates. The test checks HTTP wake from zero, ordered init containers and authenticated pulls from a disposable registry in the run's group. The nightly run also exercises CPU and memory scaling and waits for Key Vault rotation without a new revision. The secrets Recipe copies a test group's `rtcAcaRun` tag onto its vaults so that cleanup can prove their ownership after soft delete. The nightly sweep deletes owned `rrttest-*-aca` groups older than 6 hours and retries purge for matching vaults soft-deleted more than 6 hours ago whose group is gone.
