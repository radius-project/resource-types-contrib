## Overview

The Radius.Compute/containers Resource Type is the primary resource type for running one or more containers. It is always part of a Radius Application. It is analogous to a Kubernetes Deployment. The schema in the Resource Type definition is heavily biased towards Kubernetes Pods and Deployments but is designed with the intention of supporting Recipes for AWS ECS, Azure Container Apps, Azure Container Instances, and Google Cloud Run in the fullness of time.

Developer documentation is embedded in the Resource Type definition YAML file. Developer documentation is accessible via `rad resource-type show Radius.Compute/containers`.

## Recipes

A list of available Recipes for this Resource Type, including links to the Bicep and Terraform templates:

| Platform | IaC Language | Recipe Name | Stage |
| --- | --- | --- | --- |
| TODO | TODO | TODO | Alpha |
| Azure Container Apps | Bicep | recipes/azure-aca/bicep/azure-aca-containers.bicep | Alpha |

## Recipe Input Properties

| Radius Property | Kubernetes Property |
| --- | --- |
| context.resource.properties.containers | PodSpec.containers |
| context.resource.properties.containers.image | PodSpec.containers.image |
| context.resource.properties.containers.cmd | PodSpec.containers.cmd |
| context.resource.properties.containers.args | PodSpec.containers.args |
| context.resource.properties.containers.env | PodSpec.containers.env |
| context.resource.properties.containers.env.value | PodSpec.containers.env.value |
| context.resource.properties.containers.env.valueFrom.secretKeyRef | PodSpec.containers.env.valueFrom.secretKeyRef |
| context.resource.properties.containers.env.valueFrom.secretKeyRef.secretName | N/A (Radius Secret) |
| context.resource.properties.containers.env.valueFrom.secretKeyRef.key | N/A (Radius Secret) |
| context.resource.properties.containers.workingDir | PodSpec.containers.workingDir |
| context.resource.properties.containers.resources.requests.cpu | PodSpec.containers.resources.requests.cpu |
| context.resource.properties.containers.resources.requests.memoryInMib | PodSpec.containers.resources.requests.memory |
| context.resource.properties.containers.resources.limits.cpu | PodSpec.containers.resources.limits.cpu |
| context.resource.properties.containers.resources.limits.memoryInMib | PodSpec.containers.resources.limits.memory |
| context.resource.properties.containers.ports.* | PodSpec.containers.ports.* |
| context.resource.properties.containers.volumeMounts | PodSpec.containers.volumeMounts |
| context.resource.properties.containers.volumeMounts.volumeName | PodSpec.containers.volumeMounts.name |
| context.resource.properties.containers.volumeMounts.mountPath | PodSpec.containers.volumeMounts.mountPath |
| context.resource.properties.containers.readinessProbe.* | PodSpec.containers.readinessProbe.* |
| context.resource.properties.containers.livenessProbe.* | PodSpec.containers.livenessProbe.* |
| context.resource.properties.initContainers (same as containers) | PodSpec.initContainers (same as containers) |
| context.resource.properties.volumes | PodSpec.volumes |
| context.resource.properties.volumes.persistentVolume | PersistentVolumeClaim |
| context.resource.properties.volumes.persistentVolume.resourceId | N/A (Radius PersistentVolume) |
| context.resource.properties.volumes.persistentVolume.accessMode | PersistentVolumeClaim.accessModes |
| context.resource.properties.volumes.secretName | N/A (Radius Secret) |
| context.resource.properties.volumes.emptyDir | PodSpec.volumes.emptyDir |
| context.resource.properties.restartPolicy | PodSpec.restartPolicy |
| context.resource.properties.replicas | DeploymentSpec.replicas |
| context.resource.properties.autoScaling.* | HorizontalPodAutoscalerSpec.* |
| context.resource.properties.extensions | Dapr extension for Radius |
| context.resource.properties.platformOptions | Kubernetes Deployment and Pod override properties |

### Connections and secrets

For ordinary connections, the Kubernetes Recipes preserve the existing behavior of injecting scalar metadata from `context.resource.connections.<name>` and values from `context.resource.connections.<name>.properties` as `CONNECTION_<CONNECTION-NAME>_<PROPERTY-NAME>` environment variables. When a producer Recipe returns secrets, Radius supplies reference metadata under `context.resource.connections.<name>.secrets`; the same connection injects each secret through a Kubernetes `secretKeyRef`. For example, Redis connection `redis` supplies its ordinary `host` and `port` values together with the secret-backed `CONNECTION_REDIS_URL`.

