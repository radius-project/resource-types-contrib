# Kubernetes Recipe Pack

This folder contains the **Kubernetes Recipe Pack** — a collection of Recipes that provision Radius Resource Types on Kubernetes. Deploying the pack creates only a reusable `Radius.Core/recipePacks` resource. Create the target Radius Environment separately, then associate the pack with it.

| File | Description |
| --- | --- |
| `default.bicep` | Recipe Pack wiring the Bicep recipes for all Kubernetes-provisioned types. |

The pack declares one `Radius.Core/recipePacks` resource for the non-AI default types that can run on Kubernetes. It does not create or modify a `Radius.Core/environments` resource. AI services and non-default types are outside this pack.

**PostgreSQL TLS:** Both transport policies enable TLS. An absent or empty `<resource-name>-tls` Secret selects a generated self-signed development certificate. For verified identity, supply an operator certificate and configure clients to trust its CA. Invalid supplied material fails initialization, and the Recipe never deletes the operator Secret. See [Kubernetes TLS](../../Data/postgreSqlDatabases/README.md#kubernetes-tls) for setup, verification, migration, and manual rotation.

**MySQL TLS:** Updated Bicep and Terraform Recipes enforce `required` by
default; `optional` permits plaintext. The deployment tests query the server
setting for both policies, not just connection success. Older pinned Recipe
sources keep their connection-only test mode. See the
[MySQL guide](../../Data/mySqlDatabases/README.md#kubernetes-recipes) for
certificate trust, credential handling, and data-loss limits.

## AKS and EKS

This pack uses Kubernetes resources on AKS and EKS; it does not switch to the
`azure-aks` or `aws-eks` cloud-service packs. Install Radius with Contour and
Dapr, and provide a working default StorageClass. On EKS, install and authorize
the EBS CSI driver before using EBS-backed claims. Use topology-aware volume
binding for multi-zone node pools.

The [managed Kubernetes tests](../../docs/recipe-pack-testing.md#managed-kubernetes-deployment-tests-aks-and-eks) create fresh AKS and EKS clusters on relevant PRs and nightly runs. They use the existing resource test applications for the checked-in pack and Terraform equivalents. Manual release tests use the published sources pinned by the requested Radius release. There is no Kubernetes version matrix. External PR code needs approval; trusted runs are automatic. Cloud configuration and quota are required. SQL Server runs only with recorded operator consent; container image workloads remain excluded. Local KinD results alone do not prove managed-cluster coverage.

## Recipes in this pack

Kube-recipes tagged `:edge` are rebuilt on every push to `main`. `:latest` and the version tags track stable releases, but `:latest` moves to a new digest each time a release publishes, so pin a version tag if you need a reproducible deployment.

| Resource Type | Kind | Source |
| --- | --- | --- |
| `Radius.Compute/containers` | Bicep | `ghcr.io/radius-project/kube-recipes/containers:latest` |
| `Radius.Compute/containerImages` | Bicep | `ghcr.io/radius-project/kube-recipes/containerimages:latest` |
| `Radius.Compute/persistentVolumes` | Bicep | `ghcr.io/radius-project/kube-recipes/persistentvolumes:latest` |
| `Radius.Compute/routes` | Bicep | `ghcr.io/radius-project/kube-recipes/routes:latest` |
| `Radius.Security/secrets` | Bicep | `ghcr.io/radius-project/kube-recipes/secrets:latest` |
| `Radius.Data/mySqlDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/mysqldatabases:latest` |
| `Radius.Data/mongoDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/mongodatabases:latest` |
| `Radius.Data/postgreSqlDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/postgresqldatabases:latest` |
| `Radius.Data/redisCaches` | Bicep | `ghcr.io/radius-project/kube-recipes/rediscaches:latest` |
| `Radius.Data/sqlServerDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/sqlserverdatabases:latest` |
| `Radius.Messaging/kafka` | Bicep | `ghcr.io/radius-project/kube-recipes/kafka:latest` |
| `Radius.Messaging/rabbitMQ` | Bicep | `ghcr.io/radius-project/kube-recipes/rabbitmq:latest` |
| `Radius.Storage/objectStorage` | Bicep | `ghcr.io/radius-project/kube-recipes/objectstorage:latest` |
| `Radius.Dapr/stateStores` | Bicep | `ghcr.io/radius-project/kube-recipes/daprstatestores:latest` |
| `Radius.Dapr/pubSubBrokers` | Bicep | `ghcr.io/radius-project/kube-recipes/daprpubsubbrokers:latest` |
| `Radius.Dapr/secretStores` | Bicep | `ghcr.io/radius-project/kube-recipes/daprsecretstores:latest` |
| `Radius.Dapr/configurationStores` | Bicep | `ghcr.io/radius-project/kube-recipes/daprconfigurationstores:latest` |

`rad init` and `rad env create` (without `--recipe-packs`) link Radius's built-in default pack, `/planes/radius/local/resourceGroups/default/providers/Radius.Core/recipePacks/default`. Current Radius source builds embed the compiled pack selected by `recipePacks[].ref` in `deploy/manifest/defaults.yaml`; they do not fetch this working copy at runtime. The CLI pins each recipe source to its namespace's resource-types-contrib commit for that Radius release (`:edge` for edge builds). Older CLI releases can contain a smaller pack. **Deploying this file to the same pack ID overwrites the built-in pack for every Environment that references it and switches all of its sources to `:latest`.** To get the built-in pack back, see [Restoring Radius's default pack](#restoring-radiuss-default-pack).

## Service prerequisites

These are development services, not managed production services. Check each Recipe's README before use. Kafka uses a single broker with plaintext transport. Object storage uses the Azurite Blob emulator over HTTP, not an S3 endpoint or the full Azure Storage service. Persistent services need a suitable storage provisioner and enough capacity. Deploying the pack registers recipes only; it does not create their workloads, credentials, or volumes.

Container image builds use the literal registry default `localhost:31500` and no credentials. This needs a Radius installation with BuildKit and the matching in-cluster registry enabled; the pack does not create either service. For another registry, set the Environment's `Radius.Compute/containerImages` recipe parameters `registry` and `registrySecretName` explicitly. Store only the existing Secret name, never its credentials. The literal pack defaults let Radius embed the pack without evaluating ARM expressions.

### Operator-owned credentials

MongoDB and objectStorage Bicep Recipes read existing Kubernetes Secrets. Create them in the namespace used by the resource's Recipe context (`context.runtime.kubernetes.namespace`) before deploying that resource:

| Resource | Recipe parameter | Default Secret name | Required key |
| --- | --- | --- | --- |
| MongoDB | `mongoCredentialsSecretName` | `<resource-name>-mongodb-credentials` | `password`: at least 16 characters |
| objectStorage | `objectStorageCredentialsSecretName` | `<resource-name>-blob-credentials` | `accountKey`: base64 encoding of 64 random bytes |

The MongoDB default name above applies to lowercase resource names up to 43 characters. For mixed-case or longer names, set `mongoCredentialsSecretName` explicitly to your operator Secret name; the Bicep and Terraform naming hashes differ.

Use your secret manager or restricted local files. For example, with existing files that contain only the required value and no trailing newline:

```bash
kubectl create secret generic <resource-name>-mongodb-credentials \
  --namespace <recipe-namespace> \
  --from-file=password=<protected-password-file>
kubectl create secret generic <resource-name>-blob-credentials \
  --namespace <recipe-namespace> \
  --from-file=accountKey=<protected-account-key-file>
```

`--from-file` adds Kubernetes' base64 encoding. The object storage file must itself contain the base64 account key, not raw random bytes. Do not copy secret files into this repository.

Keep the Secrets stable when you deploy a resource again. The operator owns backup and rotation; resource cleanup must not delete these supplied Secrets. MongoDB password changes need the database's rotation procedure, not only a Secret update. See [MongoDB](../../Data/mongoDatabases/README.md) and [objectStorage](../../Storage/objectStorage/README.md) for the Recipe contracts and rotation limits.

The pack stores no password or account key. Bicep secret inputs must use `@secure()`, but that annotation does not protect a value copied into a stored `RecipePack.parameters` property. Store only Secret names in Recipe configuration. Do not add a generated password as a pack default.

### SQL Server license consent

Registering this pack does **not** accept Microsoft's SQL Server license. The SQL Server Recipe requires `sqlServerAcceptEula: 'Y'` with no default. Read the [SQL Server Recipe requirements](../../Data/sqlServerDatabases/README.md) first. Only after accepting the terms, add this per-type override to the Environment's existing `properties.recipeParameters`:

```bicep
recipeParameters: {
  'Radius.Data/sqlServerDatabases': {
    sqlServerAcceptEula: 'Y'
  }
}
```

Merge the override with the Environment's existing configuration; do not replace its providers or pack references. Without this explicit setting, SQL Server deployment fails rather than accepting a license for you. Other types do not need this setting. Automated Kubernetes tests skip SQL Server unless the operator sets `RTC_SQLSERVER_ACCEPT_EULA=Y`; pack deployment alone is not consent. A direct SQL Server pack-entry test returns status `77` when consent is absent, not a passing test result. The batch pack runner counts this case as skipped before deployment. For local pack tests, configure the override on the dedicated test Environment yourself. The managed AKS/EKS workflow reads recorded acceptance from the repository Actions variable and merges the override into only its run-owned disposable Environment.

## Terraform alternatives

Each listed type also has a Terraform Recipe at `<Category>/<resourceType>/recipes/kubernetes/terraform`. To use it, replace that type's Bicep entry in a copy of the pack with a Terraform Git source:

```bicep
'Radius.Data/redisCaches': {
  kind: 'terraform'
  source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/redisCaches/recipes/kubernetes/terraform?ref=<full-commit-sha>'
}
```

Select a commit that contains the required module and its fixes, and replace `<full-commit-sha>` with that commit. Use the same path pattern for the other types in the table. The Radius worker needs Git and network access to GitHub and the provider registries. A namespace release archive does not contain these modules. The test module server's cluster-local ZIP URLs are not public Recipe sources.

Keep one entry per Resource Type; do not attach overlapping Bicep and Terraform packs to the same Environment. Terraform-generated credentials are retained in state: protect and back up that state. Switching an existing resource between Bicep and Terraform is not an in-place migration; use a new resource and migrate its data. SQL Server still requires explicit license consent.

## Publication prerequisites

Before deploying or releasing this pack, confirm every referenced Recipe is public and available at `:latest`:

```bash
RECIPE_PACK=kubernetes bash .github/scripts/release/verify-recipe-pack-sources.sh
```

The pack includes all 17 supported non-AI types, including the containerImages recipe with literal registry settings and the four `Radius.Dapr` types. SQL Server still requires explicit operator consent.

The four Recipe sources that need publication are `mongodatabases`, `sqlserverdatabases`, `kafka`, and `objectstorage`. A push to `main` publishes commit and `:edge` tags, not `:latest`. Stable publication must follow the [Recipe publication lifecycle](../README.md#release-readiness); a pack release or namespace release alone does not advance `:latest`. Repeat the source check before use or release. Verify that MongoDB and objectStorage artifacts use the existing-Secret contract, not a raw-credential input.

The current template uses literal recipe definitions, as required by the Radius embedded-pack loader. It does not include the configurable Bicep parameter expressions proposed in #359. Blob storage remains the default here; an S3 pack is a separate choice, not a replacement for the Blob source.

## Prerequisite: persistent storage

Applications that use `Radius.Compute/persistentVolumes`, including containers that mount them, need a working Kubernetes storage provisioner. Configure either a default StorageClass on the cluster or an explicit class through the Bicep recipe's `storageClass` parameter in a customized pack. The selected class must support the requested access mode. This pack does not install storage drivers or create StorageClasses. kind and AKS clusters include a default StorageClass.

On standard Amazon EKS with EC2 worker nodes, install the Amazon EBS CSI driver with the required AWS IAM permissions and create a suitable StorageClass, such as `gp3`. Setting a default class alone is not enough without its driver and permissions. See [Persistent storage on Amazon EKS](https://docs.radapp.io/edge/installation/#persistent-storage-on-amazon-eks) for setup steps and the different storage provisioner used by EKS Auto Mode.

PVC creation alone does not prove that storage works. Verify that a consuming Pod can mount, write, and read the volume. With `WaitForFirstConsumer`, binding waits for a consuming Pod so the provisioner can use its scheduling requirements.

## Prerequisite: Dapr

The `Radius.Dapr` Recipes deploy only Dapr components. They need the Dapr control plane on the cluster, and this pack does not install it. Install Dapr before you deploy an application that uses a `Radius.Dapr` type, for example with `dapr init -k` or the [Dapr Helm chart](https://docs.dapr.io/operations/hosting/kubernetes/kubernetes-deploy/). Consumer containers get a Dapr sidecar from `extensions.daprSidecar` on the `Radius.Compute/containers` resource.

Radius does not register the `Radius.Dapr` types by default yet, so an application that uses them fails even when this pack and Dapr are installed. Until a Radius release registers them ([radius-project/radius#14317](https://github.com/radius-project/radius/pull/14317)), register them from the root of this repository:

```bash
rad resource-type create --from-file Dapr/stateStores/stateStores.yaml
rad resource-type create --from-file Dapr/pubSubBrokers/pubSubBrokers.yaml
rad resource-type create --from-file Dapr/secretStores/secretStores.yaml
rad resource-type create --from-file Dapr/configurationStores/configurationStores.yaml
```

The `stateStores`, `pubSubBrokers`, and `configurationStores` Recipes also deploy a single-replica, non-persistent Redis instance when the resource does not set `componentType`. Use that mode for development and test only. The `secretStores` Recipe does not give Kubernetes secret read access to the sidecar. See [Secret Read Access](../../Dapr/secretStores/README.md#secret-read-access) before you read secrets through Dapr.

## Prerequisite: `bicepconfig.json`

`rad deploy` needs a `bicepconfig.json` that registers the `radius` extension. This repo does not commit one. Before deploying, create one above `recipe-packs/` (Bicep looks for `bicepconfig.json` by walking up from the `.bicep` file's directory, not your current directory), for example:

```json
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:0.63"
  }
}
```

The example selects the stable Radius 0.63 extension. Use `:edge` instead when developing against `main`. GHCR requires Bicep 0.45.6 or newer with OCI enabled as shown above; check the actual compiler version with `rad version`.

For older Radius releases, keep working release pins at their original registry. The repository's `./.github/scripts/update-bicepconfig.sh` converts legacy ACR development `latest` references to GHCR `:edge`, preserves explicit release pins, and also registers the `aws` extension.

## Deploying

Create the Environment first:

```bash
rad env create default \
  --kubernetes-namespace default
```

`rad deploy` writes the pack to your workspace's **current** resource group, and Radius's built-in default pack always lives in group `default`. Pass `--group default` so the pack lands in group `default`. With `--group default`, `--environment <name>` is also looked up in group `default`; if the Environment is in another group, pass its full ID instead:

```bash
rad deploy recipe-packs/kubernetes/default.bicep \
  --group default \
  --environment default
```

```bash
# When the Environment is in a group other than "default":
rad deploy recipe-packs/kubernetes/default.bicep \
  --group default \
  --environment /planes/radius/local/resourceGroups/<environment-group>/providers/Radius.Core/environments/<env-name>
```

If the pack keeps the same ID as the Environment's current pack, the Environment's existing reference already resolves and no further step is needed. Only run `rad env update` if the Environment is not yet associated with the pack, and scope it to the Environment's own group (which may differ from `default`):

```bash
rad env update default \
  --group <environment-group> \
  --recipe-packs default \
  --recipe-pack-group default
```

After the association is confirmed, every Resource Type the pack covers can be used in an application deployed to that Environment.

## Restoring Radius's default pack

Deploying this file cannot restore the exact pack Radius creates, because its sources are always `:latest`. Use `rad` instead:

- `rad init` always rewrites the default pack from the pack built into that `rad` version. It also creates or updates the Environment you choose during init.
- `rad env create` without `--recipe-packs`, and `rad deploy` of a template whose Environment sets no `recipePacks`, create the default pack only when it is missing; they never update an existing pack. To use one of them, delete the pack first.

  `rad recipe-pack delete` removes the pack from each Environment in the pack's `referencedBy` list. Before you delete the pack, record the Environments in that list:

  ```bash
  rad recipe-pack show default --group default -o json
  ```

  `rad env create` and `rad env update` add an Environment to `referencedBy` only when you link the pack with `--recipe-packs`. A full write of the pack, such as `rad deploy` of this file or `rad init`, clears the list. Thus, after you deploy this file, the list is usually empty.

  Delete the pack, then recreate it, for example by creating a new Environment:

  ```bash
  rad recipe-pack delete default --group default --yes
  rad env create <new-env-name>
  ```

  Environments that are not in `referencedBy` keep the pack ID and use the recreated pack. Re-link each Environment that was in `referencedBy`:

  ```bash
  rad env update <env-name> \
    --group <environment-group> \
    --recipe-packs default \
    --recipe-pack-group default
  ```

## Contributing a Recipe

To add a Recipe for another Resource Type to this pack, add an entry to the `recipes` map keyed by the Resource Type (for example `Radius.Data/mySqlDatabases`). For guidance on writing Recipes and wiring them into a Recipe Pack, see [Contributing Resource Types and Radius Recipes](../../docs/contributing/contributing-resource-types-recipes.md#recipes-and-recipe-packs).
