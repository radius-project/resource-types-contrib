# Kubernetes Recipe Pack

This folder contains the **Kubernetes Recipe Pack** — a collection of Recipes that provision Radius Resource Types on Kubernetes. Deploying the pack creates only a reusable `Radius.Core/recipePacks` resource. Create the target Radius Environment separately, then associate the pack with it.

| File | Description |
| --- | --- |
| `default.bicep` | Recipe Pack wiring the Bicep recipes for all Kubernetes-provisioned types. |

The pack declares one `Radius.Core/recipePacks` resource whose `recipes` map contains an entry for every Resource Type. It does not create or modify a `Radius.Core/environments` resource.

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

The opt-in [managed Kubernetes tests](../../docs/recipe-pack-testing.md#managed-kubernetes-deployment-tests-aks-and-eks)
create fresh AKS or EKS clusters and test this checkout's pack entries with the
existing resource test applications. They also test Terraform recipes for the
same entries. There is no Kubernetes version matrix. Cloud approval and quota
are required; local KinD results alone do not prove managed-cluster coverage.
SQL Server license tests and container image builds are not enabled by this lane.

## Recipes in this pack

Kube-recipes tagged `:edge` are rebuilt on every push to `main`. `:latest` and the version tags track stable releases, but `:latest` moves to a new digest each time a release publishes, so pin a version tag if you need a reproducible deployment.

| Resource Type | Kind | Source |
| --- | --- | --- |
| `Radius.Compute/containers` | Bicep | `ghcr.io/radius-project/kube-recipes/containers:latest` |
| `Radius.Compute/persistentVolumes` | Bicep | `ghcr.io/radius-project/kube-recipes/persistentvolumes:latest` |
| `Radius.Compute/routes` | Bicep | `ghcr.io/radius-project/kube-recipes/routes:latest` |
| `Radius.Security/secrets` | Bicep | `ghcr.io/radius-project/kube-recipes/secrets:latest` |
| `Radius.Data/mySqlDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/mysqldatabases:latest` |
| `Radius.Data/postgreSqlDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/postgresqldatabases:latest` |
| `Radius.Data/redisCaches` | Bicep | `ghcr.io/radius-project/kube-recipes/rediscaches:latest` |
| `Radius.Messaging/rabbitMQ` | Bicep | `ghcr.io/radius-project/kube-recipes/rabbitmq:latest` |

`rad init` and `rad env create` (without `--recipe-packs`) link Radius's built-in default pack, `/planes/radius/local/resourceGroups/default/providers/Radius.Core/recipePacks/default`. Radius does not read this file. The `rad` CLI defines the same recipes and pins each source to the resource-types-contrib commit for that Radius release (`:edge` for edge builds). **Deploying this file to the same pack ID overwrites the built-in pack for every Environment that references it and switches all of its sources to `:latest`.** To get the built-in pack back, see [Restoring Radius's default pack](#restoring-radiuss-default-pack).

In Radius 0.61 and earlier, `rad init` and `rad env create` target `Radius.Core` only with `--preview`. Add `--preview` to the `rad init` and `rad env create` commands in this README when you use those versions.

## Prerequisite: `bicepconfig.json`

`rad deploy` needs a `bicepconfig.json` that registers the `radius` extension. This repo does not commit one. Before deploying, create one above `recipe-packs/` (Bicep looks for `bicepconfig.json` by walking up from the `.bicep` file's directory, not your current directory), for example:

```json
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge"
  }
}
```

This example uses the development `edge` extension. For a released CLI, keep its
working compatibility reference until the corresponding GHCR release tag has
been published; do not substitute `edge` for a missing release tag. Future GHCR
release tags are produced by the normal release workflow, not historical backfills.
GHCR requires Bicep 0.45.6 or newer; check the actual compiler shown by `rad version`.
Older `rad init` versions may still write ACR references. The repository's
`./.github/scripts/update-bicepconfig.sh` migrates development `latest` references,
preserves explicit release pins, and also registers the `aws` extension.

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
