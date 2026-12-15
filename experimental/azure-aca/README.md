# Experimental Azure Container Apps Recipe Pack

`azure-aca` runs a [two-service Radius app](app.bicep) on an **existing** Azure Container Apps (ACA) managed environment. The frontend calls the backend over internal HTTPS on every request. Only the backend checks the Key Vault secret and reads the original release marker from Azure Files. An [optional HTTP route](route.bicep) exposes a path to the frontend without enabling direct external ingress on either app.

This prototype implements a subset of [radius-project/radius#13377](https://github.com/radius-project/radius/issues/13377) and the [core resource mappings](https://github.com/radius-project/radius/blob/main/eng/design-notes/extensibility/2026-10-ecs-aca-core-resource-mappings.md). The [pack](azure-aca.bicep) is outside automatic discovery and publication. It does not replace the ACI or default packs.

## Scope

- [Containers](modules/containers.bicep): each `Radius.Compute/containers` resource becomes one Container App with one or more regular Linux containers, optional init containers, one HTTP listener on a TCP port, fixed or autoscaled replicas and optional ACA-managed Dapr. No resource limits, working directory or platform options.
- [Routes](modules/routes.bicep): one `Microsoft.App/managedEnvironments/httpRouteConfigs` per `Radius.Compute/routes` resource, with an HTTPS listener on port 443. The route owns only this child resource. Different rules can target different Container Apps.
- [Secrets](modules/secrets.bicep): each generic Radius secret holds one or more nonempty string keys in its own vault. Its user-assigned identity has **Key Vault Secrets User** on that vault, not individual keys. ACA resolves versionless URLs. No base64, secret volumes or registry credentials.
- [Persistent volumes](modules/persistentvolumes.bicep): each positive `sizeInGib` provisions one `ReadWriteMany` SMB share. A container can mount multiple shares. The storage account key goes directly to the environment storage binding. Other workloads in the same environment can reference that binding; use a trusted test environment.
- [Dapr secret stores](modules/secretstores.bicep) (opt-in): a scoped `secretstores.azure.keyvault` v1 component backed by an existing Azure Key Vault and user-assigned identity.
- [Dapr state stores](modules/statestores.bicep) (opt-in): a scoped `state.redis` v1 component backed by existing Azure Managed Redis with Microsoft Entra authentication.
- [Dapr configuration stores](modules/statestores.bicep) (opt-in): a separate `configuration.redis` v1 component for reading configuration from existing Azure Managed Redis. Both Redis mappings use the same recipe artifact.
- [Dapr pub/sub brokers](modules/pubsubbrokers.bicep) (opt-in): a scoped `pubsub.azure.servicebus.topics` v1 component for one existing Azure Service Bus topic and its subscriptions.

Declare dependencies in `connections`. A peer container supplies only `CONNECTION_<ALIAS>_HOSTS`, a JSON map of container names to provider-returned hosts. The frontend reads `web` from `CONNECTION_BACKEND_HOSTS`; it receives no backend environment, identity, token or mount. Match `secretKeyRef` by secret resource name and key, and `persistentVolume.resourceId` by connection source, not alias. `CONNECTION_<ALIAS>_<KEY>` references the secret and volume defaults expose the declared size and access mode.

### Sidecars and init containers

Use [co-located containers](https://learn.microsoft.com/azure/container-apps/containers#multiple-containers) for processes that share a network, revision and scaling lifecycle. Keep separate Radius resources for independently deployed services such as the demo frontend and backend. ACA names are the lowercased Radius keys and must be valid and unique across both groups. Exactly one regular container declares one TCP port for HTTP ingress. Only its **original Radius key** appears in `hosts` and is eligible for routing. Sidecars can communicate over `localhost` without declaring ports.

Set `initContainer: true` for setup steps. They run sequentially in alphabetical Radius key order (Bicep `items()`), not declaration order. Use zero-padded keys such as `init-10` and `init-20`. Each must exit successfully before the next step or the regular containers start. Init containers cannot declare ports or probes. There is no startup ordering guarantee among regular containers.

For example, add these entries alongside `web` in the backend's `properties.containers`. The init step prepares a directory on the existing share and the sidecar records a heartbeat. Neither receives the backend's explicit `TOKEN` variable.

```bicep
'init-10': {
  initContainer: true
  image: 'docker.io/library/busybox:1.37.0'
  command: ['mkdir', '-p', '/data/status']
  volumeMounts: [{ volumeName: 'data', mountPath: '/data' }]
}
heartbeat: {
  image: 'docker.io/library/busybox:1.37.0'
  command: ['sh', '-ec']
  args: ['while true; do date -u > /data/status/heartbeat; sleep 60; done']
  volumeMounts: [{ volumeName: 'data', mountPath: '/data' }]
}
```

Connection defaults apply to **every** regular and init container. Explicit variables override them only in that container. When only one sibling needs a secret, set `disableDefaultEnvVars: true` on the connection and declare its `secretKeyRef` only there. Mount paths must not overlap within a container, but siblings can mount the same volume at the same path. ACA identities and registry configuration belong to the app, not individual containers. Only co-locate mutually trusted workloads.

Omitting requests allocates 0.25 vCPU and 512 MiB **per container**. Request matching multiples (`'0.25'`, `'0.5'`, `'0.75'`, `'1'`, etc.). The prototype uses the Consumption-only profile ceiling of 2 vCPU and 4096 MiB per replica, not the maximum of every ACA plan. Regular containers count together; each sequential init step is checked separately. Adding the example increases the running backend allocation to 0.5 vCPU and 1024 MiB. The default demo does not include these siblings.

### ACA-managed Dapr sidecar

The sample leaves Dapr disabled. To opt in, add this block to the backend's `properties`, alongside `containers`, not inside `web`:

```bicep
extensions: {
  daprSidecar: {}
}
```

ACA manages [one Dapr sidecar per replica](https://learn.microsoft.com/azure/container-apps/dapr-overview) for the whole Container App. The recipe uses the generated ACA app name as the stable Dapr app ID and the regular container's HTTP ingress target port as the application port. It adds no workload image or separate resource. Remove `daprSidecar` and redeploy to explicitly disable Dapr.

To override either default, use `daprSidecar: { appId: 'orders-api', appPort: 9090 }`. The application must listen for HTTP on the chosen port. This setting does not change ingress or routes. Use an ID unique in the ACA environment. This prototype accepts 1–32 lowercase letters, digits and single hyphens, starting with a letter and ending with a letter or digit. Ports must be 1–65535. When Dapr is enabled, neither the ingress target nor `appPort` can use the sidecar's ports 3500 and 50001.

Only `appId` and `appPort` are supported. The recipe rejects named Dapr configurations (`config`) and other extensions. Enabling the sidecar alone neither installs a runtime nor grants access to a secret store.

### Replicas and autoscaling

The demo keeps one replica of each app. Without `autoScaling`, `replicas: 3` sets both the minimum and maximum to three. Fixed counts must be 1 to 1,000. With `autoScaling`, `replicas` is the floor (default 1) and `maxReplicas` is the ceiling (default 10, range 1 to 1,000). The floor cannot exceed the ceiling. Capacity and quotas still apply.

For example, add these fields to the frontend's `properties` to [scale on CPU or memory](https://learn.microsoft.com/azure/container-apps/scale-app). The CPU target is 65% of the requested CPU. The memory target is 256 MiB expressed in bytes.

```bicep
replicas: 2
autoScaling: {
  maxReplicas: 8
  metrics: [
    { kind: 'cpu', target: { averageUtilization: 65 } }
    { kind: 'memory', target: { averageValue: 268435456 } }
  ]
}
```

CPU and memory require at least one replica. Each accepts either `averageUtilization` (1 to 100 percent) or a positive integer `averageValue` (whole CPU cores or bytes of memory per replica). Use percentages for fractional CPU allocations. The recipe passes these to KEDA as `Utilization` or `AverageValue`.

To let an idle frontend scale to zero and wake on an HTTP request, use this configuration **instead**. `httpConcurrency` maps a positive per-replica `averageValue` to ACA's native `concurrentRequests` setting. It does not change ingress visibility. The first request after idle can take longer.

```bicep
replicas: 0
autoScaling: {
  maxReplicas: 5
  metrics: [
    { kind: 'custom', customMetric: 'httpConcurrency', target: { averageValue: 20 } }
  ]
}
```

Provide at least one metric, at most one per kind, and exactly one target per metric. Only the HTTP rule alone permits zero replicas. Absolute `target.value`, other custom metrics and arbitrary KEDA configuration are not supported.

### Private workload images

The optional [managed identity pull](https://learn.microsoft.com/azure/container-apps/managed-identity-image-pull) uses one existing Azure Container Registry (ACR) and one existing user-assigned managed identity. This is separate from `recipeRepository`, which Radius uses to fetch the Bicep modules. The sample images remain public.

Allow the ACA environment to reach ACR and enable ARM audience tokens on the registry. Grant the identity [pull access](https://learn.microsoft.com/azure/container-registry/container-registry-rbac-built-in-roles-overview): `AcrPull` for RBAC-only registries or `Container Registry Repository Reader` for ABAC-enabled registries, scoped to the needed repositories where possible. The Radius provisioning identity needs permission to assign the user-assigned identity to the Container App.

Add both parameters to the **pack** deployment in [Publish and register](#publish-and-register). Use the registry's actual login server (including any DNS hash) and the identity's full ARM resource ID, not its client ID:

```bash
-p acrLoginServer=example-abc123.azurecr.io \
-p acrPullIdentityId="/subscriptions/$SUBSCRIPTION/resourceGroups/identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/aca-pull"
```

Set the workload's `image` to a fully qualified reference such as `example-abc123.azurecr.io/team/frontend:v1`. An exact, case-insensitive registry host match on any regular or init image selects the identity. This prototype accepts public Azure `*.azurecr.io` login servers without a scheme, port or path. Other hosts use anonymous pulls. Do not put credentials in the image, application or pack.

The recipe combines the pull identity with any Key Vault identities and sets its [identity lifecycle](https://learn.microsoft.com/azure/container-apps/managed-identity#control-managed-identity-availability) to `None`. ACA can use it for pulls and Key Vault references, but container code cannot request its tokens. The recipe does not create, grant access to or delete the supplied registry or identity. Use a dedicated pull identity and grant only the access appropriate for all workloads using this pack.

### Multiple secrets and Azure Files mounts

The sample still provisions one vault and one share. To extend it, add `username: { value: username }` alongside `token` in `credentials.properties.data` using a secure string parameter. Given a second generic secret `partner` with its own `token` and another persistent volume `archive`, use these fields in the backend's `properties`:

```bicep
connections: {
  credentials: { source: credentials.id }
  partnerApi: { source: partner.id, disableDefaultEnvVars: true }
  files: { source: disk.id, disableDefaultEnvVars: true }
  history: { source: archive.id, disableDefaultEnvVars: true }
}
volumes: {
  data: { persistentVolume: { resourceId: disk.id, accessMode: 'ReadWriteMany' } }
  logs: { persistentVolume: { resourceId: archive.id, accessMode: 'ReadWriteMany' } }
}
```

In `containers.web`, keep the existing image, command, arguments and port, and use:

```bicep
env: {
  RELEASE: { value: release }
  TOKEN: { valueFrom: { secretKeyRef: { secretName: credentials.name, key: 'token' } } }
  PARTNER_TOKEN: { valueFrom: { secretKeyRef: { secretName: partner.name, key: 'token' } } }
}
volumeMounts: [
  { volumeName: 'logs', mountPath: '/archive' }
  { volumeName: 'data', mountPath: '/data' }
]
```

`TOKEN` and `CONNECTION_CREDENTIALS_TOKEN` share one ACA reference. `CONNECTION_CREDENTIALS_USERNAME` is generated automatically. `PARTNER_TOKEN` uses the second vault. A disabled or fully overridden connection contributes no identity unless explicitly referenced. Connect each secret name and volume ID only once. Mount each declared volume by name at an absolute, non-root path without trailing slashes, `.` or `..` segments, duplicates or nested mounts. The storage binding must belong to the configured ACA environment.

**Upgrades:** use a Radius runtime that [preserves server-owned status on update](https://github.com/radius-project/radius/blob/main/pkg/dynamicrp/frontend/statusfilter.go). Upgrade the container recipe before adding keys. It reads both the original `secretKey`/`keyVaultUrl` pair and the new `keyVaultUrls` map. The original key keeps its physical Key Vault name `value` when the resource grows; new keys have stable names derived from the key, not its position. To upgrade an existing single-secret app, redeploy it once before adding connections so Radius records which reference owns the ACA name `credential`. Rotate values or add keys in place. **Do not remove or rename keys in place**: the recipe rejects this because ARM cannot delete a single Key Vault secret while keeping the vault. Instead, create a new Radius secret, move consumers, then remove the old resource and its dedicated vault.

### Health probes

The backend checks HTTP readiness on `/` and TCP liveness on port 8080. Each [ACA probe](https://learn.microsoft.com/azure/container-apps/health-probes) accepts exactly one `httpGet` (absolute path, `http` or `https`, default `http`) or `tcpSocket`. Ports are integers from 1 to 65535 and address the container directly, not the HTTPS ingress. ACA receives uppercase schemes. `exec` is unsupported. The current Radius schema declares only `value` for HTTP headers; ACA also requires a name, so omit custom headers.

If supplied, `initialDelaySeconds` must be 1–60. `periodSeconds` and `timeoutSeconds` accept 1–240 (defaults 10 and 1). `failureThreshold` and `successThreshold` accept 1–10 (defaults 3 and 1); liveness requires `successThreshold: 1`. Only liveness accepts `terminationGracePeriodSeconds` (0–3600), subject to [ACA API support](https://learn.microsoft.com/azure/templates/microsoft.app/2025-01-01/containerapps#containerappprobe).

### Routing and exposure

Both apps are internal by default. [ACA environment routes can expose internal apps](https://learn.microsoft.com/azure/container-apps/rule-based-routing) without changing their ingress settings. Only enable `allowHttpRoutes` in a trusted environment where route authors can be trusted to publish their targets. On an internet-facing environment the route is public and unauthenticated. The demo never targets the backend. For direct ingress on a standalone workload, the full Radius `externalIngressContainerId` replaces the previous pack-wide `externalIngress` switch. Do not combine it with `allowHttpRoutes`.

Deploy the target containers before their routes. A destination is not a Radius connection. The recipe reads the existing Radius container in the route's group, compares the full ID, application, environment, container name and port, then extracts the ACA app name from `properties.hosts[containerName]` after checking the managed environment's internal domain. It does not hash the route ID to guess the target or change existing Container App names.

Only HTTP rules with path matches are supported. Omitted `kind` means HTTP; omitted `httpPath` means `/`. More specific paths come first, with declaration order breaking ties. `/demo` matches `/demo` and `/demo/items`, not `/demonstration`. Paths are case-sensitive and forwarded unchanged. The recipe rejects custom hostnames, non-HTTP kinds, method, header and query filters, empty rules or match lists, and nonliteral or relative paths.

## Prerequisites

Use Bash on Linux with `jq`, OpenSSL, curl, Azure CLI with `containerapp`, and a configured `rad` workspace with the Azure provider credential. Use a matching Radius CLI and control plane with Recipe Packs, `context.azure.resourceNameHash` and the four base `2025-08-01-preview` types above. Check `rad resource-type list` and [register any missing types](../../docs/contributing/testing-resource-types-recipes.md) before continuing.

Use an existing Consumption-capable environment in the **same subscription and Azure resource group** as the provider. Allow public image pulls, Key Vault access and SMB to Azure Files (TCP 445). The Radius provisioning identity needs rights to create and delete the resources, write secrets and environment storage, list storage keys, assign the identity and manage the vault's role assignment. Shared key access must be permitted. Use disposable data; Azure charges apply.

For the optional route, the recipe deployment needs read access to the Radius containers and managed environment, plus permission to create, update and delete `httpRouteConfigs` on that environment. Use an Azure CLI with `az containerapp env http-route-config list`.

From the repository root, prepare the ignored Bicep configuration. With Node.js 24, `rad` and cached Radius types, `node --test test.js` builds temporary local Dapr extensions from the checkout, compiles the templates, substitutes synthetic provider reads for snapshots and tests the clients and lifecycle against local stubs. It does not publish to a registry. Offline tests do not establish live Dapr component loading, managed identity access, Redis connectivity, configuration retrieval, Service Bus delivery or Key Vault denial. The base smoke test does not cover Dapr.

```bash
cd experimental/azure-aca
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep download
"$HOME/.rad/bin/bicep" restore azure-aca.bicep
node --test test.js
```

## Opt-in lifecycle smoke test

Use [smoke.js](smoke.js) instead of the manual registration, deployment and cleanup steps below. It requires Node.js 24 or later on Linux, the prerequisites above and **all four modules already published** at the same tag. It never publishes modules. The signed-in Azure CLI user needs read access to the resource group, Container Apps environment, apps, storage bindings and, for `--external`, HTTP routes. The named Radius workspace must allow listing, creating and deleting groups and managing their contents.

From `experimental/azure-aca`, export `WORKSPACE` (Radius workspace name), `SUBSCRIPTION` (Azure subscription ID), `AZURE_RG`, `ACA_ENV`, `REPO` and `TAG` as described below. **This creates billable resources and deletes the test data.** By default, run from a host that can resolve and reach the internal HTTPS endpoint inside the same ACA environment. For a deliberately public, unauthenticated demo on an internet-facing environment only, append `--external`. The runner ignores `EXTERNAL` and never changes ingress on a failed probe.

```bash
node smoke.js --live
```

The runner checks that its random Radius group name is unused before creating it. Do not add anything to this group. It deploys the pack and sample, passes a new disposable token on stdin for each release and checks HTTPS 200 with `frontend=v1 secret=present current=v1 first=v1`, then `frontend=v1 secret=present current=v2 first=v1` on the same apps and storage binding. `--external` also deploys `/demo`, changes it to `/updated` on the same route and verifies that the only target is the frontend. The private run creates no route. The runner retries HTTPS and deletion inventory checks up to 30 times, five seconds apart, with a ten-second HTTPS timeout.

After success or a failed probe, the runner waits for route deletion before removing the frontend, then the backend, waiting up to 600 seconds for each app before deleting its dependencies. It checks that both apps, storage account, vault, identity and storage binding are gone, removes the Radius environment, pack and group, then verifies that the group is gone and the original ACA environment still has the same ID, location and domain. It never deletes the Azure resource group or managed environment.

If a deployment leaves ownership uncertain or a cleanup step fails, the runner exits nonzero without forcing deletion. Use the printed group name, error code and correlation ID when available to [diagnose](#diagnose-before-cleanup) and [finish cleanup](#clean-up) manually. To exercise only the stubbed lifecycle checks without any cloud access or Bicep cache, run `node --test --test-name-pattern=smoke test.js`.

## Publish and register

Set `SUBSCRIPTION`, `AZURE_RG`, `ACA_ENV` (existing environment name), `REPO` (registry host and repository prefix without `br:` or trailing slash) and `TAG` (a fresh immutable tag). Sign in to Azure and your OCI registry first. Radius must be able to pull all four modules; use a registry readable by the control plane, not a workstation-only registry. No prepublished ACA modules are assumed.

```bash
set -euo pipefail
azure=(--subscription "$SUBSCRIPTION" --resource-group "$AZURE_RG")
env_info=$(az containerapp env show "${azure[@]}" --name "$ACA_ENV" -o json)
env_id=$(jq -er .id <<<"$env_info")
location=$(jq -er .location <<<"$env_info")
for module in containers secrets persistentvolumes routes; do
  rad bicep publish --file "modules/$module.bicep" --target "br:$REPO/$module:$TAG"
done
```

Create a fresh **Radius** group and environment. The pack list is replaced, not merged. For a routed demo only, set `ALLOW_HTTP_ROUTES=true` before this step. The pack otherwise refuses route deployments.

```bash
group="aca-demo-$(openssl rand -hex 16)"
rad group list -o json | jq -e --arg name "$group" 'type == "array" and all(.[]; (.name | ascii_downcase) != $name)'
rad group create "$group"
rad env create demo -g "$group" --azure-subscription-id "$SUBSCRIPTION" --azure-resource-group "$AZURE_RG"
rad deploy azure-aca.bicep -g "$group" -e demo \
  -p recipeRepository="$REPO" -p recipeTag="$TAG" \
  -p acaEnvironmentId="$env_id" -p acaLocation="$location" \
  -p allowHttpRoutes=@/dev/stdin <<<"${ALLOW_HTTP_ROUTES:-false}"
rad env update demo -g "$group" --recipe-packs azure-aca
```

## Optional Dapr components

Supply `daprStore` for one secret store, `daprStateStore` for one state store, `daprConfigurationStore` for one configuration store and `daprPubSub` for one broker. Pass all desired bindings in the **same** pack deployment. Omitted bindings remove their mappings; omitting all four keeps only the four base recipes. Use a fresh Radius group and `demo` environment as in [Publish and register](#publish-and-register) and keep ingress private. The examples below are alternatives to the base pack deployment. Each uses a different application and Dapr app ID.

Declare exactly the approved, nonempty `scopes` on each component. Each consumer must match the configured Radius application, environment, container resource ID and effective Dapr app ID. If multiple bindings approve the same app ID, pin it to the same consumer and connect it to **all** those components. Each connection generates only `CONNECTION_<ALIAS>_COMPONENTNAME`. Explicit overrides and `disableDefaultEnvVars` affect injection, not authorization. The recipe deduplicates attached identities. Do not supply provider metadata, authentication, recipe overrides or incompatible types and versions in the application.

Reserve the app IDs and generated `ss-`, `st-`, `cfg-` and `ps-` component names across the ACA environment. Restrict writes to the pack, environment, approved workloads and identities. Scopes select which sidecars load a component; they are not a tenant boundary. All code in the app shares access to the sidecar and may have access to its identities. Use dedicated identities and enforce access on the backing services. Do not adopt existing components or change bindings while consumers still depend on them.

### Dapr Key Vault example

The [separate example](dapr-app.bicep) connects a private Dapr-enabled client to `Radius.Dapr/secretStores@2025-08-01-preview`. It declares only the dependency and intended Dapr app ID. The platform supplies the backing service through the existing ACA pack. The default app and smoke test do not use this example.

**Platform prerequisites:** use a trusted, isolated ACA environment with [managed Dapr and Key Vault support](https://learn.microsoft.com/azure/container-apps/dapr-component-connect-services). Prepare a dedicated Azure public cloud vault reachable from ACA with Azure RBAC enabled and two disposable, nonempty test secrets called `demo-allowed` and `demo-denied`. Supply an existing user-assigned identity in the ACA provider resource group. Pre-grant **Key Vault Secrets User** only at the `demo-allowed` secret scope, with no inherited access to `demo-denied`. The Radius provisioning identity must be able to read and assign the identity and manage the environment's Dapr components. The recipe looks up the identity's client ID for component metadata and attaches its ARM ID to the approved app. It creates no vault, identity, secret or grant.

Use a fresh Radius group and `demo` environment from [Publish and register](#publish-and-register), with routing and external ingress off. Confirm the `Radius.Dapr/secretStores` type is registered; if missing, [register it from this checkout](../../docs/contributing/testing-resource-types-recipes.md#2-build-your-resource-type) using `Dapr/secretStores`. Generate its local Bicep extension in `experimental/azure-aca` and publish the **additional** module at the same tag as the four base recipes:

```bash
rad bicep publish-extension -f ../../Dapr/secretStores/secretStores.yaml --target ./secretStores-extension.tgz
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep publish --file modules/secretstores.bicep --target "br:$REPO/secretstores:$TAG"
```

Set `VAULT_NAME` and `READER_NAME` to the existing resource names. Use this pack deployment **instead of** the four-module deployment, keeping the same shell and variables. The `consumers` map binds each approved Dapr app ID to a full Radius container resource ID.

```bash
prefix="/planes/radius/local/resourceGroups/$group/providers"
radius_env=$(rad env show demo -g "$group" -o json | jq -er .id)
jq -n --arg prefix "$prefix" --arg env "$radius_env" --arg vault "$VAULT_NAME" --arg reader "$READER_NAME" '{
  environmentId: $env,
  applicationId: ($prefix + "/Radius.Core/applications/dapr-demo"),
  storeId: ($prefix + "/Radius.Dapr/secretStores/demo-store"),
  consumers: {"demo-reader": ($prefix + "/Radius.Compute/containers/demo-client")},
  vaultName: $vault,
  identityName: $reader
}' | rad deploy azure-aca.bicep -g "$group" -e demo \
  -p recipeRepository="$REPO" -p recipeTag="$TAG" \
  -p acaEnvironmentId="$env_id" -p acaLocation="$location" -p daprStore=@/dev/stdin
rad env update demo -g "$group" --recipe-packs azure-aca
rad deploy dapr-app.bicep -g "$group" -e demo
host=$(rad resource show Radius.Compute/containers demo-client -g "$group" -o json | jq -er '.properties.hosts.client')
printf 'https://%s/check\n' "$host"
```

From inside the same ACA environment, request `curl -fsS "https://$host/check"` after the sidecar starts. The [client](dapr-client.js) calls the local [Dapr secrets API](https://docs.dapr.io/reference/api/secrets_api/). It returns HTTP 200 and `allowed=present denied=forbidden` only for a nonempty `demo-allowed` value followed by Dapr `ERR_SECRET_GET` with an underlying Key Vault 403 `ForbiddenByRbac` on `demo-denied`. Missing secrets, unavailable components, generic errors and unexpected access fail the check. The client never returns or logs secret values or provider responses. If the runtime hides the RBAC detail, the check fails rather than inferring denial.

Redeploying the same binding updates the same component under the existing environment. Remove `demo-client` and wait for its ACA deletion before removing `demo-store` and `dapr-demo`. Follow the remaining [cleanup steps](#clean-up) for the dedicated Radius environment, pack and group. Only the generated component belongs to the store. The vault, both secrets, identity and permissions remain platform-owned. Do not adopt a pre-existing component or change the binding while a consumer still depends on it.

### Dapr Azure Managed Redis example

The [state example](dapr-state-app.bicep) declares a `Radius.Dapr/stateStores@2025-08-01-preview` dependency and a private client. It does not require the Key Vault example. Before deployment, verify these prerequisites:

1. Supply an existing Azure Managed Redis instance and user-assigned identity in the ACA provider resource group. The recipe reads the instance hostname and the `default` database. It requires `<instance>.<region>.redis.azure.net` with encrypted connections on port 10000 and [EnterpriseCluster or NoCluster](https://learn.microsoft.com/azure/redis/architecture#cluster-policies). Both use `redisType: node`. `OSSCluster`, plaintext, access keys and actor state are unsupported. Ensure ACA can resolve the regional hostname and reach it even when using a private endpoint.
2. Authorize the identity as a [Redis data user](https://learn.microsoft.com/azure/redis/entra-for-authentication), not just an Azure resource reader. Restrict it to the required Dapr operations and app keys where [Redis ACLs](https://learn.microsoft.com/azure/redis/configure-access-permissions) permit. Use an isolated test instance if fine-grained permissions are unavailable. The Radius provisioning identity needs read access to Redis, the database and the identity, permission to assign the identity, and management access to ACA Dapr components.
3. Confirm the ACA-managed Dapr build supports [Redis Entra authentication](https://github.com/dapr/components-contrib/blob/v1.18.0/common/component/redis/redis.go), [user-assigned client ID selection](https://github.com/dapr/components-contrib/blob/v1.18.0/common/authentication/azure/metadata-properties.go) and [TLS certificate verification](https://github.com/dapr/components-contrib/blob/v1.18.0/common/component/redis/v9client.go). Upstream components-contrib v1.18.0 implements these features; this does **not** establish support in a particular ACA build. The recipe sets `useEntraID` and `enableTLS` to `true`, `insecureSkipTLSVerify` to `false` and `azureClientId` to the existing identity's client ID. Do not use a runtime that ignores certificate verification.

Confirm the state type is registered. If missing, [register it from the checkout](../../docs/contributing/testing-resource-types-recipes.md#2-build-your-resource-type) using `Dapr/stateStores`. From `experimental/azure-aca`, set `REDIS_NAME` and `STATE_IDENTITY_NAME` to the existing resource names, not URLs, keys or client IDs. Use the shell variables and base modules from [Publish and register](#publish-and-register):

```bash
rad bicep publish-extension -f ../../Dapr/stateStores/stateStores.yaml --target ./stateStores-extension.tgz
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep publish --file modules/statestores.bicep --target "br:$REPO/statestores:$TAG"
prefix="/planes/radius/local/resourceGroups/$group/providers"
radius_env=$(rad env show demo -g "$group" -o json | jq -er .id)
jq -n --arg prefix "$prefix" --arg env "$radius_env" --arg redis "$REDIS_NAME" --arg identity "$STATE_IDENTITY_NAME" '{
  environmentId: $env,
  applicationId: ($prefix + "/Radius.Core/applications/state-demo"),
  storeId: ($prefix + "/Radius.Dapr/stateStores/demo-state"),
  consumers: {"demo-state-client": ($prefix + "/Radius.Compute/containers/demo-state-client")},
  redisName: $redis,
  identityName: $identity
}' | rad deploy azure-aca.bicep -g "$group" -e demo \
  -p recipeRepository="$REPO" -p recipeTag="$TAG" \
  -p acaEnvironmentId="$env_id" -p acaLocation="$location" -p daprStateStore=@/dev/stdin
rad env update demo -g "$group" --recipe-packs azure-aca
rad deploy dapr-state-app.bicep -g "$group" -e demo
host=$(rad resource show Radius.Compute/containers demo-state-client -g "$group" -o json | jq -er '.properties.hosts.client')
printf 'https://%s/check\n' "$host"
```

From inside the same ACA environment, run `curl -fsS -X POST "https://$host/check"`. The [client](dapr-state-client.js) uses `CONNECTION_STATE_COMPONENTNAME` and the local [Dapr state API](https://docs.dapr.io/reference/api/state_api/) to write a random value under a unique key with a 60-second TTL, read it back, compare it exactly and delete just that key. Only a successful round trip and deletion return HTTP 200 `state=verified`. HTTP 503 indicates the failed step without returning payloads. The TTL bounds leftovers if a request fails or is interrupted.

Remove `demo-state-client` first and wait for its ACA deletion. Then remove `demo-state` and `state-demo` before cleaning up the dedicated Radius environment, pack and group. The recipe owns only the generated ACA component. Redis, its database and existing data, identity and access policy remain platform-owned. The offline suite uses synthetic provider reads and a stubbed sidecar; a live run must still verify the environment's Dapr build, Redis connectivity, authorization, round trip and cleanup.

### Dapr Redis configuration example

The [private configuration example](dapr-config-app.bicep) reads one non-sensitive key. It needs neither a state store nor a subscription. Use the [Managed Redis prerequisites](#dapr-azure-managed-redis-example), including a verified TLS connection on port 10000, `EnterpriseCluster` or `NoCluster`, and an existing user-assigned identity authorized as a Redis data user. Confirm that your [ACA-managed Dapr build](https://learn.microsoft.com/azure/container-apps/dapr-overview#tier-2-components) supports `configuration.redis` with Entra ID and certificate verification.

Use a dedicated read-only identity. [Upstream Dapr v1.18.0](https://github.com/dapr/components-contrib/blob/v1.18.0/configuration/redis/redis.go) uses `PING` and `INFO replication` during initialization, and `GET` for the named key. Allow the Redis client's connection and version checks, including `INFO server`. Restrict `GET` to `radius-test-key` where ACLs permit. No writes, `KEYS`, `CONFIG SET` or keyspace notifications are needed for this check. If an identity also has state write permissions, component scopes do not remove those permissions.

Confirm `Radius.Dapr/configurationStores@2025-08-01-preview` is registered; if missing, [register the type](../../docs/contributing/testing-resource-types-recipes.md#2-build-your-resource-type) from `Dapr/configurationStores`. Set `REDIS_NAME` and `CONFIG_IDENTITY_NAME` to existing resource names in the provider resource group. Use a fresh tag with the updated `statestores` module, published **once** for both Redis mappings. The separate `cfg-` and `st-` component names remain distinct even when the cache and consumer are shared.

```bash
rad bicep publish-extension -f ../../Dapr/configurationStores/configurationStores.yaml --target ./configurationStores-extension.tgz
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep publish --file modules/statestores.bicep --target "br:$REPO/statestores:$TAG"
prefix="/planes/radius/local/resourceGroups/$group/providers"
radius_env=$(rad env show demo -g "$group" -o json | jq -er .id)
jq -n --arg prefix "$prefix" --arg env "$radius_env" --arg redis "$REDIS_NAME" --arg identity "$CONFIG_IDENTITY_NAME" '{
  environmentId: $env,
  applicationId: ($prefix + "/Radius.Core/applications/config-demo"),
  storeId: ($prefix + "/Radius.Dapr/configurationStores/demo-config"),
  consumers: {"demo-config-client": ($prefix + "/Radius.Compute/containers/demo-config-client")},
  redisName: $redis,
  identityName: $identity
}' | rad deploy azure-aca.bicep -g "$group" -e demo \
  -p recipeRepository="$REPO" -p recipeTag="$TAG" \
  -p acaEnvironmentId="$env_id" -p acaLocation="$location" -p daprConfigurationStore=@/dev/stdin
rad env update demo -g "$group" --recipe-packs azure-aca
rad deploy dapr-config-app.bicep -g "$group" -e demo
host=$(rad resource show Radius.Compute/containers demo-config-client -g "$group" -o json | jq -er '.properties.hosts.client')
printf 'https://%s/check\n' "$host"
```

Immediately before checking, have the platform operator run this command in an authenticated TLS Redis console against the disposable instance's default database, **not** through the app identity:

```text
SET radius-test-key "dapr-config-ok||1" NX EX 600
```

Continue only on `OK`. `NX` prevents overwriting an existing key. If it already exists, stop and use an isolated instance. The new string expires in ten minutes. The [Redis configuration parser](https://github.com/dapr/components-contrib/blob/v1.18.0/configuration/redis/internal/redis_value.go) splits `value||version` into the value and optional version. Use the literal key, not an app-prefixed Dapr state key, JSON object or Redis hash.

From inside the ACA environment, run `curl -fsS "https://$host/check"`. The [client](dapr-config-client.js) calls `GET /v1.0/configuration/{component}?key=radius-test-key` on the local sidecar using `CONNECTION_CONFIG_COMPONENTNAME`. Only HTTP 200 with the exact requested key and expected value returns `configuration=verified`. Missing, mismatched, malformed or timed-out responses fail without echoing data. The client never lists, subscribes to or modifies keys.

Remove `demo-config-client` first and wait for its ACA deletion before removing `demo-config` and `config-demo`. The recipe owns only the generated ACA Dapr component. Redis, data, permissions and the identity stay platform-owned. The disposable key expires without a cleanup write.

### Dapr Azure Service Bus Topics example

The [private pub/sub example](dapr-pubsub-app.bicep) uses one replica as both publisher and subscriber. It requires an ACA-managed Dapr build with [Service Bus Topics](https://docs.dapr.io/reference/components-reference/supported-pubsub/setup-azure-servicebus-topics/), managed identity, [topic scoping](https://docs.dapr.io/developing-applications/building-blocks/pubsub/pubsub-scopes/) and programmatic HTTP subscriptions. It does not require either store.

Prepare these resources **before** deploying the pack:

1. In the ACA provider resource group, use a reachable Standard or Premium Service Bus namespace in public Azure. Create a dedicated, disposable `radius-test` topic and an active, non-session subscription named `demo-pubsub-client` with an all-messages filter and no forwarding or other receivers. For other workloads, precreate one subscription per scoped Dapr app ID. Dapr defaults `consumerID` to the app ID. The recipe sets `disableEntityManagement: true` and limits `allowedTopics` to one literal topic (lowercase letters, digits and internal hyphens).
2. Preauthorize an existing user-assigned identity in the same resource group with [Azure Service Bus Data Sender](https://learn.microsoft.com/azure/service-bus-messaging/authenticate-application#azure-built-in-roles-for-azure-service-bus) on the topic and **Azure Service Bus Data Receiver** on the subscription. No SAS keys, connection strings or management roles are needed by the client. The Radius provisioning identity must be able to read the namespace, topic, subscriptions and identity, assign the identity to ACA and manage Dapr components.
3. Check `rad resource-type list` for `Radius.Dapr/pubSubBrokers@2025-08-01-preview`. If missing, [register it from this checkout](../../docs/contributing/testing-resource-types-recipes.md#2-build-your-resource-type) using `Dapr/pubSubBrokers`. Set `BUS_NAME` to the lowercase namespace name, not a URL, and `BUS_IDENTITY_NAME` to the identity name.

From `experimental/azure-aca`, use the shell variables and base modules from [Publish and register](#publish-and-register):

```bash
rad bicep publish-extension -f ../../Dapr/pubSubBrokers/pubSubBrokers.yaml --target ./pubSubBrokers-extension.tgz
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep publish --file modules/pubsubbrokers.bicep --target "br:$REPO/pubsubbrokers:$TAG"
prefix="/planes/radius/local/resourceGroups/$group/providers"
radius_env=$(rad env show demo -g "$group" -o json | jq -er .id)
jq -n --arg prefix "$prefix" --arg env "$radius_env" --arg bus "$BUS_NAME" --arg identity "$BUS_IDENTITY_NAME" '{
  environmentId: $env,
  applicationId: ($prefix + "/Radius.Core/applications/pubsub-demo"),
  brokerId: ($prefix + "/Radius.Dapr/pubSubBrokers/demo-broker"),
  consumers: {"demo-pubsub-client": ($prefix + "/Radius.Compute/containers/demo-pubsub-client")},
  namespaceName: $bus,
  topicName: "radius-test",
  identityName: $identity
}' | rad deploy azure-aca.bicep -g "$group" -e demo \
  -p recipeRepository="$REPO" -p recipeTag="$TAG" \
  -p acaEnvironmentId="$env_id" -p acaLocation="$location" -p daprPubSub=@/dev/stdin
rad env update demo -g "$group" --recipe-packs azure-aca
rad deploy dapr-pubsub-app.bicep -g "$group" -e demo
host=$(rad resource show Radius.Compute/containers demo-pubsub-client -g "$group" -o json | jq -er '.properties.hosts.client')
printf 'https://%s/check\n' "$host"
```

From inside the same ACA environment, run `curl -fsS -X POST "https://$host/check"`. The [client](dapr-pubsub-client.js) exposes only the check on private ingress port 8080. Dapr uses loopback port 8081 for `GET /dapr/subscribe` and the CloudEvent callback. Each check publishes a new random marker with a 60-second message TTL. HTTP 200 `published=ok received=ok` requires both a successful publish and a matching callback within 15 seconds. A concurrent check returns 409, publish failure returns 503 and missing delivery returns 504. The client acknowledges stale and duplicate messages without logging payloads. Never use a shared subscription. Avoid revision rollouts during the check: correlation is in memory, not shared across replicas.

Remove `demo-pubsub-client` and wait for its ACA deletion before removing `demo-broker` and `pubsub-demo`. The broker owns only its generated ACA Dapr component. The platform operator remains responsible for the namespace, topic, subscriptions, queued or dead-lettered messages, identity and grants. Local snapshots and simulated callbacks do not verify live component loading, role propagation or Service Bus delivery.

## Deploy, verify and update

Keep the same shell and group. Generate a disposable value for each deployment and pipe it as a JSON string into the secure parameter. Never put credentials in pack or environment parameters, arguments, logs or source control.

```bash
deploy_demo() {
  openssl rand -hex 32 | jq -R . | rad deploy app.bicep -g "$group" -e demo \
    -p token=@/dev/stdin -p release="$1" -p frontendRelease="${2:-v1}"
}
deploy_demo v1
backend=$(rad resource show Radius.Compute/containers demo-web -g "$group" -o json | jq -er '.properties.hosts.web')
frontend=$(rad resource show Radius.Compute/containers demo-frontend -g "$group" -o json | jq -er '.properties.hosts.frontend')
backend_id=$(az containerapp show "${azure[@]}" -n "${backend%%.*}" --query id -o tsv)
frontend_id=$(az containerapp show "${azure[@]}" -n "${frontend%%.*}" --query id -o tsv)
host=$frontend
if [[ "${ALLOW_HTTP_ROUTES:-false}" == true ]]; then
  rad deploy route.bicep -g "$group" -e demo
  host=$(rad resource show Radius.Compute/routes demo-route -g "$group" -o json | jq -er '.properties.listener.hostname')
  route_id="$env_id/httpRouteConfigs/${host%%.*}"
fi
printf 'https://%s/demo\n' "$host"
```

Run `curl -fsS "https://$host/demo"` from another app **inside the same ACA environment** for internal ingress, or from your workstation for a public route. Expect `frontend=v1 secret=present current=v1 first=v1`. The backend starts only after checking that the secret is nonempty. The frontend forwards only a status line, not the mount or secret.

Run `deploy_demo v2` and repeat the request after the new backend revision is ready. Expect `frontend=v1 secret=present current=v2 first=v1`: the new process read the original marker from the share. This does not prove immediate secret rotation; ACA refreshes versionless references asynchronously. Use `deploy_demo v2 v2` to change the frontend marker while retaining the backend release. With routing enabled, `rad deploy route.bicep -g "$group" -e demo -p path=/updated` changes just the route. Request `/updated` on the same listener.

## Diagnose before cleanup

On failure, preserve the Radius error code and correlation ID before deleting anything. Inspect failed ARM operations in the resource group's Activity Log, following the correlation ID to the innermost error. Do not dump request bodies, secret resources or storage keys.

```bash
az monitor activity-log list "${azure[@]}" --offset 1h --status Failed \
  --query '[].{time:eventTimestamp,operation:operationName.value,resource:resourceId,correlation:correlationId}' -o table
```

Check the environment ID and region, role assignment permissions, vault reachability, storage policy and SMB connectivity. A new vault role can take time to propagate; retry `deploy_demo v1` in the same group after it takes effect. If deployment failed before saving the route or app IDs, identify each resource from the failed operation and confirm ownership before cleanup. Skip checks only for resources confirmed never created. Do not force deletion; it can leave orphans.

## Clean up

Remove the **route first** if deployed. Wait for Azure deletion at each step before removing the next dependency. Deleting the volume destroys its share and data. Do not delete the Azure resource group or managed environment.

```bash
if [[ "${ALLOW_HTTP_ROUTES:-false}" == true ]]; then
  rad resource delete Radius.Compute/routes demo-route -g "$group" --yes
  az resource wait --deleted --ids "$route_id" --api-version 2025-07-01 --timeout 600
fi
rad resource delete Radius.Compute/containers demo-frontend -g "$group" --yes
az resource wait --deleted --ids "$frontend_id" --api-version 2025-01-01 --timeout 600
rad resource delete Radius.Compute/containers demo-web -g "$group" --yes
az resource wait --deleted --ids "$backend_id" --api-version 2025-01-01 --timeout 600
rad app delete files-demo -g "$group" --yes
rad env delete demo -g "$group" --yes
rad recipe-pack delete azure-aca -g "$group" --yes
rad group delete "$group" --yes
az containerapp list "${azure[@]}" --query "[?id=='$frontend_id' || id=='$backend_id'].id" -o json | jq -e 'length == 0'
test "$(az containerapp env show "${azure[@]}" --name "$ACA_ENV" --query id -o tsv)" = "$env_id"
az containerapp env storage list "${azure[@]}" --name "$ACA_ENV" --query '[].name' -o tsv
```

Expect `true`, a successful environment ID comparison and no leftover binding from this run. A soft-deleted vault reserves its name; use a fresh Radius group for another run. The published modules remain in your registry.
