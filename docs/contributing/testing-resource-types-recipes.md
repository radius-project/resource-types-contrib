# Testing Resource Types and Recipes

This guide explains how to test Resource Types and Recipes locally using the standardized `make` commands provided in this repository.

## Prerequisites

Before testing, ensure you have:

- Docker installed (for running kind)
- `kubectl` installed
- `helm` installed
- `oras` installed
- `jq` installed (also required by the Recipe Pack unit tests)
- `make` available in your environment

GHCR Bicep extensions require Bicep **0.45.6 or newer** with `experimentalFeaturesEnabled.ociEnabled: true` in `bicepconfig.json`. Check the compiler version with `rad version` after installing or upgrading Radius: an existing Bicep installation may be older. The PostgreSQL app and Azure harness were compiled with released Radius v0.62.0 and its downloaded Bicep 0.46.1.

For stable Radius 0.63, use `br:ghcr.io/radius-project/bicep-types-radius:0.63` and `br:ghcr.io/radius-project/bicep-types-aws:0.63`. For development against `main`, use `:edge` instead. When testing an older release, keep its working registry and version pins; do not assume historical tags exist on GHCR.

## Quick Start

### Offline Discovery Tests

Run `make test-recipe-discovery` from the repository root with Bash 4+ and
standard Unix tools. This suite does not need Radius, a cluster, or cloud access.
It uses temporary files and stub build/test commands to check invalid roots,
invalid recipe kinds, discovery command failures, failed Bicep and Terraform
scans, paths with spaces, and empty readable directories.

Discovery and scan errors must return a nonzero exit status. A readable directory
with no matching recipes remains a successful no-op. A nested build scan can
fail after some builds have run; the script reports failure but does not undo
those builds.

### 1. Set Up Your Environment

Create a local Kubernetes cluster with Radius (and Dapr) installed:

```bash
# Install Radius CLI (optionally select a verified compatible release with RAD_VERSION)
make install-radius-cli
rad version

# Create kind cluster with Radius configured
make create-radius-cluster
```

> The `make create-radius-cluster` target provisions Dapr in the cluster so recipes that depend on the Dapr sidecar work out of the box.

### 2. Build Your Resource Type

Build and validate a Resource Type definition:

```bash
make build-resource-type TYPE_FOLDER=Data/mySqlDatabases
```

This command:
- Creates the Resource Type in Radius using `rad resource-type create`
- Generates a Bicep extension file (`.tgz`)
- Updates `bicepconfig.json` to reference the extension
- Enables IntelliSense and validation in your Bicep files

The config updater uses `br:ghcr.io/radius-project/bicep-types-radius:edge` and
`br:ghcr.io/radius-project/bicep-types-aws:edge` for new configs and enables OCI
support. Existing legacy ACR Radius/AWS development `latest` references become
GHCR `edge`. Explicit ACR channel/full-version compatibility pins stay at their
original registry; select a published GHCR release tag explicitly when upgrading.
Other settings, experimental flags, and custom extension references are retained;
published local `*-extension.tgz` files are still merged. To refresh just the
configuration, run `./.github/scripts/update-bicepconfig.sh` from the repository root.
Run `make test-bicepconfig` for offline regression tests (no publish or deployment).

The extension package is stored beside its schema. For example,
`Data/mySqlDatabases/mySqlDatabases.yaml` produces
`Data/mySqlDatabases/mySqlDatabases.yaml-extension.tgz`. Keeping the full path
and schema suffix prevents collisions between categories, type folders, and
`.yaml`/`.yml` files.

Run the config updater from the repository root. It adds a path-based alias
such as `Data_mySqlDatabases_mySqlDatabases_yaml` and keeps the short
`mySqlDatabases` alias when only one package uses that basename. Existing
`extension mySqlDatabases` statements therefore continue to work.
If two schemas have the same basename, use their path-based aliases instead:

```bicep
extension Data_shared_shared_yaml
extension Messaging_shared_shared_yaml
```

Path-based aliases replace each character other than a letter, digit, or
underscore with an underscore. If this produces duplicate aliases, the updater
fails without replacing the config. Rename the conflicting schema or folder.
The aliases `radius` and `aws` are reserved for the base extensions.

Old root-level packages such as `mySqlDatabases-extension.tgz` remain supported
until the schema is rebuilt. The updater then prefers the new package, even
if the old file remains on disk. It removes a generated local short alias when
that basename becomes ambiguous, but keeps an explicit remote alias for that
basename. Unrelated config settings remain unchanged. Duplicate legacy packages
cause an error until the schemas are rebuilt. Scripts that read an old package
path directly must switch to the new path; the build does not write a second
copy at the old path.

Run the offline path and config regression tests with Bash, `jq`, and `make`:

```bash
make test-resource-type-extensions
```

These tests use a stub `rad`. They do not require a cluster or registry access.

### 3. Build Your Recipes

#### Bicep Recipe

```bash
make build-bicep-recipe RECIPE_PATH=Data/mySqlDatabases/recipes/kubernetes/bicep
```

This publishes the Bicep recipe to a local OCI registry.

#### Terraform Recipe

```bash
make build-terraform-recipe RECIPE_PATH=Security/secrets/recipes/kubernetes/terraform
```

This packages the Terraform module and publishes it to an in-cluster HTTP server.

### 4. Add Your Recipes to a Recipe Pack

The Environment gets its Recipes from a Recipe Pack. Generate a pack from the
recipes you built, deploy it, and attach it to the Environment. The pack name
sets the recipe kind: a name that contains `terraform` selects Terraform
recipes. All other names select Bicep recipes.

Use a dedicated generated file for `OUTPUT_FILE`. If a valid selection has no
recipes, the generator reports no recipes, removes that output, and exits
successfully. It removes an output symlink, not its target. It does not remove
directories. If removal fails, the command reports an error and exits nonzero.
After a successful run, check that the output file exists before you deploy it.
Run `make test-generate-recipe-pack-empty` for the offline output-cleanup tests.

```bash
# Bicep recipes
RECIPE_PLATFORM_FILTER=kubernetes make generate-recipe-pack PACK_NAME=biceprecipepack OUTPUT_FILE=recipe-pack-bicep.bicep
make deploy-recipe-pack BICEP_FILE=recipe-pack-bicep.bicep
make update-env-recipe-pack RECIPE_PACK_NAME=biceprecipepack

# Terraform recipes
RECIPE_PLATFORM_FILTER=kubernetes make generate-recipe-pack PACK_NAME=terraformrecipepack OUTPUT_FILE=recipe-pack-terraform.bicep
make deploy-recipe-pack BICEP_FILE=recipe-pack-terraform.bicep
make update-env-recipe-pack RECIPE_PACK_NAME=terraformrecipepack
```

Attach the pack for the recipe kind that you want to test before you run the
tests. Always set `RECIPE_PLATFORM_FILTER` to one platform (for example,
`kubernetes`). Without the filter, the generator includes the recipes for all
platforms. The pack then has duplicate resource type keys and does not compile.

### 5. Test Individual Recipes

Deploy a test application with the recipe from the active Recipe Pack:

```bash
# Test a Bicep recipe
make test-recipe RECIPE_PATH=Data/mySqlDatabases/recipes/kubernetes/bicep

# Test a Terraform recipe
make test-recipe RECIPE_PATH=Security/secrets/recipes/kubernetes/terraform
```

The `test-recipe` command:
- Auto-detects whether the recipe is Bicep or Terraform
- Uses the recipe from the Recipe Pack on the Environment
- Deploys the `test/app.bicep` file (if it exists)
- Cleans up resources after testing

If Azure reports `ResourceDeploymentFailure` with `Connection reset by peer`,
the test runner retries the deployment up to three attempts, waiting 10 and 20
seconds before retrying. Retries reuse the same application name and parameters;
cleanup runs only after the final attempt. Other deployment errors, assertion
failures, and cleanup failures still fail the test.

The same retry limit and delays apply to
`AzureContainerInstance/ContainerGroupTransitioning` errors for
`Microsoft.ContainerInstance/ngroups` when the error confirms that the group is
still transitioning. A standalone CLI `TraceId:` line with a 32-digit hexadecimal
ID does not block a retry; spaces and tabs around the ID are allowed. The trace
ID does not qualify an error for retry. Unknown errors and mixed failures still
fail without a retry.

The same retry limit and delays apply when `terraform init` fails to download
a provider package from `releases.hashicorp.com` with `connection reset by peer`.
This includes errors inside a Radius `RecipeDeploymentFailed` JSON response.
Each retry logs the reason and the next attempt number. No other Terraform
download errors qualify. Invalid versions, checksum or signature errors,
authorization errors, and invalid configuration fail without a retry.

