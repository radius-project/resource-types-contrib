# Kubernetes Terraform Recipe Pack

This opt-in pack registers 17 Kubernetes Recipes with `kind: terraform`.
The Bicep file registers only the pack, named `kubernetes-terraform`. It does
not change the built-in `default` pack, create an Environment, or deploy
application resources. These are development services, not managed production
databases or messaging services.

## Requirements

- A compatible Radius installation with `Radius.Core/recipePacks`, Terraform
  Recipe support, and the Resource Type schemas used below. Register missing
  types with `rad resource-type create -f <schema.yaml>`. The pack does not
  register schemas.
- A `bicepconfig.json` above this directory that registers the `radius`
  extension. Follow the [existing pack setup](../kubernetes/README.md#prerequisite-bicepconfigjson).
  Radius 0.61 and earlier need `--preview` when creating a `Radius.Core`
  Environment.
- Terraform 1.7 or later in the Recipe runtime, Git, access to the public
  GitHub sources and Terraform providers, and Kubernetes deployment access.
  Protect the Terraform state and its backups with access control and
  encryption. State can contain database passwords, registry credentials,
  Secret data, and generated storage keys. Do not delete it between runs.
- A default StorageClass for persistent services. Without one, volume claims
  stay Pending and the tests time out. KinD and AKS include a default. A new
  Amazon EKS cluster does not. On EKS, install the Amazon EBS CSI driver
  add-on (`aws-ebs-csi-driver`) and mark a StorageClass that uses the
  `ebs.csi.aws.com` provisioner as the default.
  Routes need the Gateway API
  CRDs and an existing Gateway with suitable listeners. SQL Server needs
  Linux AMD64 nodes and sufficient memory.
- Image builds need a reachable registry. For authenticated builds, create a
  Kubernetes Secret in the Environment namespace with `username` and
  `password` keys. Pass only its name, never its credentials, to this pack.
  Cluster image-pull credentials are a separate operator task. Local build
  contexts require the operator-managed PVC described in the
  [containerImages guide](../../Compute/containerImages/README.md).
- The Dapr control plane on the cluster for the `Radius.Dapr` types. The
  pack does not install it. See
  [Prerequisite: Dapr](../kubernetes/README.md#prerequisite-dapr).

## Register and attach

Use a new, empty Environment and a dedicated namespace. The following Bash
commands are examples for an operator; tests in this change do not run them:

```bash
rad env create tf-dev --group default --kubernetes-namespace tf-dev
rad deploy recipe-packs/kubernetes-terraform/kubernetes-terraform.bicep \
  --group default --environment tf-dev \
  --parameters containerImagesRegistry=ghcr.io/myorg \
  --parameters containerImagesRegistrySecretName=build-registry
rad env update tf-dev --group default \
  --recipe-packs kubernetes-terraform --recipe-pack-group default
```

For an unauthenticated registry, omit `containerImagesRegistrySecretName`.
Use an existing, correctly configured registry; the pack does not create one.
If the Environment is in another group, pass its full ID to `rad deploy`
and use that group for `rad env update`. Keep `--recipe-pack-group` equal to
the group where you registered this pack.

**Do not attach this pack and an overlapping pack at the same time.** This
includes `default`, the Bicep Kubernetes pack, and cloud packs that cover the
same types. `--recipe-packs` replaces the Environment's active list; record
the old list before changing it. It does not delete the other pack.

**Switching Recipe engines is not an in-place data migration.** Terraform
does not adopt Bicep-created resources or their credentials and state. Use
a new Environment and resources, back up data, transfer it with the service's
supported tools, and verify it before retiring old resources. Changing a
module pin can also change resource behavior. Review plans, retained volumes,
and credentials before an upgrade. Never delete state to force a switch.

## Pack parameters

| Parameter | Default | Purpose |
| --- | --- | --- |
| `containerImagesRegistry` | Required | Target registry path for image builds. |
| `containerImagesRegistrySecretName` | Empty | Existing build credential Secret name; empty means no authentication. |
| `routesGatewayName` | `radius` | Existing Gateway name, mapped to Terraform `gateway_name`. |
| `routesGatewayNamespace` | `radius-system` | Existing Gateway namespace, mapped to `gateway_namespace`. |
| `mongoCredentialsSecretName` | Empty | Existing MongoDB Secret name with a `password` key. Empty omits the module input so Terraform generates and retains credentials in state. |
| `sqlServerAcceptEula` | Empty | Only `Y` supplies license acceptance. Empty omits the module input and SQL Server deployment fails because consent is required. |

Pack and Environment recipe parameters are readable. Do not put credential
values in them. Keep MongoDB credentials stable while retaining its data
volume; changing a Secret does not rotate the stored database password.

### SQL Server license

Review the [Microsoft SQL Server container license terms](https://go.microsoft.com/fwlink/?linkid=857698)
before deploying SQL Server. This pack does not accept them for you. Only an
operator who has accepted them can redeploy the pack with
`--parameters sqlServerAcceptEula=Y`. Other types do not need this parameter.
Unattended pack-entry and direct-module tests skip SQL Server rather than
supply consent.
An Environment or resource-level override must not be used to bypass review.

## Sources and release limits

Each entry uses
`git::https://github.com/radius-project/resource-types-contrib.git//<module>?ref=<40-character-commit>`.
No entry uses a moving branch, OCI alias, local module server, or invented
Terraform release archive. The referenced Git revision must remain available.
There is no Terraform publication service in this change.

| Resource Type | Module directory | Revision provenance |
| --- | --- | --- |
| `Radius.Compute/containers` | `Compute/containers/recipes/kubernetes/terraform` | Main pin |
| `Radius.Compute/containerImages` | `Compute/containerImages/recipes/kubernetes/terraform` | Main pin |
| `Radius.Compute/persistentVolumes` | `Compute/persistentVolumes/recipes/kubernetes/terraform` | Main pin |
| `Radius.Compute/routes` | `Compute/routes/recipes/kubernetes/terraform` | Main pin |
| `Radius.Security/secrets` | `Security/secrets/recipes/kubernetes/terraform` | Main pin |
| `Radius.Data/postgreSqlDatabases` | `Data/postgreSqlDatabases/recipes/kubernetes/terraform` | Main pin |
| `Radius.Data/redisCaches` | `Data/redisCaches/recipes/kubernetes/terraform` | Main pin |
| `Radius.Data/mySqlDatabases` | `Data/mySqlDatabases/recipes/kubernetes/terraform` | Main pin (merged #512) |
| `Radius.Messaging/rabbitMQ` | `Messaging/rabbitMQ/recipes/kubernetes/terraform` | Main pin (merged #513) |
| `Radius.Messaging/kafka` | `Messaging/kafka/recipes/kubernetes/terraform` | Main pin (merged #514) |
| `Radius.Data/sqlServerDatabases` | `Data/sqlServerDatabases/recipes/kubernetes/terraform` | Main pin (merged #515) |
| `Radius.Data/mongoDatabases` | `Data/mongoDatabases/recipes/kubernetes/terraform` | Main pin (merged #516) |
| `Radius.Storage/objectStorage` | `Storage/objectStorage/recipes/kubernetes/terraform` | Main pin (merged #517) |
| `Radius.Dapr/stateStores` | `Dapr/stateStores/recipes/kubernetes/terraform` | Main pin (merged #405) |
| `Radius.Dapr/pubSubBrokers` | `Dapr/pubSubBrokers/recipes/kubernetes/terraform` | Main pin (merged #405) |
| `Radius.Dapr/secretStores` | `Dapr/secretStores/recipes/kubernetes/terraform` | Main pin (merged #405) |
| `Radius.Dapr/configurationStores` | `Dapr/configurationStores/recipes/kubernetes/terraform` | Main pin (merged #405) |

All 17 entries use main revision `14a0f2370eb153e6de73a4505929d1a25a8ecdfc`, selected on 2026-12-09 after #512, #515, and #516 merged. The Dapr modules have not changed since that revision. Their matching shared applications and helpers are now on main. Register the Resource Type schemas from this revision before deployment. Later merges do not update these immutable pins automatically.

The pack is independent of the Bicep default-pack changes merged in [#518](https://github.com/radius-project/resource-types-contrib/pull/518) and does not change another author's work in [#359](https://github.com/radius-project/resource-types-contrib/pull/359).

The pinned PostgreSQL Terraform Recipe supports TLS and settings, but does
not run `initSql`. That fix is tracked in
[#534](https://github.com/radius-project/resource-types-contrib/pull/534).
Do not use this pin when application setup depends on that feature. MongoDB,
Kafka, RabbitMQ, SQL Server, and Azurite retain their individual development
limits. Object storage uses the merged Azurite Blob Recipe, not the independent
AWS S3 Recipe. Read the README at each pinned revision before use.

## Checks and deployment tests

These commands need no cluster:

```bash
node --test .github/scripts/tests/test-kubernetes-terraform-pack.js
bash .github/scripts/validate-recipe-packs.sh
bash .github/scripts/validate-direct-module-mappings.sh
RECIPE_PACK=kubernetes-terraform bash .github/scripts/release/verify-recipe-pack-sources.sh
```

The first command needs Node and the Radius-bundled Bicep compiler. Source
verification needs curl and tar; it checks that each public pinned archive
contains the module's `main.tf`. It does not execute the module or providers.
Terraform `get` can check the actual download separately, without `apply`.
Run the optional network check with Terraform installed:

```bash
RTC_VERIFY_TERRAFORM_SOURCES=1 node --test .github/scripts/tests/test-kubernetes-terraform-pack.js
```

It downloads all 17 exact Git sources into a temporary directory, runs
`terraform init -backend=false -input=false` and `terraform validate`, and
removes the directory. It does not run a plan or apply. SQL consent and the
resource context remain unset input variables. This checks module inputs and
provider compatibility, not application behavior. Provider versions follow
the modules' constraints; module commit pins do not pin provider releases.

The shared Kubernetes pack-entry driver discovers this pack and reuses the
original Resource Type `test/app.bicep` files. It does not add another
application template. In a disposable, dedicated test environment, build the
schemas and extension configuration first, then register the checked-in
packs and run:

```bash
RECIPE_PACK_USE_LOCAL_RECIPES=true \
  bash .github/scripts/deploy-all-checked-in-recipe-packs.sh kubernetes tf-dev
bash .github/scripts/test-all-recipe-pack-entries.sh kubernetes default tf-dev
```

These scripts replace the active pack list, deploy resources, and clean up
test applications. They are not safe checks for a shared Environment.
The Terraform pack keeps its pinned Git sources even in local-recipe mode;
only repository-owned Bicep OCI sources are replaced. PostgreSQL uses the
Terraform test mode, which does not claim `initSql` coverage. SQL Server is
skipped without operator consent, and image builds retain the shared
registry-test exclusion tracked in #398. No live deployment is implied by
successful static checks or module downloads.

Deployment tests use the merged shared applications and helpers; the pack does not copy their test or Recipe code. MongoDB pack entries pass `terraform` to the authenticated write/read lifecycle; this uses state-backed credentials and does not create the Bicep input Secret. A missing MongoDB helper is an error, not a generic test pass. The current MySQL pack-entry selection tests both required and optional transport policies, because the checked-out Terraform module sets `--require-secure-transport`. Static validation and module downloads do not prove live deployment behavior.

Both outer test drivers count entry exit code `77` as skipped, not tested or
failed, and continue with other entries. If every selected test is skipped
and no setup or discovery error occurs, the driver also returns `77`, not
success. Callers must preserve that skip result.
