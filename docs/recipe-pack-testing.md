# Plan: CI coverage for committed Recipe Packs (Issue #312)

## Managed Kubernetes deployment tests (AKS and EKS)

`managed-kubernetes-recipe-pack-tests.yaml` adds a manual, opt-in cloud test
path. Select `aks`, `eks`, or `both`. There is no Kubernetes version matrix
and no schedule. AKS uses its service default version. EKS uses the default
version of the pinned `eksctl` tool.

An offline job checks that every selected type has its schema and Kubernetes
Bicep and Terraform backends before the approval gate or cloud login. Runnable
types also need their existing test application. Missing prerequisites fail
without creating a billed cluster. The pack runner repeats the check before
it changes Kubernetes resources.

Each selected provider gets a **new cluster for that run**. The workflow does
not attach to an existing cluster. It installs the same Radius, Contour, Dapr,
and HPA permissions as the KinD path, then creates the existing `default`
workspace and `radius-recipe-validation` namespace. It checks managed node
provider IDs and a default StorageClass. The pack runner checks a run-owned
ConfigMap before it changes the cluster context's resources. EKS uses the EBS CSI add-on with an
IAM role and a `gp3` default class with `WaitForFirstConsumer` and `Delete`.
AKS uses its installed default class.

These are the generic **Kubernetes** recipes running on AKS or EKS. The
`azure-aks` and `aws-eks` packs provision cloud services and are not selected.
Blob/Azurite remains the Kubernetes object storage contract; these tests do
not substitute S3 or Azure Storage.

The test runner discovers the checked-in Kubernetes pack entries, publishes
their recipes from the checkout, and runs their existing `test/app.bicep`
applications through the shared pack-entry lifecycle. The Bicep pack keeps
its mappings; only repository-owned source locations and HTTP transport
change. A generated Terraform pack tests the same type set with the same
applications. Checked-in Terraform packs are also tested when present and
mapped to the `kubernetes` platform group. A missing Terraform backend fails
the run instead of reducing coverage.

The registry runs inside the cluster. The runner publishes through a local
port-forward; Radius reads recipes through cluster DNS. The existing
Terraform module server supplies the Terraform archives.

### Operator setup and approval

Configure these **repository** variables before dispatch:

| Variable | Purpose |
| --- | --- |
| `RTC_AKS_TESTS_ENABLED` | Set to `true` only after AKS approvals, trust, and budget are ready. |
| `RTC_AKS_TEST_REGION` | Azure region with quota for two `Standard_D4s_v5` nodes. |
| `RTC_EKS_TESTS_ENABLED` | Set to `true` only after EKS approvals, trust, and budget are ready. |
| `RTC_EKS_TEST_REGION` | AWS region with quota for two `m5.xlarge` nodes. |
| `AWS_ACCOUNT_ID` | Expected 12-digit AWS account ID. |

AKS uses the existing `azure` environment approval gate and the existing
`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, and `AZURE_SUBSCRIPTION_ID` secrets.
The Azure identity needs rights to create and delete the test resource group,
AKS cluster, managed identity, and managed node resources. It needs permission
to fetch the new cluster's admin credentials. No Radius Azure provider or
`TEST_AZURE_OIDC_JSON` is needed for these Kubernetes workloads.

EKS requires a protected `aws` environment and an `AWS_ROLE_TO_ASSUME` OIDC
role secret. Configure that role for a six-hour session. It needs the
permissions required by `eksctl` for EKS, managed node groups, CloudFormation,
VPC resources, IAM roles, OIDC, and the EBS CSI role. Cleanup also needs permission
to inspect and delete owned classic/v2 load balancers, inspect and delete tagged
EBS volumes, wait for volume deletion, and remove the owned EKS worker group
through the AWS API. Node roles need image pull access; CSI needs disk
create/delete access. No long-lived AWS access keys are used.

Set required reviewers and allowed deployment branches on both environments.
The separate approval job follows the existing Azure approval pattern. OIDC
uses the selected branch, not an environment subject. Restrict cloud trust
to this repository and approved refs. The test job runs the selected
checkout after approval; do not approve an untrusted ref. Environment-only
secrets are not passed from the separate gate: use repository secrets, as
the existing Azure validation path does.

Dispatch from the Actions page, or, after the workflow is available:

```bash
gh workflow run managed-kubernetes-recipe-pack-tests.yaml \
  --ref main -f provider=both -f version=edge
