# Radius.Data/mySqlDatabases

## Overview

The **Radius.Data/mySqlDatabases** resource type represents a MySQL database. It allows developers to create and easily connect to a MySQL database as part of their Radius applications. The developer provides the administrator `username` and `password` directly on the resource; the `password` property is marked `x-radius-sensitive`, so Radius encrypts it at rest, redacts it on reads, and injects it decrypted only into the platform's Recipe.

Developer documentation is embedded in the resource type definition YAML file and is accessible via the `rad resource-type show Radius.Data/mySqlDatabases` command.

## Properties

| Property | Type | Access | Description |
| --- | --- | --- | --- |
| `environment` | string | Required | The Radius Environment ID. Typically set by the `rad` CLI. |
| `application` | string | Optional | The Radius Application ID. |
| `username` | string | Required | The administrator username for the MySQL database. Passed to the Recipe as `{{context.resource.properties.username}}`. |
| `password` | string (`x-radius-sensitive`) | Required | The administrator password. Encrypted at rest, redacted on reads, and injected decrypted into the Recipe as `{{context.resource.properties.password}}`. |
| `database` | string | Optional | The name of the database. Defaults to `mysql_db`. |
| `version` | string (`5.7`, `8.0`, `8.4`) | Optional | The major MySQL server version. Defaults to `8.4`. |
| `tls` | string (`required`, `optional`) | Optional | The requested transport policy for connections to the database server. Defaults to `required`. Use `optional`, which permits non-TLS connections, only when the server is not publicly reachable. See below for platform behavior. |
| `host` | string | Read only | The host name used to connect to the database. Set from the Recipe module's output. |
| `port` | integer | Optional | The TCP port used to connect to the database. Defaults to `3306`, the standard port every Recipe in this repository provisions. A Recipe that provisions the database on a different port overwrites this value from its own output. Setting it in an application definition changes only the value reported to connected containers, never the port the server listens on. |

## Recipe Packs

Recipes for this resource type are provided through the platform Recipe Packs at the repository root under [`recipe-packs/`](../../recipe-packs/). A platform engineer configures an Environment by deploying the Recipe Pack for their target platform, which registers the Recipe for `Radius.Data/mySqlDatabases` along with the Recipes for every other Resource Type on that platform.

| Platform | Recipe Pack | Recipe source |
| --- | --- | --- |
| Azure | [`recipe-packs/azure-aks/azure-aks.bicep`](../../recipe-packs/azure-aks/azure-aks.bicep) | Direct module — Azure Verified Module `avm/res/db-for-my-sql/flexible-server` |
| AWS | [`recipe-packs/aws-eks/aws-eks.bicep`](../../recipe-packs/aws-eks/aws-eks.bicep) | `ghcr.io/radius-project/aws-eks-recipes/mysqldatabases` (Amazon RDS for MySQL) |
| Kubernetes | [`recipe-packs/kubernetes/default.bicep`](../../recipe-packs/kubernetes/default.bicep) | `ghcr.io/radius-project/kube-recipes/mysqldatabases` |

## Using the resource type

Add a `mySqlDatabases` resource to your application and connect a container to
it. Unless `disableDefaultEnvVars` is enabled on the connection, Radius injects
the database's connection properties into the container as environment
variables named `CONNECTION_<CONNECTION-NAME>_<PROPERTY-NAME>`. For example, a
connection named `mysqldb` produces `CONNECTION_MYSQLDB_HOST`,
`CONNECTION_MYSQLDB_PORT`, `CONNECTION_MYSQLDB_DATABASE`, and
`CONNECTION_MYSQLDB_TLS`. Because `tls` defaults to `required`, configure your
MySQL client for TLS — for example, by passing
`ssl: { minVersion: 'TLSv1.2' }` to the Node.js `mysql2` driver.