Radius returns an initialization failure before it calls Terraform apply.
The runner repeats the same deployment, with the same application name and
parameters, so Radius can reuse resources from earlier work. It does not delete
partially deployed resources between attempts. These rules apply to both
per-recipe and Recipe Pack entry tests.

#### Azure OpenAI test isolation

The general Azure CI, nightly, and release-candidate jobs exclude OpenAI
deployments. OpenAI account or model quota failures no longer fail those jobs.
`validate-azure-openai-recipes.yaml` runs the model tests as a separate check
when model sources, their Kubernetes dependencies, Azure AKS packs, or shared
test code change. External pull requests require approval for the exact head
SHA before the job receives Azure credentials.

For `pull_request_target`, GitHub loads the caller and its local reusable
workflow from the base branch, even when the worker checks out the PR head.
A rerun uses the same workflow revision. To test a workflow change before it
merges, run `validate-azure-openai-recipes.yaml` with `workflow_dispatch` on the
same-repository PR branch. Azure federated credentials must allow that branch's
OIDC subject; main-only trust rejects the login before deployment. Do not broaden
cloud trust to bypass this check. A workflow change on the base branch can still
be needed for PR validation.

`nightly-azure-openai-tests.yaml` runs daily at 10:00 UTC. CI, nightly, and
release-candidate OpenAI jobs test the checked-in model pack entry, which uses
the external AVM account module rather than a local wrapper Recipe.
All three use `test-azure-openai.yaml` and the
single shared job concurrency group `azure-openai-test-capacity`. One OpenAI
test job runs at a time; up to 100 can wait. Other Azure tests do not wait for
this slot. Cleanup runs before the job releases the slot, with a separate
fallback cleanup job. A failed cleanup, cancellation, or lost runner can
leave Azure resources behind.

The shared test helper passes `--parameters modelName=gpt-4.1-mini` and
`--parameters modelVersion=2025-04-14` to the model test application. Both
per-recipe and Recipe Pack entry tests use this pair. The application maps
these parameters to `properties.model` and `properties.modelVersion`; the
Azure pack passes both properties to the AVM deployment. The Resource Type
defaults remain `gpt-5-mini` and `2025-08-07`. The worker's
`make build-azure-recipes` step registers the checkout's updated model schema
before pack deployment. The test application uses `extension radius`, which
must also include the `modelVersion` property. Building the local model schema
does not update the published Radius extension. Tests require both the updated
Radius extension and Radius v0.60.0 or later.

Automated OpenAI test runs purge only accounts verified as owned by that run
before deleting its resource group. This cleanup does not change manual recipe
testing or purge unrelated accounts. Review failed cleanup before assuming that
account quota is available for another run.

`RTC_OPENAI_TEST_SCOPE=only` selects Azure `AI/models` recipes and model
entries in checked-in Azure packs. `exclude` omits those tests but retains
other entries in the same packs. Unset or `all` keeps the full test set;
other values fail. An OpenAI-only test run fails if no model recipe or pack
entry is found. Kubernetes-backed client containers and secrets remain in
the checked-in Azure AKS pack. The model connection and secret assertions do
not change.

This separation limits concurrent tests; it does not increase Azure quota
or guarantee model capacity. Quota errors still fail the OpenAI check.
No automatic quota retry or alternate model is used.

Run the offline selection and workflow checks with `make test-openai-isolation`.
These checks do not prove that the live approval gate, Azure OIDC trust, or
shared concurrency group works. A maintainer must verify these after the new
workflow is on the default branch. Live tests create billable Azure resources.

Use an external pull request with a model change to check that no OpenAI
credential job starts before approval. Review its exact head SHA, approve
the Azure gate, then confirm that the worker checks out that SHA and Azure
login succeeds without placing the credential job on the protected Environment.
Start a second OpenAI caller while the first worker runs. Confirm that it
waits in the shared group until the first worker finishes resource-group
deletion. Check that the normal cleanup and fallback cleanup both succeed,
and verify that the run's resource group is absent. If cleanup fails, the
slot can still be released; do not treat that as proof that quota is free.

To run the daily tests manually:

```bash
gh workflow run nightly-azure-openai-tests.yaml -f version=edge
```

#### Azure Container Instance quota and capacity recovery

`validate-azure-aci-recipes.yaml` runs the ACI CI tests.
`nightly-azure-aci-tests.yaml` runs once a day and also tests the checked-in
ACI Recipe Pack. The general Azure workflows exclude ACI deployments and
do not wait for ACI capacity. Release-candidate ACI coverage runs as a separate
job, without waiting for PostgreSQL preflight.

All three call `test-azure-aci.yaml`. It assigns each run to one of four shared
job concurrency groups, `azure-aci-test-capacity-0` through
`azure-aci-test-capacity-3`, using the workflow run ID modulo four. Each group
allows one running job, so at most four ACI test jobs can run at once across
CI, nightly, and release-candidate workflows. Runs assigned to the same slot
wait in that slot even if another slot is free. This is a fixed assignment,
not a quota-aware scheduler. The four-job limit does not reserve Azure cores
or guarantee that concurrent tests fit the regional quota.

ACI tests run in `southcentralus`. Set repository variable `RTC_ACI_TEST_LOCATION` to use another region. ACI tests do not use `AZURE_LOCATION` or the PostgreSQL region list. In December 2026, ACI container groups in `westus3` often stayed in `Creating` with no events until the test timed out. Each test app uses four public IPs, so four running tests need 16 of the test subscription's 20 public IPs per region.

Each slot uses `queue: max`, which allows up to 100 pending jobs per slot.
The limit of four applies to **running ACI test jobs**, not waiting jobs.
GitHub Actions does not support a pending queue size of four. Jobs retain their
slot through confirmed resource-group deletion. A separate cleanup job remains
as a fallback. Manual cancellation or a lost runner can still interrupt cleanup;
a failed cleanup releases the job slot but does not prove that quota is available.
Cleanup checks whether the resource group exists before deletion. A verified
absent group passes, so fallback cleanup can run after normal cleanup. Failed
reads, invalid responses, and failed deletes still fail cleanup.

`RTC_ACI_TEST_SCOPE=only` selects the Azure Bicep containers recipe and the
containers entry in the checked-in `azure-aci` pack. `exclude` omits those tests
but keeps the other Azure tests, including non-container entries in that pack
and Kubernetes-backed containers in the `azure-aks` pack. Unset or `all` keeps
the full test set. Other values fail. The generated ACI pack still includes the
volume and secret recipes needed by its container test.
An ACI-only test run fails if no ACI recipe is found.

With `RTC_ACI_TEST_SCOPE=exclude`, Azure Bicep builds also publish the
Kubernetes containers and secrets Recipes from the checkout. Generated Azure
Bicep packs select those Recipes so tests such as `AI/models/test/app.bicep`
can deploy their client containers and API key secrets without ACI. Each type
has one pack entry; the Kubernetes secrets entry replaces the Azure entry.
Before this phase, Azure validation generates a separate Azure secrets pack
and runs the secrets test against Key Vault. The main test loop also tests
secrets against the Kubernetes backend. These dependencies do not add
independent Kubernetes recipe tests. Generation fails if either source is
missing. Dependencies come from the checkout that contains the generator,
not the discovery scope. For example, `RESOURCE_TYPE_ROOT="$PWD/AI/models"`
limits discovery to models but still uses the checkout's shared containers
and secrets Recipes. Terraform packs and the dedicated ACI tests keep their
existing recipe selection.

To run the daily ACI tests manually:

```bash
gh workflow run nightly-azure-aci-tests.yaml -f version=edge
```

The basic Azure Bicep CI tests set `RTC_ACI_TEST_DESIRED_COUNT=1` when generating
their Recipe Pack. This sets the ACI Recipe's `desiredCount` to one per container
resource. It does not change CPU requests or production defaults. The nightly
checked-in `azure-aci` Recipe Pack tests and release-candidate tests retain the
default of three instances per resource. These test multi-instance deployment,
not an autoscaling operation. Without the variable, the generator keeps Recipe
defaults; a value other than `1` fails generation.

In GitHub Actions, both Azure container per-recipe tests and Recipe Pack entry tests allow one clean redeployment in the same region for these exact structured errors:

- `AzureContainerInstance/ContainerGroupQuotaReached` on an ACI NGroups resource.
- `AzureContainerInstance/InternalOperationError` on an ACI NGroups resource whose message says the requested resource "is not available in the location".
- `PublicIPCountLimitReached` on a public IP address. Four concurrent ACI tests use 16 of the subscription's 20 public IP addresses per region.