```

### Cleanup and coverage limits

Cloud resources use `rtc-<aks|eks>-<run-id>-<attempt>` names and an `rtc-owner`
tag containing the repository, run ID, and attempt. Setup refuses an existing
group or cluster stack. Cleanup checks the account and ownership tag before
deletion. Failed setup still enables cleanup once creation can start.
EKS cleanup removes load balancer Services and the test, Radius, and Dapr
namespaces while the CSI controller still runs. It waits for their PV deletion,
including a second PV list after namespace deletion. Kubernetes operations use
three bounded attempts within a ten-minute phase limit.

Before cluster deletion, an AWS recovery phase checks the account, root stack,
and cluster ownership again. It removes only load balancers in the owned
cluster's VPC with that cluster's exact `owned` tag. The EKS StorageClass tags
test disks with `rtc-owner`, `rtc-cluster`, and `rtc-test-volume=true`. Recovery
requires all three tags and waits for disk release before deletion. If test
disks remain attached, it verifies the worker group's run ownership and removes
that worker group through the AWS API first, without a Kubernetes drain.
It never force-detaches a disk. Node root disks are not selected by the test disk
tags.

The AWS phase has a 25-minute limit; root cluster deletion has a 20-minute limit.
Unknown ownership, failed AWS inventories, or remaining disks/load balancers
block root teardown with an error for operator recovery. A failed Kubernetes
phase still fails the job even when AWS recovery and root deletion succeed.
AKS cleanup waits for deletion of the owned resource group and cluster.
Cleanup failures fail the job.

Runner loss, forced cancellation, provider outages, or an expired credential
can prevent cleanup. Check the named resource group or `eksctl-<name>-cluster`
stack and its ownership tag. Recover with the cloud tools only after checking
the account, tag, node groups, load balancers, disks, and stacks. Never delete
an unrelated cluster or shared resource group.

`containerImages` is still skipped under #398. Managed-cluster SQL Server
tests are explicitly skipped: this lane does not grant operator license
consent. Kubernetes object storage uses its existing Secret lifecycle helper;
credential values are never Recipe Pack or Environment parameters.

The branch includes the recipe prerequisites from #512, #515, and #516 and the expanded default Bicep pack from #518. The checked-in pack now has 13 entries. Managed tests discover those entries without granting SQL Server license consent or enabling the excluded container image workload. The merged pack changes are not evidence that these cloud tests passed.

Offline checks use `make test-managed-kubernetes-unit` and the existing pack
script tests. They check ownership, failed creation, cleanup, source routing,
backend selection, failure handling, and explicit exclusions. **A passing
offline run does not prove a live AKS or EKS deployment.** No cloud deployment
is claimed until an approved workflow run succeeds.

## Problem

The checked-in Recipe Packs are the files users actually install:
`recipe-packs/kubernetes/default.bicep`, `recipe-packs/azure-aks/azure-aks.bicep`,
`recipe-packs/azure-aci/azure-aci.bicep`. Before this change, CI did not reliably
test these exact files, and testing was built ad hoc per pack rather than as
a reusable framework:

1. **The Kubernetes pack was not built/deployed in CI.** Only its static shape
   was checked (`validate-recipe-packs.sh`). The Azure packs (`azure-aks`,
   `azure-aci`) *were* deployed for real, but via two one-off, hand-written
   workflow steps (PR #316 / #292).
2. **No coverage of "direct-module" mappings** — entries that reference an
   AVM/third-party module directly in the pack, rather than a recipe published
   by this repository. Existing recipe-folder tests did not exercise these
   pack mappings. A wrong AVM parameter name, or a wrong conditional mapping
   (e.g. `tls` → `require_secure_transport`), could pass CI.

**User requirement:** build this as a general framework that works for every
pack we have today (Kubernetes, Azure AKS, Azure ACI) and keeps working when
packs are added later, in both the per-PR and nightly test paths — not three
separate hand-wired test paths.

## The Framework

One shared script, `.github/scripts/lib-recipe-packs.sh`, supplies discovery
helpers for the three testing layers. It answers three questions:

| Function | Answers |
| --- | --- |
| `rtc_list_recipe_packs` (from `lib-namespaces.sh`) | "What packs exist?" — scans directories under `recipe-packs/` for Bicep files |
| `rtc_recipe_pack_platform_group <pack>` | "What platform does this pack target?" — small lookup table (`kubernetes` → `kubernetes`, `azure-aks`/`azure-aci` → `azure`, `aws-eks` → `aws`); every new pack needs a mapping, and a new platform also needs CI jobs |
| `rtc_list_direct_module_types <pack>` | "Which entries reference external modules and have test apps?" — selects sources outside `ghcr.io/radius-project/` when the Resource Type has a `test/app.bicep`; it does not check for a recipe folder |
| `rtc_list_recipe_pack_types <pack>` | "Which Resource Types does this pack contain?" — lists every entry for full nightly coverage |

Each discovered pack must contain exactly one Bicep template. Missing platform
mappings and multiple templates fail the checks. Entries without test apps
are excluded from Layers 2 and 3.

Adding a pack on an existing platform needs a platform mapping, but no new
workflow step. New required pack parameters without defaults need test values
in `rtc_recipe_pack_param_value`. New direct-module entries need test apps
and any checks needed for their behavior.

Three testing layers use these shared helpers:

- **Layer 1 — "does the committed pack still deploy?"**
  New `.github/scripts/deploy-all-checked-in-recipe-packs.sh <platform-group>
  <environment>` finds packs for the requested platform group and
  deploys+associates each one (reusing the existing
  per-template parameter detection from `deploy-checked-in-azure-recipe-pack.sh`,
  generalized). This replaces the two hand-written Azure steps and adds the
  missing Kubernetes step, with one call per platform group:
  - `validate-resource-types.yaml` calls it with `kubernetes` (local KinD, no cloud resources).
  - `validate-azure-recipes.yaml` calls it with `azure` (real Azure resources,
    already gated by the existing approval flow for forks).
  These calls run in the Bicep jobs, after the build step.
  Deploying a pack does not test each resource mapping inside it.

- **Layer 2 — "are the direct-module property references valid?"** (every PR,
  no cloud cost)
  New `.github/scripts/validate-direct-module-mappings.sh` loops over every
  pack, calls `rtc_list_direct_module_types`, and for each hit:
  1. Collects `{{ ... }}` expressions in that entry's `parameters`/`outputs`.
  2. Confirms each referenced top-level `context.resource.properties.*`
     property is declared in that Resource Type's YAML schema
     (catches typos/renames with zero deployment).
  3. For properties with a declared `enum` (e.g. `tls: [required, optional]`),
     checks that a quoted value compared with `==` is an allowed value.
     Several enum values can share the same else branch.
  It does not evaluate if/else results or validate module parameter names,
  input types, or nested property paths. A reversed `tls` →
  `require_secure_transport` mapping needs a deployment test.
  This runs once, against every pack, regardless of platform. Entries are
  discovered, not hardcoded.

- **Layer 3 — "does every runnable pack entry work against real
  infrastructure?"** (nightly and manual runs, real cloud cost)
  New workflow with two fixed jobs: `kubernetes` and `azure`.
  For each platform group: bring up its environment; generate and test Bicep
  and Terraform packs for every repository recipe; run Layer 1's checked-in
  pack deploy script; then use `test-all-recipe-pack-entries.sh` to activate
  each pack before testing every entry that has `test/app.bicep`. A type in
  two packs is tested with each pack.
  For each entry, run
  `.github/scripts/test-recipe-pack-entry.sh <resource-type-path>
  <workspace> <environment>` to deploy that type's `test/app.bicep` for
  real and assert success (reusing shared deploy/assert logic refactored out
  of `test-recipe.sh` into a sourced library, so it works without needing a
  `recipes/<platform>/` folder to anchor on).
  MySQL runs with both TLS values and checks the server's
  `require_secure_transport` setting. This catches reversed TLS mappings that
  Layer 2 cannot detect.
  Explicit temporary exclusions are reported as skipped. Any other entry
  without a test app fails, as does a pack with no runnable entries, so
  nightly cannot silently lose coverage. The current exclusion is
  `containerImages`; issue #398 tracks its enablement.
  New entries with test apps are picked up automatically.

## Kubernetes cluster coverage

`make create-radius-cluster` calls `.github/scripts/create-cluster.sh`, which
creates a local KinD cluster. PR validation tests both Bicep and Terraform
recipes. The nightly and release-candidate workflows also use this cluster
setup for generated packs and checked-in pack entries.

The script does not pin a `kindest/node` image. It uses the installed KinD
version's default Kubernetes version, so there is no fixed Kubernetes version
or supported-version test matrix. Local runs use the same setup, but their
version can differ from GitHub Actions runners.

These workflows do not run the Kubernetes recipes on AKS or EKS. The
`azure-aks` pack name does not prove AKS cluster coverage: Azure tests also
start a local KinD cluster and add Azure provider credentials for cloud
resources. AWS pack registration and input checks do not prove EKS coverage.
Managed-cluster coverage and explicit Kubernetes version selection need
separate test work.

Pack registration and script fixtures are not workload tests. The
`containerImages` workload remains excluded under #398. SQL Server Kubernetes
workload tests require explicit operator license consent; a skipped test is
not proof that SQL Server works.

## Rollout

The implementation follows these steps:

1. Build `lib-recipe-packs.sh` (discovery + platform-group mapping +
   direct-module detection) and unit-test it directly, before anything else
   depends on it.
2. Build `deploy-all-checked-in-recipe-packs.sh`, wire it into both
   `validate-resource-types.yaml` (kubernetes) and `validate-azure-recipes.yaml`
   (azure), replacing the two hand-written Azure steps.
3. Build `validate-direct-module-mappings.sh` (Layer 2) and wire it into the
   existing cheap/local `validate-release-automation` job.
4. Refactor `test-recipe.sh`'s shared deploy/assert logic into a sourced
   library; build `test-recipe-pack-entry.sh` and its compatibility wrapper on
   top of it.
5. Build the nightly workflow (Layer 3), with Kubernetes and Azure jobs, reusing
   steps 2 and 4 through `test-all-recipe-pack-entries.sh`.
6. Update docs: `recipe-packs/README.md` (how to add a pack / how coverage
   works) and `docs/contributing/testing-resource-types-recipes.md`.
7. Add script-level tests for every new script under `.github/scripts/tests/`,
   matching existing conventions (e.g. `test-validate-recipe-packs.sh`), and
   run them in the PR workflow.

## What's Out of Scope

- Testing every possible property value, including every declared `enum`
  value. Deployment tests use the test app's values, with explicit checks
  for both MySQL TLS values.
- Cloud-resource packs outside the existing `azure` tests. The manual managed
  cluster lane above tests the `kubernetes` platform group on AKS and EKS, not
  the `aws` cloud-resource group.

## Open Questions / Risks

- The Layer 2 check uses text matching for the expression and schema formats
  used in `recipe-packs/**` today. It is not a full expression parser and may
  need changes as new expression shapes are added.
- Nightly Azure tests need `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`,
  `AZURE_SUBSCRIPTION_ID`, and `TEST_AZURE_OIDC_JSON`, plus Azure trust for the
  GitHub identity of the selected branch. Scheduled runs use the default
  branch; manual runs on other branches need matching trust. Secret presence
  alone does not verify login or a successful deployment.
