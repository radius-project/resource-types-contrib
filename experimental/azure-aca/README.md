# Experimental Azure Container Apps Recipe Pack

The [pack](azure-aca.bicep) maps Radius resources to an existing Azure Container Apps (ACA) environment. Choose one sample and use a new Radius group for it. You can run either sample on its own without building a custom image or exposing a public endpoint.

- [Docker Voting](#docker-voting): Cast a vote and watch the results update over Socket.IO. The app, Redis, and PostgreSQL run in one disposable replica.
- [Radius Dapr](#radius-dapr): Submit an order through the .NET frontend. A separate Node service reads it back from Azure Managed Redis.

Check the [Prerequisites](#prerequisites), then follow [Publish and register](#publish-and-register). Keep Voting private. For Radius Dapr, the [optional frontend route](#optional-frontend-route) is a separate resource you can add or remove without changing the workloads.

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

The `node --test test.js` command creates a temporary local state store extension and compiles both samples, the shared route, the pack, the recipes, and the [validation fixtures](#live-validation). It checks the CLI parameter file against the compiled template and tests the probes with local substitutes. Snapshots compare repeated runs, image-only and route-only changes, independent resource owners, listener removal and restoration, and corrected inputs. They do not verify live Azure behavior.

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
  rad deploy azure-aca.bicep -g "$group" -e demo -p @azure-aca.parameters.json \
    -p recipeRepository="$REPO" -p recipeTag="$TAG" \
    -p acaEnvironmentId="$env_id" -p acaLocation="$location" \
    -p allowHttpRoutes=@/dev/stdin "$@" <<<"${ALLOW_HTTP_ROUTES:-false}"
  rad env update demo -g "$group" --recipe-packs azure-aca
}
```

Keep this shell open and save the group name for cleanup. Stop if you cannot look up or create the group. If you plan to deploy the [optional frontend route](#optional-frontend-route), set `ALLOW_HTTP_ROUTES=true` before you call `register_pack`. Otherwise, leave routes disabled.

The helper passes [four null Dapr bindings](azure-aca.parameters.json) first. Radius CLI 0.63 checks for `defaultValue` in the compiled template. Bicep marks these parameters as nullable but does not emit that key and rejects an explicit default on a nullable type. The parameter file lets you omit unused bindings without weakening their schemas. Put any binding overrides **after** the file. Later values take precedence.

Include all the bindings you need in one deployment. The helper replaces the pack's mappings when it deploys the pack and replaces the list of packs when it updates the environment.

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

[Voting](samples/voting.bicep) uses the [Docker example-voting-app](https://github.com/dockersamples/example-voting-app/tree/63e9150ca17af4ed05880d4245e486481f73fcb4). The [Radius build](https://github.com/radius-project/samples/blob/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/.github/workflows/build.yaml) applies an [endpoint and credential patch](https://github.com/radius-project/samples/blob/1ebbe80c9ca6164b6a53aa8e4b973f1052ac7109/samples/local-aks-aci/images/voting-app.patch) because the original Docker images hardcode Compose hostnames and database credentials.

The pinned results image uses the same source and patch with a Node.js 24 base. The base image update merged in [radius-project/samples#2768](https://github.com/radius-project/samples/pull/2768). The live test used the digest published separately as `node24-63e9150-20261215`, not `latest`. Keep the tested digest until a replacement release is verified.

**Keep Voting private.** The results build reported 14 existing dependency findings: 1 critical, 8 high, 1 moderate, and 4 low. Changing the Node.js base did not fix those application dependencies. Leave `ALLOW_HTTP_ROUTES` unset and do not deploy a route or enable direct external ingress for Voting.

One private ACA replica runs Flask, Redis, the .NET worker, PostgreSQL 15, the Node results service, and Caddy. Only Caddy declares an ingress port. Redis and PostgreSQL listen on the loopback interface.

The services cannot scale independently. Keep the app at one replica because each replica would count its own votes. Restarting the database or replacing the replica can erase the results.

You only need the base pack. The Radius provisioning identity needs permission to create the dedicated vault, write secrets, create and assign an identity, and grant that identity the **Key Vault Secrets User** role on the vault.

Pass a new, disposable password through stdin. Keep it out of shell history and pack parameters. Only PostgreSQL, the worker, and the results service receive the secret reference. All containers share the app's identity.

```bash
app=voting
unset ALLOW_HTTP_ROUTES
register_pack
openssl rand -hex 32 | jq -R . | rad deploy samples/voting.bicep -g "$group" -e demo -p postgresPassword=@/dev/stdin
host=$(rad resource show Radius.Compute/containers voting-frontend -g "$group" -o json | jq -er .properties.hosts.frontend)
printf 'Vote: https://%s/\nResults: https://%s/results\n' "$host" "$host"
```

From inside the ACA environment, open `/results` in one tab and `/` in another. Vote for Cats, then vote for Dogs in the same browser. You should see one vote move from Cats to Dogs. Flask uses a cookie to recognize the same voter, so the total should stay the same.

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

Skip this step for Voting and for private Dapr checks. For an approved Dapr route, set `ALLOW_HTTP_ROUTES=true` before registering the pack. Wait for the frontend to be ready, then deploy the [separate route](frontend-route.bicep). **Anyone can write through an internet-facing route without signing in.** Remove it as soon as you finish testing.

The route targets only the `frontend` listener on port 8080 of the existing `<applicationName>-frontend` resource. Each route has its own HTTPS hostname and forwards `/` unchanged, including paths for framework assets, Socket.IO, and SignalR. The route does not change the app's direct ingress settings.

```bash
test "$app" = dapr
rad deploy frontend-route.bicep -g "$group" -e demo -p applicationName="$app"
host=$(rad resource show Radius.Compute/routes "$app-route" -g "$group" -o json | jq -er .properties.listener.hostname)
printf 'Frontend: https://%s/\n' "$host"
```

## Live validation

Run these checks only in a disposable environment you control. They incur charges and change or delete test resources. The commands are opt-in, not CI jobs. They require no third sample. The fixtures under `validation/` exercise individual recipe behaviors. A passing offline test or a successful deployment does not prove that a live check passed.

Use separate, fresh Radius groups for Voting, Dapr, and the fixtures. Run `rad` and `az` commands from `experimental/azure-aca` in the setup shell. Run [verify.js](validation/verify.js) with Node.js 24 from a caller that can reach the private HTTPS hosts, such as a manual ACA Job in the same environment. Copy the script into the caller, not the provisioning credentials. For the Dapr checks, install `playwright` and its matching Chromium in the caller image. Use a new browser process for each check. Stop on a nonzero exit or timeout. Never repeat a write whose outcome is uncertain.

### 1C.4.1: Count a vote and change it

Deploy [Voting](#docker-voting) without an image substitution or extra Dapr arguments. Use a fresh replica with no votes or other users. On the private caller, run:

```bash
node validation/verify.js voting "https://$host"
```

The check loads both pages, connects to the results service over a Socket.IO WebSocket, and waits for `0:0`. It submits one Cats vote, waits for `1:0`, and submits Dogs with the **same voter cookie**. Only a final `0:1` passes. The socket wait is limited to 60 seconds. The check does not retry a POST. If it fails, inspect the last confirmed score before deciding how to reset the test. [Clean up](#clean-up) the Voting run separately.

### 1C.4.2: Read a Dapr order after a backend revision

Deploy [Radius Dapr](#radius-dapr). Generate `run_id=$(openssl rand -hex 16)` once. Pass that nonsecret ID and the frontend hostname to the private caller. Run the first command only once:

```bash
node validation/verify.js dapr-submit "https://$host" "$run_id"
```

The probe waits for the UI's SignalR connection and server-side form changes. It submits a unique item and price and requires exactly one matching row. Run `node validation/verify.js dapr-read "https://$host" "$run_id"` in a new session before changing the backend. Verify that the deployed state component lists only `dapr-backend` in its scopes. Check that only the backend has the approved Redis identity and that its `CONNECTION_ORDERS_COMPONENTNAME` matches the component name.

Keep the same Dapr app ID and state binding. To request a new backend revision without editing the sample, add a nonsecret environment marker in a temporary copy next to the template. Record the backend's `latestReadyRevisionName` before and after.

```bash
backend=$(rad resource show Radius.Compute/containers dapr-backend -g "$group" -o json | jq -er .properties.hosts.backend)
backend_id=$(az containerapp show "${azure[@]}" -n "${backend%%.*}" --query id -o tsv)
before=$(az containerapp show "${azure[@]}" -n "${backend%%.*}" --query properties.latestReadyRevisionName -o tsv)
(
  copy=$(mktemp samples/revision-XXXXXXXX.bicep)
  trap 'rm -f "$copy"' EXIT
  sed "s/env: { DAPR_HTTP_PORT:/env: { CHECK_REVISION: { value: '$run_id' }, DAPR_HTTP_PORT:/" samples/radius-dapr.bicep > "$copy"
  grep -q CHECK_REVISION "$copy"
  rad deploy "$copy" -g "$group" -e demo
)
az resource wait --ids "$backend_id" --api-version 2025-01-01 --timeout 300 --interval 5 \
  --custom "properties.latestReadyRevisionName != '$before' && properties.latestRevisionName == properties.latestReadyRevisionName"
```

Repeat `node validation/verify.js dapr-read "https://$host" "$run_id"` on the caller. It must find that exact item and price in a fresh browser **without writing**. A successful first request alone is not evidence of persistence. [Clean up](#clean-up) the Dapr group. Have the Redis operator verify that the instance and the app's `order` key still exist without printing its contents.

### 1C.4.3: Check updates and ownership

Use a new group and an empty `demo` environment. Set `IMAGE_A` and `IMAGE_B` to two distinct Linux Node.js 24 image digests with `node` on the path. For private images, set `ACR` and `PULL_ID` as described in [Private workload images](#private-workload-images). The fixture needs no image build. Only enable routes with separate permission to expose test status. If you cannot expose a route, leave `ALLOW_HTTP_ROUTES` unset and skip all route steps, including the multi-target check. Do not report skipped checks as passed.

```bash
register_pack -p acrLoginServer="$ACR" -p acrPullIdentityId="$PULL_ID"
export SUBSCRIPTION AZURE_RG ACA_ENV
check_deploy() { rad deploy "validation/$1.bicep" -g "$group" -e demo "${@:2}"; }
workload() {
  check_deploy workload -p target="$1" -p image="$2" -p marker="$3" -p mode="$4" "${@:5}"
}
owned_id() {
  rad resource show "$1" "$2" -g "$group" -o json |
    jq -er '[.properties.status.outputResources[] | select(.radiusManaged) | .id] | unique | select(length == 1) | .[0]'
}
observe() {
  APP_ID=$(owned_id Radius.Compute/containers "$1")
  export APP_ID
  bash validation/observe.sh "$@"
}
check_deploy setup
workload primary "$IMAGE_A" a fixed
workload peer "$IMAGE_A" a fixed
primary_id=$(owned_id Radius.Compute/containers primary)
peer_id=$(owned_id Radius.Compute/containers peer)
primary_rev=$(observe primary a ready "$IMAGE_A")
peer_rev=$(observe peer a ready "$IMAGE_A")
test "$primary_id" != "$peer_id"
```

[observe.sh](validation/observe.sh) uses read-only Azure requests for up to ten minutes. It checks the group, managed environment, private ingress, image, target, and marker before reporting a revision. Use `rad resource show Radius.Compute/containers "$name" -g "$group" -o json | jq -er .properties.hosts.web` to get a private host. On the caller, run `node validation/verify.js fixture "https://$host" primary a none` with the expected target, marker, and key generation. Check both hosts after changes. A deployment that serves the previous revision does not pass.

1. **Repeat and update.** Repeat `workload primary "$IMAGE_A" a fixed`. Its ID and ready revision must match the originals. If routes are approved, run `check_deploy route -p routeName=check-one` and `check_deploy route -p routeName=check-two`. Record each `owned_id Radius.Compute/routes "$route"` and its `.properties.listener.hostname`. Both must serve primary at `/`. Now run `workload primary "$IMAGE_B" a fixed`. Only the image changes. Require the same app ID, a different ready revision from `observe primary a ready "$IMAGE_B"`, both existing routes still working if enabled, and the original peer ID, revision, and response.
2. **Independent routes.** Change only the first with `check_deploy route -p routeName=check-one -p path=/changed`. Check `/changed` on the first and `/` on the second. The route IDs must differ from each other, stay stable, and own only their respective `httpRouteConfigs`. Neither app should get a new revision.
3. **Reject and correct.** Try `check_deploy route -p routeName=check-one -p path=relative` in a separate shell or an `if` condition. Require the literal-path validation error, not a timeout or unrelated error. Inspect the route and confirm the peer still responds. Correct the path to `/` and verify the original route ID and response. Without routes, use the invalid workload combination `workload peer "$IMAGE_A" a storage` and require the primary-only error before restoring `fixed`.
4. **Remove and recreate a route.** Delete only `check-one` with `rad resource delete Radius.Compute/routes check-one -g "$group" --yes`. Wait for its recorded Azure ID with `az resource wait --deleted --ids "$route_id" --api-version 2025-07-01 --timeout 600`. Verify both private apps and `check-two` still work. Recreate `check-one` with the same name. Require its original ID, one listener, and no duplicate resources. Remove both routes and wait for each before changing a listener.
5. **Remove and restore the listener.** Run `workload primary "$IMAGE_B" off headless` and `observe primary off headless "$IMAGE_B"`. Require no ACA ingress and an empty Radius `hosts` map, not an old FQDN. Restore with `workload primary "$IMAGE_B" b fixed`. Confirm private access on the original app ID and no route.
6. **Recreate the app resource.** After checking ownership, delete just the peer with `rad resource delete Radius.Compute/containers peer -g "$group" --yes`. Wait for `$peer_id` with API version `2025-01-01` as in [Clean up](#clean-up). Confirm primary still responds. Repeat `workload peer "$IMAGE_A" a fixed`. Require the original peer ID and exactly one ready peer.

For concurrent independent updates, use the following commands. Wait for **both** operations. Require the expected revision and private response on each original app ID, with neither update lost. To check isolation across applications, deploy the same fixture in a second approved test group with a different marker. The new app IDs must be distinct. Recheck the first group's IDs, revisions, and responses before and after cleaning up the second group. Do not use an unrelated existing application for this test.

```bash
workload primary "$IMAGE_B" parallel1 fixed & first=$!
workload peer "$IMAGE_A" parallel2 fixed & second=$!
failed=0
wait "$first" || failed=1
wait "$second" || failed=1
test "$failed" = 0
observe primary parallel1 ready "$IMAGE_B"
observe peer parallel2 ready "$IMAGE_A"
test "$(owned_id Radius.Compute/containers primary)" = "$primary_id"
test "$(owned_id Radius.Compute/containers peer)" = "$peer_id"
```

### 1C.4.4: Check scaling, recovery, and storage

Use the same disposable fixture group, helpers, and two app IDs. Run one case at a time. Keep public traffic off during scaling. Confirm the peer still returns `peer parallel2 none` after each case. Finish with [fixture cleanup](#fixture-cleanup), even if a check fails.

**HTTP activation.** Run `workload primary "$IMAGE_B" wake http`. Stop sending requests, then run `observe primary wake 0 "$IMAGE_B"`. Only after observing zero replicas, run `node validation/verify.js fixture "https://$host" primary wake none` against the private primary hostname. Require the matching response within 90 seconds and `observe primary wake 1 "$IMAGE_B"`. A successful request without first observing zero does not prove wake-up.

**CPU and memory.** Each mode sets only its own utilization rule, a floor of one and a ceiling of two. The [fixture](validation/fixture.js) starts a 150-second CPU or memory pulse on each new replica. HTTP requests cannot trigger the pulse. Observe both scale-out and return to one before changing the metric.

```bash
for metric in cpu memory; do
  workload primary "$IMAGE_B" "$metric" "$metric"
  observe primary "$metric" 2 "$IMAGE_B"
  observe primary "$metric" 1 "$IMAGE_B"
done
```

**Readiness and liveness.** Run `workload primary "$IMAGE_B" badready unready`. The readiness path returns 503, but liveness stays healthy. Require a failed or unhealthy revision that never becomes the ready revision (`observe primary badready unready "$IMAGE_B"`) and a readiness failure in ACA system events. A failed deployment alone is not proof. Correct it with `workload primary "$IMAGE_B" recovered fixed` and verify the new ready revision and response.

Test liveness separately. The readiness path stays healthy while `/live` returns 503 until a fixed UTC cutoff. Set the cutoff no more than five minutes ahead. The fault expires even across restarts. Require an increased restart count for the new revision and a matching liveness event. After the cutoff, require the **same** revision to be healthy and serving requests without further restarts. If provisioning outlasts the fault, report the check as inconclusive.

```bash
cutoff=$(($(date +%s) + 180))
workload primary "$IMAGE_B" restart unhealthy -p failUntil=@/dev/stdin <<<"$cutoff"
restarted=$(observe primary restart restarted "$IMAGE_B")
while (( $(date +%s) < cutoff + 45 )); do sleep 5; done
test "$(observe primary restart ready "$IMAGE_B")" = "$restarted"
```

**Private image recovery.** Confirm the selected private repository allows pulls by the existing identity. Use a tag that the operator has verified is missing in **that same repository**: `workload primary "$MISSING_IMAGE" missing fixed`. Require an image-not-found event or provider error tied to this update. Authentication, networking, and quota errors do not count. Do not change credentials or grants. Inspect the existing app before correcting the image with `workload primary "$IMAGE_B" restored fixed`. Require the original app ID, the approved pull identity, `observe primary restored ready "$IMAGE_B"`, and a matching response.

**Multiple targets.** Only with route approval, run `check_deploy route -p routeName=check-one -p includePeer=@/dev/stdin <<<true`. On its HTTPS host verify `/` returns the current primary marker and `/peer` and `/peer/item` return the peer marker. `/peers` must still go to primary. Use `verify.js fixture` for each path. Remove the route and wait for its recorded ID before continuing.

**Two secrets, two mounts, and ordered init.** Use the vault permissions from [Voting](#docker-voting) and the [Azure Files prerequisites](#multiple-secrets-and-azure-files-mounts). The setup adds one secret with two keys, two 1 GiB shares in separate storage accounts, and their environment bindings. Keep tracing off. The following function generates independent random values, labels them with the expected generation, and sends them only through stdin.

```bash
rotate_keys() {
  openssl rand -hex 64 | jq -R --arg gen "$1" '{
    parameters: {
      firstKey: {value: ("first:" + $gen + ":" + .[0:64])},
      secondKey: {value: ("second:" + $gen + ":" + .[64:128])}
    }
  }' | check_deploy setup -p @/dev/stdin
}
rotate_keys first
workload primary "$IMAGE_B" initial seed
observe primary initial ready "$IMAGE_B"
workload primary "$IMAGE_B" persisted storage
storage_rev=$(observe primary persisted ready "$IMAGE_B")
```

Verify `primary initial first` before the `storage` update and `primary persisted first` afterward. The first init step checks `/left`, the second checks `/right` and the first step's marker. Each share has the same filename but different content. Only `seed` creates the originals. The new revision must read them both and finish both init steps in order. The workload reports only `first` or `rotated` when **both** injected values have the expected key labels and agree on the generation. Missing or mixed values fail readiness. No secret value or hash is returned.

Run `rotate_keys rotated` without redeploying the workload. Check the same private host every 30 seconds for at most 45 minutes. Count automatic refresh only if `primary persisted rotated` appears with the same `$storage_rev`, unchanged secret URLs, and no manual restart or workload update. Record whether ACA restarted replicas. If it does not refresh, record that separately. A new revision from `workload primary "$IMAGE_B" refreshed storage` followed by `primary refreshed rotated` proves a **forced refresh only**. It does not prove automatic rotation.

### Fixture cleanup

First inspect `rad resource list -g "$group" -e demo -o json | jq 'map({name,type,app:.properties.application,ids:[.properties.status.outputResources[]?.id]|unique})'`. Match every resource to `aca-check`, this run, and the recorded IDs. On unexpected ownership or uncertain writes, stop and reconcile before deleting anything. Do not force deletion.

1. Delete only the test routes that exist and wait for each recorded route ID. Then delete `primary` and `peer` individually, waiting for their recorded app IDs as in [Clean up](#clean-up).
2. Only when both apps are gone, run `rad app delete aca-check -g "$group" --yes`. This destroys the test data. If storage was enabled, verify that both environment storage bindings, shares, accounts, the active vault, keys, reader identity, and scoped grant are gone. Do not purge the vault.
3. Follow the final group step in [Clean up](#clean-up). Confirm that the preexisting managed environment, registry, pull identity, and any unrelated resources are unchanged.

## Clean up

Use only the dedicated group you recorded. To see resource names, types, and output IDs without printing full resource bodies, pipe `rad resource list -g "$group" -e demo -o json` to `jq 'map({name, type, outputs: [.properties.status.outputResources[]?.id]})'`. Match each ID to a resource this run created.

Stop if an owner is unexpected, an operation fails, or you are unsure what the deployment created. Do not force deletion. Save error codes and correlation IDs, but never save secret values or provider responses.

1. If a route exists, run `rad resource delete Radius.Compute/routes "$app-route" -g "$group" --yes`. Use its recorded `httpRouteConfigs` ID to wait for deletion: `az resource wait --deleted --ids "$route_id" --api-version 2025-07-01 --timeout 600`.
2. For Voting, delete `voting-frontend`. For Dapr, delete `dapr-frontend` first, then `dapr-backend`. For each container, run `rad resource delete Radius.Compute/containers "$name" -g "$group" --yes`. Before you continue, use that app's recorded ID to wait for deletion: `az resource wait --deleted --ids "$app_id" --api-version 2025-01-01 --timeout 600`.
3. Run `rad app delete "$app" -g "$group" --yes`. For Voting, check that the vault, secret, role assignment, and identity are gone. A soft-deleted vault can still reserve its name. For Dapr, check that the generated component is gone. Leave the existing ACA environment, Redis instance and data, preauthorized identity, and permissions to the platform operator.
4. Confirm that no unrelated resources remain. Run `rad env delete demo -g "$group" --yes`, then `rad recipe-pack delete azure-aca -g "$group" --yes`, then `rad group delete "$group" --yes`. **Never delete a shared group.** The last command also deletes the resources in the group. Use `rad group list` to confirm the group is gone. Published images stay in the registry.

## Live results: December 15, 2026

These checks ran on Azure Container Apps in West US 2 with Radius 0.63.0 and Bicep 0.46.1. Both samples stayed private. Only the disposable status fixtures used temporary public routes.

- **1C.4.1: Voting.** The documented registration command and pinned Node.js 24 image worked without overrides. The same voter changed the Socket.IO scores from `0:0` to `1:0` to `0:1`.
- **1C.4.2: Radius Dapr.** A fresh browser retrieved the exact item and price after the backend revision changed and the old revision scaled to zero. The frontend revision, backend app ID, and backend-only state component stayed the same.
- **1C.4.3: Lifecycle.** The first deployment failed with `NotFound` because Radius looked up the optional secret and volumes even when the workload did not use them. The fixtures now condition the existing resources themselves, including the optional route peer. The rerun passed repeat deployment, image-only and route-only updates, invalid path recovery, listener removal and restoration, and same-ID route and peer recreation. Concurrent updates to **different** workloads preserved both changes and left the separate test application unchanged.
- **1C.4.4: Scaling and recovery.** A private request woke the app from zero replicas. CPU and memory each scaled from one replica to two and back to one. Deployment reported success even when readiness failed or the image tag was missing. Revision health, system events, and private responses confirmed failure and recovery. Liveness recovered on the same revision after two restarts. The route sent `/peer/item` to the peer and `/peers` to primary.
- **1C.4.4: Storage and rotation.** Both Azure Files shares retained distinct markers across revisions. The init containers ran in order. ACA replaced the replica without changing the revision or secret URLs. The private check confirmed both rotated keys 29 minutes and 36 seconds after the update, without a manual restart or redeployment.

Cleanup removed the test apps, routes, components, storage, active vaults, and app-owned grants. Vaults remained under normal soft-delete retention. The existing platform resources and their permissions were retained.

## Deferred for later

- **P1: Remaining validation.** Test competing updates to the same resource and define the expected conflict behavior. Confirm that managed Dapr rejects invalid Redis certificates. The live run requested certificate verification but did not prove enforcement. The observed rotation time is not a guarantee.
- **P2: Repeatable automation.** Use the live results to decide which checks belong in opt-in CI. Filter explicitly for ACA so unrelated platforms do not provision resources. Agree on credentials, capacity, timeouts, and cleanup ownership first. Align resource relationships with the [resource-reference proposal](https://github.com/radius-project/resource-types-contrib/pull/508) once the schema is available.
- **P2: Portability.** Run the same application definitions on Kubernetes and ACA with platform-specific packs. Compare connection variables, secret handling, state behavior, and cleanup. Document differences rather than promising identical networking or storage. This needs equivalent test infrastructure and agreed pass criteria on both platforms.
- **P3: Networking.** [Native TCP and port remapping](https://github.com/radius-project/resource-types-contrib/pull/509) would let services such as Redis run separately. Wait for the [delegation design](https://github.com/radius-project/radius/pull/13481) and [Radius runtime and planner](https://github.com/radius-project/radius/pull/13772) to support dispatch alongside independently owned HTTP routes. Evaluate additional Layer 7 filters where ACA supports them. Custom hosts and certificates need clear ownership for DNS verification, renewal, and removal before a route can safely use them.
- **P3: Additional capabilities.** Terraform parity needs stable resource and ownership contracts. Dapr actors, bindings, and workflows are outside the MVP. Before adding them, confirm managed runtime support and define how to test durable state, delivery, and recovery. Defer Picture Analysis until the team agrees on image availability and the required bindings and backing services.
- **P4: Exit criteria and production release.** Publish a support matrix by resource, operation, platform, and tested version. Separate live passes, offline-only checks, failures, and unsupported cases. Require reproducible sample runs, verified recovery and cleanup, and owners for unresolved gaps before recommending production use. Agree on versioning and publication for the [production ACA pack](https://github.com/radius-project/radius/issues/13015). Verify a results image from the merged upstream build and address the remaining application dependencies before replacing the pin. Automatic publication still excludes this prototype.
