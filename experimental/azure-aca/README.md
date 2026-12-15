# Experimental Azure Container Apps Recipe Pack

The [pack](azure-aca.bicep) maps Radius resources to an existing Azure Container Apps (ACA) environment. Choose **one** validation sample per fresh Radius group. Neither sample requires the other, a custom image build or a public endpoint.

- [Docker Voting](#docker-voting): cast a vote and watch the result change over Socket.IO. Redis and PostgreSQL run alongside the workloads in one disposable replica.
- [Radius Dapr](#radius-dapr): submit an order through the .NET frontend and read it back from Azure Managed Redis through a separate Node service.

Start with [Prerequisites](#prerequisites) and [Publish and register](#publish-and-register). The [optional frontend route](#optional-frontend-route) is a separate resource you can add or remove without changing the workloads.

This prototype implements a subset of [radius-project/radius#13377](https://github.com/radius-project/radius/issues/13377) and the [core resource mappings](https://github.com/radius-project/radius/blob/main/eng/design-notes/extensibility/2026-10-ecs-aca-core-resource-mappings.md). The [pack](azure-aca.bicep) is outside automatic discovery and publication. It does not replace the ACI or default packs.

## Scope

- [Containers](modules/containers.bicep): each `Radius.Compute/containers` resource owns one Container App with one or more regular Linux containers, optional init containers, zero or one HTTP listener, fixed or autoscaled replicas and optional ACA-managed Dapr. No resource limits, working directory or platform options.
- [Routes](modules/routes.bicep): one `Microsoft.App/managedEnvironments/httpRouteConfigs` per `Radius.Compute/routes` resource, with an HTTPS listener on port 443. The route owns only this child resource. Different rules can target different Container Apps.
- [Secrets](modules/secrets.bicep): each generic Radius secret holds one or more nonempty string keys in its own vault. Its user-assigned identity has **Key Vault Secrets User** on that vault, not individual keys. ACA resolves versionless URLs. No base64, secret volumes or registry credentials.
- [Persistent volumes](modules/persistentvolumes.bicep): each positive `sizeInGib` provisions one `ReadWriteMany` SMB share. A container can mount multiple shares. The storage account key goes directly to the environment storage binding. Other workloads in the same environment can reference that binding; use a trusted test environment.
- [Dapr secret stores](modules/secretstores.bicep) (opt-in): a scoped `secretstores.azure.keyvault` v1 component backed by an existing Azure Key Vault and user-assigned identity.
- [Dapr state stores](modules/statestores.bicep) (opt-in): a scoped `state.redis` v1 component backed by existing Azure Managed Redis with Microsoft Entra authentication.
- [Dapr configuration stores](modules/statestores.bicep) (opt-in): a separate `configuration.redis` v1 component for reading configuration from existing Azure Managed Redis. Both Redis mappings use the same recipe artifact.
- [Dapr pub/sub brokers](modules/pubsubbrokers.bicep) (opt-in): a scoped `pubsub.azure.servicebus.topics` v1 component for one existing Azure Service Bus topic and its subscriptions.

Declare dependencies in `connections`. A peer container supplies only `CONNECTION_<ALIAS>_HOSTS`, a JSON map keyed by the original container name. A Dapr connection supplies only `CONNECTION_<ALIAS>_COMPONENTNAME`. Secret keys use `CONNECTION_<ALIAS>_<KEY>` references and volume defaults expose the declared size and access mode. Explicit variables override defaults; `disableDefaultEnvVars` suppresses injection, not authorization.

### Headless and HTTP workloads

For a background worker or outbound-only service, omit `ports` or set `ports: {}` on every regular container. The recipe sets `configuration.ingress` to `null` and returns `hosts: {}` without reading an FQDN. A headless app cannot be a route destination or the target of `externalIngressContainerId`. It needs at least one replica and can scale on CPU or memory, not HTTP concurrency. For a dependency on a headless peer, set `disableDefaultEnvVars: true` on the connection. Default host injection requires a real endpoint, even if a previous revision had one.

For HTTP, declare one TCP `containerPort` (1–65535) on one regular container. ACA creates private ingress even without a route. Only the listener's original Radius key appears in `hosts` and is eligible for routing. Remove or redirect dependent routes and update consumers before removing the port. Removing the port clears ingress on the same app; removing a route alone leaves the listener intact.

### Sidecars and init containers

Use [co-located containers](https://learn.microsoft.com/azure/container-apps/containers#multiple-containers) for processes that share a network, revision and scaling lifecycle. Other processes can listen on distinct local ports without declaring them. Container names must be valid and distinct after lowercasing.

`initContainer: true` entries run sequentially in alphabetical key order, not declaration order. Use zero-padded keys such as `init-01` and `init-02`. They cannot declare ports or probes. Regular containers start after the init steps succeed, with no ordering guarantee among siblings.

Connection defaults apply to **every** regular and init container. Explicit variables override them only in that container. When only one sibling needs a secret, set `disableDefaultEnvVars: true` on the connection and declare its `secretKeyRef` only there. Mount paths must not overlap within a container, but siblings can mount the same volume at the same path. ACA identities and registry configuration belong to the app, not individual containers. Only co-locate mutually trusted workloads.

Omitting requests allocates 0.25 vCPU and 512 MiB **per container**. Set `resources.requests.cpu` and `memoryInMib` together in matching multiples of 0.25 vCPU and 512 MiB. Trailing fractional zeros are optional: `'0.50'` and `'0.5'` both require 1024 MiB; `'1.00'` and `'1'` both require 2048 MiB. Malformed and off-grid values are rejected, not rounded. The prototype uses the Consumption-only profile ceiling of 2 vCPU and 4096 MiB per replica, not the maximum of every ACA plan. Regular containers count together; each sequential init step is checked separately. `resources.limits` is unsupported.

### ACA-managed Dapr sidecar

ACA manages [one Dapr sidecar per replica](https://learn.microsoft.com/azure/container-apps/dapr-overview) for the whole Container App. The recipe defaults the Dapr app ID to the generated ACA app name and `appPort` to the declared HTTP listener, if any. A headless subscriber can set `extensions: { daprSidecar: { appPort: 8081 } }` for callbacks without exposing ACA ingress. Without either port, the recipe omits `appPort`; it does not invent a listener. Remove `daprSidecar` and redeploy to explicitly disable Dapr.

Set `properties.extensions.daprSidecar` to `{}` for the defaults or supply `appId` and `appPort`. The application must listen for HTTP on the chosen port. This setting does not change ingress or routes. Use an ID unique in the ACA environment. This prototype accepts 1–32 lowercase letters, digits and single hyphens, starting with a letter and ending with a letter or digit. Ports must be 1–65535. When Dapr is enabled, neither the ingress target nor `appPort` can use the sidecar's ports 3500 and 50001.

Only `appId` and `appPort` are supported. The recipe rejects named Dapr configurations (`config`) and other extensions. Enabling the sidecar alone neither installs a runtime nor grants access to a secret store.

### Replicas and autoscaling

The default is one replica. Without `autoScaling`, `replicas: 3` sets both the minimum and maximum to three. Fixed counts must be 1 to 1,000. With `autoScaling`, `replicas` is the floor (default 1) and `maxReplicas` is the ceiling (default 10, range 1 to 1,000). The floor cannot exceed the ceiling. Capacity and quotas still apply.

For a stateless workload, add these fields to `properties` to [scale on CPU or memory](https://learn.microsoft.com/azure/container-apps/scale-app). The CPU target is 65% of the requested CPU. The memory target is 256 MiB expressed in bytes.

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

Allow the ACA environment to reach ACR and enable ARM audience tokens on the registry. Grant the identity [pull access](https://learn.microsoft.com/azure/container-registry/container-registry-rbac-built-in-roles-overview): `AcrPull` for RBAC-only registries or `Container Registry Repository Reader` for registries using attribute-based access control, scoped to the needed repositories where possible. The Radius provisioning identity needs permission to assign the user-assigned identity to the Container App.

Add both parameters to the **pack** deployment in [Publish and register](#publish-and-register). Use the registry's actual login server (including any DNS hash) and the identity's full ARM resource ID, not its client ID:

```bash
-p acrLoginServer=example-abc123.azurecr.io \
-p acrPullIdentityId="/subscriptions/$SUBSCRIPTION/resourceGroups/identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/aca-pull"
```

Set the workload's `image` to a fully qualified reference such as `example-abc123.azurecr.io/team/frontend:v1`. An exact, case-insensitive registry host match on any regular or init image selects the identity. This prototype accepts public Azure `*.azurecr.io` login servers without a scheme, port or path. Other hosts use anonymous pulls. Do not put credentials in the image, application or pack.

The recipe combines the pull identity with any Key Vault identities and sets its [identity lifecycle](https://learn.microsoft.com/azure/container-apps/managed-identity#control-managed-identity-availability) to `None`. ACA can use it for pulls and Key Vault references, but container code cannot request its tokens. The recipe does not create, grant access to or delete the supplied registry or identity. Use a dedicated pull identity and grant only the access appropriate for all workloads using this pack.

### Multiple secrets and Azure Files mounts

Match `secretKeyRef` by secret resource name and key. Multiple references to the same key share one ACA secret. A disabled or fully overridden connection contributes no identity unless explicitly referenced. Connect each secret name and volume ID only once. Match `persistentVolume.resourceId` by connection source, not alias. Mount each declared volume by name at an absolute, non-root path without trailing slashes, `.` or `..` segments, duplicates or nested mounts. The storage binding must belong to the configured ACA environment. Azure Files requires shared key access, permission to list storage keys and manage environment storage, and SMB connectivity on TCP 445.

**Upgrades:** use a Radius runtime that [preserves server-owned status on update](https://github.com/radius-project/radius/blob/main/pkg/dynamicrp/frontend/statusfilter.go). Upgrade the container recipe before adding keys. It reads both the original `secretKey`/`keyVaultUrl` pair and the new `keyVaultUrls` map. The original key keeps its physical Key Vault name `value` when the resource grows; new keys have stable names derived from the key, not its position. To upgrade an existing single-secret app, redeploy it once before adding connections so Radius records which reference owns the ACA name `credential`. Rotate values or add keys in place. **Do not remove or rename keys in place**: the recipe rejects this because ARM cannot delete a single Key Vault secret while keeping the vault. Instead, create a new Radius secret, move consumers, then remove the old resource and its dedicated vault.

### Health probes

Each [ACA probe](https://learn.microsoft.com/azure/container-apps/health-probes) accepts exactly one `httpGet` (absolute path, `http` or `https`, default `http`) or `tcpSocket`. Ports are integers from 1 to 65535 and address the container directly, not the HTTPS ingress. ACA receives uppercase schemes. `exec` is unsupported. The current Radius schema declares only `value` for HTTP headers; ACA also requires a name, so omit custom headers.

If supplied, `initialDelaySeconds` must be 1–60. `periodSeconds` and `timeoutSeconds` accept 1–240 (defaults 10 and 1). `failureThreshold` and `successThreshold` accept 1–10 (defaults 3 and 1); liveness requires `successThreshold: 1`. Only liveness accepts `terminationGracePeriodSeconds` (0–3600), subject to [ACA API support](https://learn.microsoft.com/azure/templates/microsoft.app/2025-01-01/containerapps#containerappprobe).

### Routing and exposure

All apps are internal by default. [ACA environment routes can expose internal apps](https://learn.microsoft.com/azure/container-apps/rule-based-routing) without changing their ingress settings. Only enable `allowHttpRoutes` where route authors can be trusted to publish their targets. On an internet-facing environment the route is public and unauthenticated. Neither sample uses direct ingress. For a standalone workload, `externalIngressContainerId` can expose a single full Radius container ID instead. Do not combine it with `allowHttpRoutes`.

Deploy the target containers before their routes. A destination is not a Radius connection. The recipe reads the existing Radius container in the route's group, compares the full ID, application, environment, container name and port, then extracts the ACA app name from `properties.hosts[containerName]` after checking the managed environment's internal domain. It does not hash the route ID to guess the target or change existing Container App names.

Each HTTP route owns only its own `httpRouteConfigs` child. Multiple routes can target the same app without sharing ownership. The container recipe owns only its app, not its routes or connected resources. With the same `context.azure.resourceNameHash`, changing an image or a route rule keeps the respective Azure resource ID stable.

Only HTTP rules with path matches are supported. Omitted `kind` means HTTP; omitted `httpPath` means `/`. More specific paths come first, with declaration order breaking ties. `/shop` matches `/shop` and `/shop/items`, not `/shopping`. Paths are case-sensitive and forwarded unchanged. The recipe rejects custom hostnames, non-HTTP kinds, method, header and query filters, empty rules or match lists, and nonliteral or relative paths.

## Prerequisites

Use Bash on Linux with `jq`, OpenSSL, curl, Azure CLI with `containerapp`, and a configured `rad` workspace with the Azure provider credential. Use a matching Radius CLI and control plane with Recipe Packs, `context.azure.resourceNameHash` and the four base `2025-08-01-preview` types above. Check `rad resource-type list` and [register any missing types](../../docs/contributing/testing-resource-types-recipes.md) before continuing.

Use an existing Consumption-capable environment in the **same subscription and Azure resource group** as the provider. Allow image pulls from GHCR and Docker Hub. The Radius provisioning identity needs rights to manage Container Apps and the resources required by the chosen sample. Use a disposable test environment and synthetic data; Azure charges apply. Neither sample needs Azure Files.

For the optional route, the recipe deployment needs read access to the Radius containers and managed environment, plus permission to create, update and delete `httpRouteConfigs` on that environment. Use an Azure CLI with `az containerapp env http-route-config list`.

From the repository root, prepare the ignored Bicep configuration. With Node.js 24, `rad` and cached Radius types, `node --test test.js` generates a temporary local state store extension, compiles both samples, the shared route, pack and recipes, and checks snapshots with synthetic provider reads. The snapshots compare repeat renders, image-only and route-only changes, independent owners, listener removal and restoration, and corrected invalid inputs. They do not run the applications or prove Azure deletion, concurrency or recovery behavior.

```bash
cd experimental/azure-aca
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep download
"$HOME/.rad/bin/bicep" restore azure-aca.bicep
node --test test.js
```

## Publish and register

Use the following setup once for each independent run, starting in `experimental/azure-aca`. Set `SUBSCRIPTION`, `AZURE_RG`, `ACA_ENV` (existing managed environment name), `REPO` (registry host and repository prefix without `br:` or a trailing slash) and `TAG` (a fresh immutable tag). Sign in to Azure and your OCI registry. The Radius control plane must be able to pull the recipes. Reuse existing published modules at that tag instead of publishing them again.

```bash
set -euo pipefail
azure=(--subscription "$SUBSCRIPTION" --resource-group "$AZURE_RG")
env_info=$(az containerapp env show "${azure[@]}" --name "$ACA_ENV" -o json)
env_id=$(jq -er .id <<<"$env_info")
location=$(jq -er .location <<<"$env_info")
for module in containers secrets persistentvolumes routes; do
  rad bicep publish --file "modules/$module.bicep" --target "br:$REPO/$module:$TAG"
done

group="aca-$(openssl rand -hex 12)"
rad group list -o json | jq -e --arg name "$group" 'type == "array" and all(.[]; (.name | ascii_downcase) != $name)'
rad group create "$group"
rad env create demo -g "$group" --azure-subscription-id "$SUBSCRIPTION" --azure-resource-group "$AZURE_RG"
printf 'Dedicated Radius group: %s\n' "$group"

register_pack() {
  rad deploy azure-aca.bicep -g "$group" -e demo \
    -p recipeRepository="$REPO" -p recipeTag="$TAG" \
    -p acaEnvironmentId="$env_id" -p acaLocation="$location" \
    -p allowHttpRoutes=@/dev/stdin "$@" <<<"${ALLOW_HTTP_ROUTES:-false}"
  rad env update demo -g "$group" --recipe-packs azure-aca
}
```

Keep this shell open and record the group name. Stop if group lookup or creation fails. Only set `ALLOW_HTTP_ROUTES=true` before calling `register_pack` if you intend to deploy the [optional frontend route](#optional-frontend-route). The helper accepts additional pack parameters for your application. Deploy **all** desired bindings together: deploying the pack replaces its mappings and updating the environment replaces its pack list.

### Reusing Dapr bindings

Each binding approves one Radius component resource. Use full Radius IDs for `environmentId`, `applicationId` and `storeId` (or `brokerId`). `consumers` maps each approved Dapr app ID to its full Radius container ID in the same group. Declare exactly these nonempty `scopes` on the component. Each approved consumer needs an enabled sidecar and one connection to each component that scopes it. Supply existing backend and user-assigned identity **names**, not access keys or connection strings. Publish the corresponding module at the pack tag before enabling a binding.

- `daprStore`: `secretstores` uses `vaultName` and `identityName`. Grant the identity access only to the required Key Vault secrets.
- `daprStateStore` and `daprConfigurationStore`: `statestores` serves both Redis types with distinct component names. Supply `redisName` and `identityName`. Use separate read-only permissions for configuration, including `PING`, `INFO` and `GET` on the intended keys.
- `daprPubSub`: `pubsubbrokers` uses `namespaceName`, `topicName` and `identityName`. Precreate one dedicated active topic on Standard or Premium Service Bus and one active, non-session subscription without forwarding per scoped app ID, including publishers. Grant only the required data sender and receiver roles. Entity management is disabled.

Reserve the Dapr app IDs and generated component names across the ACA environment. Scopes are not a tenant boundary. Restrict who can modify bindings, workloads and identities. The recipe owns only the generated component; do not adopt existing components or change bindings while consumers depend on them. Applications cannot override provider metadata, authentication or platform bindings.

## Docker Voting

[Voting](samples/voting.bicep) uses the real [Docker example-voting-app](https://github.com/dockersamples/example-voting-app/tree/63e9150ca17af4ed05880d4245e486481f73fcb4). The [Radius build](https://github.com/radius-project/samples/blob/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/.github/workflows/build.yaml) applies an [endpoint and credential patch](https://github.com/radius-project/samples/blob/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/samples/local-aks-aci/images/voting-app.patch) to that revision before publishing the pinned images. The original Docker images hardcode Compose hostnames and database credentials; they are not drop-in replacements.

One private ACA replica runs Flask, Redis, the .NET worker, PostgreSQL 15, Node results and Caddy. Only Caddy declares an ingress port. Redis and PostgreSQL listen on loopback. This trades independent scaling and durability for a self-contained check. Do not scale it out: each replica would have its own votes. Restarting the database or replacing the replica can erase the results.

The base pack suffices. The Radius provisioning identity needs permission to create the dedicated vault, write secrets, create and assign an identity, and grant it **Key Vault Secrets User** on that vault. Use a fresh disposable password passed on stdin, not in shell history or pack parameters. Only PostgreSQL, worker and result receive the secret reference. The app's identity is shared between containers.

```bash
app=voting
register_pack
openssl rand -hex 32 | jq -R . | rad deploy samples/voting.bicep -g "$group" -e demo -p postgresPassword=@/dev/stdin
host=$(rad resource show Radius.Compute/containers voting-frontend -g "$group" -o json | jq -er .properties.hosts.frontend)
printf 'Vote: https://%s/\nResults: https://%s/results\n' "$host" "$host"
```

From inside the ACA environment, or using the optional route hostname, open **`/results`** in one tab and **`/`** in another. Vote for Cats, then Dogs in the same browser. The results should move one vote between choices, not count two voters: Flask remembers the voter in a cookie. Alternatively, watch the results while running `curl -fsS --data 'vote=a' "https://$host/" -o /dev/null` from a caller with access.

Both GET and POST `/` and `/static/*` go to Flask on port 80. Caddy asks browsers to upgrade the upstream HTTP script to HTTPS. `/results` loads the result page from port 4000; the root-relative styles, scripts and `/socket.io/` polling and WebSocket traffic go to the same result server. If the page loads but counts do not change, check browser network requests for the socket connection and allow the worker time to initialize the database. An HTTP 200 from Flask alone does not verify the vote.

## Radius Dapr

[Radius Dapr](samples/radius-dapr.bicep) uses the published Blazor and Node images from the [upstream Dapr sample](https://github.com/radius-project/samples/tree/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/samples/dapr). The UI on 8080 invokes `dapr-backend` on 3000 through its managed sidecar using `CONNECTION_BACKEND_APPID`. Only the backend connects to `orders`, which supplies `CONNECTION_ORDERS_COMPONENTNAME`. It calls the Dapr state API on port 3500. No Kubernetes Redis or separate Dapr installation is used.

Start with [Publish and register](#publish-and-register) in a fresh group, not the Voting group. Reserve `dapr-frontend` and `dapr-backend` in the managed environment. Check that `Radius.Dapr/stateStores@2025-08-01-preview` is registered and [register it if missing](../../docs/contributing/testing-resource-types-recipes.md#2-build-your-resource-type). Set `REDIS_NAME` and `STATE_IDENTITY_NAME` to an existing Azure Managed Redis instance and user-assigned identity in the provider resource group.

Use the regional `<instance>.<region>.redis.azure.net` endpoint, encrypted port 10000, `default` database and `EnterpriseCluster` or `NoCluster`. Authorize the identity as a [Redis data user](https://learn.microsoft.com/azure/redis/entra-for-authentication), not just a resource reader. Allow Dapr initialization and read/write access to its app-prefixed `order` key. The Radius provisioning identity must read Redis, the database and identity, assign the identity and manage ACA Dapr components. Confirm the managed Dapr build supports Entra ID, user-assigned client ID selection and TLS certificate verification; successful reads alone cannot establish certificate verification.

```bash
app=dapr
rad bicep publish-extension -f ../../Dapr/stateStores/stateStores.yaml --target ./stateStores-extension.tgz
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep publish --file modules/statestores.bicep --target "br:$REPO/statestores:$TAG"
radius_env=$(rad env show demo -g "$group" -o json | jq -er .id)
prefix="/planes/radius/local/resourceGroups/$group/providers"
binding=$(jq -n --arg p "$prefix" --arg env "$radius_env" --arg redis "$REDIS_NAME" --arg identity "$STATE_IDENTITY_NAME" '{
  environmentId: $env,
  applicationId: ($p + "/Radius.Core/applications/dapr"),
  storeId: ($p + "/Radius.Dapr/stateStores/orders"),
  consumers: {"dapr-backend": ($p + "/Radius.Compute/containers/dapr-backend")},
  redisName: $redis,
  identityName: $identity
}')
register_pack -p daprStateStore=@<(printf '%s\n' "$binding")
rad deploy samples/radius-dapr.bicep -g "$group" -e demo
host=$(rad resource show Radius.Compute/containers dapr-frontend -g "$group" -o json | jq -er .properties.hosts.frontend)
printf 'Dapr Store: https://%s/\n' "$host"
```

Open the frontend from inside ACA or via the optional route. Enter a unique synthetic item and a price, select **Place Order**, then open a fresh browser session. The same item and price must appear under **Previous orders**. The page reloads `GET /order` through Dapr; a successful `POST /neworder` alone is not the check. Submit one order at a time: the upstream service updates one list without concurrent-write protection. It sets no expiry. Use an isolated Redis instance or key space; data remains after deleting the sample.

## Optional frontend route

Skip this step for private validation. If `ALLOW_HTTP_ROUTES=true` was set before registering the pack, deploy the [separate route](frontend-route.bicep) **after** the frontend is ready. It targets only the existing `<applicationName>-frontend` resource's `frontend` listener on 8080. Each route has its own HTTPS hostname and forwards `/` unchanged, including framework assets, Socket.IO and SignalR paths. The route does not change direct app ingress. An internet-facing route permits unauthenticated writes; remove it promptly.

```bash
rad deploy frontend-route.bicep -g "$group" -e demo -p applicationName="$app"
host=$(rad resource show Radius.Compute/routes "$app-route" -g "$group" -o json | jq -er .properties.listener.hostname)
printf 'Frontend: https://%s/\n' "$host"
```

## Clean up

Use only the dedicated group you recorded. Check `rad resource list -g "$group" -e demo -o json` without printing full resource bodies: pipe it to `jq 'map({name, type, outputs: [.properties.status.outputResources[]?.id]})'`. Match the IDs to resources created by this run. Stop on an unexpected owner, a failed operation or an ambiguous deployment. Do not use force. Keep error codes and correlation IDs, not secret values or provider responses.

1. If a route exists, run `rad resource delete Radius.Compute/routes "$app-route" -g "$group" --yes` and wait for its recorded `httpRouteConfigs` ID to disappear with `az resource wait --deleted --ids "$route_id" --api-version 2025-07-01 --timeout 600`.
2. Delete `voting-frontend` for Voting, or `dapr-frontend` **then** `dapr-backend` for Dapr. For each, run `rad resource delete Radius.Compute/containers "$name" -g "$group" --yes` and `az resource wait --deleted --ids "$app_id" --api-version 2025-01-01 --timeout 600` using that app's recorded ID before continuing.
3. Run `rad app delete "$app" -g "$group" --yes`. Verify the Voting vault, secret, grant and identity or the generated Dapr component are gone. A soft-deleted vault can reserve its name. Leave the existing ACA environment, Redis, its data, preauthorized identity and permissions to the platform operator.
4. After confirming no unrelated resources remain, run `rad env delete demo -g "$group" --yes`, `rad recipe-pack delete azure-aca -g "$group" --yes`, then `rad group delete "$group" --yes`. The last command cascades: never use it on a shared group. Verify the group is absent with `rad group list`. The published images remain in the registry.

## Deferred for later

- **P1 — Live validation:** verify Voting and Radius Dapr end to end. Exercise failed and concurrent updates, independent route deletion, same-ID recreation, listener removal and restoration, and cleanup without orphaning resources or disturbing peers.
- **P2 — Automation and references:** add opt-in CI with explicit ACA platform filtering. Align resource relationships with the [resource-reference schema proposal](https://github.com/radius-project/resource-types-contrib/pull/508) when available.
- **P3 — Networking and parity:** evaluate [native TCP and port remapping](https://github.com/radius-project/resource-types-contrib/pull/509) once the [delegation design](https://github.com/radius-project/radius/pull/13481) and [Radius runtime and deployment planner](https://github.com/radius-project/radius/pull/13772) support dispatch alongside independently owned HTTP routes. Defer Terraform parity, additional L7 matching and Picture Analysis until their prerequisites are agreed.
- **P4 — Production release:** agree on supported versions, packaging and publication for the [production ACA pack](https://github.com/radius-project/radius/issues/13015). This prototype remains outside automatic publication.