Direct connections to user-authored `Radius.Security/secrets` resources remain supported and inject one secret-backed variable per data key. Both regular and init containers receive generated variables. Explicit container environment variables take precedence, managed secret references take precedence over ordinary properties with the same generated name, and `disableDefaultEnvVars: true` disables both ordinary and secret-backed variables for that connection.

Connection names, property names, and secret names are uppercased when generating environment variable names. Secret names that collide after uppercasing are rejected. Direct Secret connections now fully uppercase the generated variable name, including the data key; this intentionally replaces the previous `envFrom` behavior, which preserved the Secret data key's casing after the uppercase connection prefix. The Kubernetes Secret name is derived from the final segment of each full Radius Secret resource ID. Secret values remain in Kubernetes references and are never copied into Recipe output or plaintext container configuration.

The Azure ACI Recipe is unchanged and does not consume the Kubernetes secret reference metadata described above.

The Kubernetes Bicep Recipe doesn't turn a connected resource's `awsIamPolicy` property into an environment variable. The AWS EKS Recipe uses it for the pods' IAM role; see [AWS credentials for containers](../../recipe-packs/aws-eks/README.md#aws-credentials-for-containers). To grant those permissions from a Resource Type, see [AWS IAM permissions for connected containers](../../docs/contributing/contributing-resource-types-recipes.md#aws-iam-permissions-for-connected-containers).

Note: The Azure ACI recipe does not support `context.resource.properties.extensions.daprSidecar` and ignores Dapr sidecar configuration provided through `extensions`.
Note: The Azure ACI recipe does not support `context.resource.properties.replicas` or `context.resource.properties.autoScaling.*`; scaling is controlled by recipe-specific parameters (`desiredCount` and `maintainDesiredCount`).
Note: The Azure ACI recipe does not support `context.resource.properties.containers.args` or `context.resource.properties.containers.workingDir`; `args` are only used by merging into the ACI `command` array, and `workingDir` is ignored.
Note: The Azure ACI recipe accepts an optional `allowPlatformOptions` parameter (default `true`). When set to `false`, the recipe ignores all `context.resource.properties.platformOptions` values.
Note: The Azure ACI recipe always deploys to `resourceGroup().location`; `context.resource.properties.platformOptions.location` is not supported and is ignored.
Note: The Azure ACI recipe names its Azure resources (virtual network, load balancer, public IPs, NAT gateway, network security group, container group profile, and NGroups) with a hash of the resource group and the Radius resource ID, so containers resources that share a resource group get separate infrastructure. Overriding a name through a recipe parameter applies it to every containers resource that uses the recipe.

## Recipe Output Properties

| Radius Property | Kubernetes Property | Notes |
| --- | --- | --- |
| context.resource.properties.hosts | Service in-cluster DNS names | Read-only. Map of container name to that container's Kubernetes Service DNS name (`<container-resource-name>-<container-name>.<namespace>`). The name is cluster-domain-independent, so it resolves regardless of the cluster's configured DNS domain. Populated for every container that exposes a port, so a multi-container resource publishes all of its Service hosts. Peers reference `<peer>.properties.hosts.<containerName>`. |

For the Azure ACI recipe, `hosts` maps the first regular container that exposes a port to the public IP address of the recipe's load balancer. The load balancer forwards only that container's first port, so other containers are not included.

## Azure Container Apps Recipe

The Azure Container Apps (ACA) Recipe creates one Container App for each `Radius.Compute/containers` resource in the Container Apps environment that the [ACA Recipe Pack](../../recipe-packs/azure-aca/README.md) names with `acaEnvironmentId`. All of the resource's containers run in that app.

Supported:

- One or more containers with `image`, `command`, `args`, literal `env` values, `resources.requests`, and HTTP or TCP `readinessProbe` and `livenessProbe`.
- At most one TCP port across the resource's containers. It becomes **internal** ingress, reachable only inside the environment. Internal ingress redirects HTTP to HTTPS, so peers should call `https://<host>`. With no port, the app is headless and has no ingress. Use a `Radius.Compute/routes` resource to expose an app outside the environment.
- `replicas` defaults to 1. Without `autoScaling` it fixes the replica count (1–1000). With `autoScaling` it sets the minimum, and `autoScaling.maxReplicas` sets the maximum (default 10, limit 1000). Declare at least one metric, without repeating a kind. CPU and memory each take either `target.averageUtilization` (1–100 percent) or a positive `target.averageValue` (CPU cores or memory bytes). HTTP concurrency uses `kind: 'custom'`, `customMetric: 'httpConcurrency'`, and a positive `target.averageValue` with an HTTP listener. `replicas: 0` requires HTTP concurrency as the only metric.
- CPU and memory requests as matching pairs of 0.25 CPU and 512 MiB (for example `cpu: '0.5'` with `memoryInMib: 1024`), up to 2 CPU and 4096 MiB per replica across concurrent workload containers and per individual init container. Without requests, each container gets 0.25 CPU and 512 MiB.
- `initContainer: true` runs before the workload, one at a time in container key order. Declare at least one regular container. Init containers can use commands, environment variables (including secret references), resource requests and volume mounts, but not ports or probes.
- Private images from the ACR login server configured in the pack. ACA uses the pack's pull identity only for an exact registry host match, including init images. The identity is not available in the running containers.
- `extensions.daprSidecar` enables ACA-managed Dapr. `appId` defaults to the Container App name and must be 1–32 lowercase letters, digits or single hyphens, beginning with a letter and ending with a letter or digit. `appPort` is an HTTP callback port; it defaults to the ingress port, or is omitted for a headless client. Neither the ingress nor callback port may use 3500 or 50001. A connected Dapr component generates `CONNECTION_<ALIAS>_COMPONENTNAME` and requires a platform-approved app ID and container in the [pack binding](../../recipe-packs/azure-aca/README.md#dapr-bindings).
- Connections to other `Radius.Compute/containers` resources. Each generates `CONNECTION_<CONNECTION-NAME>_HOSTS`, the peer's `hosts` map as JSON (`{}` for a headless peer).
- Connections to any other Resource Type. As in the Kubernetes Recipe, each non-null top-level value and property of the connected resource becomes `CONNECTION_<CONNECTION-NAME>_<PROPERTY>`, except `recipe`, `secrets`, `status`, `provisioningState`, `secretName`, `awsIamPolicy` and any name that is also one of the resource's producer secret references. Objects and arrays are set as JSON. A property wins over a top-level value with the same name.
- For every connection, explicit `env` values take precedence and `disableDefaultEnvVars: true` turns the generated variables off. Generated names that collide after uppercasing fail the deployment.

- Connected [Radius secrets](../../Security/secrets/README.md#azure-container-apps-recipe) become ACA Key Vault references. Use `env.<NAME>.valueFrom.secretKeyRef` with the Radius secret name and key, or use the generated `CONNECTION_<ALIAS>_<KEY>` variables. A volume with `secretName` projects the keys of that directly connected secret as files. The vault reader identity is not available to the running workload.
- A connected producer's secret references (or its `secretName`) generate `CONNECTION_<ALIAS>_<KEY>` variables when the backing Radius secret is also connected and has ACA Key Vault outputs. Disable defaults on the backing secret connection to avoid duplicate variables. A Kubernetes-only secret or missing Key Vault metadata fails rather than falling back to plain env. Independently redacted properties stay omitted.
- Connect an [ACA persistent volume](../persistentVolumes/README.md#azure-container-apps-recipe), declare a `volumes` entry with its `resourceId` and `accessMode: 'ReadWriteMany'`, and mount it with `volumeMounts`. The binding must be in the same ACA environment. Every declared volume must have at least one container mount. Mount paths must be distinct, non-overlapping, absolute and not `/`.

Rejected with an error that names the property: `workingDir`, `resources.limits`, `emptyDir` volumes, `env.valueFrom` other than `secretKeyRef`, unsupported scaling metrics, extensions other than `daprSidecar`, Dapr settings other than `appId` and `appPort` (including `config`), `platformOptions`, `restartPolicy` other than `Always`, exec probes, and more than one port.

The resource cannot override `acaEnvironmentId`, `acaLocation`, `acrLoginServer`, `acrPullIdentityId`, `daprStateStore`, `daprConfigurationStore`, `daprVault` or `daprPubSub` through `recipe.parameters`; the Recipe fails and names the parameter.

Output: `hosts` maps the name of the container that exposes the port to the app's internal host, `ca-<hash>.internal.<environment default domain>`. A headless app publishes `{}`.

The Container App is named `ca-<hash>` from the Radius resource and tagged with `radapp.io-resource`, `radapp.io-application` and `radapp.io-environment` set to the Radius names.