All failure details must qualify. The runner collects diagnostics, deletes the failed application with `rad app delete --force` (Radius requires it when it can't recover a failed Recipe deployment's resource list), and confirms that the Azure resource-group inventory has no new resource IDs before it waits 60 seconds and retries with a new application name. Failed cleanup, failed inventory, mixed errors, registry errors, other `InternalOperationError` messages, and deployments stopped at their time limit do not qualify. The Bicep warning about enabled experimental features is ignored when classifying the error.

The full ACI test has a 35-minute limit, shortened by any enclosing test-step deadline. The ACI test steps have 40-minute limits. Each deployment can take up to 15 minutes, because ACI sometimes needs more than nine minutes to start container groups. The test reserves eleven minutes for diagnostics, cleanup, and inventory checks.

Application deletion has a six-minute limit on both successful and failed deployments. Radius deletes Azure output resources in parallel; network dependencies can cause 60-second retries while the NGroup, load balancer, virtual network, NAT gateway, and public IPs are removed. A three-minute limit can stop the test while those retries are still active. The longer limit does not fix control-plane deletion errors or prove that deletion will finish. If Radius is still applying an earlier operation, such as a deployment stopped at its time limit, it rejects deletion with `409 Conflict` and "The target resource is in progress state". Cleanup retries only that rejection, every 20 seconds and up to ten attempts, within the same six-minute limit. Cleanup failure still fails the test and blocks quota recovery.

A retry starts only if more than 22 minutes remain: 60 seconds of waiting, ten minutes to deploy, and the cleanup reserve. Existing transport retries still use the same application within each deployment attempt. A second quota or capacity rejection fails with `deployment was not validated`; it never counts as a passing test.

Run the offline regression tests with:

```bash
bash .github/scripts/tests/test-aci-quota-recovery.sh
```

### 6. Test All Recipes

Run tests for all recipes in the repository:

```bash
make test
```

This discovers and tests every recipe automatically.

To run only Bicep or Terraform recipes, set the `RECIPE_TYPE` variable. You can also override the environment name with `ENVIRONMENT` if you created an isolated Radius environment for testing:

```bash
# Test only Bicep recipes
make test RECIPE_TYPE=bicep

# Test Terraform recipes in a custom environment
make test RECIPE_TYPE=terraform ENVIRONMENT=my-terraform-env
```

## Build All Resources

### PostgreSQL Kubernetes transport tests

After publishing the updated Recipe and attaching its Recipe Pack, run:

```bash
.github/scripts/test-recipe.sh Data/postgreSqlDatabases/recipes/kubernetes/bicep
# Switch to the generated Terraform Recipe Pack before running:
.github/scripts/test-recipe.sh Data/postgreSqlDatabases/recipes/kubernetes/terraform
```

Use an isolated Environment/resource group/namespace without an existing `postgresql` Deployment or `postgresql-tls` Secret. Pass the Environment name as the second argument if it is not `default`. The runner tests omitted policy, unchanged redeployment, optional, and explicit required with generated certificates, then repeats with an operator certificate. It checks empty-Secret fallback, encrypted TCP without trust enrollment, explicit public-certificate enrollment for verified identity, operator precedence, connection properties, container restart, and manual rotation. Cleanup deletes test-owned certificates, but application deletion must leave the operator Secret intact. Bicep tests also assert `initSql` execution.