The Azure and AWS Recipes enforce the requested policy on the server. The AWS Recipe's server is not publicly accessible. To verify its certificate, mount `ca.pem` from the Kubernetes Secret `<name>-mysql-rds-ca` that the AWS Recipe creates in the app's namespace; see [Amazon RDS CA bundle](../../recipe-packs/aws-eks/README.md#amazon-rds-ca-bundle). The Kubernetes Recipes enforce `tls` through MySQL's `require_secure_transport` setting. An omitted or `required` policy rejects plaintext TCP connections. `optional` permits plaintext without disabling TLS. Both Recipes keep the MySQL image's entrypoint, which creates server certificates. Encryption does not verify the server's identity: clients need a trusted CA and hostname verification for that.

Use `optional` only when the server is not publicly reachable. Non-TLS
connections can expose administrator credentials and query traffic in transit.
Private reachability does not encrypt traffic, so TLS remains preferred.
Keep it required with the Azure pack as written; see
[MySQL transport policy](../../recipe-packs/azure-aks/README.md#mysql-transport-policy)
for public-network restrictions.

### Using developer-owned credentials

The Kubernetes Recipe no longer includes its unused developer-provided
`password` and derived `connectionString` entries in `result.secrets`. These
entries were not declared by the resource schema, so applications could not
consume them as managed outputs. Applications that need the password must
author the value in a `Radius.Security/secrets` resource.

With a Kubernetes Container Recipe that supports direct Secret connections,
connect the container to that authored Secret to receive secret-backed
`CONNECTION_<CONNECTION-NAME>_<KEY>` environment variables. For gradual
adoption or environments using an earlier Container Recipe, bind the authored
Secret explicitly with `env.valueFrom.secretKeyRef`, as shown in
[`test/app.bicep`](test/app.bicep). In either case, pass the same
developer-owned password to the database resource and the authored Secret; do
not depend on the MySQL Recipe to copy it into a new managed Secret.

## Kubernetes Recipes

The [Bicep Recipe](recipes/kubernetes/bicep/kubernetes-mysql.bicep) and
[Terraform Recipe](recipes/kubernetes/terraform/main.tf) create the same
Secret, Deployment, and ClusterIP Service in
`context.runtime.kubernetes.namespace`. They support MySQL `5.7`, `8.0`,
and `8.4` (default), and default the database name to `mysql_db`.
The server, Service, and reported connection use port `3306`, regardless of
an authored `port` property.

Both Recipes return three Kubernetes UCP IDs in `result.resources` for cleanup
and `host`, `port`, and `database` in `result.values`. Neither returns
`result.secrets`: the administrator credentials remain developer-owned inputs.
The Pod reads them from a Kubernetes Secret. Protect Terraform state because
the provider stores the Secret data there.

Both Recipes supply an independent root password through the same Secret's
`ROOT_PASSWORD` key. They do not use `MYSQL_RANDOM_ROOT_PASSWORD`, because
the image logs that generated password. Terraform generates and retains a
32-character password in sensitive state. Bicep's secure `mysqlRootPassword`
parameter defaults to a new GUID on each deployment. Root credentials are
initialization inputs, not managed outputs or a live password-rotation service.
Never put this parameter in readable Recipe Pack or Environment parameters;
use its generated default unless you deploy the Recipe directly.

Terraform rejects empty usernames, empty passwords, and the username `root`
during create/update plans. Credential preconditions prevent an invalid update
from being applied; their error messages do not print password values. These
checks do not run during destroy, because Radius redacts passwords on deletion
and Terraform must use its saved state to remove the resources.

The Terraform Recipe replaces the Deployment when an authored username or
password changes. A built-in `terraform_data` resource tracks these inputs as
sensitive state and triggers replacement; no credentials or password hashes
are added to Pod annotations. This is not a live Secret watcher.
The Bicep extension does not expose the Secret resource version;
the Bicep Recipe does not support in-place credential updates. Recreate that
development database with the new credentials instead.

These are development Recipes. They do not configure persistent storage or
backups. Credential updates reset the database and lose all existing data.
Credential changes replace the Deployment object. The provider waits for
that object's deletion, not for all old Pods to stop, so old and new Pods can
briefly overlap. `Recreate` controls Pod-template updates within an existing
Deployment; it does not guarantee no overlap during Deployment replacement.
Clients lose service during this reset. Back up data before changing
credentials and update the database and client credentials together.
Pod replacement can lose data. Applying the TLS change rolls the
Deployment and rejects plaintext clients when `tls` is omitted or `required`.
Configure clients for TLS before updating an existing deployment. MySQL `5.7`
is retained for compatibility; prefer a supported MySQL release.

The Bicep publication path remains
`ghcr.io/radius-project/kube-recipes/mysqldatabases`.
For Terraform, package `recipes/kubernetes/terraform` as a module archive or
reference that directory from a Git source pinned to a commit. For local,
dedicated test clusters, `make build-terraform-recipe` publishes the archive
`mySqlDatabases-kubernetes.zip` to the test module server. Adding source files
does not publish the module or change an Environment's Recipe Pack.

### Offline validation

Use the Radius-bundled Bicep CLI, Node.js, and Terraform 1.7 or later.
From the repository root:

```bash
node --test Data/mySqlDatabases/test/kubernetes-recipe.test.js
node --test Data/mySqlDatabases/test/terraform-credentials.test.js
bash .github/scripts/tests/test-mysql-offline-package.sh
```

The Terraform suite copies the module to a temporary directory, runs `init`,
format checks, `validate`, and mocked tests there, then removes the copy.
It also runs mutation tests that remove each credential reference and require
the contract check to fail. Do not initialize Terraform in the published
Recipe directory: the local module-server build archives that entire directory,
including any provider downloads left in `.terraform/`.
The archive regression needs Bash, Python 3, and `zip`. It runs validation
before the real module archive builder and checks the archive's contents and
size. Its Kubernetes calls are stubbed; it does not publish to a live cluster.

These tests evaluate Bicep snapshots and mocked Terraform plans. They check
defaults, explicit and null properties, TLS arguments, Secret references,
namespace selection, selectors, actual ports, and cleanup/output contracts.
Terraform also checks invalid version and TLS inputs.
The credential test checks actual Terraform plan actions: username-only,
password-only, and combined changes replace the Deployment object after deletion,
while unchanged credentials leave it and the Service in place.
They do not prove live TLS behavior or deploy to a cluster.

With Docker available, run the same suites with disposable MySQL containers:

```bash
MYSQL_RUNTIME_TEST=1 node --test Data/mySqlDatabases/test/kubernetes-recipe.test.js Data/mySqlDatabases/test/terraform-credentials.test.js
```

The runtime checks use the rendered image, arguments, Secret references, and
TCP readiness query. They check a fresh start and a replacement with new
credentials, startup logs, both transport policies, and a literal `app$$db`
database. They use unique container names, publish no ports, and remove their
containers and anonymous volumes. MySQL 5.7 needs amd64 emulation on ARM hosts.
These checks do not replace a Radius deployment test.

For each Recipe kind, build and attach the matching Recipe Pack on a dedicated
cluster as described in the
[testing guide](../../docs/contributing/testing-resource-types-recipes.md).
Then run the existing single-Recipe script from the repository root, switching
the attached pack between these invocations:

```bash
bash .github/scripts/test-recipe.sh Data/mySqlDatabases/recipes/kubernetes/bicep
bash .github/scripts/test-recipe.sh Data/mySqlDatabases/recipes/kubernetes/terraform
```

Each run uses the existing `test/app.bicep`, checks both `required` and
`optional` server settings, waits for client readiness, and cleans up each
application. Publish Bicep with `rad bicep publish`, not `az bicep build`, so
validation uses the Radius-bundled compiler.
