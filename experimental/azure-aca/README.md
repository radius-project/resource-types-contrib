# Experimental Azure Container Apps Recipe Pack

The [pack](azure-aca.bicep) maps Radius resources to an existing Azure Container Apps (ACA) environment. Choose one sample and use a new Radius group for it. None requires public ingress. Voting and Radius Dapr use published images. Picture Analysis requires four private images and a dedicated environment.

- [Docker Voting](#docker-voting): Cast a vote and watch the results update over Socket.IO. The app, Redis, and PostgreSQL run in one disposable replica.
- [Radius Dapr](#radius-dapr): Submit an order through the .NET frontend. A separate Node service reads it back from Azure Managed Redis.
- [Picture Analysis](#picture-analysis): Submit an image through a private gateway and check the original bytes and the asynchronous notification in two Blob containers.

To check the pack locally, start with [Offline validation](#offline-validation). To deploy a sample, check the [Prerequisites](#prerequisites), then follow [Publish and register](#publish-and-register). Keep Voting private. For Radius Dapr, the [optional frontend route](#optional-frontend-route) is a separate resource you can add or remove without changing the workloads.

This prototype implements part of [radius-project/radius#13377](https://github.com/radius-project/radius/issues/13377) and the [core resource mappings](https://github.com/radius-project/radius/blob/main/eng/design-notes/extensibility/2026-10-ecs-aca-core-resource-mappings.md). The [pack](azure-aca.bicep) does not replace the ACI or default packs. The repository does not automatically discover or publish it.

## Scope

- [Containers](modules/containers.bicep): Each `Radius.Compute/containers` resource owns one Container App with one or more regular Linux containers. You can add init containers, one HTTP listener, and ACA-managed Dapr. Use a fixed replica count or autoscaling. The recipe does not support resource limits, a working directory, or platform options.
- [Routes](modules/routes.bicep): Each HTTP route owns one `Microsoft.App/managedEnvironments/httpRouteConfigs` child that listens for HTTPS on port 443. Different rules can target different Container Apps. [Internal TCP](#internal-tcp-delegation) is an opt-in experiment that requires an unreleased Radius build.
- [Secrets](modules/secrets.bicep): Each generic Radius secret has its own vault and one or more nonempty string keys. Its user-assigned identity has the **Key Vault Secrets User** role for the whole vault, not individual keys. ACA resolves URLs without a version. The recipe does not support base64, secret volumes, or registry credentials.
- [Persistent volumes](modules/persistentvolumes.bicep): Each volume requires a positive `sizeInGib` and gets one `ReadWriteMany` SMB share. A container can mount multiple shares. The recipe passes the storage account key directly to the environment storage binding. Use a trusted test environment because other workloads in it can reference that binding.

You can also enable these Dapr components:

- [Dapr secret stores](modules/secretstores.bicep): A scoped `secretstores.azure.keyvault` v1 component uses an existing Azure Key Vault and user-assigned identity.
- [Dapr state stores](modules/statestores.bicep): A scoped `state.redis` v1 component uses an existing Azure Managed Redis instance with Microsoft Entra authentication.
- [Dapr configuration stores](modules/statestores.bicep): A separate `configuration.redis` v1 component reads configuration from an existing Azure Managed Redis instance. Both Redis mappings use the same recipe artifact.
- [Dapr pub/sub brokers](modules/pubsubbrokers.bicep): A scoped `pubsub.azure.servicebus.topics` v1 component uses existing Azure Service Bus topics and subscriptions.
- [Dapr Blob bindings](modules/blobbindings.bicep): Each `bindings.azure.blobstorage` v1 output binding uses an existing private container and a user-assigned identity. This is not a filesystem mount.

Declare dependencies in `connections`. The default environment variables depend on what you connect to:

- A peer container supplies only `CONNECTION_<ALIAS>_HOSTS`, a JSON map that uses the original container name as the key.
- A Dapr component supplies only `CONNECTION_<ALIAS>_COMPONENTNAME`.
- Each secret key has a `CONNECTION_<ALIAS>_<KEY>` reference.
- A volume supplies its declared size and access mode.

Variables you set explicitly override the defaults. `disableDefaultEnvVars` stops the recipe from adding default variables. It does not change permissions.

### Headless and HTTP workloads

For a background worker or a service that only makes outbound requests, omit `ports` or set `ports: {}` on every regular container. The recipe sets `configuration.ingress` to `null` and returns `hosts: {}` without reading a fully qualified domain name (FQDN).

A headless app needs at least one replica. It can scale based on CPU or memory use, but not HTTP concurrency. You cannot target it with a route or `externalIngressContainerId`. If you connect to a headless app, set `disableDefaultEnvVars: true` on the connection. The default host variable requires a current endpoint, even if an earlier revision had one.

For HTTP, declare one TCP `containerPort` from 1 to 65535 on one regular container. With [private TCP enabled](#internal-tcp-delegation), also set `appProtocol: 'http'` on that port. Without the policy, an omitted `appProtocol` still means HTTP. ACA creates private HTTP ingress even without a route. Only that port can receive traffic from an HTTP route.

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

None of the samples uses direct external ingress. For a standalone workload, you can expose one container directly by setting `externalIngressContainerId` to its full Radius container ID. Do not combine it with `allowHttpRoutes`.

Deploy the target containers before their HTTP routes. A route destination is not a Radius connection. The recipe looks up the existing Radius container in the route's group and checks the full ID, application, environment, container name, and port. It verifies the managed environment's internal domain before reading the ACA app name from `properties.hosts[containerName]`. It does not derive the target from a hash of the route ID or rename existing Container Apps.

Multiple HTTP routes can target the same app. Each owns only its `httpRouteConfigs` child. The container recipe owns only the app, not its HTTP routes or connected resources. As long as `context.azure.resourceNameHash` stays the same, changing an image or a route rule leaves the corresponding Azure resource ID unchanged.

The HTTP recipe supports path matches. The default `kind` is HTTP, and the default `httpPath` is `/`. More specific paths take priority. Ties follow the order in which you declare the rules. For example, `/shop` matches `/shop` and `/shop/items`, but not `/shopping`. Paths are case-sensitive, and ACA forwards them unchanged.

Paths must be absolute and literal. The recipe rejects custom hostnames, non-HTTP kinds, empty rules or match lists, and filters based on methods, headers, or query parameters.

### Internal TCP delegation

Leave `tcpIngress` empty on released Radius. The experiment requires a fresh group, a matching local build of the CLI, Core, Dynamic RP, UCP and Bicep types, and a deployment engine with preflight support. The server-side changes build on [radius-project/radius#13772](https://github.com/radius-project/radius/pull/13772). Check that the registered [container schema](../../Compute/containers/containers.yaml) has `ports.*.appProtocol`, the [route schema](../../Compute/routes/routes.yaml) has the typed destination from [#508](https://github.com/radius-project/resource-types-contrib/pull/508), and the saved pack contains both `delegateWhen` and `acceptsDelegationFrom`.

**Authorization limit:** UCP checks the owner and logical writes during protected preflight, but a single-resource execution record still cannot authorize a whole group. Grouped provisioning is unavailable with enforced component authorization or a configured user policy on the unbound path. Do not disable authorization to run the experiment.

One pack registers `Radius.Compute/routes` once. Only `kind: 'TCP'` selects the destination's container recipe. HTTP and omitted kinds still use the independent HTTP recipe. Do not attach the TCP-only pack from [#509](https://github.com/radius-project/resource-types-contrib/pull/509) alongside this pack.

**Platform engineer:** Set the allowed private target ports once on the pack. Only specify `exposedPort` to remap a port. This policy covers both the [TCP fixture](validation/tcp.bicep) and any number of instances of the [portable application](validation/portable.bicep) without naming an application, container or route. Keep `allowHttpRoutes` off unless you separately approve HTTP exposure.

```bicep
param tcpIngress = [
  { targetPort: 6379, exposedPort: 16379 }
  { targetPort: 6380, exposedPort: 16380 }
  { targetPort: 9000 }
]
```

**Application developer:** Describe what each port serves. `protocol` is the transport, not the application protocol. With the policy enabled, only `appProtocol: 'http'` selects the private HTTP listener. Mark existing HTTP ports before enabling the policy. Other TCP ports stay closed until a route selects them.

```bicep
ports: {
  web: { containerPort: 8080, appProtocol: 'http' }
  events: { containerPort: 9000, protocol: 'TCP' }
}
```

The two fixtures use `extension containers` for this schema. The offline and manual runners configure it automatically. To compile the fixtures yourself from `experimental/azure-aca`, run `rad bicep publish-extension -f ../../Compute/containers/containers.yaml --target ./containers-extension.tgz` and add `"containers": "./containers-extension.tgz"` beside `radius` in the `extensions` section of `bicepconfig.json`.

Each TCP route needs `matches: []`, no hostnames, and the same regular workload and declared TCP port in every rule. Use one route per endpoint. Unsupported rules fail the entire route. UCP resolves the group from the deployment engine's preflight and the registered schemas and recipes. The container recipe receives all active contributions, including `[]` after the last removal. It alone writes the Container App. Each route returns a `listener` with the internal FQDN, exposed port and protocol `TCP`, but owns no Azure resources.

Use one policy entry per target port. Two apps can reuse the same private exposed port, but distinct active endpoints on one app cannot. Ports must be between 1 and 65535. Do not use 36985, expose 80 or 443, or use 3500 or 50001 with Dapr. Keep at least one replica. Internal ingress limits traffic to the ACA environment, not to the Radius application.

The private HTTP listener stays primary if present. Otherwise the lowest active TCP target port is primary. ACA allows [five additional TCP ports](https://learn.microsoft.com/azure/container-apps/ingress-overview#additional-tcp-ports). Routes to the same endpoint share one mapping. Deleting the final TCP route leaves HTTP intact or makes a TCP-only app headless. External TCP, UDP and TLS routes are not supported.

Read `route.properties.listener.hostname` and `.port` in consumers. Redeploy consumers that copied a changed endpoint. A [route-only deployment](validation/tcp-route.bicep) must reference the existing container. Use `rad app graph <application>` to check which resource provisions a route, the recipe, and the current listener or a recorded failure code. A preflight rejection has no saved graph entry. Delete and recreate a route to move it to a different owner or change between HTTP and TCP. An incremental deployment does not delete omitted routes. Remove delegates before deleting the owner or downgrading the runtime.

## Offline validation

From the repository root, use GNU Make, Bash and Node.js 24. You do not need Azure credentials, a Radius workspace, a cluster, Docker, or a separate samples checkout.

```bash
# On a fresh host, install the Radius CLI and its Bicep compiler.
make install-radius-cli RAD_VERSION=0.63.0

# Run the same checks as the pull request workflow.
make test-azure-aca
```

Installation downloads public tools from GitHub. If you already have `rad` 0.63.0 but not its Bicep compiler, run `rad bicep download` to install Bicep 0.46.1. The first build restores the public `ghcr.io/radius-project/bicep-types-radius:0.63` extension if it is missing. To rerun without network access, keep the tools and Bicep cache in the same home directory and run only `make test-azure-aca`.

The [test suite](test.js) packages local extensions for containers, the Dapr state store, secret store, broker and experimental Blob binding. It compiles all three samples, the shared route, the pack, the recipes and the [validation fixtures](#live-validation). It checks recipe contracts, computed outputs, CLI parameters and invalid configurations. Snapshots cover repeated runs, image-only and route-only updates, independent owners, listener changes and recovery. Probe tests use local substitutes. Nothing is published or deployed, and no workload images are pulled.

The [portable fixture](validation/portable.bicep) uses the same application model twice with different names and a single policy. The suite supplies resolved IDs to both sets of recipes. Kubernetes renders a `ClusterIP` Service with the HTTP hint and a `TCPRoute` pointing at port 9000. ACA renders one app with private HTTP and one additional TCP port. These are rendering checks, not a live Gateway or Azure traffic test.

Use `ACA_RADIUS_EXTENSION=/path/to/radius.tgz make test-azure-aca` to repeat the checks with a local extension built from the delegation branch. The default check uses released types. A successful template snapshot does not prove that a released server understands delegation.

The [PR workflow](../../.github/workflows/validate-azure-aca.yaml) runs this target on pull requests to `main` that change the ACA prototype, the schemas or Kubernetes Bicep recipes it uses, or the validation setup. It does not run live Azure checks. The target includes [offline tests of the manual runner](validation/live.test.js) with stub CLIs. To run just those tests on Linux, use `node --test experimental/azure-aca/validation/live.test.js`.

## Prerequisites

Use Bash on Linux with `jq`, OpenSSL, curl, and the Azure CLI with `containerapp`. Configure a `rad` workspace with the Azure provider credential.

Use matching versions of the Radius CLI and control plane that support Recipe Packs, `context.azure.resourceNameHash`, and the four base `2025-08-01-preview` types listed above. Check `rad resource-type list` and [register any missing types](../../docs/contributing/testing-resource-types-recipes.md) before continuing.

Choose an existing, disposable ACA test environment that supports Consumption. It must use the **same subscription and Azure resource group** as the provider. Use only synthetic data. Azure charges apply.

Allow image pulls from the registries your sample uses. The Radius provisioning identity needs permission to manage Container Apps and the resources your sample uses. None of the three samples needs Azure Files.

For the optional route, the recipe needs read access to the Radius containers and managed environment, plus permission to create, update, and delete `httpRouteConfigs` in that environment. Your Azure CLI must support `az containerapp env http-route-config list`.

For live deployments, prepare the Bicep configuration that Git ignores. Start at the repository root:

```bash
cd experimental/azure-aca
bash ../../.github/scripts/update-bicepconfig.sh
rad bicep download
"$HOME/.rad/bin/bicep" restore azure-aca.bicep
```

## Publish and register

Start in `experimental/azure-aca` and complete this setup once per run. Sign in to Azure and your OCI registry. Make sure the Radius control plane can pull the recipes.

Set these shell variables before you start:

- `SUBSCRIPTION` and `AZURE_RG`: the Azure subscription and resource group for the provider.
- `ACA_ENV`: the name of the existing managed environment.
- `REPO`: the registry host and repository prefix, without `br:` or a trailing slash.
- `TAG`: a new, immutable tag. Reuse any modules you already published with that tag instead of publishing them again.

For a repeatable run, use a dedicated prefix in an existing, durable private OCI registry. Keep the following checks separate from workload image pulls:

1. Pin the Radius and Bicep versions and record the source commit, module hashes, registry host, immutable tag, and manifest digest of each module. Use separate short-lived publisher and read-only credentials scoped to this prefix. Do not put credentials in pack parameters, shell history, or logs.
2. Have the operator configure the environment's `bicepSettings` for the exact registry host with `BasicAuth` and a `basicAuthSecretId` referencing a preexisting `basicAuthentication` secret. Bootstrap it independently of this pack. Radius 0.63.0 does not forward Azure workload identity for this recipe pull. `acrPullIdentityId` only pulls workload images.
3. Verify DNS, a valid certificate for the registry hostname, and CA trust from both the publisher and Radius. Record certificate and credential expiration times. Renew before a run if either could expire during validation or recovery. Check each pinned manifest with the read-only client and confirm that Radius can pull it. Do not skip TLS verification or fall back to a public registry.

An isolated in-cluster registry with temporary storage is suitable only for a short experiment. After a restart or certificate change, recheck trust and every digest before reuse. Skip the publication loop for existing verified modules. Stop on a missing or changed artifact; only publish replacements under an approved new tag. Agree on retention and who will retire credentials and artifacts before starting.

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

Each binding approves one Radius component resource. Use full Radius IDs for `environmentId`, `applicationId`, and `storeId`, `brokerId` or `bindingId`. In `consumers`, map each approved Dapr app ID to the full ID of its Radius container in the same group.

Set the component's `scopes` to exactly those app IDs. The list cannot be empty. Each approved consumer needs an enabled sidecar and one connection to each component that lists its app ID.

Before you enable a binding, publish its module with the pack tag. Supply the names of the existing backend and user-assigned identity. Do not supply access keys or connection strings.

- `daprStore`: The `secretstores` module uses `vaultName` and `identityName`. Grant the identity access only to the Key Vault secrets it needs.
- `daprStateStore` and `daprConfigurationStore`: The `statestores` module uses `redisName` and `identityName` for both Redis stores. Each store has a distinct component name. Give the configuration store separate read-only permissions, including `PING`, `INFO`, and `GET` on the intended keys.
- `daprPubSub`: Use `namespaceName` and `identityName` with a Standard or Premium Service Bus namespace. The original `topicName` mode requires an active subscription for every scoped app, including publishers. Alternatively, set `topics` to a map of literal topic names to `publishers` and `subscribers` arrays. Each app may publish to multiple topics and subscribe to at most one. Only subscribers need subscriptions, named after their app IDs. Keep sessions, forwarding and entity management off. The recipe sets both [directional scopes](https://docs.dapr.io/developing-applications/building-blocks/pubsub/pubsub-scopes/) for every app, including empty directions, and protects each allowed topic.
- `daprBlobBindings`: Supply one entry per `Radius.Dapr/blobBindings` resource with `accountName`, `containerName`, `identityName` and `decodeBase64`. The default is an empty array, so existing CLI parameter files need no change. Each entry must resolve to a preexisting private container. The recipe does not create containers, list account keys or grant access.

Reserve the Dapr app IDs and generated component names across the ACA environment. Scopes do not isolate tenants. Restrict who can change bindings, workloads, and identities.

Names are hashed by default. A platform operator may set `componentName` for a broker, secret store or Blob binding only in a reserved private environment. Set `reservedDaprEnvironmentId` to the exact `acaEnvironmentId`, disable routes and leave `externalIngressContainerId` empty. Names must be distinct lowercase Dapr labels. Do not rename a deployed component. The reservation is an operator assertion, not a lock: check for existing names first and keep one writer throughout the run. ARM can update an existing child with the same name.

The recipe owns only the component it creates. Do not adopt existing components or change bindings while consumers depend on them. Applications cannot override provider metadata, authentication, or platform bindings.

## Docker Voting

[Voting](samples/voting.bicep) uses the [Docker example-voting-app](https://github.com/dockersamples/example-voting-app/tree/63e9150ca17af4ed05880d4245e486481f73fcb4). The [Radius build](https://github.com/radius-project/samples/blob/0378074cb6de4e91a848eaa82330706185562c10/.github/workflows/build.yaml) applies a [patch](https://github.com/radius-project/samples/blob/0378074cb6de4e91a848eaa82330706185562c10/samples/local-aks-aci/images/voting-app.patch) because the original Docker images hardcode Compose hostnames and database credentials.

**Keep Voting private.** Leave `ALLOW_HTTP_ROUTES` unset and do not deploy a route or enable direct external ingress for Voting.

The sample pins the Linux AMD64 results image published by the [post-merge build](https://github.com/radius-project/samples/actions/runs/49931189395/job/153894867737) of [radius-project/samples#2770](https://github.com/radius-project/samples/pull/2770) at `0378074`. The merged patch matched the reviewed candidate at `261c503`. The results service's `npm ci` step reported zero findings, down from 14 in the [previous build](https://github.com/radius-project/samples/actions/runs/49660648883/job/152958009583). This resolves F05 for those npm dependencies only. It is not a security assessment of the whole image.

**Local verification, not ACA.** The Podman run verified the published digest, Node.js 24.24.0 and the application lockfile SHA-256 (`f7caa711ea9499cf3a4441a3f21af0b998c7a26a98bda15e685d5a297ea8d5b6`), which matched the tested candidate. The other five image pins, commands, settings and Caddy configuration stayed the same.

With a temporary trusted TLS certificate, the unchanged [Voting probe](validation/verify.js) received HTTP 200 for `/` and `/results` and HTTP 101 for one WebSocket upgrade. On that connection, one voter changed the scores from `0:0` to `1:0` for Cats and then `0:1` for Dogs. A read-only PostgreSQL query confirmed one vote row.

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

The observed ACA build was `1.16.4-msft.18`. [ACA versioning](https://learn.microsoft.com/azure/container-apps/dapr-overview#versioning) distinguishes API compatibility from Microsoft's implementation. The [ACA TLS announcement](https://github.com/microsoft/azure-container-apps/issues/1676) covers internal control-plane connections, not Redis server certificates. For both `state.redis` and `configuration.redis`, obtain Microsoft documentation or support confirmation that the managed build validates the Redis server certificate chain and hostname and rejects invalid certificates. Do not disable verification.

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

## Picture Analysis

This independent [sample](samples/picture-analysis.bicep) targets the .NET service contracts in [Picture Analysis at `aa5eba9`](https://github.com/fabistb/dapr-picture-analysis/tree/aa5eba9dfe3f8068eb64fd30e1e61eb963eda504). It does not include application source or images. Use only images you are authorized to run. **Offline coverage only:** the private images, Azure services and managed runtime have not been exercised together here. This sample is not part of the manual two-sample CI workflow.

Each service runs in a separate Container App with one replica, a managed Dapr sidecar, port 8080 and HTTP probes on `/health`. Only `gateway` has a listener, and it is internal. The other services receive calls from their sidecars. The connections establish deployment dependencies without injecting unused host or component variables.

| Dapr app ID | Service contract | Component access |
| --- | --- | --- |
| `gateway` | Accept the upload, invoke `file-service`, then publish `message-received` | `messagebus`, publish only |
| `file-service` | Create and read the GUID-named original in `file-entry` | `file-entry-storage-binding`, `decodeBase64=true` |
| `computervision` | Subscribe to `message-received`, fetch the original through `file-service`, read `cognitive-service-key` and call Vision | `secretstore` and `messagebus`; publish `notification-received` |
| `notification` | Subscribe to `notification-received` and write the notification text | `messagebus`, subscribe only, and `notification-storage` targeting the container of the same name with `decodeBase64=false` |

### Prepare a dedicated environment

Use [Publish and register](#publish-and-register) in a fresh Radius group. Reserve a separate empty ACA environment and an isolated Service Bus namespace. Use the same provider resource group for the managed identities, storage account, vault and namespace. Before deployment, have the operator verify the following:

- `ACR` is the approved `*.azurecr.io` login server. `PULL_ID` is a dedicated [pull identity](#private-workload-images) ARM ID. Supply `GATEWAY_IMAGE`, `FILE_IMAGE`, `VISION_IMAGE` and `NOTIFICATION_IMAGE` as Linux AMD64 `repository@sha256:digest` values relative to that registry. Use the .NET Gateway, FileService, Computervision and NotificationDotnet builds. Do not use tags.
- `STORAGE_ACCOUNT` has two empty, private Blob containers. Grant `FILE_IDENTITY` blob read and write on `file-entry` only. Grant `NOTIFICATION_IDENTITY` blob write on `notification-storage` only. Use container-scoped data roles with no management or account key permissions. No mount or shared volume is needed.
- `BUS_NAMESPACE` has only `message-received` with subscription `computervision` and `notification-received` with subscription `notification`. Use active, non-session subscriptions with no forwarding and a rule that delivers the events. Grant `BUS_IDENTITY` Data Sender on these two topics and Data Receiver on these two subscriptions only. The component uses one identity across its three scoped apps. Dapr enforces direction, but the identity itself has the union of these rights. Do not treat this as isolation between untrusted services.
- `VAULT_NAME` contains `cognitive-service-key` for `VISION_ACCOUNT`. Grant `VAULT_IDENTITY` read access to just that secret. Only `computervision` receives this identity. `COGNITIVE_SERVICE_URL` is the HTTPS endpoint derived from the account name. Never put the key in a parameter, image or log.
- Use five distinct identities. The four `*_IDENTITY` variables above are names, not IDs. Give the provisioning identity read access to the existing entities and identities, permission to assign those identities, and permission to manage only the test apps and Dapr components. The operator must also be able to check app, route, component and Service Bus inventories.

Register the missing types only in the isolated Radius installation. Check `rad resource-type list` first. For each missing type use `rad resource-type create -f` with the corresponding schema below. The [Blob schema](types/blobBindings.yml) is local to this prototype, not a released namespace. Use one approved recipe tag for the base modules and `blobbindings`, `pubsubbrokers` and `secretstores`. The following commands assume those modules are already available and the setup shell is in `experimental/azure-aca`.

```bash
for type in secretStores pubSubBrokers; do
  rad bicep publish-extension -f "../../Dapr/$type/$type.yaml" --target "./$type-extension.tgz"
done
rad bicep publish-extension -f types/blobBindings.yml --target ./blobBindings-extension.tgz
bash ../../.github/scripts/update-bicepconfig.sh
unset ALLOW_HTTP_ROUTES
export GROUP="$group" SUBSCRIPTION AZURE_RG ACA_ENV ACR PULL_ID
export STORAGE_ACCOUNT FILE_IDENTITY NOTIFICATION_IDENTITY BUS_NAMESPACE BUS_IDENTITY VAULT_NAME VAULT_IDENTITY
(
  params=$(mktemp)
  trap 'rm -f "$params"' EXIT
  node validation/picture.js prepare > "$params"
  register_pack -p "@$params"
)
jq -n --arg gateway "$GATEWAY_IMAGE" --arg fileService "$FILE_IMAGE" \
  --arg computerVision "$VISION_IMAGE" --arg notification "$NOTIFICATION_IMAGE" \
  '{gateway:$gateway, fileService:$fileService, computerVision:$computerVision, notification:$notification}' |
  rad deploy samples/picture-analysis.bicep -g "$group" -e demo \
    -p acrLoginServer="$ACR" -p visionAccountName="$VISION_ACCOUNT" -p images=@/dev/stdin
```

`prepare` checks for an empty managed environment, no routes, exactly the two expected subscriptions and empty queues before it emits the pack bindings. Stop on conflicts, partial lists or uncertain writes. Do not adopt resources, reuse a previous environment or run two deployments concurrently.

### Private acceptance and cleanup

1. Record the four managed app IDs and four managed environment component IDs from the new group's Radius outputs. Match the application, environment, identities, component names and scopes above. Require each latest revision to be healthy, with its intended image and replica ready. Verify that the three workers have no ingress and that no route exists. Confirm the active and dead-letter queues are empty, there are no scheduled or in-flight messages, and no other client can submit work.
2. Use a private caller with Node.js 24, Azure CLI, the `validation` directory, read-only access to app, identity, component and Service Bus inventories, and Storage Blob Data Reader on just the two containers. Pass the same nonsecret environment settings, not deployment credentials. Choose a known-positive JPEG or PNG under 1 MiB. The upstream service checks the **first** category whose name contains `cat`, ignoring case, and publishes only if its score is strictly greater than `0.5`. An arbitrary cat photo is not a reliable fixture.
3. Run `node validation/picture.js verify /path/to/known-positive.jpg` once. The [probe](validation/picture.js) checks the expected app IDs for the Radius group, component metadata, identities, scopes, private listener and empty containers. It posts `fileName` and `base64` once to the private `/api/v1.0/Gateway` endpoint and requires an empty `202`. It allows three minutes for one new GUID-named original with identical bytes and one UUID-named notification containing exactly `The submitted picture probably contains a cat`. It waits for delivery counters to drain within the same deadline, checks that neither blob version changed and rechecks isolation. Dead letters, extra outputs, stale data, a timeout or a response mismatch fail the check.
4. Record the time, revisions, output counts and error categories, not image bytes, credentials or raw logs. On failure, check sidecar readiness, component scopes, subscription delivery and dead letters, Blob encoding, secret access and the Vision response category. Never retry an uncertain submission. A `202` alone is not proof of analysis.
5. After verifying ownership, delete only the four recorded Radius containers in order: `gateway`, `computervision`, `notification`, `file-service`. Wait for each recorded Azure ID to disappear. Remove the two `Radius.Dapr/blobBindings`, the `Radius.Dapr/pubSubBrokers` and `Radius.Dapr/secretStores` resources individually. Verify each recorded component is gone before removing the empty application and following the final [group cleanup](#clean-up) step. Leave the environment, account, containers, namespace, subscriptions, vault, Vision service, identities and grants intact. The data owner should remove only the two confirmed test blobs by name and ETag if authorized. Never empty a container or purge a queue.

### Gaps and limits

The previous pack could not represent two Blob bindings, reserve literal component names or distinguish a publisher from a subscriber. These were missing capabilities, not observed ACA failures. The integration adds them without a public route, Cosmos DB, actors or a new workload runtime. The .NET code still reads a Key Vault secret; a managed identity for the vault does not replace the Vision API key.

The notification does not carry the source GUID. Isolation and exact output checks provide evidence for a single run, not proof of correlation under concurrent traffic. The service also uses Vision 3.2 Categories via SDK 7.0.1. Confirm regional API availability and plan for the [September 25, 2028 retirement](https://learn.microsoft.com/azure/ai-services/computer-vision/migration-options). Real image compatibility, service permissions, managed Dapr behavior and end-to-end delivery remain unverified. No live defect is inferred from those gaps.

## Optional frontend route

Skip this step for Voting, Picture Analysis and private Dapr checks. For an approved Radius Dapr route, set `ALLOW_HTTP_ROUTES=true` before registering the pack. Wait for the frontend to be ready, then deploy the [separate route](frontend-route.bicep). **Anyone can write through an internet-facing route without signing in.** Remove it as soon as you finish testing.

The route targets only the `frontend` listener on port 8080 of the existing `<applicationName>-frontend` resource. Each route has its own HTTPS hostname and forwards `/` unchanged, including paths for framework assets, Socket.IO, and SignalR. The route does not change the app's direct ingress settings.

```bash
test "$app" = dapr
rad deploy frontend-route.bicep -g "$group" -e demo -p applicationName="$app"
host=$(rad resource show Radius.Compute/routes "$app-route" -g "$group" -o json | jq -er .properties.listener.hostname)
printf 'Frontend: https://%s/\n' "$host"
```

## Manual CI on a dedicated platform

The [Test Azure ACA workflow](../../.github/workflows/test-azure-aca.yaml) is **manual only**. It has not run on GitHub or Azure yet. It does not create a cluster, publish recipes, grant platform access or delete an Azure resource group. Do not point it at a shared environment or one with retained workloads.

### Operator setup

1. Protect `main` and the `azure-aca` GitHub environment. Require review and restrict environment deployments to `main`. Restrict the `azure-aca` runner group to this workflow on that ref. Use an ephemeral Linux runner with Node.js 24, Bash, `jq`, `curl`, `flock`, ORAS 1.2.0, Azure CLI with `containerapp`, `kubectl`, Radius 0.63.0, Bicep 0.46.1 and cached Radius 0.63 types. Configure a workspace **without a default environment**, using a non-admin Kubernetes context. Allow access to Radius and read access to the `radius-system` namespace and `dynamic-rp` deployment. The temporary directory must allow execution.
2. Use a dedicated Azure resource group and Consumption environment in the same region. Tag **both** `purpose=azure-aca-ci`. Reserve the platform for one writer. Start with no apps, routes, Dapr components, storage bindings, storage accounts or active vaults. Provision the [Redis data user](#radius-dapr), [pull identity](#private-workload-images), and a separate Radius workload identity. Register the four base types, `Radius.Dapr/stateStores` and the core types at `2025-08-01-preview`. Give ORAS read access to the approved recipes and prepare [Radius registry authentication](#publish-and-register) separately. Do not put registry credentials in workflow variables.
3. Federate a separate GitHub Actions identity to the protected environment. Set its environment variables `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID`. Give it provider, usage, inventory, role and role-definition reads, ACR metadata access, ACA system event access and permission to start and inspect the dedicated Job. Only Radius needs the workload write permissions, including scoped vault role assignment management. The [preflight](validation/platform.js) checks explicit permissions and available quota. It cannot guarantee future capacity or override Azure Policy.
4. Provide an existing manual ACA Job in that environment with one container named `check`, parallelism and completion count of one, no retries, and a timeout of at most 150 seconds. Pin an image with Node.js 24, Playwright, matching Chromium and the unchanged [probe](validation/verify.js) at `/opt/check/validation/verify.js`. Use only the registry pull identity, with lifecycle `None`. Do not configure environment variables, secrets, mounts or init containers on this Job. The [caller](validation/private-probe.js) checks the image, execution arguments and result for each invocation.

Set `ACA_CONFIG` to one JSON object in the protected environment. These are nonsecret operator settings, not dispatch inputs:

| Fields | Values |
| --- | --- |
| `group`, `environment`, `region`, `coreQuota` | Azure resource group, ACA environment, canonical region and the `name.value` of its Consumption core usage record. Allow at least four free cores and two additional storage accounts. |
| `workspace`, `context`, `namespaceUid` | Prepared Radius workspace, Kubernetes context and UID of its `radius-system` namespace. |
| `bicepSettingsId` | Full ID of the operator's existing `Radius.Core/bicepSettings` resource authorizing read-only recipe pulls. The workflow references it without copying credentials or changing it. |
| `provisionerIdentity`, `provisionerClientId`, `provisionerObjectId` | Radius managed identity name, client ID and principal ID. Use direct role assignments with verifiable permissions. |
| `redis`, `stateIdentity`, `stateClientId` | Azure Managed Redis name and its authorized user-assigned identity name and client ID. Reserve the sample's Redis key space for synthetic orders. |
| `acr`, `pullIdentity`, `pullClientId` | ACR name, registry-scoped pull identity name and client ID. The registry, Redis, Job and three identities must be in `group`. |
| `repository`, `tag`, `digests` | Trusted OCI host and repository prefix without `br:`, release tag, and an object mapping `containers`, `routes`, `secrets`, `persistentvolumes` and `statestores` to approved `sha256:` manifest digests. The runner verifies the tag with ORAS and pins each digest in a temporary copy of the pack. Do not use `edge` or `latest`. |
| `imageA`, `imageB`, `job`, `probeImage` | Two distinct digest-pinned Linux Node.js 24 images from the same ACR repository, the Job name and its full digest-pinned ACR image. |
| `platformIds`, `allowFixtureRoutes` | Optional array of additional approved platform resource IDs in the group and a boolean permitting the separate fixture route opt-in. Both default to no additional access. |
| `delegation` | Required only for `native_tcp`. Supply the full CLI build `commit` and approved `sha256:` values for `applicationsRpDigest`, `dynamicRpDigest`, `ucpDigest`, `engineDigest` and `extensionDigest`. The runner also needs read access to the `applications-rp`, `ucp` and `bicep-de` deployments. |

### Run and review

After the workflow is on the default branch, choose **Actions → Test Azure ACA → Run workflow** on protected `main` and enter `azure-aca` for `platform`. Keep `fixture_routes` off unless the operator explicitly approves temporary public status endpoints. Both the input and `allowFixtureRoutes` must be true. Skipped routes are recorded as skipped. Neither sample gets a public route.

Choose `native_tcp` only on the matching experimental installation, instead of the released-runtime scenarios. The runner checks the build pins, destination annotation and `appProtocol` schema, then deploys two TCP routes to one owner through `rad deploy`. It checks the consumer, repeats the deployment, changes the owner image, moves one route, removes both routes in order and recreates them. The private job checks reply bytes on active ports and rejects unexpected traffic on removed ports. With separate HTTP approval, the runner also checks two HTTP children, `/peer` path boundaries and a route-only edit. Verify one initial owner invocation and one corresponding Azure write in the provider and deployment records. An unchanged revision alone does not prove the write count.

The [runner](validation/live.js) uses separate random Radius groups for Voting, Dapr and the fixtures, one at a time. Each group must be absent before creation. It deploys `demo` and its pack together with an explicit reference to that pack. This avoids creating or updating the shared default pack. The runner verifies the private vote transition and reads the same order in a fresh browser after the first backend revision drains. As in the manual sample, the synthetic order remains in Redis. The runner never flushes Redis.

The fixture exercises repeat and image updates, optional independent routes, listener changes, concurrent and serial writes, activation from zero, utilization scaling, recovery, file persistence and automatic key refresh. It never forces a refresh.

The workflow saves only `aca-evidence.jsonl` for seven days. It records the commit, groups, probe executions, matching event categories, revision health and available error codes and correlation IDs. It captures evidence before cleanup on success or failure. [Cleanup](validation/ownership.js) verifies the target, managed IDs and inventory, removes routes before apps and apps before their dependencies, and requires an empty Radius group before removing it. It checks the original Azure inventory afterward. Vault soft deletion still applies.

An uncertain mutation, unexpected owner, incomplete inventory, job cancellation or runner loss can leave billable resources. Do not rerun to clean them up. Reconcile the recorded group and operation IDs with the platform operator using [fixture cleanup](#fixture-cleanup) and [sample cleanup](#clean-up). A failed check stays failed even if cleanup succeeds.

## Live validation

The following commands are the operator walkthrough, separate from [manual CI](#manual-ci-on-a-dedicated-platform) and [Picture Analysis](#picture-analysis). Run them only in a disposable environment you control. They incur charges and change or delete test resources. The fixtures under `validation/` exercise individual recipe behaviors. A passing offline test or a successful deployment does not prove that a live check passed.

Use separate, fresh Radius groups for Voting, Dapr, and the fixtures. Run `rad` and `az` commands from `experimental/azure-aca` in the setup shell. Run [verify.js](validation/verify.js) with Node.js 24 from a caller that can reach the private HTTPS hosts, such as a manual ACA Job in the same environment. Copy the script into the caller, not the provisioning credentials. For the Dapr checks, install `playwright` and its matching Chromium in the caller image. Use a new browser process for each check. Stop on a nonzero exit or timeout. Never repeat a write whose outcome is uncertain.

If the operator requests retention for review, skip deletion, recreation, and cleanup steps. Record the remaining IDs, owner, and ongoing charges. Do not count skipped checks as passes.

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

Before the first `observe`, configure private access. By default the observer runs `verify.js fixture` locally over private HTTPS. If only an internal caller has access, export `ACA_PROBE` as the absolute path to a trusted executable that accepts `APP_NAME TARGET MARKER GENERATION REVISION`. It must verify the private host and revision, run the same check inside ACA, and confirm that exact execution and its result. Print only `Fixture verified` to stdout and exit zero on success. Otherwise exit nonzero. Allow up to three minutes per call and reconcile any uncertain execution before continuing. Never switch to public ingress for a probe.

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
  local id
  id=$(owned_id Radius.Compute/containers "$1") || return 1
  case "$1" in
    primary) test "$id" = "$primary_id" || return 1 ;;
    peer) test "$id" = "$peer_id" || return 1 ;;
    *) return 1 ;;
  esac
  APP_ID="$id" bash validation/observe.sh "$@"
}
check_deploy setup
workload primary "$IMAGE_A" a fixed
workload peer "$IMAGE_A" a fixed
primary_id=$(owned_id Radius.Compute/containers primary)
peer_id=$(owned_id Radius.Compute/containers peer)
primary_rev=$(observe primary a ready "$IMAGE_A" fixed)
peer_rev=$(observe peer a ready "$IMAGE_A" fixed)
test "$primary_id" != "$peer_id"
```

`observe TARGET MARKER EXPECTATION IMAGE MODE [GENERATION]` checks the recorded ID and managed environment, then compares both the app and latest revision with the supplied inputs. For a serving app, require successful provisioning, an active, healthy latest revision that is also the ready revision, the expected replica count, and the exact private response. The observer rechecks the revision after the request. Set `PREVIOUS_REVISION` to exclude a stale revision on change or `EXPECTED_REVISION` to require a specific one. Headless and zero-replica checks send no traffic. The wait is ten minutes, or twelve for `unready` because ACA can take ten minutes to mark activation failed. These are validation rules, not new Radius deployment guarantees.

1. **Repeat and update.** Repeat `workload primary "$IMAGE_A" a fixed`. Its ID and ready revision must match the originals. If routes are approved, run `check_deploy route -p routeName=check-one` and `check_deploy route -p routeName=check-two`. Record each `owned_id Radius.Compute/routes "$route"` and its `.properties.listener.hostname`. Both must serve primary at `/`. Now run `workload primary "$IMAGE_B" a fixed`. Only the image changes. Require the same app ID, a different ready revision from `PREVIOUS_REVISION="$primary_rev" observe primary a ready "$IMAGE_B" fixed`, both existing routes still working if enabled, and the original peer ID, revision, and response.
2. **Independent routes.** Change only the first with `check_deploy route -p routeName=check-one -p path=/changed`. Check `/changed` on the first and `/` on the second. The route IDs must differ from each other, stay stable, and own only their respective `httpRouteConfigs`. Neither app should get a new revision.
3. **Reject and correct.** Try `check_deploy route -p routeName=check-one -p path=relative` in a separate shell or an `if` condition. Require the literal-path validation error, not a timeout or unrelated error. Inspect the route and confirm the peer still responds. Correct the path to `/` and verify the original route ID and response. Without routes, use the invalid workload combination `workload peer "$IMAGE_A" a storage` and require the primary-only error before restoring `fixed`.
4. **Remove and recreate a route.** Delete only `check-one` with `rad resource delete Radius.Compute/routes check-one -g "$group" --yes`. Wait for its recorded Azure ID with `az resource wait --deleted --ids "$route_id" --api-version 2025-07-01 --timeout 600`. Verify both private apps and `check-two` still work. Recreate `check-one` with the same name. Require its original ID, one listener, and no duplicate resources. Remove both routes and wait for each before changing a listener.
5. **Remove and restore the listener.** Run `workload primary "$IMAGE_B" off headless` and `observe primary off headless "$IMAGE_B" headless`. Require no ACA ingress and an empty Radius `hosts` map, not an old FQDN. Restore with `workload primary "$IMAGE_B" b fixed`. Confirm private access on the original app ID and no route.
6. **Recreate the app resource.** After checking ownership, delete just the peer with `rad resource delete Radius.Compute/containers peer -g "$group" --yes`. Wait for `$peer_id` with API version `2025-01-01` as in [Clean up](#clean-up). Confirm primary still responds. Repeat `workload peer "$IMAGE_A" a fixed`. Require the original peer ID and exactly one ready peer.

For concurrent independent updates, use the following commands. Wait for **both** operations. Require the expected revision and private response on each original app ID, with neither update lost. To check isolation across applications, deploy the same fixture in a second approved test group with a different marker. The new app IDs must be distinct. Recheck the first group's IDs, revisions, and responses before and after cleaning up the second group. Do not use an unrelated existing application for this test.

```bash
workload primary "$IMAGE_B" parallel1 fixed & first=$!
workload peer "$IMAGE_A" parallel2 fixed & second=$!
failed=0
wait "$first" || failed=1
wait "$second" || failed=1
test "$failed" = 0
observe primary parallel1 ready "$IMAGE_B" fixed
observe peer parallel2 ready "$IMAGE_A" fixed
test "$(owned_id Radius.Compute/containers primary)" = "$primary_id"
test "$(owned_id Radius.Compute/containers peer)" = "$peer_id"
```

### 1C.4.4: Check scaling, recovery, and storage

Use the same disposable fixture group, helpers, and two app IDs. Run one case at a time. Keep public traffic off during scaling. Confirm the peer still returns `peer parallel2 none` after each case. If testing [competing updates](#1c45-competing-updates-to-one-resource), do that now, before changing the primary's mode. Follow the agreed retention policy or [fixture cleanup](#fixture-cleanup), even if a check fails.

**HTTP activation.** Run `workload primary "$IMAGE_B" wake http`. Stop sending requests, then run `wake_rev=$(observe primary wake 0 "$IMAGE_B" http)`. Only after observing zero replicas, run `node validation/verify.js fixture "https://$host" primary wake none` against the private primary hostname. Require the matching response within 90 seconds and `EXPECTED_REVISION="$wake_rev" observe primary wake 1 "$IMAGE_B" http`. A successful request without first observing zero does not prove wake-up.

**CPU and memory.** Each mode sets only its own utilization rule, a floor of one and a ceiling of two. The [fixture](validation/fixture.js) starts a 150-second CPU or memory pulse on each new replica. HTTP requests cannot trigger the pulse. Observe both scale-out and return to one before changing the metric.

```bash
for metric in cpu memory; do
  workload primary "$IMAGE_B" "$metric" "$metric"
  scaled=$(observe primary "$metric" 2 "$IMAGE_B" "$metric")
  EXPECTED_REVISION="$scaled" observe primary "$metric" 1 "$IMAGE_B" "$metric"
done
```

**Readiness and liveness.** Run `workload primary "$IMAGE_B" badready unready`. The readiness path returns 503, but liveness stays healthy. Run `bad_rev=$(observe primary badready unready "$IMAGE_B" unready)`. Require an unhealthy or failed latest revision that is not ready and a readiness 503 event for that revision. A deployment result alone is not proof. Correct it with `workload primary "$IMAGE_B" recovered fixed` and `PREVIOUS_REVISION="$bad_rev" observe primary recovered ready "$IMAGE_B" fixed`.

Test liveness separately. The readiness path stays healthy while `/live` returns 503 until a fixed UTC cutoff. Set the cutoff no more than five minutes ahead. The fault expires even across restarts. Require an increased restart count for the new revision and a matching liveness event. After the cutoff, require the **same** revision to be healthy and serving requests without further restarts. If provisioning outlasts the fault, report the check as inconclusive.

```bash
cutoff=$(($(date +%s) + 180))
workload primary "$IMAGE_B" restart unhealthy -p failUntil=@/dev/stdin <<<"$cutoff"
restarted=$(observe primary restart restarted "$IMAGE_B" unhealthy)
while (( $(date +%s) < cutoff + 45 )); do sleep 5; done
EXPECTED_REVISION="$restarted" observe primary restart ready "$IMAGE_B" unhealthy
```

**Private image recovery.** Confirm the selected private repository allows pulls by the existing identity. Use a tag that the operator has verified is missing in **that same repository**: `workload primary "$MISSING_IMAGE" missing fixed`. Run `missing_rev=$(observe primary missing missing "$MISSING_IMAGE" fixed)`. Require `ImagePullFail` and `MANIFEST_UNKNOWN` for that image on the latest non-ready revision. Authentication, network, quota, or unrelated deployment errors do not count. The observer reports only the revision, status, and event category, not raw logs. Do not change credentials or grants. Confirm the approved pull identity, correct the image with `workload primary "$IMAGE_B" restored fixed`, then run `PREVIOUS_REVISION="$missing_rev" observe primary restored ready "$IMAGE_B" fixed`.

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
observe primary initial ready "$IMAGE_B" seed first
workload primary "$IMAGE_B" persisted storage
storage_rev=$(observe primary persisted ready "$IMAGE_B" storage first)
```

Verify `primary initial first` before the `storage` update and `primary persisted first` afterward. The first init step checks `/left`, the second checks `/right` and the first step's marker. Each share has the same filename but different content. Only `seed` creates the originals. The new revision must read them both and finish both init steps in order. The workload reports only `first` or `rotated` when **both** injected values have the expected key labels and agree on the generation. Missing or mixed values fail readiness. No secret value or hash is returned.

Run this pipeline once in the setup shell with `set -euo pipefail`. It waits for the observer to confirm the first generation, both references, and the baseline replica before writing the rotated keys. If it never receives the confirmation, it does not write. The keys are the only inputs that change, but `setup.bicep` can reapply the same storage resources. Do not restart or redeploy the workload.

```bash
APP_ID="$primary_id" node validation/rotation.js "$storage_rev" "$IMAGE_B" | (
  IFS= read -r -t 650 armed || exit 1
  [[ $armed == *" Armed: first generation verified."* ]] || exit 1
  printf '%s\n' "$armed"
  rotate_keys rotated
  date -u
  cat
)
```

The observer checks every 30 seconds for up to 45 minutes from arming. It requires the same revision, both versionless key URLs, key mappings, and identities. After replica replacement or a container restart it requires the actual `primary persisted rotated` response. The reported interval starts before the key update, not at the vault write. A timeout is not a pass. After reconciling the write, an explicitly approved `workload primary "$IMAGE_B" refreshed storage` and `PREVIOUS_REVISION="$storage_rev" observe primary refreshed ready "$IMAGE_B" storage rotated` prove **forced refresh only**.

### 1C.4.5: Competing updates to one resource

Use a dedicated private fixture pair from 1C.4.3 **before adding storage**. Both apps must be healthy in `fixed` mode with no routes or other writers. Set `WORKSPACE` to the verified current workspace and use the two recorded app IDs. Only `primary` receives writes. The harness checks the peer's ownership, revision, inputs, private host and response before and after. Do not repurpose a storage workload.

**Radius 0.63.0 contract.** The [dynamic resource route](https://github.com/radius-project/radius/blob/91005505acd359dc30de897ab18b80150e9954f7/pkg/dynamicrp/frontend/routes.go#L103-L106) uses the [asynchronous PUT handler](https://github.com/radius-project/radius/blob/91005505acd359dc30de897ab18b80150e9954f7/pkg/armrpc/frontend/defaultoperation/defaultasyncput.go#L49-L69). It [rejects a nonterminal resource and saves `Accepted` before queueing](https://github.com/radius-project/radius/blob/91005505acd359dc30de897ab18b80150e9954f7/pkg/armrpc/frontend/controller/operation.go#L111-L190). A request that sees an operation in progress gets [HTTP 409 Conflict](https://github.com/radius-project/radius/blob/91005505acd359dc30de897ab18b80150e9954f7/pkg/armrpc/rest/results.go#L607-L645). If both requests read the old state, the [Kubernetes store rejects a stale ETag](https://github.com/radius-project/radius/blob/91005505acd359dc30de897ab18b80150e9954f7/pkg/components/database/apiserverstore/apiserverclient.go#L421-L433). Do not label every failed deployment a 409.

The [worker updates the resource state before the operation status](https://github.com/radius-project/radius/blob/91005505acd359dc30de897ab18b80150e9954f7/pkg/armrpc/asyncoperation/worker/worker.go#L395-L414). The [CLI progress window](https://github.com/radius-project/radius/blob/91005505acd359dc30de897ab18b80150e9954f7/pkg/cli/deploy/deploy.go#L40-L66) covers more than the resource write. Two clients can overlap and both succeed if the second PUT reaches the resource after the first operation reaches a terminal state. That is not permission for two simultaneous updates or a guarantee that their properties merge.

**Race.** Run once to start two clients together:

```bash
export WORKSPACE IMAGE_A IMAGE_B
export GROUP="$group" APP_ID="$primary_id" PEER_ID="$peer_id"
node validation/compete.js --live
```

Two `rad deploy` clients submit different image and marker pairs to the same `aca-check` primary. Each has a five-minute limit. Record both client deployment windows (Unix milliseconds), exit codes, markers, available trace IDs, and observed revisions. The windows must overlap after deployment progress begins. This demonstrates competing clients, not simultaneous server writes. The observer allows five minutes for convergence and checks the private response and settled Radius and ACA state. It warns and retries only the final Radius read once on a recognized transient error. It never repeats a write.

- **Explicit conflict:** One write succeeds, the other reports a conflict, only the accepted pair produces a revision, and that pair is served.
- **Overlapping clients with two successes:** Each accepted image and marker must match one distinct revision. Only the final revision may be active. The private response and settled Radius and ACA state must agree. CLI exit order does not identify the winner.
- **Inconclusive or failed:** Nonoverlapping windows, timeouts, unrelated errors, a missing accepted revision, mixed inputs, or stale state do not pass. Preserve the evidence and reconcile both operations before any further write. Never blindly retry.

**Serial control.** As a separate opt-in check, run `node validation/compete.js --live --serial` with the same exports. The harness waits for the first successful deployment, new healthy revision, matching Radius inputs and private response before submitting the second replacement. It then requires the exact first revision in history and the second revision active and serving. It stops if the first result is uncertain. This checks the supported boundary, not an overlapping race. The harness never retries a rejected write or switches modes automatically.

**Recovery.** Once both operations have settled and ownership is confirmed, make one bounded recovery update if needed. Verify the original app ID and the new private response, then recheck the unchanged peer. Stop if any step fails. Recovery does not turn a failed race into a pass.

```bash
test "$(owned_id Radius.Compute/containers primary)" = "$primary_id"
marker="recovery-$(openssl rand -hex 4)"
timeout 300s rad deploy validation/workload.bicep -w "$WORKSPACE" -g "$group" -e demo \
  -p target=primary -p image="$IMAGE_B" -p marker="$marker" -p mode=fixed
observe primary "$marker" ready "$IMAGE_B" fixed
observe peer parallel2 ready "$IMAGE_A" fixed
```

### Fixture cleanup

Only with permission to delete, inspect `rad resource list -g "$group" -e demo -o json | jq 'map({name,type,app:.properties.application,ids:[.properties.status.outputResources[]?.id]|unique})'`. Match every resource to `aca-check`, this run, and the recorded IDs. On unexpected ownership or uncertain writes, stop and reconcile before deleting anything. Do not force deletion.

For each of `check-left` and `check-right`, record the suffix from its managed `files-<suffix>` binding. Run `node validation/files.js before "$suffix"` and compare all three IDs with that volume's managed outputs. Check that no unrelated app uses the binding. After removing the consuming apps, the expected deletion order is binding, share, then storage account. Record the operation timestamps and results for each ID from the Azure activity log. The order of IDs in the recipe is not proof of deletion order.

1. Delete only the test routes that exist and wait for each recorded route ID. Then delete `primary` and `peer` individually, waiting for their recorded app IDs as in [Clean up](#clean-up).
2. Only when both apps are gone, run `rad app delete aca-check -g "$group" --yes`. This destroys the test data. For each recorded volume, run `node validation/files.js after "$suffix"`. Check that the active vault, keys, reader identity, and scoped grant are gone. Do not purge the vault.
3. Follow the final group step in [Clean up](#clean-up). Confirm that the preexisting managed environment, registry, pull identity, and any unrelated resources are unchanged.

If the recorded share lookup returns `AccountNotFound` or another recognized child 404, treat the share as absent only after the scoped account and environment binding inventories independently confirm both are gone. The helper fails on a remaining resource, incomplete inventory, or unexpected error. This reconciles final state only. Preserve any Radius deletion failure, verify its resource record is gone, and investigate incorrect ordering before proceeding. Never suppress a failed delete or use force.

## Clean up

Use only the dedicated group you recorded. To see resource names, types, and output IDs without printing full resource bodies, pipe `rad resource list -g "$group" -e demo -o json` to `jq 'map({name, type, outputs: [.properties.status.outputResources[]?.id]})'`. Match each ID to a resource this run created.

Stop if an owner is unexpected, an operation fails, or you are unsure what the deployment created. Do not force deletion. Save error codes and correlation IDs, but never save secret values or provider responses.

1. If a route exists, run `rad resource delete Radius.Compute/routes "$app-route" -g "$group" --yes`. Use its recorded `httpRouteConfigs` ID to wait for deletion: `az resource wait --deleted --ids "$route_id" --api-version 2025-07-01 --timeout 600`.
2. For Voting, delete `voting-frontend`. For Dapr, delete `dapr-frontend` first, then `dapr-backend`. For each container, run `rad resource delete Radius.Compute/containers "$name" -g "$group" --yes`. Before you continue, use that app's recorded ID to wait for deletion: `az resource wait --deleted --ids "$app_id" --api-version 2025-01-01 --timeout 600`.
3. Run `rad app delete "$app" -g "$group" --yes`. For Voting, check that the vault, secret, role assignment, and identity are gone. A soft-deleted vault can still reserve its name. For Dapr, check that the generated component is gone. Leave the existing ACA environment, Redis instance and data, preauthorized identity, and permissions to the platform operator.
4. Confirm that no unrelated resources remain. Run `rad env delete demo -g "$group" --yes`, then `rad recipe-pack delete azure-aca -g "$group" --yes`, then `rad group delete "$group" --yes`. **Never delete a shared group.** The last command also deletes the resources in the group. Use `rad group list` to confirm the group is gone. Published images stay in the registry.

## Live results: December 15, 2026

These checks ran on Azure Container Apps in West US 2 with Radius 0.63.0 and Bicep 0.46.1. Both samples stayed private. Only the disposable status fixtures used temporary public routes.

- **1C.4.1: Voting.** The live run used the earlier Node.js 24 results image `node24-63e9150-20261215` (`sha256:5aa00da633fe0b1c4b6dfff621181f86d8f274a49ec72d64b2374d982af6d809`), not the [current pin](#docker-voting). The documented registration command worked without overrides. The same voter changed the Socket.IO scores from `0:0` to `1:0` to `0:1`.
- **1C.4.2: Radius Dapr.** A fresh browser retrieved the exact item and price after the backend revision changed and the old revision scaled to zero. The frontend revision, backend app ID, and backend-only state component stayed the same.
- **1C.4.3: Lifecycle.** The first deployment failed with `NotFound` because Radius looked up the optional secret and volumes even when the workload did not use them. The fixtures now condition the existing resources themselves, including the optional route peer. The rerun passed repeat deployment, image-only and route-only updates, invalid path recovery, listener removal and restoration, and same-ID route and peer recreation. Concurrent updates to **different** workloads preserved both changes and left the separate test application unchanged.
- **1C.4.4: Scaling and recovery.** A private request woke the app from zero replicas. CPU and memory each scaled from one replica to two and back to one. Deployment reported success even when readiness failed or the image tag was missing. Revision health, system events, and private responses confirmed failure and recovery. Liveness recovered on the same revision after two restarts. The route sent `/peer/item` to the peer and `/peers` to primary.
- **1C.4.4: Storage and rotation.** Both Azure Files shares retained distinct markers across revisions. The init containers ran in order. ACA replaced the replica without changing the revision or secret URLs. The private check confirmed both rotated keys 29 minutes and 36 seconds after the update, without a manual restart or redeployment.

Cleanup removed the test apps, routes, components, storage, active vaults, and app-owned grants. Vaults remained under normal soft-delete retention. The existing platform resources and their permissions were retained.

**Earlier Voting image comparison.** After the Node.js 24 base update in [radius-project/samples#2768](https://github.com/radius-project/samples/pull/2768), the upstream build at `cdfdd88a` published `sha256:d3c0a52e1c41b57133da507f13b6e926038421fe3da49c03800238887a687933`. It matched the December 15 image's entrypoint, command, 14 application files and 1,085 dependency entries. Both passed an isolated HTTP check and a Socket.IO handshake. Their manifests differed. This comparison predates the lockfile update.

**Azure Files deletion order.** The Azure activity log for that cleanup shows the storage account deletion started at 01:39:24.569 UTC on December 16, about 347 ms before the share deletion. The overlapping share delete returned `AccountNotFound` before the account delete succeeded. The binding deletion also succeeded. A later read returned `ParentResourceNotFound` for the share and confirmed both the account and binding were absent. This explains the historical failure and rules out an orphan in that case. The validation helper does not change Radius deletion order.

## Phase 1C.4.5 results: December 16, 2026 (UTC)

The private fixture used the existing Radius 0.63.0 installation and in-cluster registry. The run reused the original recipe references and pull identity. No modules were republished, no registry trust settings changed, and no public routes were created.

- **F01: Explicit conflict, confirmed after a failed final read.** The client deployment windows overlapped by 25.599 seconds. One client succeeded and one reported a conflict. Azure recorded one app write. Only the accepted image and marker produced a revision, and the private response matched. The script exited nonzero on its last Radius read. Fresh read-only checks against the recorded client results confirmed the same winner in Radius and ACA. The race was not repeated. One recovery update succeeded, and the peer kept its original revision and response. The follow-up tested outcome classification offline only. Neither two successful overlapping clients nor the new serial control has been observed live.
- **F03: Readiness.** Deployment and ACA provisioning reported success. The observer detected readiness 503 events on the new revision while the previous revision remained ready. ACA reported `Unhealthy` and `ActivationFailed` almost ten minutes later. A corrected revision served the expected private response.
- **F04: Missing image.** Deployment and ACA provisioning again reported success. The observer found `ImagePullFail` with `MANIFEST_UNKNOWN` for the exact missing tag on the new revision. The previous revision remained ready. Restoring the pinned image produced a healthy revision and matching private response without a grant change.
- **F06: Storage ownership.** Both 1 GiB SMB shares, accounts, and environment bindings matched their original Radius output IDs before and after refresh. This run did not retest deletion.
- **F08: Automatic refresh.** The observer confirmed both first-generation values before the update. Both vault writes succeeded at 03:47:45 UTC. Setup also reapplied the existing storage accounts and bindings. ACA replaced the replica without a Container App write or manual restart. The private check confirmed both rotated values at 04:16:55 UTC, about 29 minutes and 11 seconds after the writes. The revision, versionless URLs, key mappings, and identities stayed the same. The observer finished 29 minutes and 22 seconds after arming. Neither interval is a guarantee.

The Radius group, private apps, storage, vault, reader identity, and grant remain available for review alongside the existing infrastructure. No cleanup ran. Retained resources continue to incur charges.

## Phase 1C prototype review

The prototype is ready for design review, not production approval. The evidence below refers to the [operator runs](#live-results-december-15-2026) and [follow-up checks](#phase-1c45-results-december-16-2026-utc), not a hosted workflow pass.

| Resource or check | Supported scope | Evidence and limits |
| --- | --- | --- |
| `Radius.Compute/containers` | `containers`, `image`, `command`, `args`, `env`, one TCP `containerPort` for HTTP, private `hosts`, `initContainer`, `volumeMounts` | Live: co-located Voting services, ordered init, image updates and headless transitions. The current Voting results digest was tested on Podman only. No independent scaling within an app. |
| Container resources and health | `resources.requests.cpu`, `memoryInMib`, `replicas`, `autoScaling.maxReplicas`, HTTP, CPU and memory metrics, `livenessProbe` and `readinessProbe` | Live: cold start, utilization scaling, HTTP probe failures, restarts and recovery. Offline: allocation boundaries, TCP probe mapping and invalid inputs. No exec probes, resource limits or arbitrary KEDA rules. |
| Container identity and connections | Private ACR pulls, `connections`, `disableDefaultEnvVars`, `secretKeyRef`, `extensions.daprSidecar.appId` and `appPort` | Live: private pulls, missing-tag recovery, scoped Redis access and service invocation. Offline: collision and invalid binding checks. Identity is shared within an app. |
| `Radius.Compute/routes` | HTTP `rules`, literal `httpPath`, `destinationContainer`, `listener.hostname` and port | Live: two independent HTTP route owners, image-only changes, multi-target path boundaries, deletion and recreation. Offline only: delegated internal TCP and mixed ingress. No custom hosts, certificates or header matching. |
| `Radius.Security/secrets` | Generic `data` keys, versionless Key Vault references and a vault-scoped reader | Live: two-key refresh by replica replacement without a new revision. No refresh deadline guarantee or in-place key removal. |
| `Radius.Compute/persistentVolumes` | `sizeInGib`, `ReadWriteMany`, SMB bindings | Live: distinct markers persisted on two shares. Historical overlapping deletion reconciled without an orphan. Deletion order is not guaranteed by the recipe. |
| `Radius.Dapr/stateStores` | Scoped `state.redis`, managed identity, encrypted single endpoint | Live: a fresh browser read the order after a backend revision change. Certificate enforcement remains open for both Redis components. |
| `Radius.Dapr/secretStores`, `configurationStores`, `pubSubBrokers` | Approved Key Vault, Redis and Service Bus bindings, application scopes and consumer checks | Separate Phase 1B operator runs on managed Dapr `1.16.4-msft.18` passed Key Vault allow and deny checks, Redis value and missing-key reads, and correlated Service Bus publish and delivery. These checks are outside the two-sample CI run and do not prove Redis certificate enforcement. |
| Picture Analysis | `Radius.Dapr/blobBindings`, explicit component names, two topics and per-app directions, private ACR images | Offline contracts only. No private image, Vision, Blob or live delivery result for this sample. The two-sample manual CI workflow does not exercise it. |
| Same-resource updates | One complete image and marker per accepted write, independent peer | Live conflict confirmed by follow-up reads, not a clean script pass. Serial control and the two-success classification have offline coverage only. |
| CI and recovery | PR checks, opt-in live runner, evidence and ownership checks | Local checks and stub CLIs only. Hosted execution, real permissions, capacity, failure cleanup and cancellation handling still need operator verification. |

**Design tradeoffs.** A single recipe owns each Container App. Independent environment-level routes avoid competing writes to the app, but require a private HTTP listener and explicit exposure approval. Co-location keeps loopback connections portable at the cost of one scaling and identity boundary. Per-resource vaults and storage accounts simplify ownership checks but consume quota and require platform permissions. Deployment completion is separate from application readiness, so the harness checks both provider state and a private response. Preconfigured infrastructure reduces setup and teardown risk but requires exclusive access, pinned modules and an operator-managed caller.

Maintainers should decide whether to accept these ownership boundaries, the supported property subset and the evidence required for promotion. The [roadmap](ROADMAP.md) tracks the open checks and later work.

## Deferred for later

- **P1: Remaining validation.** Confirm managed Redis certificate enforcement with Microsoft. Capture a clean live [competing updates check and separate serial control](#1c45-competing-updates-to-one-resource). See [the findings](ROADMAP.md#2-phase-1c45-remaining-validation-findings).
- **P2: Repeatable automation.** Verify the offline workflow on GitHub and the manual workflow on a dedicated test platform. Review cleanup evidence and recovery after interruption. Align resource relationships with the [resource-reference proposal](https://github.com/radius-project/resource-types-contrib/pull/508) once the schema is available.
- **P2: Portability.** Run the same application definitions on Kubernetes and ACA with platform-specific packs. Compare connection variables, secret handling, state behavior, and cleanup. Document differences rather than promising identical networking or storage. This needs equivalent test infrastructure and agreed pass criteria on both platforms.
- **P3: Networking.** Verify [internal TCP delegation](#internal-tcp-delegation) on Azure alongside independently owned HTTP routes. The [delegation design](https://github.com/radius-project/radius/pull/13481) and [Radius runtime and planner](https://github.com/radius-project/radius/pull/13772) are not released. Evaluate additional Layer 7 filters where ACA supports them. Custom hosts and certificates need clear ownership for DNS verification, renewal, and removal before a route can safely use them.
- **P3: Additional capabilities.** Terraform parity needs stable resource and ownership contracts. Dapr actors, other bindings and workflows need managed runtime support and recovery tests. Run [Picture Analysis](#picture-analysis) privately once approved images, service access and a known-positive fixture are available.
- **P4: Production release.** Require reproducible sample runs, verified recovery and cleanup, and owners for unresolved gaps before recommending production use. Agree on versioning and publication for the [production ACA pack](https://github.com/radius-project/radius/issues/13015). Automatic publication still excludes this prototype.
