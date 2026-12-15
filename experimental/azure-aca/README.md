# Experimental Azure Container Apps Recipe Pack

The [pack](azure-aca.bicep) maps Radius resources to an existing Azure Container Apps (ACA) environment. Choose one sample and use a new Radius group for it. You can run either sample on its own without building a custom image or exposing a public endpoint.

- [Docker Voting](#docker-voting): Cast a vote and watch the results update over Socket.IO. The app, Redis, and PostgreSQL run in one disposable replica.
- [Radius Dapr](#radius-dapr): Submit an order through the .NET frontend. A separate Node service reads it back from Azure Managed Redis.

Check the [Prerequisites](#prerequisites), then follow [Publish and register](#publish-and-register). The [optional frontend route](#optional-frontend-route) is a separate resource you can add or remove without changing the workloads.

This prototype implements part of [radius-project/radius#13377](https://github.com/radius-project/radius/issues/13377) and the [core resource mappings](https://github.com/radius-project/radius/blob/main/eng/design-notes/extensibility/2026-10-ecs-aca-core-resource-mappings.md). The [pack](azure-aca.bicep) does not replace the ACI or default packs. The repository does not automatically discover or publish it.

## Scope

- [Containers](modules/containers.bicep): Each `Radius.Compute/containers` resource owns one Container App with one or more regular Linux containers. You can add init containers, one HTTP listener, and ACA-managed Dapr. Use a fixed replica count or autoscaling. The recipe does not support resource limits, a working directory, or platform options.
- [Routes](modules/routes.bicep): Each `Radius.Compute/routes` resource owns only one child resource, `Microsoft.App/managedEnvironments/httpRouteConfigs`. It listens for HTTPS on port 443. Different rules can target different Container Apps.
- [Secrets](modules/secrets.bicep): Each generic Radius secret has its own vault and one or more nonempty string keys. Its user-assigned identity has the **Key Vault Secrets User** role for the whole vault, not individual keys. ACA resolves URLs without a version. The recipe does not support base64, secret volumes, or registry credentials.
- [Persistent volumes](modules/persistentvolumes.bicep): Each volume requires a positive `sizeInGib` and gets one `ReadWriteMany` SMB share. A container can mount multiple shares. The recipe passes the storage account key directly to the environment storage binding. Use a trusted test environment because other workloads in it can reference that binding.

You can also enable these Dapr components:

- [Dapr secret stores](modules/secretstores.bicep): A scoped `secretstores.azure.keyvault` v1 component uses an existing Azure Key Vault and user-assigned identity.
- [Dapr state stores](modules/statestores.bicep): A scoped `state.redis` v1 component uses an existing Azure Managed Redis instance with Microsoft Entra authentication.
- [Dapr configuration stores](modules/statestores.bicep): A separate `configuration.redis` v1 component reads configuration from an existing Azure Managed Redis instance. Both Redis mappings use the same recipe artifact.
- [Dapr pub/sub brokers](modules/pubsubbrokers.bicep): A scoped `pubsub.azure.servicebus.topics` v1 component uses one existing Azure Service Bus topic and its subscriptions.

Declare dependencies in `connections`. The default environment variables depend on what you connect to:

- A peer container supplies only `CONNECTION_<ALIAS>_HOSTS`, a JSON map that uses the original container name as the key.
- A Dapr component supplies only `CONNECTION_<ALIAS>_COMPONENTNAME`.
- Each secret key has a `CONNECTION_<ALIAS>_<KEY>` reference.
- A volume supplies its declared size and access mode.

Variables you set explicitly override the defaults. `disableDefaultEnvVars` stops the recipe from adding default variables. It does not change permissions.

### Headless and HTTP workloads

For a background worker or a service that only makes outbound requests, omit `ports` or set `ports: {}` on every regular container. The recipe sets `configuration.ingress` to `null` and returns `hosts: {}` without reading a fully qualified domain name (FQDN).

A headless app needs at least one replica. It can scale based on CPU or memory use, but not HTTP concurrency. You cannot target it with a route or `externalIngressContainerId`. If you connect to a headless app, set `disableDefaultEnvVars: true` on the connection. The default host variable requires a current endpoint, even if an earlier revision had one.

For HTTP, declare one TCP `containerPort` from 1 to 65535 on one regular container. ACA creates private ingress even without a route. Only the listener's original Radius key appears in `hosts`, and only that container can receive traffic from a route.

Before you remove the port, remove or redirect any routes that use it and update the consumers. Removing the port clears ingress on the same app. Removing just the route leaves the listener in place.

### Sidecars and init containers

Use [co-located containers](https://learn.microsoft.com/azure/container-apps/containers#multiple-containers) for processes that scale together and share the same network and revision. Other processes can listen on different local ports without declaring them. Container names must be valid and unique after the recipe converts them to lowercase.

Containers with `initContainer: true` run one at a time in alphabetical order by key, regardless of where you declare them. Use zero-padded keys such as `init-01` and `init-02`. Init containers cannot declare ports or probes. Once all init containers succeed, regular containers can start in any order.

Connection defaults apply to every regular and init container. An explicit variable overrides the default only in the container where you set it. If only one container needs a secret, set `disableDefaultEnvVars: true` on the connection and declare `secretKeyRef` only in that container.

Mount paths cannot overlap within a container. Different containers can mount the same volume at the same path. All containers in the app share ACA identities and registry settings, so only group workloads that trust each other.

Each container gets 0.25 vCPU and 512 MiB by default. To request more, set `resources.requests.cpu` and `memoryInMib` together in matching multiples of 0.25 vCPU and 512 MiB. You can omit trailing zeros after the decimal point. Both `'0.50'` and `'0.5'` require 1024 MiB, and both `'1.00'` and `'1'` require 2048 MiB. The recipe rejects invalid values instead of rounding them.

This prototype uses the Consumption-only profile limit of 2 vCPU and 4096 MiB per replica. Other ACA plans may have different limits. The recipe adds up the requests for all regular containers and checks each init container separately. It does not support `resources.limits`.

### ACA-managed Dapr sidecar

ACA manages [one Dapr sidecar per replica](https://learn.microsoft.com/azure/container-apps/dapr-overview) for all containers in the app. Set `properties.extensions.daprSidecar` to `{}` to use the defaults. The Dapr app ID defaults to the generated ACA app name, and `appPort` defaults to the HTTP listener port, if any.

You can set `appId` and `appPort` yourself. For example, a headless subscriber can use `extensions: { daprSidecar: { appPort: 8081 } }` to receive callbacks without exposing ACA ingress. If you declare neither an HTTP listener nor a callback port, the recipe omits `appPort`. The sidecar settings do not change ingress or routes.

- `appId` must be unique in the ACA environment and contain 1 to 32 characters. Use lowercase letters, digits, and single hyphens. Start with a letter and end with a letter or digit.
- `appPort` must be between 1 and 65535. The application must listen for HTTP on that port. When Dapr is enabled, the sidecar reserves ports 3500 and 50001. You cannot use either for the ingress target or `appPort`.

The recipe supports only these two settings. It rejects named Dapr configurations (`config`) and other extensions. Enabling the sidecar alone does not install a runtime or grant access to a secret store. To disable Dapr, remove `daprSidecar` and redeploy.

### Replicas and autoscaling

The default is one replica. Without `autoScaling`, you can set a fixed count from 1 to 1,000. For example, `replicas: 3` sets both the minimum and maximum to three.

With `autoScaling`, `replicas` sets the minimum (default 1). `maxReplicas` sets the maximum (default 10, range 1 to 1,000). The minimum cannot exceed the maximum. Capacity and quotas still apply.

For a stateless workload, add these fields to `properties` to [scale on CPU or memory](https://learn.microsoft.com/azure/container-apps/scale-app). This example targets 65% of the requested CPU and 256 MiB of memory, expressed in bytes.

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

CPU and memory rules require at least one replica. For each rule, set either `averageUtilization` (1 to 100 percent) or `averageValue` (a positive integer in whole CPU cores or bytes of memory per replica). Use a percentage for fractional CPU requests. The recipe passes these targets to KEDA as `Utilization` or `AverageValue`, respectively.

To scale an idle frontend to zero and start it again on the next HTTP request, use this configuration instead. The `httpConcurrency` rule sets ACA's `concurrentRequests` to the positive `averageValue` you specify per replica. It does not change who can reach the app. The first request after an idle period can take longer.

```bicep
replicas: 0
autoScaling: {
  maxReplicas: 5
  metrics: [
    { kind: 'custom', customMetric: 'httpConcurrency', target: { averageValue: 20 } }
  ]
}
```

Specify at least one metric. Use each kind only once and set exactly one target per metric. To scale to zero, use the HTTP rule alone. The recipe does not support absolute `target.value`, other custom metrics, or arbitrary KEDA settings.

### Private workload images

ACA can [pull private workload images with a managed identity](https://learn.microsoft.com/azure/container-apps/managed-identity-image-pull). You need one existing Azure Container Registry (ACR) and one existing user-assigned managed identity. Radius uses `recipeRepository` separately to fetch the Bicep modules. Both samples use public images.

Allow the ACA environment to reach ACR and enable ARM audience tokens on the registry. The Radius provisioning identity needs permission to assign the pull identity to the Container App.

Grant the user-assigned identity [pull access](https://learn.microsoft.com/azure/container-registry/container-registry-rbac-built-in-roles-overview). Use `AcrPull` for RBAC-only registries or `Container Registry Repository Reader` for registries that use attribute-based access control. Limit access to the required repositories where possible.

Add both parameters to the pack deployment in [Publish and register](#publish-and-register). Use the registry's login server, including any DNS hash, and the identity's full ARM resource ID, not its client ID:

```bash
-p acrLoginServer=example-abc123.azurecr.io \
-p acrPullIdentityId="/subscriptions/$SUBSCRIPTION/resourceGroups/identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/aca-pull"
```

Set the workload's `image` to a fully qualified reference such as `example-abc123.azurecr.io/team/frontend:v1`. The recipe uses the identity if the registry host for any regular or init container image matches the login server exactly, ignoring case. This prototype accepts public Azure `*.azurecr.io` login servers without a scheme, port, or path. ACA pulls images from other hosts anonymously. Do not put credentials in the image, application, or pack.

The recipe adds the pull identity alongside any Key Vault identities and sets the pull identity's [lifecycle](https://learn.microsoft.com/azure/container-apps/managed-identity#control-managed-identity-availability) to `None`. ACA can use it for image pulls and Key Vault references, but container code cannot request its tokens.

The recipe does not create, delete, or grant access to the registry or identity. Use a dedicated pull identity with only the permissions that every workload using this pack should have.

### Multiple secrets and Azure Files mounts

Connect each secret name and volume ID only once. In `secretKeyRef`, specify the secret resource name and key. References to the same key share one ACA secret. If you disable or override all default variables for a connection, the recipe adds the secret's identity only when you explicitly reference a key.

Set `persistentVolume.resourceId` to the connection source, not the alias. Mount each declared volume by name at an absolute path other than the root. Paths cannot end in a slash or contain `.` or `..` segments. Do not duplicate or nest mount paths within a container.

The storage binding must belong to the configured ACA environment. Azure Files requires shared key access, permission to list storage keys and manage environment storage, and an SMB connection on TCP port 445.

For upgrades, use a Radius runtime that [preserves server-owned status on update](https://github.com/radius-project/radius/blob/main/pkg/dynamicrp/frontend/statusfilter.go). Upgrade the container recipe before adding keys. It reads both the original `secretKey`/`keyVaultUrl` pair and the new `keyVaultUrls` map. If your app uses a single secret, redeploy it once before adding connections so Radius records which reference owns the ACA name `credential`.

You can rotate values or add keys in place. The original key keeps its Key Vault name, `value`. Each new key gets a stable name based on the key itself, regardless of its position.

**Do not remove or rename keys in place.** The recipe rejects those changes because ARM cannot delete a single Key Vault secret while keeping the vault. Create a new Radius secret, switch consumers to it, then remove the old resource and its dedicated vault.

### Health probes

For each [ACA probe](https://learn.microsoft.com/azure/container-apps/health-probes), choose either `httpGet` or `tcpSocket`. The recipe does not support `exec`. Set the port to an integer from 1 to 65535. Probes connect directly to the container, bypassing HTTPS ingress.

For HTTP probes, use an absolute path and either `http` or `https`. The default is `http`. The recipe converts the scheme to uppercase for ACA. Omit custom headers because ACA requires a name and the current Radius schema defines only `value`.

- If you set `initialDelaySeconds`, use 1 to 60 seconds.
- `periodSeconds` and `timeoutSeconds` each accept 1 to 240 seconds. Their defaults are 10 and 1, respectively.
- `failureThreshold` and `successThreshold` each accept 1 to 10. Their defaults are 3 and 1, respectively. Liveness probes require `successThreshold: 1`.
- Only liveness probes accept `terminationGracePeriodSeconds` (0 to 3600), subject to [ACA API support](https://learn.microsoft.com/azure/templates/microsoft.app/2025-01-01/containerapps#containerappprobe).

### Routing and exposure

All apps are internal by default. [ACA environment routes can expose internal apps](https://learn.microsoft.com/azure/container-apps/rule-based-routing) without changing their ingress settings. In an internet-facing environment, anyone can use the route without signing in. Enable `allowHttpRoutes` only if you trust route authors to decide which apps to expose.

Neither sample uses direct ingress. For a standalone workload, you can expose one container directly by setting `externalIngressContainerId` to its full Radius container ID. Do not combine it with `allowHttpRoutes`.

Deploy the target containers before their routes. A route destination is not a Radius connection. The recipe looks up the existing Radius container in the route's group and checks the full ID, application, environment, container name, and port. It verifies the managed environment's internal domain before reading the ACA app name from `properties.hosts[containerName]`. It does not derive the target from a hash of the route ID or rename existing Container Apps.

Multiple routes can target the same app. Each route owns only its `httpRouteConfigs` child. The container recipe owns only the app, not its routes or connected resources. As long as `context.azure.resourceNameHash` stays the same, changing an image or a route rule leaves the corresponding Azure resource ID unchanged.

The recipe supports only HTTP rules with path matches. The default `kind` is HTTP, and the default `httpPath` is `/`. More specific paths take priority. Ties follow the order in which you declare the rules. For example, `/shop` matches `/shop` and `/shop/items`, but not `/shopping`. Paths are case-sensitive, and ACA forwards them unchanged.

Paths must be absolute and literal. The recipe rejects custom hostnames, non-HTTP kinds, empty rules or match lists, and filters based on methods, headers, or query parameters.

## Prerequisites

Use Bash on Linux with `jq`, OpenSSL, curl, and the Azure CLI with `containerapp`. Configure a `rad` workspace with the Azure provider credential.

Use matching versions of the Radius CLI and control plane that support Recipe Packs, `context.azure.resourceNameHash`, and the four base `2025-08-01-preview` types listed above. Check `rad resource-type list` and [register any missing types](../../docs/contributing/testing-resource-types-recipes.md) before continuing.

Choose an existing, disposable ACA test environment that supports Consumption. It must use the **same subscription and Azure resource group** as the provider. Use only synthetic data. Azure charges apply.

Allow image pulls from GHCR and Docker Hub. The Radius provisioning identity needs permission to manage Container Apps and the resources your sample uses. Neither sample needs Azure Files.

For the optional route, the recipe needs read access to the Radius containers and managed environment, plus permission to create, update, and delete `httpRouteConfigs` in that environment. Your Azure CLI must support `az containerapp env http-route-config list`.

From the repository root, prepare the Bicep configuration that Git ignores. The local checks require Node.js 24, `rad`, and cached Radius types.

```bash
cd experimental/azure-aca
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep download
"$HOME/.rad/bin/bicep" restore azure-aca.bicep
node --test test.js
```

The `node --test test.js` command creates a temporary local state store extension and compiles both samples, the shared route, the pack, and the recipes. It uses simulated provider responses to compare snapshots across repeated runs, image-only and route-only changes, and resources with different owners. It also checks what happens when you remove and restore a listener or correct invalid inputs. These checks do not run the apps or verify how Azure handles deletion, concurrent updates, or recovery.

## Publish and register

Start in `experimental/azure-aca` and complete this setup once per run. Sign in to Azure and your OCI registry. Make sure the Radius control plane can pull the recipes.

Set these shell variables before you start:

- `SUBSCRIPTION` and `AZURE_RG`: the Azure subscription and resource group for the provider.
- `ACA_ENV`: the name of the existing managed environment.
- `REPO`: the registry host and repository prefix, without `br:` or a trailing slash.
- `TAG`: a new, immutable tag. Reuse any modules you already published with that tag instead of publishing them again.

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

Keep this shell open and save the group name for cleanup. Stop if you cannot look up or create the group. If you plan to deploy the [optional frontend route](#optional-frontend-route), set `ALLOW_HTTP_ROUTES=true` before you call `register_pack`. Otherwise, leave routes disabled.

You can pass additional pack parameters to the helper. Include all the bindings you need in one deployment. The helper replaces the pack's mappings when it deploys the pack and replaces the list of packs when it updates the environment.

### Reusing Dapr bindings

Each binding approves one Radius component resource. Use full Radius IDs for `environmentId`, `applicationId`, and `storeId` (or `brokerId`). In `consumers`, map each approved Dapr app ID to the full ID of its Radius container in the same group.

Set the component's `scopes` to exactly those app IDs. The list cannot be empty. Each approved consumer needs an enabled sidecar and one connection to each component that lists its app ID.

Before you enable a binding, publish its module with the pack tag. Supply the names of the existing backend and user-assigned identity. Do not supply access keys or connection strings.

- `daprStore`: The `secretstores` module uses `vaultName` and `identityName`. Grant the identity access only to the Key Vault secrets it needs.
- `daprStateStore` and `daprConfigurationStore`: The `statestores` module uses `redisName` and `identityName` for both Redis stores. Each store has a distinct component name. Give the configuration store separate read-only permissions, including `PING`, `INFO`, and `GET` on the intended keys.
- `daprPubSub`: The `pubsubbrokers` module uses `namespaceName`, `topicName`, and `identityName`. First, create one dedicated, active topic in a Standard or Premium Service Bus namespace. For each app ID in scope, including publishers, create one active subscription with sessions and forwarding disabled. Grant only the required data sender and receiver roles. Entity management is disabled.

Reserve the Dapr app IDs and generated component names across the ACA environment. Scopes do not isolate tenants. Restrict who can change bindings, workloads, and identities.

The recipe owns only the component it creates. Do not adopt existing components or change bindings while consumers depend on them. Applications cannot override provider metadata, authentication, or platform bindings.

## Docker Voting

[Voting](samples/voting.bicep) uses the [Docker example-voting-app](https://github.com/dockersamples/example-voting-app/tree/63e9150ca17af4ed05880d4245e486481f73fcb4). The [Radius build](https://github.com/radius-project/samples/blob/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/.github/workflows/build.yaml) applies an [endpoint and credential patch](https://github.com/radius-project/samples/blob/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/samples/local-aks-aci/images/voting-app.patch) to that revision before publishing the pinned images. Use the pinned images because the original Docker images hardcode Compose hostnames and database credentials.

One private ACA replica runs Flask, Redis, the .NET worker, PostgreSQL 15, the Node results service, and Caddy. Only Caddy declares an ingress port. Redis and PostgreSQL listen on the loopback interface.

The services cannot scale independently. Keep the app at one replica because each replica would count its own votes. Restarting the database or replacing the replica can erase the results.

You only need the base pack. The Radius provisioning identity needs permission to create the dedicated vault, write secrets, create and assign an identity, and grant that identity the **Key Vault Secrets User** role on the vault.

Pass a new, disposable password through stdin. Keep it out of shell history and pack parameters. Only PostgreSQL, the worker, and the results service receive the secret reference. All containers share the app's identity.

```bash
app=voting
register_pack
openssl rand -hex 32 | jq -R . | rad deploy samples/voting.bicep -g "$group" -e demo -p postgresPassword=@/dev/stdin
host=$(rad resource show Radius.Compute/containers voting-frontend -g "$group" -o json | jq -er .properties.hosts.frontend)
printf 'Vote: https://%s/\nResults: https://%s/results\n' "$host" "$host"
```

From inside the ACA environment or through the optional route hostname, open `/results` in one tab and `/` in another. Vote for Cats, then vote for Dogs in the same browser. You should see one vote move from Cats to Dogs. Flask uses a cookie to recognize the same voter, so the total should stay the same.

You can also watch the results while you run `curl -fsS --data 'vote=a' "https://$host/" -o /dev/null` from a machine that can reach the app.

Caddy sends GET and POST requests for `/` and `/static/*` to Flask on port 80. It asks browsers to load the upstream HTTP script over HTTPS. The results server on port 4000 handles `/results`, the root-relative styles and scripts, and both polling and WebSocket traffic for `/socket.io/`.

An HTTP 200 from Flask alone does not confirm that the vote counted. If the page loads but the counts stay the same, give the worker time to initialize the database and check the socket connection in your browser's network panel.

## Radius Dapr

[Radius Dapr](samples/radius-dapr.bicep) uses the published Blazor and Node images from the [upstream Dapr sample](https://github.com/radius-project/samples/tree/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/samples/dapr). The UI listens on port 8080. It uses `CONNECTION_BACKEND_APPID` to call `dapr-backend` on port 3000 through its managed sidecar.

Only the backend connects to `orders`, which supplies `CONNECTION_ORDERS_COMPONENTNAME`. The backend calls the Dapr state API on port 3500. The sample does not use Redis on Kubernetes or a separate Dapr installation.

Follow [Publish and register](#publish-and-register) in a new group. Do not reuse the Voting group. Reserve `dapr-frontend` and `dapr-backend` in the managed environment. Check that `Radius.Dapr/stateStores@2025-08-01-preview` is registered and [register it if missing](../../docs/contributing/testing-resource-types-recipes.md#2-build-your-resource-type).

Set `REDIS_NAME` to the name of an existing Azure Managed Redis instance and `STATE_IDENTITY_NAME` to the name of an existing user-assigned identity. Both must be in the provider resource group.

- Use the regional `<instance>.<region>.redis.azure.net` endpoint with TLS on port 10000. Use the `default` database and either `EnterpriseCluster` or `NoCluster`.
- Authorize the user-assigned identity as a [Redis data user](https://learn.microsoft.com/azure/redis/entra-for-authentication). Resource read access alone is not enough. Allow Dapr to initialize and to read and write its `order` key, which has the app ID as a prefix.
- The Radius provisioning identity needs permission to read the Redis instance, database, and user-assigned identity. It must also be able to assign that identity and manage ACA Dapr components.

Confirm that your managed Dapr build supports Entra ID, lets you select the client ID of a user-assigned identity, and verifies TLS certificates. A successful read alone does not prove that Dapr verified the certificate.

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

Open the frontend from inside ACA or through the optional route. Enter a unique, made-up item and a price, then select **Place Order**. Open the frontend in a new browser session. The same item and price must appear under **Previous orders**. This checks that the page can retrieve the order through Dapr with `GET /order`. A successful `POST /neworder` alone does not confirm that.

Submit one order at a time. The upstream service updates a single list without protecting it from concurrent writes. It does not set an expiration time, so the data stays in Redis after you delete the sample. Use an isolated Redis instance or key space.

## Optional frontend route

Skip this step if you want to keep the test private. If you set `ALLOW_HTTP_ROUTES=true` before registering the pack, wait until the frontend is ready, then deploy the [separate route](frontend-route.bicep). **Anyone can write through an internet-facing route without signing in.** Remove it as soon as you finish testing.

The route targets only the `frontend` listener on port 8080 of the existing `<applicationName>-frontend` resource. Each route has its own HTTPS hostname and forwards `/` unchanged, including paths for framework assets, Socket.IO, and SignalR. The route does not change the app's direct ingress settings.

```bash
rad deploy frontend-route.bicep -g "$group" -e demo -p applicationName="$app"
host=$(rad resource show Radius.Compute/routes "$app-route" -g "$group" -o json | jq -er .properties.listener.hostname)
printf 'Frontend: https://%s/\n' "$host"
```

## Clean up

Use only the dedicated group you recorded. To see resource names, types, and output IDs without printing full resource bodies, pipe `rad resource list -g "$group" -e demo -o json` to `jq 'map({name, type, outputs: [.properties.status.outputResources[]?.id]})'`. Match each ID to a resource this run created.

Stop if an owner is unexpected, an operation fails, or you are unsure what the deployment created. Do not force deletion. Save error codes and correlation IDs, but never save secret values or provider responses.

1. If a route exists, run `rad resource delete Radius.Compute/routes "$app-route" -g "$group" --yes`. Use its recorded `httpRouteConfigs` ID to wait for deletion: `az resource wait --deleted --ids "$route_id" --api-version 2025-07-01 --timeout 600`.
2. For Voting, delete `voting-frontend`. For Dapr, delete `dapr-frontend` first, then `dapr-backend`. For each container, run `rad resource delete Radius.Compute/containers "$name" -g "$group" --yes`. Before you continue, use that app's recorded ID to wait for deletion: `az resource wait --deleted --ids "$app_id" --api-version 2025-01-01 --timeout 600`.
3. Run `rad app delete "$app" -g "$group" --yes`. For Voting, check that the vault, secret, role assignment, and identity are gone. A soft-deleted vault can still reserve its name. For Dapr, check that the generated component is gone. Leave the existing ACA environment, Redis instance and data, preauthorized identity, and permissions to the platform operator.
4. Confirm that no unrelated resources remain. Run `rad env delete demo -g "$group" --yes`, then `rad recipe-pack delete azure-aca -g "$group" --yes`, then `rad group delete "$group" --yes`. **Never delete a shared group.** The last command also deletes the resources in the group. Use `rad group list` to confirm the group is gone. Published images stay in the registry.

## Deferred for later

- P1: Live validation. Test Voting and Radius Dapr end to end. Check what happens when updates fail or run at the same time. Test deleting a route independently, recreating resources with the same IDs, and removing and restoring a listener. Verify that cleanup leaves no orphaned resources and does not affect other workloads.
- P2: Automation and references. Add opt-in CI that explicitly filters for ACA. Update resource relationships to follow the [resource-reference schema proposal](https://github.com/radius-project/resource-types-contrib/pull/508) when it becomes available.
- P3: Networking and parity. Evaluate [native TCP and port remapping](https://github.com/radius-project/resource-types-contrib/pull/509) once the [delegation design](https://github.com/radius-project/radius/pull/13481) and [Radius runtime and deployment planner](https://github.com/radius-project/radius/pull/13772) support dispatch alongside independently owned HTTP routes. Defer Terraform parity, more Layer 7 matching options, and Picture Analysis until the team agrees on their prerequisites.
- P4: Production release. Agree on supported versions and how to package and publish the [production ACA pack](https://github.com/radius-project/radius/issues/13015). Automatic publication still excludes this prototype.
