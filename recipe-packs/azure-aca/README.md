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

Secrets, volumes, Dapr, autoscaling, init containers, private registries and TCP between apps are not supported yet. The Recipes reject properties they cannot honor with an error that names them; see the [containers](../../Compute/containers/README.md#azure-container-apps-recipe) and [routes](../../Compute/routes/README.md#azure-container-apps-recipe) READMEs for the full list.

## Parameters

| Parameter | Default | Description |
| --- | --- | --- |
| `acaEnvironmentId` | (required) | Full ARM ID of an existing Container Apps environment. It must be in the resource group of the Radius Environment's Azure provider. |
| `acaLocation` | `''` | Azure region of the Container Apps environment. Empty means the region of the Azure provider resource group. Set it when the two differ. |
| `allowHttpRoutes` | `false` | Allow `Radius.Compute/routes` to expose apps on the environment's public endpoint. While `false`, deploying a route fails. |

Radius applies a resource's `recipe.parameters` on top of these values, so the Recipes reject any resource that sets one of them. Only the platform engineer controls them, through the pack.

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

```bash
AZURE_SUBSCRIPTION_ID=<subscription-id> \
AZURE_TENANT_ID=<tenant-id> \
AZURE_CLIENT_ID=<service-principal-app-id> \
AZURE_CLIENT_SECRET=<service-principal-secret> \
AZURE_LOCATION=westus3 \
make test-aca-e2e
```

The service principal needs Contributor on the subscription, because the test creates its own resource group. The test needs Bash 5, GNU `timeout`, Docker, kind, kubectl, Helm, the Azure CLI, the Radius CLI, jq and Node (the version in `.node-version`). On macOS, install `bash` and `coreutils` with Homebrew and put `$(brew --prefix coreutils)/libexec/gnubin` on your `PATH` so that `timeout` is found. `AZURE_RESOURCE_GROUP` optionally names the new group (default `aca-e2e-<random>`); the test refuses to use a group that already exists and only deletes a group that carries its own `rtcAcaRun` tag.

In CI, `test-azure-aca.yaml` runs the same test on pull requests that touch ACA paths (after the approval gate for external pull requests), nightly, and for Radius release candidates. A nightly job deletes any `rrttest-*-aca` resource group older than 6 hours.