The ordinary Azure test path does not create Kubernetes database certificates. For manual database deployments outside this test runner, follow [PostgreSQL Kubernetes TLS](../../Data/postgreSqlDatabases/README.md#kubernetes-tls).

The nightly workflow also sets `RTC_POSTGRES_FEATURE_TESTS=1` for the
generated Recipes and checked-in packs. This enables live extension,
server-setting, protected-port, and supported SQL initialization checks.
See [nightly PostgreSQL checks](../../Data/postgreSqlDatabases/README.md#nightly-settings-and-initialization-checks)
for the assertions and limits. To run these checks manually after building
the Recipes and attaching the matching pack:

```bash
RTC_POSTGRES_FEATURE_TESTS=1 .github/scripts/test-recipe.sh Data/postgreSqlDatabases/recipes/kubernetes/bicep
RTC_TEST_PLATFORM=azure RTC_POSTGRES_FEATURE_TESTS=1 \
  make test-recipe-pack-entries PLATFORM_GROUP=azure WORKSPACE=default ENVIRONMENT=default
```

The Azure command uses the existing capacity preflight and needs the Azure
subscription, resource group, and credentials described below. It runs live
pack entry tests, not offline checks. The normal application deletion and
strict Azure inventory checks still apply. The nightly workflow uses
checkout-built Recipes; it does not require the new public Recipe tag.

Partial and malformed operator material must produce a failed/restarting certificate init container, a certificate-specific diagnostic, and no ready replicas in a fresh deployment. Tests verify the current Deployment generation and ReplicaSet/Pod ownership; a Pending Pod, image-pull error, or timeout is not certificate-failure evidence. Production retains the normal rollout/provider deadlines. The runner observes failures while deployment is in flight, repairs the test Secret, replaces only the failed Pod to reset backoff, and waits for the original operation to settle before cleanup or any recovery redeploy. It does not require `ProgressDeadlineExceeded` or a prompt Terraform CLI failure. Bicep reports resource submission rather than workload readiness, so its CLI success is never the readiness assertion.

The fixture target also requires Python 3 and OpenSSL. It executes the certificate-preparation scripts extracted from both Recipes and checks their parity, generated certificates, RSA/EC operator keys, malformed inputs, and private-key permissions. Release-candidate runs with pinned sources that predate the lifecycle script retain the legacy application test and explicitly report that transport coverage is unavailable.

Both drivers also test a failed update from a healthy `optional` database to requested `required` policy after corrupting the same operator Secret in place. The new Pod must fail certificate initialization while the original ready Pod remains the only ready Service endpoint. Service-addressed plaintext and verified-TLS SQL queries check both `pg_stat_ssl` and `inet_server_addr()` to attribute traffic to that old Pod, with UID, restart-count, readiness, and EndpointSlice checks around each query. The test reselects a ready client and copies its public CA before each probe because Bicep can replace the client during the failed update. It repairs the Secret, settles the original apply before any explicit `required` recovery deployment, and requires a healthy required-policy rollout with the old Pod removed. This bounded observation does not prove indefinite availability or live IPv6 connectivity.

Build all resource types and recipes at once:

```bash
make build
```

`make build`, `make list-recipes`, and `make generate-recipe-pack` use the same
`RECIPE_PLATFORM_FILTER` rule. Each comma-separated value matches the start of a
platform folder name, without regard to case. For example, `azure` selects
`azure`, `azure-aci`, and `azure-aks`; `AZURE, aws` also selects AWS recipes.
Spaces around values and empty values are ignored. An unset, empty, or
blank-only filter selects all platforms. The filter does not restrict Resource
Type builds. Recipe Pack generation can still produce duplicate resource type
keys if the selected platforms provide recipes for the same type.

Run the filter regression tests from the repository root with Bash, `make`,
and standard Unix tools. These tests use temporary fixtures and a stub build
command. They do not publish recipes or need a cluster:

```bash
make test-recipe-platform-filter
```

The expected final output is `Recipe platform filter tests passed`.

## Utility Commands

List available resource types:

```bash
make list-resource-types
```

List all recipes (Bicep and Terraform):

```bash
make list-recipes
```

## Creating Test Applications

For recipes to be tested via `make test-recipe` or `make test`, create a `test/app.bicep` file in your Resource Type directory:

```
Data/mySqlDatabases/
├── mySqlDatabases.yaml
├── README.md
├── recipes/
│   └── kubernetes/
│       ├── bicep/
│       │   └── kubernetes-mysql.bicep
│       └── terraform/
│           └── main.tf
└── test/
    └── app.bicep  # Test application
```

Example `test/app.bicep`:

```bicep
extension radius
extension mySqlDatabases

param environment string
param applicationName string = 'testapp'

resource app 'Applications.Core/applications@2023-10-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource mysql 'Radius.Data/mySqlDatabases@2025-08-01-preview' = {
  name: 'mysql'
  properties: {
    environment: environment
    application: app.id
  }
}
```

## Cleanup

All test apps must declare `applicationName` and use it for the application
resource name. The test runner passes the generated name to both the template
and the CLI, then uses that name for assertions and cleanup. Keep the default
name for manual use. Other required credentials must use a secure `password`
parameter; the runner generates its value. Usernames can have a test default.

Delete your test cluster when done:

```bash
make delete-radius-cluster
```

## Azure PostgreSQL test capacity

Azure Bicep CI and the nightly and release-candidate Azure pack tests select a PostgreSQL region
before they create the main resource group or configure the Azure provider.
The release-candidate workflow keeps the released source and pack pins. A pack
mapping that does not match the test tuple fails the PostgreSQL check.
The release-candidate workflow passes the original pinned test app to the shared
test helper, without first copying it to the runner's temporary directory.
For older release pins whose PostgreSQL test app fixes `size: 'S'`, the helper
creates a temporary parameterized test harness beside the source test app. This
keeps the same `bicepconfig.json` lookup and relative file paths. The runner
removes the temporary file on success or failure and does not change the source.
The harness lets the selected `S` or `M` reach the deployment without changing the pinned
resource type, recipe, pack, or test app. Unsupported test-app shapes fail before
deployment rather than silently testing the wrong size.

### Candidate settings and order

Set repository variable `RTC_AZURE_TEST_REGIONS` to a comma-separated list of
approved regions. It overrides all other region settings. If it is not set,
the workflows use `AZURE_LOCATION` (default `uksouth`), then
`AZURE_FALLBACK_LOCATION` (default `polandcentral`), then `japaneast`, then
`australiaeast`. The automatic default list is
`uksouth,polandcentral,japaneast,australiaeast`.
These two legacy settings are also repository variables. Scripts accept the same
names as environment variables. The selector's `RTC_AZURE_TEST_REGIONS` takes
precedence over positional regions. The separate Azure OpenAI workflow does not
use this list; it uses `AZURE_LOCATION`, or `westus3` when that is not set.

Every Azure pack test in the job uses the selected region, so each default
region must accept all `azure-aks` services, not only PostgreSQL. The defaults
come from live probes in the CI subscription on 2026-12-18. Each probe created
the pack's PostgreSQL and MySQL `Standard_B1ms` servers, Azure SQL `Basic`,
AI Search `basic`, Redis Enterprise `Balanced_B0`, Cosmos DB for MongoDB,
Event Hubs `Standard`, and Storage. The four defaults passed every service in
two separate rounds. Except for Redis Enterprise, each service finished in less
than six minutes. Redis Enterprise took 6 to 12 minutes in every region tested,
so its time did not rank regions. The defaults
are in four different geographies, so one regional capacity shortage cannot
block all candidates. The two regions nearest to the US-hosted runners come
first. The probes rejected these earlier defaults or likely alternatives:

| Region | Probe result in the CI subscription |
| ------ | ----------------------------------- |
| `eastus2` | Azure SQL provisioning restricted; AI Search `InsufficientResourcesAvailable` in nightly runs |
| `westus3` | PostgreSQL `Standard_B1ms` `SkuNotAvailable` |
| `centralus` | AI Search create took more than 20 minutes in one round |
| `westcentralus`, `southcentralus`, `swedencentral`, `austriaeast` | AI Search create took more than ten minutes; PostgreSQL also failed in the last three |
| `eastus`, `westus`, `westus2`, `northcentralus`, `northeurope`, `westeurope` | Azure SQL provisioning restricted |

Capacity changes over time. Before you add a region, confirm subscription
access, quota, policy, PostgreSQL 16, and the other `azure-aks` pack services.
The defaults are candidates, not a claim that every subscription can use them.

Duplicates are removed without changing order. At most four distinct regions
are allowed. An explicit one-region list prevents selection in another region.
The default produces four regions x two sizes, or eight candidate tuples.

Before it probes PostgreSQL in a region, the selector reads Azure SQL's
regional capabilities
(`Microsoft.Sql/locations/<region>/capabilities`). This read-only call reports
`Available` when the subscription can create SQL servers. When the subscription
is restricted in that region, it reports `Visible` with a provisioning
restriction reason. The selector trusts only the documented statuses:
`Available` and `Default` allow the region, and `Visible` and `Disabled` mark it
as restricted. It records a restricted region as `restricted` with error code
`SqlProvisioningRestricted` and does not allocate PostgreSQL there.
The result is cached for each region. `az rest` sends one request and does not
retry, so the selector retries a failed read twice, after 5 and then 10
seconds. A failed capability read after these retries, or any undocumented
status, is a `probe_error`, like other Azure configuration failures. The log
shows the status that Azure returned, or that no status came back. All read
attempts and waits share one limit: 60 seconds or the remaining preflight time,
whichever is less. The selector checks the deadline again before it starts a PostgreSQL probe. Azure AI Search has no
equivalent capacity API, so the default list relies on the probe results above.

Repository variable `RTC_POSTGRES_TEST_SIZES` defaults to `S,M`. Only `S` and
`M` are allowed; duplicates are removed. `S` maps to `Standard_B1ms`/`Burstable`;
`M` maps to `Standard_D2ds_v5`/`GeneralPurpose`. Try the first size in every
region before trying the next size. Thus the default order is all four `S`
candidates, then all four `M` candidates. Empty or malformed script settings,
unsafe region values, and excessive lists fail before Azure calls.

Probes use PostgreSQL 16, 32 GiB storage, no HA, no geo-redundant backup,
automatic zone placement, password and Entra authentication, and public
networking without a firewall rule. They do not disable TLS. The pack's public
size contract and production defaults do not change.

The probe reads `az postgres flexible-server list-skus --location <region>`
before allocation. Azure's capability catalog lists SKU names, vCores, memory,
and restrictions. It can support a CPU/memory ranking, but it does not report
the lowest price or reserve live capacity. Tests use only the existing `S` and
`M` recipe mappings. Selecting an arbitrary catalog SKU would require a
separate change to the recipe's inputs or size mapping.

### Workflow, recovery, and cleanup

Azure Bicep CI calls the same selector script within its approved validation
job. It uses the same region and size variables, 45-minute search budget,
15-minute probe-group cleanup budget, and ownership checks. The main group and
Azure provider use the selected region. The per-recipe runner checks the
selection's size, SKU, tier, and region before passing `postgresSize` to the
temporary test harness. A missing, invalid, or unsuccessful selection fails
the PostgreSQL test; it cannot pass by skipping deployment. A fresh 30-minute
deadline bounds deployment and the existing one-size recovery attempt.
CI opts in with `RTC_POSTGRES_RECIPE_SELECTION_FILE`. Other per-recipe runs
keep their existing behavior and do not consume the pack-entry phase's selection
deadline. Other recipe failures keep their failure status.

After application cleanup, the shared test helper checks Azure resource IDs
up to six times, with ten seconds between checks. Azure inventory can briefly
show a resource after deletion completes. The helper must confirm that no new
IDs remain before it passes the test or tries another size. An inventory error
fails at once. IDs that remain after the final check also fail the test and are
reported in the log. The helper does not delete untracked resources.

Nightly and release-candidate generated Bicep recipe tests also set
`RTC_POSTGRES_RECIPE_SELECTION_FILE`. Both test paths validate the probe-selected
region, size, SKU, and tier. The selection record does not start a deployment
deadline while cluster setup or unrelated tests run. Pack-entry tests use their
step deadline; generated-recipe tests start a fresh 30-minute work deadline.
An explicit deadline in a selection record is still enforced.

The test log and `azure-test-diagnostics/postgres-test-events.jsonl` record
`probe-selection-validated`, `mapped-deployment-request`, and `deployment-result`
events. Each event includes the phase, region, logical size, SKU, tier, timestamp,
and attempt. Result events include the test helper's return status
(`0` for success, `42` for a confirmed capacity failure after cleanup).
Mapped requests describe the size passed to the test harness and its validated
recipe mapping, not an observed Azure PUT. Failure snapshots in `azure.json`
also include the SKU name and tier of PostgreSQL servers returned by Azure.
These are later resource-group snapshots, not proof of an individual request.
A rejected create can leave no server to inspect. Neither record includes
passwords, recipe context, or raw deployment parameters.

CI keeps the sanitized selection record in `azure-test-diagnostics` and adds
the attempt table to the job summary. The job limit is 150 minutes to include
the search, normal tests, and owned-group cleanup. Each matrix job uses a
separate `ci-bicep` or `ci-terraform` group prefix. An independent cleanup job
uses the same contributor approval gate and reviewed source SHA. It retries
owned-group cleanup even after a validation timeout. The Terraform matrix
does not run PostgreSQL selection because it has no Azure PostgreSQL recipe.

The nightly and release-candidate callers first create deterministic main and
probe group names plus one 128-bit owner token. They then call
`.github/workflows/azure-postgres-preflight.yaml` as a reusable job. The job
returns typed status, location, size, SKU, tier, probe group, and sanitized
attempt records.

The preflight creates every candidate server in the exact disposable probe
group. It does not delete servers individually. It deletes the complete group
after selection and confirms deletion. GNU `timeout` bounds Azure CLI commands,
but stopping the CLI does not cancel the provider request. A late server create
therefore remains inside the owned probe group. The existing unconditional
cleanup job independently retries deletion after the caller jobs finish.

`capacity_exhausted`, `unsupported`, and `restricted` are candidate outcomes.
The selector continues when it receives them. A mixture of unsupported and
restricted candidates reports `catalog_unavailable`, not capacity exhaustion.
Malformed catalog data, authentication or configuration failures, command
timeouts, and unconfirmed group cleanup report `probe_error` and stop the Azure
test path. Safe no-selection results allow unrelated Azure tests to continue,
but the PostgreSQL phase is skipped and reported as failed. Those tests use the
first candidate region that accepts Azure SQL. If no candidate accepts Azure
SQL, the selector fails, so the preflight job fails and no Azure tests start.

The preflight job has a 65-minute limit: 45 minutes for candidate work, up to
15 minutes for group deletion, and five minutes for job setup and reporting.
The main Azure test job keeps its 330-minute limit. After a successful
selection, the caller gives the real
PostgreSQL deployment and same-region recovery a fresh 45-minute deadline. If
the real deployment returns only a structured capacity error, cleanup succeeds,
and Azure inventory confirms that no new resources remain, the entry runner can
retry once with the other approved size in the same region. It does not retry
other failures and never changes region after the main group exists.

Nightly Azure pack-entry tests then run in two separate 60-minute steps.
The `data-ai` phase runs `Data/` and `AI/` entries except PostgreSQL. The
`remaining` phase runs every other category, including storage, messaging,
compute, and secrets. Each step sets its own deadline and retains six minutes
for diagnostics and cleanup. Slow database tests cannot consume the next
step's deployment budget. Entries from different packs remain separate tests,
even when they have the same resource type. A failed or skipped phase fails the
final job report; the next phase still runs after an entry failure. The
330-minute job limit, PostgreSQL budget, generated-recipe budgets, and separate
ACI coverage do not change. The two steps can use up to 120 minutes combined,
instead of sharing one 60-minute limit; the job limit can still stop later
work if several phases reach their limits.

The sanitized preflight record is uploaded as a workflow artifact and rendered
as a job-summary table. It contains no credentials or raw provider messages.
More candidates can improve reliability, but a successful probe does not
reserve capacity for deployment.

For example, after checking access and service support for `centralus`, constrain
the next nightly run to that region and test the existing `M` mapping first:

```bash
gh variable set RTC_AZURE_TEST_REGIONS --body centralus
gh variable set RTC_POSTGRES_TEST_SIZES --body M,S
gh workflow run nightly-recipe-pack-tests.yaml -f version=edge
```

These are persistent repository settings. Restore or remove them after the run
if they were only for diagnosis. Inspect the summary and diagnostics rather than
treating a probe as a passing deployment test.

Offline fixtures need Bash, Node.js, `jq`, and GNU `timeout`:

```bash
make test-recipe-pack-entries-unit
```

## Azure CLI login renewal in CI

Azure validation, nightly tests, and release candidate tests install
`azure-cli-with-refresh.sh` after `azure/login`. The wrapper requests a fresh
GitHub OIDC assertion and logs in again before an Azure CLI call when the last
login is at least four minutes old. A file lock prevents concurrent callers
from renewing the same login at once. It also sets the test subscription.
This covers capacity probes, lock checks, cleanup, and diagnostic child
processes throughout a long test step, not just between workflow steps.

The five-minute GitHub assertion is not an Azure access token. Cached access
tokens can work for about an hour, then fail when Azure CLI tries to exchange
the expired assertion. Renewing only at job start does not prevent that error.
The wrapper fails the command if renewal fails. It does not retry deployments
or change Radius pods' separate Azure workload identity.

## Azure lock inventory diagnostics

Recipe Pack entry tests compare Azure management locks before and after each
deployment with the lock IDs in the test application's Radius inventory.
A new, test-owned lock must be deleted before Radius application cleanup.
A lock ID recorded by Radius but absent from Azure is an inventory error,
not proof that the test identity lacks `Microsoft.Authorization/locks/delete`.
The test still fails and skips application deletion in that case.

On either lock failure, the test saves `locks.json` with the application name,
the two Azure lock lists, and the Radius lock ID list. It does not save raw
Radius resource properties or secrets. Download
`azure-test-diagnostics-nightly-azure` or `azure-test-diagnostics-rc-azure`.
Set `RTC_AZURE_DIAGNOSTICS_DIR` for local collection.

If the post-deploy Radius inventory request fails or returns malformed JSON,
the test fails and discards all lock IDs from that response. It does not delete
Azure locks without proof of ownership. If diagnostics are enabled, the test
attempts collection before cleanup unless it has already done so. A collection
failure is reported but does not stop cleanup. Fallback application deletion uses
`timeout --kill-after=5s 3m`, and cleanup of Kubernetes resources selected by
the test application's label is still attempted.
Run `bash .github/scripts/tests/test-azure-lock-inventory.sh` to check these
paths with offline fixtures, or `make test-recipe-pack-entries-unit` to run
the full Recipe Pack entry unit test suite.

Nightly and release candidate pod-log artifacts also include
`deployment-engine.log`, alongside Dynamic RP logs that record the resource
IDs returned by the Deployment Engine. These logs help identify conditional
resources that the engine skipped but still returned as output resources.
If no Deployment Engine pod is found, the file states that explicitly.

## Test failure diagnostics

Validation, nightly tests, and release candidate tests save diagnostics **before** they delete
a failed test app. Resource type and application name do not control whether logs
are collected. This applies to Azure, Kubernetes, and other platforms, for both
per-recipe tests and checked-in Recipe Pack tests. Deployment, assertion, and
cleanup failures all trigger collection. Cleanup-only failures trigger collection
after the failed cleanup attempt.
The collector does not retry a deployment or turn a failed test into a pass.
Successful attempts do not trigger collection. Failed attempts keep their logs
even if a later PostgreSQL capacity-recovery attempt succeeds. The validation, nightly, and release candidate
runtime jobs also collect a workflow-level snapshot after any failed step. This
includes build, setup, pack deployment, and PostgreSQL preflight failures that occur
before a test app deploys. Steps with `continue-on-error` are checked by their
original outcome, so they cannot suppress collection. PostgreSQL selection details
remain in `postgres-selection.json`.

Download `azure-test-diagnostics-bicep` from Azure validation, or
`azure-test-diagnostics-nightly-azure` from the nightly run. Each failure has a
separate directory with `azure.json` and `collector-status.txt`. There is no
artifact when no test attempt or workflow stage fails. Azure Terraform validation uses
`azure-test-diagnostics-terraform`.
Release candidate tests use `azure-test-diagnostics-rc-azure`.
Kubernetes validation uses `test-diagnostics-bicep` or `test-diagnostics-terraform`.
The nightly and release candidate Kubernetes artifacts are
`test-diagnostics-nightly-kubernetes` and `test-diagnostics-rc-kubernetes`.
Non-Azure snapshots contain `radius.json` rather than `azure.json`.

Runtime jobs set `RTC_TEST_DIAGNOSTICS_DIR` to their artifact directory.
`RTC_AZURE_DIAGNOSTICS_DIR` remains a fallback for older workflows and local
commands. An explicit empty `RTC_TEST_DIAGNOSTICS_DIR` disables collection.
If neither variable is set, local runs do not collect diagnostics.
Azure context is optional for Radius logs: missing credentials, a missing resource
group, or a failed Azure account lookup cannot prevent cluster log collection.
Azure API reads run only with a valid Azure subscription and resource group.

In GitHub Actions, the Azure container test limits `rad deploy` to 15 minutes
and `rad app delete` to 3 minutes after a deployment or assertion failure,
with a further 5-second kill limit for each. App cleanup after a successful
test has no timeout.
This leaves time to collect evidence when provisioning stalls, instead of
waiting for the 30-minute job limit. A timeout remains a test failure.
Collection runs before app cleanup, and Kubernetes cleanup is still attempted.
The nightly and release candidate test steps also pass their absolute deadline
as `RTC_AZURE_TEST_STEP_DEADLINE_EPOCH`. Each Azure deployment must stop at least
six minutes before that deadline, or eighteen minutes for PostgreSQL capacity recovery
to preserve its twelve-minute application deletion budget and cleanup verification.
Assertions use the time left before the same
cutoff; they cannot use the diagnostics and cleanup reserve. Container tests retain their shorter
15-minute limit. PostgreSQL tests retain their shorter recovery deadline.
Other failure cleanup uses a three-minute application deletion limit and bounded
Kubernetes deletion requests. PostgreSQL recovery waits for Kubernetes cleanup
and blocks recovery if deletion fails. A test cannot start a deployment after the
reserved part of the step budget begins. This lets a stalled MongoDB deployment
reach the collector instead of waiting for the workflow to terminate the step.
These limits do not apply to local runs or non-Azure tests.
They do not cancel an Azure operation or fix the cause of a provider
stall; the workflow still performs its final resource-group cleanup.

The JSON file contains an allowlist of resource IDs, provisioning states, container image references, container states, event names/counts/timestamps, subnet, NAT, NSG and route-table links, custom DNS server IP addresses, and Activity Log operation/status/correlation/request IDs when Azure returns them. This is a snapshot of the test's dedicated resource group, not proof that every resource belongs to the failed app. It includes NGroups, container group profiles, standard container groups, VNets, NAT gateways, load balancers, and public IP resource states. Network links are kept only when they point into that resource group. The summary prints `not returned or outside the resource group` when Azure returns no link or the link points to another resource group. These are configured links, not effective NSG rules, routes, DNS results, or a connectivity test from ACI.

Each Azure resource snapshot, Activity Log snapshot and Kubernetes log snapshot also has a `summary.txt` file. It lists the error codes from all saved sources: Activity Log records, Radius log records, and Cosmos operation snapshots. For Azure, it also lists each resource's provisioning state, resource state, and container-group instance state. Under each container group, it lists the current and previous state and the restart count of each container. A group can show `provisioning=Succeeded` while a container is still `Waiting` for its image. The summary then lists network links and a timestamped Activity Log timeline with correlation and service-request IDs when available. It shows failed reads and truncation without copying raw error messages. Truncation includes container lists and event lists that the collector cut, with the resource ID and container name. These nested truncations also make the collector return exit code 1. Read the collector status as well: a stopped collector can leave a partial summary. An ARM or Radius HTTP status is not the registry's HTTP status. The summary does not infer a registry root cause from these statuses or from an empty log.

After an ACI workflow failure, the worker takes one more Activity Log snapshot after its existing resource-group cleanup attempt. A failed test, pack deployment, or later workflow step starts this snapshot. The step runs when the workflow recorded the start timestamp, which it writes before `az group create`. Thus a failed or timed-out group create also gets a snapshot. The separate artifact is `azure-test-diagnostics-aci-delayed`, with `activity.json`, `summary.txt`, and `collector-status.txt`. The step writes `collector-status.txt` before it starts the collector, and replaces it with the result when the collector stops. If the step limit stops the collector, the file says that collection did not finish. The step returns the collector's exit status. Its query starts at resource-group creation and ends when this later snapshot starts. It can read events for a deleted group without the Kubernetes cluster. It keeps events for the resource group itself, such as the group delete, and events for resources in the group. It has the same collection bounds and a two-minute workflow step limit. Collection errors remain visible, and the original test failure remains a failure. This step does not delay cleanup, add a sleep, retry a deployment, or run after cancellation. It is not guaranteed to capture all delayed events. It uses the existing Azure login and does not add permissions or enable paid diagnostic settings.

For every Azure failure, the collector saves a resource-group inventory and
OpenAI account, model deployment, Cosmos DB account, MongoDB database, and
PostgreSQL server states. Activity Log records also include structured error
codes, but not provider error messages. These provider-specific reads add detail;
they are not an application or resource-type filter.

When an Azure deployment command returns an error, the test helper also saves
`deployment-error-*/deployment-error.json` before it removes the temporary CLI
transcript. This report contains the app name, deployment start and capture times,
CLI trace IDs, and scoped ACI `RegistryErrorResponse` codes and error-target UUIDs.
The targets come from structured error fields, not free-text messages.
Use the app name and start time to match this report to the resource snapshot.
Qualified error codes, such as `AzureContainerInstance/RegistryErrorResponse`,
are also retained in filtered component logs and Activity Log records.

This capture requires `AZURE_SUBSCRIPTION_ID` and `AZURE_RESOURCE_GROUP`, in
addition to an enabled diagnostic output directory. It makes no cloud requests.
It reads at most 2 MiB of the transcript, keeps at most 20 records and targets
per resource, and has a five-second limit with a further five-second kill limit.
`truncated` and `transcriptTruncated` identify incomplete evidence. An empty
`errors` list means no matching structured ACI registry error was captured;
it does not prove that no registry error occurred. Capture errors are reported
without changing the deployment exit status, retry rules, or cleanup.
This is evidence capture, not a fix for the ACI failure.
If the outer deployment deadline kills the command, this report may be absent.
The existing resource and log snapshots still run before cleanup.

The `radiusLogs` field contains filtered records from the deployment engine,
Dynamic RP, Applications RP, and UCP pods, including each discovered replica.
The collector reads these before Azure resource API calls and failed-test cleanup.
Records include timestamps, trace/span IDs,
logger names, operation names, recipe references, terminal-state markers, HTTP phases and methods, request
hosts/paths, response status codes, and elapsed times when the component emits
them. Image references and image IDs identify the running component builds.
Request queries, headers, bodies, and free-text log messages are not saved.
The one subscription-scoped path exception is the Cosmos DB
`Microsoft.DocumentDB/locations/<region>/operationsStatus/<UUID>` endpoint
in the selected Azure subscription.
Each pod log read has at most 2,000 records and a 512 KiB limit.
`tailOnly` and `omitted` identify a bounded, filtered snapshot, not a complete log.
Log rotation or a pod restart can remove earlier records before collection.
Workflow snapshots use a six-hour lookback to include setup and preflight activity.
Their collection limits remain the same as per-test snapshots. If setup failed
before the cluster was ready, the report records the failed collection attempt
instead of claiming that logs are complete.

For MongoDB account polling, `cosmosOperations` records up to four unique
operation paths observed in deployment-engine GET logs since deployment began.
The collector makes one GET per path with API version `2025-04-15`, within the
existing request and time budgets, after the other Azure reads. It reads only
paths in the selected subscription and a region with a Cosmos account in the
test resource-group inventory. It does not follow logged queries, headers, or
provider response links. Denied requests, missing states, and unknown states
are reported in `errors`. A read that fails has `responseAvailable: false`;
an absent state stays null, not `Succeeded`.

Each snapshot saves only recognized operation `status` and
`properties.provisioningState`, structured error codes, the operation UUID,
trace/span IDs, observation and collection times, and candidate account IDs.
It never saves response bodies, keys, connection strings, or credentials.
The path is subscription-scoped. A region match does **not** prove that the
operation belongs to a candidate account or the failed app. Use trace IDs
and the original account request to check that link. Log limits can remove
the initial request or all poll records.

This is diagnostic evidence, not a polling fix. HTTP 200 can contain a pending
operation state, including Cosmos DB `Enqueued` and `Dequeued` states.
Account provisioning success is not proof that the async
operation endpoint returned success. A collector GET is a later snapshot,
not the response that the engine received. The initial `Azure-AsyncOperation`
or `Location` header and the engine's poll-body interpretation still require
engine-side evidence. Do not change timeouts or retry the deployment to hide
this gap.

For an OpenAI provisioning conflict, compare account and model-deployment
Activity Log timestamps and statuses, then use trace IDs and request paths to
find the matching engine and Radius records. A successful account operation
followed by a rejected child operation differs from a child request sent while
account creation is still running. These records help locate the fault; they
do not assume that Bicep, the engine, Radius, or Azure is responsible.

The `2024-11-01-preview` API has no NGroups child-list endpoint or NGroup
instance view. Standard container-group reads can return instance-view events,
but might not expose NGroups-managed children. The collector reports empty
collections and missing instance views. Activity Log records can arrive late.
Their absence does not prove that an operation did not occur. Direct provider
operations do not require an Azure ARM deployment record.

The collector does **not** save raw resource JSON, CLI stderr, free-text event messages, detailed status text, container commands or logs, environment values, tags, credentials, or deployment parameters/outputs. It does not enable CLI debug output. Thus original PUT/poll response headers, registry HTTP responses, and free-text image-pull detail remain unavailable. Use the saved resource IDs, timestamps, and correlation IDs for a provider investigation. These diagnostics do not establish or fix the cause of a registry failure. To show these missing details to end users, the deployment engine must capture safe original response metadata and expose it through Radius. That change is outside this repository. Do not copy raw HTTP headers or enable provider logs with credentials to fill this gap.

Azure resource collection uses only GET requests, scoped to the configured subscription and test resource group. For local runs without `AZURE_SUBSCRIPTION_ID`, the collector first reads the selected account ID with `az account show --query id`. It does not list accounts or read credentials. That lookup uses the same time and request budget. Each request has a 10-second limit and a 2 MiB response limit. Each collection has a shared 90-second budget and at most 24 Azure and Kubernetes requests. The shell stops the collector after 100 seconds, with a further 5-second kill limit. Resource lists keep only the first page and at most 20 items. Activity Log reads at most four pages within the same request and time budgets. The collector reads container-group instance views first, because their container events are the most direct image-pull evidence. The earlier Kubernetes, resource inventory, resource list and child-resource reads keep two requests and two 10-second request limits. Reads before the container-group list keep one more request and request limit for that list. Thus slow earlier reads cannot prevent the container-group list, one instance view and the first Activity Log page. The instance views keep one request and one 10-second request limit for the first Activity Log page, so slow instance-view reads cannot use all of the time budget. The Activity Log can then use any requests and time that remain. Each continuation must use the same Azure host, path, subscription, API version, time filter, and field selection. Path letter case can differ. Azure returns the full original query plus `$skipToken`; the collector accepts that parameter name in any letter case. It appends only the continuation token, with its parameter name and encoding as Azure sent them, to its original query. Tokens can contain letters, digits, `%` escapes, and the characters `. _ ~ + / = ; : -`. The collector rejects changed scope, unknown query fields, other token characters, credentials, fragments, and repeated tokens. It compares decoded tokens, so a repeated token with a different encoding is also rejected. Tokens are not saved. For Activity Log, the collector selects from all events in those bounded responses, not just the first 20 events. The query covers the test resource group from deployment start through snapshot start. It requests only the fields used for diagnostics, without the unsupported `$top` query parameter. It gives priority to records with structured error codes or Failed/Canceled status. It keeps the newest record for each distinct resource, operation, status, substatus, and error-code set before it fills the remaining slots with repeats. The selected records are saved in timestamp order, newest first. An older failure in any returned page can thus survive newer cleanup progress and repeated retries. Events beyond the page or request limit remain unavailable. Partial results are saved after each request. `errors`, `truncations`, and `collector-status.txt` report failed API calls, invalid responses, and bounds. Missing permissions and unsupported APIs produce a failed-call entry with the CLI exit code. Raw provider errors are withheld to prevent secret exposure, so the artifact cannot distinguish those two causes. `collections` records the number of returned and retained events and pages read. Activity Log truncation remains explicit when a next page could not be read or the responses exceed 20 events. The collector still returns exit code 1 for any truncation: it does not claim complete evidence. If reads succeeded and only truncation remains, its message says `Failure diagnostics truncated`. Failed reads or invalid responses retain the `Failure diagnostics incomplete` message and exit code 1, even when the report also has truncations. A complete bounded response returns exit code 0.

For local tests, set `RTC_TEST_DIAGNOSTICS_DIR` to an output directory.
For Azure provider data, also set `AZURE_RESOURCE_GROUP` to the dedicated test group. Set
`AZURE_SUBSCRIPTION_ID` to use a subscription other than the selected account's.
The per-recipe runner derives the platform from the recipe path. The pack test
driver derives it from `PLATFORM_GROUP`; for a direct invocation of
`test-recipe-pack-entry.sh`, also set `RTC_TEST_PLATFORM=azure`.
Collection requires Node.js, kubectl, and GNU `timeout`. Azure provider data also
requires Azure CLI with an existing login.
It does not change permissions. In CI, its Azure CLI calls use the same login
renewal wrapper as the tests. Missing tools are reported and cleanup still runs.

Run offline checks on Linux with Node.js, Bash, Python 3, `jq`, and GNU coreutils. No Azure login is needed:

```bash
node --test .github/scripts/tests/test-azure-test-diagnostics.js
bash .github/scripts/tests/test-azure-diagnostics-integration.sh
bash .github/scripts/tests/test-aci-quota-recovery.sh
make test-recipe-pack-entries-unit
```

The focused checks cover allowed fields, secret exclusion, read-only scope,
API errors, time and size limits, collection before cleanup, unchanged failure
status, and unchanged non-Azure behavior. Run them repeatedly to check the
diagnostic code; this does not measure or validate an ACI flake fix.

## Manual Testing (Advanced)

If you prefer manual testing or need to test externally-published recipes:

### Add a Recipe to a Recipe Pack Manually

Write a Recipe Pack that points to your recipe. Use this for a recipe that is
published outside the test cluster.

**Bicep Recipe:**

```bicep
extension radius

resource mypack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'mypack'
  location: 'global'
  properties: {
    recipes: {
      'Radius.Data/mySqlDatabases': {
        kind: 'bicep'
        source: 'reciperegistry:5000/recipes/mysql/kubernetes:latest'
        plainHttp: true
      }
    }
  }
}
```

**Terraform Recipe:**

```bicep
extension radius

resource mypack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'mypack'
  location: 'global'
  properties: {
    recipes: {
      'Radius.Security/secrets': {
        kind: 'terraform'
        source: 'http://tf-module-server.radius-test-tf-module-server.svc.cluster.local/secrets-kubernetes.zip'
      }
    }
  }
}
```

Deploy the pack and attach it to the Environment:

```bash
make deploy-recipe-pack BICEP_FILE=mypack.bicep
make update-env-recipe-pack RECIPE_PACK_NAME=mypack
```

### Deploy and Test

```bash
rad deploy test/app.bicep -p environment=default
```

### Cleanup

```bash
rad app delete testapp --yes
```

## Common Workflows

### Complete Workflow for a New Resource Type

```bash
# 1. Create directory structure
mkdir -p Data/newResource/recipes/kubernetes/{bicep,terraform}
mkdir -p Data/newResource/test

# 2. Create and edit resource type definition
# Edit Data/newResource/newResource.yaml

# 3. Build and validate the resource type
make build-resource-type TYPE_FOLDER=Data/newResource

# 4. Create recipes (Bicep or Terraform)
# Edit Data/newResource/recipes/kubernetes/bicep/*.bicep

# 5. Build the recipe
make build-bicep-recipe RECIPE_PATH=Data/newResource/recipes/kubernetes/bicep

# 6. Create test application
# Edit Data/newResource/test/app.bicep

# 7. Add the recipes to a Recipe Pack and attach it to the Environment
RECIPE_PLATFORM_FILTER=kubernetes make generate-recipe-pack PACK_NAME=biceprecipepack OUTPUT_FILE=recipe-pack-bicep.bicep
make deploy-recipe-pack BICEP_FILE=recipe-pack-bicep.bicep
make update-env-recipe-pack RECIPE_PACK_NAME=biceprecipepack

# 8. Test the recipe
make test-recipe RECIPE_PATH=Data/newResource/recipes/kubernetes/bicep

# 9. Test all recipes (if you have multiple)
make test
```

### Testing an Existing Resource Type

```bash
# Test all recipes in the repository
make test

# Test a specific recipe
make test-recipe RECIPE_PATH=Security/secrets/recipes/kubernetes/bicep
```

### Available Make Commands

```bash
# Environment setup
make install-radius-cli          # Install Radius CLI
make create-radius-cluster       # Create kind cluster with Radius
make delete-radius-cluster       # Delete test cluster

# Build commands
make build                                              # Build all resources
make build-resource-type TYPE_FOLDER=<path>            # Build single resource type
make build-bicep-recipe RECIPE_PATH=<path>             # Build Bicep recipe
make build-terraform-recipe RECIPE_PATH=<path>         # Build Terraform recipe

# Test commands
make test                          # Test all recipes
make test-recipe RECIPE_PATH=<path>  # Test single recipe

# Utility commands
make list-resource-types           # List resource type folders
make list-recipes                  # List all recipes
make help                          # Show all available commands
```

## Troubleshooting

### "Error: kubectl not found"

Install kubectl by following the [official installation guide](https://kubernetes.io/docs/tasks/tools/).

### "Error: cluster not found" or cluster connection issues

Create a new cluster:
```bash
make create-radius-cluster
```

Verify cluster is running:
```bash
kubectl cluster-info
rad env list
```

### Recipe not found during testing

Ensure you've built the recipe first:
```bash
make build-bicep-recipe RECIPE_PATH=<path>
# or
make build-terraform-recipe RECIPE_PATH=<path>
```

### Bicep extension not recognized

Make sure `bicepconfig.json` is updated:
```bash
make build-resource-type TYPE_FOLDER=<folder>
```

### Recipe Pack deployment fails

Ensure the recipe is built before you generate and deploy the Recipe Pack:
- **Bicep**: `make build-bicep-recipe RECIPE_PATH=<path>`
- **Terraform**: `make build-terraform-recipe RECIPE_PATH=<path>`

## Testing Recipe Packs

Recipe Packs (`recipe-packs/*/*.bicep`) are tested separately from individual
Recipes. See [Recipe Packs: How Recipe Packs are tested in CI](../../recipe-packs/README.md#how-recipe-packs-are-tested-in-ci)
for the three layers of checks (deploy, static mapping validation, and nightly
real-deployment tests) and the `make` targets for running them locally.

Run the checks that do not require a cluster before submitting a pack change:

```bash
make validate-recipe-packs
make validate-direct-module-mappings
make test-recipe-pack-entries-unit
```

Nightly tests first generate Bicep and Terraform packs and run every repository
recipe for the selected platform. They then activate each checked-in pack
before testing every entry that has a `test/app.bicep`. Entries without a test
application fail unless they are explicitly excluded. The current temporary
exclusion is `containerImages`; issue #398 tracks its enablement. A pack with
no runnable entries also fails. The tests use the values in each Resource
Type's test app; they do not test every enum value.

See [Recipe Pack source selection and format rules](../../recipe-packs/README.md#how-recipe-packs-are-tested-in-ci)
for how nightly uses checkout-built recipes and which source declarations it accepts.

To run the same pack tests locally after cluster and resource type setup:

```bash
RECIPE_PACK_USE_LOCAL_RECIPES=true \
  .github/scripts/deploy-all-checked-in-recipe-packs.sh azure default
make test-recipe-pack-entries PLATFORM_GROUP=azure WORKSPACE=default ENVIRONMENT=default
```

The static check validates Radius property references and enum comparison
literals, not the target module's parameter contract.

## Maturity Level Testing Requirements

- **Alpha**: Manual testing using `make test-recipe` is sufficient
- **Beta**: Automated testing with `test/app.bicep` files required for all recipes
- **Stable**: Full CI/CD integration (see [Contributing Tests](contributing-resource-types-tests.md))

## Testing Azure Recipes

Azure recipes require additional setup since they deploy resources to Azure.

### Prerequisites for Azure Recipes

Before testing Azure recipes, ensure you have:

- Azure CLI installed and authenticated (`az login`)
- An Azure subscription with appropriate permissions (Contributor role recommended)
- A service principal for Radius to use when deploying Azure resources

### Local Testing

#### 1. Create a Service Principal

Radius needs a service principal to deploy Azure resources. Create one with the Azure CLI:

```bash
az ad sp create-for-rbac --name "radius-test-sp" --role Contributor --scopes /subscriptions/<your-subscription-id>
```

This outputs credentials you'll need:
```json
{
  "appId": "<client-id>",
  "displayName": "radius-test-sp",
  "password": "<client-secret>",
  "tenant": "<tenant-id>"
}
```

#### 2. Set Up Azure Environment Variables

Export the required environment variables for Azure authentication and resource configuration:

```bash
# Azure authentication (from service principal output)
export AZURE_CLIENT_ID="<appId from above>"
export AZURE_CLIENT_SECRET="<password from above>"
export AZURE_TENANT_ID="<tenant from above>"
export AZURE_SUBSCRIPTION_ID="<your-subscription-id>"

# Azure resource configuration
export AZURE_LOCATION="westus3"  # or your preferred region
export AZURE_RESOURCE_GROUP="rrttest-local"  # unique name for testing
```

#### 3. Create an Azure Resource Group

```bash
az group create \
  --name "$AZURE_RESOURCE_GROUP" \
  --location "$AZURE_LOCATION" \
  --subscription "$AZURE_SUBSCRIPTION_ID"
```

#### 4. Create a Radius Cluster with Azure Provider

Azure recipes use **Azure Workload Identity** for authentication, which requires OIDC configuration. When `AZURE_TENANT_ID` is set, the cluster setup script automatically configures the KinD cluster with OIDC support and installs the Azure Workload Identity webhook.

Follow the [Azure Workload Identity documentation for self-managed clusters](https://azure.github.io/azure-workload-identity/docs/installation/self-managed-clusters.html) to set up OIDC.

Once OIDC is configured, set the `TEST_AZURE_OIDC_JSON` environment variable with your OIDC configuration:

```bash
export TEST_AZURE_OIDC_JSON='{
  "AZURE_OIDC_ISSUER": "https://your-oidc-issuer-url",
  "AZURE_OIDC_ISSUER_PUBLIC_KEY": "<base64-encoded-public-key>",
  "AZURE_OIDC_ISSUER_PRIVATE_KEY": "<base64-encoded-private-key>"
}'
```

**Create the cluster:**

```bash
# Install Radius CLI
make install-radius-cli

# Create kind cluster with OIDC support and Radius installed
# AZURE_TENANT_ID triggers OIDC/Workload Identity setup
make create-radius-cluster

# Configure the Azure cloud provider on the Environment created by cluster setup
AZURE_ENVIRONMENT_NAME=default make configure-azure-provider
```

#### 5. Build and Test Azure Recipes

```bash
# Build all Azure recipes
make build-azure-recipes

# Add Azure Bicep recipes to a Recipe Pack and attach it
RECIPE_PLATFORM_FILTER=azure make generate-recipe-pack PACK_NAME=azurebiceprecipepack OUTPUT_FILE=recipe-pack-azure-bicep.bicep
make deploy-recipe-pack BICEP_FILE=recipe-pack-azure-bicep.bicep
make update-env-recipe-pack RECIPE_PACK_NAME=azurebiceprecipepack ENVIRONMENT=default

# Test Azure Bicep recipes
RECIPE_PLATFORM_FILTER=azure make test ENVIRONMENT=default RECIPE_TYPE=bicep

# Add Azure Terraform recipes to a Recipe Pack and attach it
RECIPE_PLATFORM_FILTER=azure make generate-recipe-pack PACK_NAME=azureterraformrecipepack OUTPUT_FILE=recipe-pack-azure-terraform.bicep
make deploy-recipe-pack BICEP_FILE=recipe-pack-azure-terraform.bicep
make update-env-recipe-pack RECIPE_PACK_NAME=azureterraformrecipepack ENVIRONMENT=default

# Test Azure Terraform recipes
RECIPE_PLATFORM_FILTER=azure make test ENVIRONMENT=default RECIPE_TYPE=terraform
```

#### 6. Cleanup

```bash
# Clean up Azure resources created by recipes
make cleanup-azure-resources

# Delete the resource group
az group delete --name "$AZURE_RESOURCE_GROUP" --yes --no-wait

# Delete the local Kubernetes cluster
make delete-radius-cluster
```

### Required Environment Variables Reference

| Variable | Description | Example |
|----------|-------------|---------|
| `AZURE_CLIENT_ID` | Service principal application (client) ID | `12345678-1234-1234-1234-123456789012` |
| `AZURE_CLIENT_SECRET` | Service principal password/secret | `your-secret-value` |
| `AZURE_TENANT_ID` | Azure AD tenant ID | `12345678-1234-1234-1234-123456789012` |
| `AZURE_SUBSCRIPTION_ID` | Azure subscription ID | `12345678-1234-1234-1234-123456789012` |
| `AZURE_LOCATION` | Azure region for resources | `westus3`, `eastus`, `westeurope` |
| `AZURE_RESOURCE_GROUP` | Resource group name for test resources | `rrttest-local` |

### Azure Recipe Directory Structure

Azure recipes should follow this structure:

```
Data/mySqlDatabases/
├── mySqlDatabases.yaml
├── README.md
├── recipes/
│   ├── azure/
│   │   ├── bicep/
│   │   │   └── azure-mysql.bicep
│   │   └── terraform/
│   │       ├── main.tf
│   │       └── var.tf
│   └── kubernetes/
│       └── ...
└── test/
    └── app.bicep
```

### Troubleshooting Azure Recipe Tests

#### "ResourceGroupNotFound" Error

Ensure the resource group exists before running tests:
```bash
az group show --name "$AZURE_RESOURCE_GROUP"
```

If it doesn't exist, create it:
```bash
az group create --name "$AZURE_RESOURCE_GROUP" --location "$AZURE_LOCATION"
```

#### Azure Authentication Fails

Verify your environment variables are set correctly:
```bash
echo "Client ID: $AZURE_CLIENT_ID"
echo "Tenant ID: $AZURE_TENANT_ID"
echo "Subscription ID: $AZURE_SUBSCRIPTION_ID"
```

Test authentication with the Azure CLI:
```bash
az login --service-principal \
  --username "$AZURE_CLIENT_ID" \
  --password "$AZURE_CLIENT_SECRET" \
  --tenant "$AZURE_TENANT_ID"
```

#### Service Principal Permission Issues

Ensure your service principal has `Contributor` role on the subscription or resource group:
```bash
az role assignment create \
  --assignee "$AZURE_CLIENT_ID" \
  --role Contributor \
  --scope "/subscriptions/$AZURE_SUBSCRIPTION_ID"
```

#### Recipe Deployment Timeout

Azure resource provisioning can take longer than Kubernetes. If deployments time out:
- Check the Azure portal for deployment status
- Review Radius pod logs 
- Some Azure resources (e.g., databases) may take 10-20 minutes to provision
