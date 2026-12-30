# Proposal: Azure Container Apps Recipe Pack

<!-- cspell:words Dariusz Porowski Tsai -->

**Status:** Proposal. The foundation change adds the test harness and this design. Deployable recipes follow in later pull requests.

Reference implementations (neither is merged; both are reused where they fit):

- **Dariusz Porowski's prototype:** branch `dariuszporowski-aca-phase-1a-recipe-pack`, draft PR "add experimental Azure Container Apps Recipe Pack" ([#610](https://github.com/radius-project/resource-types-contrib/pull/610)). It adds 49 files and about 8,000 lines under `experimental/azure-aca/`, and was validated by hand on Azure.
- **Will Tsai's earlier prototypes:** [`willtsai/.../add-azure-container-apps-recipes`](https://github.com/willtsai/radius-project-resource-types-contrib/tree/add-azure-container-apps-recipes). This branch contains a containers recipe (about 350 lines) and Dapr state store and secret store recipes. It already uses the standard `recipes/azure-aca/bicep` layout. **An early-access customer is running on these prototypes today from that feature branch.**

## 0. Product input (Will Tsai, PM) and how this plan responds

| Input | What it means for the plan |
| --- | --- |
| Writing the first ACA and Dapr recipes is fast. Reviews and operationalization to meet the `resource-types-contrib` bar take longer. | Front-load review. PR 0 commits this design doc so the contracts get agreed before code: pack parameters, ownership boundaries, the supported property subset and the test approach. Every PR must meet the repository bar (section 3, "Contribution bar"). Recipes stay generalized, with no ACA-specific properties in application definitions. |
| Use Will's earlier ACA and Dapr prototypes. | Use them alongside Dariusz's branch as a starting point for each recipe. Differences to settle are listed in D8 and D9. |
| An early-access customer can use recipes that are still in development on a feature branch. | Provide [early-access drops](#early-access-drops) so the customer can move off the year-old prototypes as soon as containers and Dapr work. |
| Docs should follow the new ACI layout. | PR E mirrors the ACI pages: a pack README like `recipe-packs/azure-aci/README.md`, a "How to deploy containers to Azure Container Apps" page under `management/container-platforms/aca/`, a row in the "Choose a container platform" table, and the ACA entry in "Configure AWS and Azure deployments". |
| Samples for testing ACA: Docker Voting (basic), the Radius Dapr sample, and Picture Analysis (an advanced customer sample). | Voting and Radius Dapr become **live end-to-end tests**: Voting in PR B (it needs a Radius secret for its PostgreSQL password), Radius Dapr in PR D. Picture Analysis stays a proof of concept with the early-access customer outside the repository (section 5). |

## 1. What changes compared with the branch

The branch is a self-contained prototype under `experimental/azure-aca/`. It has its own offline test suite (one 2,100-line `test.js`) and a custom live-test harness (`validation/live.js`). That harness needs a manually prepared Azure platform and has never run. This plan takes a different route:

1. **Move the pack into the repository's standard layout.** It currently lives in an experimental folder.
   - Recipes go to `<Namespace>/<type>/recipes/azure-aca/bicep/azure-aca-<type>.bicep`.
   - The pack goes to `recipe-packs/azure-aca/azure-aca.bicep`.
   - Build and discovery use the existing platform filter but require an exact `azure-aca` token for ACA. The `azure` filter retains its existing matches except for ACA, and publication is wired separately. A separate `azure-aca` platform folder is needed because the test harness treats one `recipes/<platform>/bicep` folder as one recipe, and `recipes/azure/bicep` already holds the ACI recipes.
2. **Use the repository's existing live-test framework, not a custom harness.** ACI already runs real Azure tests: per-PR after the approval gate, nightly, and on release candidates (`test-azure-aci.yaml`). ACA gets the same: a new resource group per run, a kind cluster with Radius, recipes published to the in-cluster registry, the pack deployed, and test apps deployed and checked. This end-to-end test lands with the first recipe and grows with each PR. No recipe merges without a live test.
3. **Ship one feature per PR.** Each PR adds a recipe or capability plus its offline tests, its live test and its docs.
4. **Hold back what isn't ready for production:**
   - native TCP delegation and the `appProtocol` schema change (they need an unreleased Radius)
   - the Blob binding type and the Picture Analysis sample
   - the operator-run `live.js` harness and its fixtures
   - the dated live-run notes in the README

   These are tracked in section 5.

## 2. Decisions needed before PR 0

| # | Decision | Options | Recommendation |
| --- | --- | --- | --- |
| D1 | Where the code lives | (a) Standard layout as above. (b) Keep `experimental/azure-aca/` and harden it there. | **(a).** Production packs live in `recipe-packs/`, and release tooling already discovers them. |
| D2 | Secrets and volumes recipes | (a) ACA-specific recipes in `recipes/azure-aca/`. (b) Reuse the existing Azure recipes (`azure-keyvault-secrets.bicep`, `azure-file-volumes.bicep`). | **(a) for now.** The existing secrets recipe is built for ACI: one vault named after the resource, an Administrator role, and no reader identity. ACA needs a reader identity and versionless URLs, and it must block renaming keys. Converging the two can be a follow-up. |
| D3 | Shared test apps | The shared `Compute/containers/test/app.bicep` sets `workingDir`. The shared `Compute/routes/test/app.bicep` sets `hostnames`. The ACA recipes reject both. (a) Let the harness use a per-platform test app (`test/azure-aca/app.bicep`) when one exists. (b) Make ACA ignore the unsupported fields and log a warning. (c) Make the shared apps portable. | **(a) now and (c) in PR E.** Rejecting unsupported fields is safer than silently ignoring them. Portability then becomes an explicit, tested goal. |
| D4 | ACA environment in CI | (a) Create one per run in that run's resource group. (b) Use one long-lived shared environment. | **(a).** It matches how ACI works, avoids state left over from earlier runs, and an idle Consumption environment costs almost nothing. Creating it adds about 3–5 minutes. |
| D5 | Dapr backing services in CI | Azure Managed Redis is slow and costly to create per run. Key Vault and Service Bus are fast. | Create Key Vault and Service Bus per run. Use a **pre-provisioned, shared Managed Redis** in the test subscription, and run Dapr live tests **nightly** plus on PRs that touch Dapr. |
| D6 | Publishing before GA | Three separate mechanisms are involved. **Folder discovery**: once PR 0 merges, the test harness finds `recipes/azure-aca/bicep` folders, which only affects test runs. **OCI publishing**: `publish-bicep-recipes.yaml` lists each non-Kubernetes recipe file and its registry explicitly, so nothing is published under `ghcr.io/radius-project/azure-aca-recipes/*` until a PR adds those steps. **Pack release**: release tooling picks up every pack in `recipe-packs/`, so merging `recipe-packs/azure-aca/` makes the pack part of the next release. | PR A adds the checked-in pack file and the publisher steps for its recipes. D6 decides only pack release selection: ask the release owners whether the pack may ship as "preview" in the next release, or whether release selection should skip it until PR E. |
| D7 | What happens to #610 | Close it or keep it as a reference. | Keep it as a **reference draft** and link it from each PR. Never merge it. |
| D8 | Pack parameter names and defaults | Will's prototype uses `containerAppsEnvironmentId` and an `ingressExternal` flag. Dariusz's uses `acaEnvironmentId` and keeps ingress internal by default, with HTTP routes as the opt-in way to expose an app. | Settle in the PR 0 design review. Recommendation: Dariusz's model, which is internal by default with exposure through routes, because that is safer and keeps exposure in the application model. Use **one** name for the environment parameter and document how to migrate for the early-access customer. |
| D9 | Who owns the Dapr state store's Redis | (a) Will's approach: the recipe **creates** its own Redis, so it is self-contained, but slow and costly per resource. (b) Dariusz's approach: the recipe **binds to an existing** Azure Managed Redis that the platform team supplies through pack parameters. | Decide in review. (a) fits how other Azure recipes in this repo provision their backing service. (b) suits shared, governed platforms. Either way, use Azure Managed Redis rather than classic Azure Cache for Redis for new work, and size D5 to match. |

## 3. PR sequence

The work ships as **6 stacked PRs** (0 and A–E). PR 0 changes only the shared test scripts and adds this design doc. Each later PR adds complete features together with offline tests, a live Azure test and docs.

| PR | Content | Live e2e added |
| --- | --- | --- |
| **0. Harness + design doc** | This plan as `docs/design/2026-12-azure-aca-recipe-pack.md`. Shared test scripts recognize `azure-aca` recipes. | None (offline only) |
| **A. Core** | Containers recipe, ACA pack, live e2e workflow, HTTP routes | Containers, routes |
| **B. Secrets and volumes** | Key Vault secrets and Azure Files volumes, wired into containers | Secret value served, data persists, **Docker Voting** |
| **C. Container extras** | Autoscaling and scale to zero, init containers, private registry images | Wake from zero, init order, private pull |
| **D. Dapr** | Sidecar, state store, secret store, configuration store, pub/sub | Dapr components, **Radius Dapr sample** |
| **E. Docs and portability** | Pack README, docs pages in the ACI layout, nightly samples job, Kubernetes vs ACA comparison | Nightly samples, portability |

**PR D can come before PR C** if the early-access customer needs Dapr sooner; D only depends on A.

### Contribution bar (every PR)

From `docs/contributing/` and `recipe-packs/README.md`:

- Recipes go at `<Namespace>/<type>/recipes/azure-aca/bicep/`, and each Resource Type README gets its platform-engineer section: recipes, input and output properties, and usage.
- Globally unique Azure names use `context.azure.resourceNameHash`.
- The pack is one `Radius.Core/recipePacks` resource, and `make validate-recipe-packs` passes. In-repo recipes are added to `publish-bicep-recipes.yaml`. `azure-aca` is added to the `recipe_pack` choice in `release-recipe-pack.yaml` **only when we agree to release it** (D6).
- No ACA-only fields in application definitions. A property the platform can't support is rejected with a clear error, and the README lists it.
- Radius applies a resource's `recipe.parameters` on top of the pack's parameters. Each recipe rejects an override of any parameter the pack sets, so every new pack parameter must be added to that recipe's protected list (`packParameters`) with an offline test.
- Offline tests (compile, snapshot of the ARM output for sample inputs, invalid inputs rejected) in `make test-azure-aca`, split per recipe.
- A live test that checks a healthy revision and a real response, not just that `rad deploy` succeeded.
- The live test **deletes everything it creates** and proves it (section 4.4). A PR that creates a new kind of Azure resource must show how it is removed, including anything that outlives its resource group (for example soft-deleted Key Vaults).

### Early-access drops

The early-access customer can use recipes from a feature branch without waiting for merges. After PR A is ready, and again after PRs B, C and D, publish the branch's recipes to a non-official dev registry. Provide a pack file pinned to the branch commit with matching image digests, the supported features, migration notes for Will's prototypes (D8 and D9), and rollback instructions.

## 4. Manual testing

### 4.1 One-time setup (reused by PRs A–E)

Run in your own subscription. The names below are examples; change any that clash with resources in your subscription. Everything lives in one resource group, so cleanup is one command.

```bash
# 1. Azure basics
export AZURE_SUBSCRIPTION_ID='<sub>' AZURE_TENANT_ID='<tenant>' AZURE_LOCATION=westus2
export AZURE_RESOURCE_GROUP=aca-test-rg
az account set -s "$AZURE_SUBSCRIPTION_ID"
az provider register -n Microsoft.App --wait
az group create -n "$AZURE_RESOURCE_GROUP" -l "$AZURE_LOCATION"

# 2. ACA environment (Consumption, ~3-5 min)
AZURE_ACA_ENVIRONMENT_ID=$(bash .github/scripts/aca-environment.sh create)
export AZURE_ACA_ENVIRONMENT_ID

# 3. Service principal Radius deploys with
az ad sp create-for-rbac -n aca-test-radius --role Contributor \
  --scopes "/subscriptions/$AZURE_SUBSCRIPTION_ID/resourceGroups/$AZURE_RESOURCE_GROUP"
#    -> note appId and password
az role assignment create --assignee '<appId>' --role "User Access Administrator" \
  --scope "/subscriptions/$AZURE_SUBSCRIPTION_ID/resourceGroups/$AZURE_RESOURCE_GROUP"

# 4. Local Radius on kind, with the in-cluster recipe registry (same as CI)
make install-radius-cli RAD_VERSION=edge
make create-radius-cluster
rad env update default --azure-subscription-id "$AZURE_SUBSCRIPTION_ID" --azure-resource-group "$AZURE_RESOURCE_GROUP"
rad credential register azure sp --client-id '<appId>' --client-secret '<password>' --tenant-id "$AZURE_TENANT_ID"
```

**Check:** `az containerapp env show -n aca-test-env -g aca-test-rg --query properties.provisioningState` prints `Succeeded`, and `rad env show default` lists the Azure provider.

### 4.2 Load a PR (repeat for each PR A–E)

From the PR's checkout:

```bash
make test-azure-aca                                          # offline checks: must pass before any Azure step
RECIPE_PLATFORM_FILTER=azure-aca make build                  # build + `rad bicep publish` each ACA recipe to the in-cluster registry (localhost:5000/radius-recipes)
RTC_ACA_TEST_SCOPE=only RECIPE_PACK_USE_LOCAL_RECIPES=true \
  bash .github/scripts/deploy-all-checked-in-recipe-packs.sh azure-aca default   # deploy the ACA pack and attach it to `default`
rad recipe-pack show azure-aca                               # lists exactly the recipes this PR adds so far
```

**Which of these exist today.** On `main` already: `make build` (runs `build-all.sh`, which publishes each Bicep recipe with `build-bicep-recipe.sh` to the kind cluster's registry at `localhost:5000/radius-recipes`), `RECIPE_PLATFORM_FILTER`, `RECIPE_PACK_USE_LOCAL_RECIPES` and `deploy-all-checked-in-recipe-packs.sh`. **New, and added by these PRs:**

| Helper | Added in |
| --- | --- |
| `azure-aca` as an exact value of `RECIPE_PLATFORM_FILTER` (before PR 0, `azure` also matched `azure-aca`) | PR 0 |
| `RTC_ACA_TEST_SCOPE` | PR 0 |
| Per-run ACA environment create/delete script; `<type>/test/azure-aca/app.bicep` support in `test-recipe.sh` | PR 0 |
| `make test-azure-aca` (offline ACA checks) | PR A |
| `make test-aca-e2e` (live test from a laptop) | PR A |
| `recipe-packs/azure-aca/azure-aca.bicep` | PR A |

The automated live test for the PR is `make test-aca-e2e` (added in PR A). The steps below check the same behavior by hand, so you can see it working.

Useful helpers used below:

```bash
app() { az containerapp list -g aca-test-rg --query "[?tags.\"radapp.io-resource\"=='$1'].name | [0]" -o tsv; }   # ACA name for a Radius container (exact tag set in PR A)
rev() { az containerapp show -g aca-test-rg -n "$1" --query "{latest:properties.latestRevisionName, ready:properties.latestReadyRevisionName}" -o tsv; }
route_url() { rad resource show Radius.Compute/routes "$1" -o json | jq -r '"https://" + .properties.listener.hostname'; }
```

### 4.3 Cleanup (after testing, or between PRs if you want a clean start)

```bash
rad app delete '<app>' -y                                    # per app; should remove its Azure resources
az resource list -g aca-test-rg -o table                       # only aca-test-env (and shared Redis/KV for PR D) should remain
az keyvault list-deleted --query "[?properties.vaultId && contains(properties.vaultId, '/resourceGroups/aca-test-rg/')].name" -o tsv   # from PR B on: vaults this group soft-deleted
# When completely done:
az group delete -n aca-test-rg -y && az ad sp delete --id '<appId>' && make clean   # deletes the kind cluster
# From PR B on, purge each vault the list-deleted command printed, or it holds its name and quota for up to 90 days:
az keyvault purge -n '<vault>'
```

### 4.4 Automated cleanup (every live run)

Every live test run, in CI or from a laptop, deletes all the Azure resources it created, whether the tests pass, fail or are cancelled. Nothing is left behind for a person to clean up.

**How it works:**

1. **One resource group per run.** CI uses `rrttest-<run id>-<attempt>-aca`, tagged with the run ID. `make test-aca-e2e` creates `aca-e2e-<random>` (or the new group named by `AZURE_RESOURCE_GROUP`) and tags it the same way. The ACA environment, apps, routes, vaults, storage, identities and registries for the run all go in that group. The scripts never create test resources outside it.
2. **Delete through Radius first, as a test.** At the end of the run, `rad app delete` removes each test app. The test then checks that the app's Container Apps, routes, Dapr components, storage bindings, vaults and storage accounts are gone. If any remain, the test fails, because that's a recipe delete bug.
3. **Then delete the group.** An `if: always()` step runs `make cleanup-azure-resources` (the existing script). It deletes the group and waits until Azure confirms it no longer exists.
4. **Fallback job.** As with ACI, a separate `cleanup-aca-resources` job runs after the test job even if that job was cancelled or its runner was lost. It checks out trusted code from `main`, not the PR, and deletes the same group name.
5. **Purge soft-deleted Key Vaults.** Deleting a group only soft-deletes its vaults, and those count toward quotas and names for up to 90 days. Before deleting the group, cleanup records the run's vaults. After deletion, it runs `az keyvault purge` for each recorded vault. Test vaults are created without purge protection. The CI identity needs permission to purge vaults (added in PR B, when vaults first appear).
6. **Shared Redis (PR D only).** The shared Azure Managed Redis (D5) is not deleted. Each run writes its keys under a run-ID prefix and deletes them at the end. Its Dapr components live in the run's ACA environment, so they go away with the group.
7. **Laptop runs.** `make test-aca-e2e` deletes its group on exit, including on failure or Ctrl+C, using a shell `trap`. It only deletes a group carrying its own run tag. Set `KEEP_RESOURCES=1` to keep everything for debugging. The script then prints the group name and the command to delete it later.
8. **Leftover sweep.** A nightly job deletes any `rrttest-*-aca` group older than 6 hours and purges the vaults it held. This catches anything that steps 3–4 missed. If the repository already has a similar sweep for other platforms, extend it rather than adding a new one.
9. **Proof in the logs.** The final step prints `az group exists` = `false` and the list of purged vaults. The job fails if the group still exists.

**Where each step is added:**

| Step | Added in |
| --- | --- |
| 1–4, 7, 8, 9 | PR A, with the live workflow and `make test-aca-e2e`. PR 0's ACA environment script creates the environment inside the run's group, so deleting the group also deletes it. |
| 5 | PR B (first vaults) |
| 6 | PR D |

**Manual check (any PR):** after a CI run or `make test-aca-e2e`, run `az group exists -n <group>` with the group name the run printed → `false`. To spot leftovers from any run, `az group list --query "[?tags.rtcAcaRun].name" -o tsv` lists every group carrying a run tag; concurrent runs may still appear. `az keyvault list-deleted --query "[].name" -o tsv` should show none of the run's vaults.

---

### PR 0: Harness + design doc

**Scope:**

- `docs/design/2026-12-azure-aca-recipe-pack.md` (this plan).
- Discovery, build and test scripts recognize `<Namespace>/<type>/recipes/azure-aca/bicep`. The platform filter selects `azure-aca` exactly and excludes ACA from legacy Azure and ACI selection.
- `RTC_ACA_TEST_SCOPE=all|only|exclude`, mirroring `RTC_ACI_TEST_SCOPE` in `lib-recipe-packs.sh`.
- `test-recipe.sh` uses `<type>/test/azure-aca/app.bicep` when present (D3).
- The pack parameter helper supplies `acaEnvironmentId` from `AZURE_ACA_ENVIRONMENT_ID`.
- `.github/scripts/aca-environment.sh create|delete` creates or deletes a per-run Consumption environment (D4).
- Offline fixtures for all of the above.

**Manual test (no Azure needed except step 6):**

1. `make test-recipe-discovery test-recipe-platform-filter test-recipe-pack-entries-unit` and `bash .github/scripts/tests/test-recipe-pack-lib.sh` — all pass, including the new `azure-aca` cases.
2. Set `fixture=$(mktemp -d)` and create two fixture directories: `mkdir -p "$fixture"/Compute/containers/recipes/{azure,azure-aca}/bicep && touch "$fixture"/Compute/containers/recipes/{azure,azure-aca}/bicep/x.bicep`.
3. `RECIPE_PLATFORM_FILTER=azure-aca make list-recipes RESOURCE_TYPE_ROOT="$fixture"` — lists only the ACA folder.
4. `RECIPE_PLATFORM_FILTER=azure make list-recipes RESOURCE_TYPE_ROOT="$fixture"` — lists the ACI folder and not the ACA folder.
5. `RTC_ACI_TEST_SCOPE=only make list-recipes RESOURCE_TYPE_ROOT="$fixture"` lists only ACI; `RTC_ACA_TEST_SCOPE=only make list-recipes RESOURCE_TYPE_ROOT="$fixture"` lists only ACA. Remove the fixture files and directories when finished.
6. Optional Azure check: use a disposable group with no `aca-test-env` environment. With `AZURE_SUBSCRIPTION_ID`, `AZURE_RESOURCE_GROUP` and `AZURE_LOCATION` exported as in section 4.1, run `bash .github/scripts/aca-environment.sh create`. It prints an environment ID in the test group. Confirm it with `az containerapp env list -g "$AZURE_RESOURCE_GROUP" -o table`, run `bash .github/scripts/aca-environment.sh delete`, and confirm the environment is no longer listed.
7. Read the design doc in the PR's rendered view: links work and decisions D1–D9 are listed.

**Expected outcome:** steps 1–5 and 7 do not deploy anything; existing ACI and Kubernetes test selection is unchanged (step 4 and the existing unit tests prove that).

---

### PR A: Core — containers, HTTP routes, live e2e

**Scope:**

- `Compute/containers/recipes/azure-aca/bicep/azure-aca-containers.bicep`: one Container App per Radius container. Supports one or more containers, `image`, `command`, `args`, `env`, one HTTP port as **internal** ingress, fixed `replicas`, `resources.requests`, HTTP and TCP liveness and readiness probes, `hosts` output, headless apps (no ports, no ingress), peer connections (`CONNECTION_<ALIAS>_HOSTS`). Connections to other resource types give plain `CONNECTION_<ALIAS>_<PROPERTY>` variables for non-sensitive properties, as the Kubernetes recipe does; sensitive values (secret connections, producer secret references, `secretName`, redacted properties) are left out until PR B. Unsupported fields (e.g. `workingDir`, `resources.limits`, `platformOptions`) are rejected with a clear error, and so is an app's `recipe.parameters` override of a pack parameter.
- `Compute/routes/recipes/azure-aca/bicep/azure-aca-routes.bicep`: each route owns one `managedEnvironments/httpRouteConfigs` child. Literal paths only. The recipe looks up and validates the destination container. `allowHttpRoutes` pack parameter, **off by default**; the CI pack turns it on.
- `recipe-packs/azure-aca/azure-aca.bicep` with the containers and routes entries.
- Live workflow `test-azure-aca.yaml`, modeled on `test-azure-aci.yaml`: approval-gated on PRs touching ACA paths, nightly, and on release candidates; per-run resource group and ACA environment; always-run cleanup.
- `make test-aca-e2e`: the same live test runnable from a laptop. It doesn't use the 4.1 setup: it creates its own resource group, ACA environment and kind cluster. It needs `AZURE_SUBSCRIPTION_ID`, `AZURE_TENANT_ID`, `AZURE_LOCATION`, and a service principal (`AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET`) with Contributor on the subscription; see the pack README's Testing section.

**Automated live checks:** app internal; latest revision ready and Healthy; image change gives a new ready revision; route serves `/` and `/b` from different apps; route change doesn't create new app revisions; route delete stops traffic but apps keep running; `rad app delete` removes every Container App and route; the run's resource group is then deleted and confirmed gone (4.4).

**Manual test** (after 4.1 and 4.2):

*Containers*

1. `rad deploy Compute/containers/test/azure-aca/app.bicep -e default -p applicationName=aca-ctr`.
2. `A=$(app web)`; `az containerapp show -g aca-test-rg -n $A --query "properties.configuration.ingress.{external:external, port:targetPort}"` → `external: false` and the declared port.
3. `rev $A` → `latest` and `ready` are the same name. `az containerapp revision show -g aca-test-rg -n $A --revision <name> --query properties.healthState` → `Healthy`.
4. The headless worker: `az containerapp show -g aca-test-rg -n $(app worker) --query properties.configuration.ingress` → `null`, and it has 1 running replica (`az containerapp replica list ...`).
5. Redeploy with `-p webImage=docker.io/library/nginx:1.28-alpine`, run `rev $A` again → a **new** revision name, ready == latest.
6. Negative: redeploy with `-p webWorkingDir=/tmp` → `rad deploy` fails with an error naming `workingDir`; `rev $A` unchanged.

*Routes*

1. `rad deploy Compute/routes/test/azure-aca/app.bicep -e default -p applicationName=aca-rt` (two marker containers `a` and `b`, one route named `route`: `/`→a, `/b`→b).
2. `U=$(route_url route)`; `curl -s $U/` → `marker-a`; `curl -s $U/b` → `marker-b`; `curl -s $U/bx` → `marker-a` (literal prefix match, not `b`).
3. Note `rev $(app a)` and `rev $(app b)`. Redeploy with `-p routeToC=true`, which adds `/c` → b. `curl -s $U/c` → `marker-b`; both `rev` outputs are **unchanged**.
4. Delete only the route: `rad resource delete Radius.Compute/routes route -a aca-rt -y`. `curl -s -o /dev/null -w '%{http_code}' $U/` → `404` (or fails to resolve); both apps still show the same ready revision.
5. Negative: redeploy the pack with `allowHttpRoutes` set to `false` (pass it as JSON, `--parameters allowHttpRoutes=@<file containing false>`, because `name=value` sends a string that the bool parameter rejects) and deploy the route again → fails with an error saying routes are disabled.

*Automated + cleanup*

 1. `make test-aca-e2e` → passes and prints the checks above. Then `rad app delete aca-ctr -y; rad app delete aca-rt -y`; `az containerapp list -g aca-test-rg -o table` → empty; `az rest --method get --url "$AZURE_ACA_ENVIRONMENT_ID/httpRouteConfigs?api-version=2025-07-01"` → no routes.

---

### PR B: Secrets and volumes

**Scope:**

- `Security/secrets/recipes/azure-aca/bicep/azure-aca-secrets.bicep`: one Key Vault per secret, a reader identity, versionless secret URLs. Removing or renaming keys in place is rejected.
- `Compute/persistentVolumes/recipes/azure-aca/bicep/azure-aca-persistentvolumes.bicep`: storage account, SMB share, environment storage binding.
- Containers recipe: `secretKeyRef` and secret connections become ACA Key Vault references; producer secret references and `secretName` connections, which PR A leaves out, become `configuration.secrets` entries with `secretRef` env vars; `volumeMounts` mount the shares.
- Docker Voting sample as a test app, with its PostgreSQL password in a Radius secret (as in Dariusz's sample). Native TCP between containers is held back, so vote, result, worker, Redis and PostgreSQL run as co-located containers in one app, with a route to the vote and result pages.
- Both added to the pack.

**Automated live checks:** secret value served through the route; adding a key in place works; renaming a key is rejected; marker file persists across a new revision; Voting: vote, see count, change vote, see count change; delete removes vault, storage and binding. Nightly only: rotation is picked up (poll up to 40 min).

**Manual test** (after 4.1 and 4.2):

*Secrets*

1. `rad deploy Security/secrets/test/azure-aca/app.bicep -e default -p applicationName=aca-sec` (secret `creds` with keys `username`, `password`; a container that serves `password` at `/secret`; a route).
2. `U=$(route_url aca-sec-route)`; `curl -s $U/secret` → the `password` value from the Bicep file.
3. `az containerapp show -g aca-test-rg -n $(app server) --query "properties.configuration.secrets"` → each entry has a `keyVaultUrl` **without** a version segment and an `identity` that's a user-assigned identity, not the system identity.
4. Add a third key `token` and redeploy → succeeds; `az keyvault secret list --vault-name <vault> -o table` shows three secrets.
5. Negative: rename `username` to `user` and redeploy → fails with "Removing or renaming Key Vault keys in place is unsupported"; vault unchanged.
6. Rotation: change the `password` value and redeploy. Note `rev $(app server)` (unchanged). Poll `curl -s $U/secret` every few minutes; within ~30 minutes it returns the new value, still with **no** new revision.

*Volumes*

1. `rad deploy Compute/persistentVolumes/test/azure-aca/app.bicep -e default -p applicationName=aca-vol` (a 1 GiB volume; container writes a random marker to `/data/marker` on first start and serves it at `/marker`; a route).
2. `M1=$(curl -s $(route_url aca-vol-route)/marker)` → a non-empty marker.
3. `az containerapp env storage list -n aca-test-env -g aca-test-rg -o table` → one binding, `accessMode` `ReadWrite`.
4. Change the image tag and redeploy → `rev` shows a new revision; `curl .../marker` → still `$M1`.
5. Negative: mount the volume at `/` → `rad deploy` fails naming the mount path.

*Docker Voting*

 1. `rad deploy Compute/containers/test/azure-aca/voting.bicep -e default -p applicationName=aca-vote`. The file declares a `Radius.Security/secrets` resource for the PostgreSQL password, which the containers read through secret references. (Not under `recipe-packs/`: `make validate-recipe-packs` requires every Bicep file there to declare only Recipe Packs.)
 2. Open `$(route_url voting-route)/` in a browser, vote **Cats**; open `/results` → Cats 1, Dogs 0.
 3. Vote **Dogs** from the same browser → result changes to Cats 0, Dogs 1 within a few seconds.

*Automated + cleanup*

 1. `make test-aca-e2e` passes. `rad app delete aca-sec -y; rad app delete aca-vol -y; rad app delete aca-vote -y`. `az resource list -g aca-test-rg -o table` → no Key Vaults, storage accounts or identities left from these apps (vaults show only under `az keyvault list-deleted`, soft-deleted); `az containerapp env storage list ...` → empty.

---

### PR C: Container extras — autoscaling, scale to zero, init containers, private images

**Scope:**

- `autoScaling` with CPU, memory or HTTP concurrency rules; `replicas` as minimum, including `0` with the HTTP rule.
- `initContainer: true`, run one at a time in key order.
- Pack parameters `acrLoginServer` and `acrPullIdentityId`: images from that registry are pulled with the managed identity.

If the PR gets large, put private images in a separate PR.

**Automated live checks:** app scales to 0 then wakes on a request; init order is `init-01,init-02`; app pulls a private image from a per-run ACR. Nightly only: CPU and memory scale-out to 2 replicas and back.

**Manual test** (after 4.1 and 4.2):

*Scale to zero*

1. `rad deploy Compute/containers/test/azure-aca/scale.bicep -e default -p applicationName=aca-scale` (`replicas: 0`, HTTP concurrency rule, a route).
2. `az containerapp show -g aca-test-rg -n $(app web) --query "properties.template.scale"` → `minReplicas: 0`, an `http` rule with the concurrency you set.
3. Wait ~5 minutes with no traffic: `az containerapp replica list -g aca-test-rg -n $(app web) --revision <ready>` → empty.
4. `time curl -s $(route_url aca-scale-route)/` → `200` with a slow first response (seconds); replica list now shows 1.

*CPU scale (optional, slow)*

1. Deploy with `replicas: 1`, `maxReplicas: 3` and a CPU rule at 50%; hit the `/burn` endpoint with `hey -z 3m $(route_url ...)/burn`; replica count reaches 2 or more, then returns to 1 about 5 minutes after load stops.

*Init containers*

1. `rad deploy Compute/containers/test/azure-aca/init.bicep -e default -p applicationName=aca-init` (init containers `init-02`, `init-01` declared in that order, each appending its name to a shared file; main container serves it).
2. `curl -s $(route_url aca-init-route)/order` → `init-01,init-02` (key order, not declaration order).
3. Negative: give an init container a `ports` entry → deploy fails naming the init container.

*Private images*

1. `az acr create -n acatestacr$RANDOM -g aca-test-rg --sku Basic`; `az acr import -n <acr> --source docker.io/library/nginx:stable --image demo/nginx:v1`.
2. `az identity create -n aca-test-pull -g aca-test-rg`; grant it `AcrPull` on the registry.
3. Redeploy the pack with `-p acrLoginServer=<acr>.azurecr.io -p acrPullIdentityId=<identity resource id>`.
4. Deploy a container using `<acr>.azurecr.io/demo/nginx:v1` → `rev` ready and Healthy; `az containerapp show ... --query properties.configuration.registries` shows the identity, no username or password.
5. Negative: point the image at a tag that doesn't exist → deploy reports success (known ACA behavior) but `az containerapp revision show ... --query properties.healthState` is `Unhealthy` and the **previous** revision keeps serving. This is why the e2e checks revision health.

*Automated + cleanup*

 1. `make test-aca-e2e` passes, and its group is gone afterwards (4.4 manual check). For the manual steps, create the ACR and pull identity **inside `aca-test-rg`** so deleting the group removes them. Delete the apps, then check `az containerapp list -g aca-test-rg -o table` is empty.

---

### PR D: Dapr — sidecar, state store, secret store, configuration store, pub/sub

Split into D1 (sidecar + state store + Radius Dapr sample) and D2 (secret store, configuration store, pub/sub) if review gets heavy.

**Scope:**

- `extensions.daprSidecar` (`appId`, `appPort`) on containers; ACA-managed Dapr.
- Recipes under `Dapr/<type>/recipes/azure-aca/bicep/`:
  - state store: scoped `state.redis` on Azure Managed Redis with Entra auth
  - configuration store: scoped `configuration.redis` on the same Redis
  - secret store: scoped `secretstores.azure.keyvault`
  - pub/sub: scoped `pubsub.azure.servicebus.topics`
- How Redis is supplied follows decision D9.
- Radius Dapr sample ([radius-project/samples `samples/dapr`](https://github.com/radius-project/samples/tree/edge/samples/dapr)) as a test app.

**Automated live checks** (nightly, and on PRs touching Dapr paths): Radius Dapr order saved and read back across a backend revision; secret store allow and deny; configuration read and missing key; pub/sub message delivered.

**Manual test** (after 4.1 and 4.2, plus these one-time resources):

```bash
# Shared backing services (D5). Redis takes ~10-15 min.
az redisenterprise create -n aca-test-redis -g aca-test-rg -l $AZURE_LOCATION --sku Balanced_B0
az identity create -n aca-test-dapr -g aca-test-rg            # identity Dapr components use
# grant aca-test-dapr data access on Redis (Entra access policy), Key Vault Secrets User on aca-test-kv, Service Bus Data Owner on aca-test-sb
az keyvault create -n aca-test-kv -g aca-test-rg --enable-rbac-authorization
az keyvault secret set --vault-name aca-test-kv -n allowed -v hello
az keyvault secret set --vault-name aca-test-kv -n denied  -v nope
az servicebus namespace create -n aca-test-sb -g aca-test-rg --sku Standard
```

Then redeploy the pack with the Dapr parameters pointing at these resources.

*Sidecar and state store (Radius Dapr sample)*

1. `rad deploy Compute/containers/test/azure-aca/radius-dapr.bicep -e default -p applicationName=aca-dapr`. (Not under `recipe-packs/`, for the same reason as the Voting sample in PR B.)
2. `az containerapp show -g aca-test-rg -n $(app backend) --query properties.configuration.dapr` → `enabled: true`, the expected `appId` and `appPort`.
3. `az containerapp env dapr-component list -n aca-test-env -g aca-test-rg -o table` → one `state.redis` component, `scopes` contains only the backend's app ID.
4. Open `$(route_url aca-dapr-route)/`, submit an order (e.g. item `order-test-1`, price 42); the page shows it.
5. Change the backend image tag and redeploy; `rev $(app backend)` → new revision; reload the page in a **new** browser window → the same order is still shown (read back from Redis).
6. Negative: set `appPort: 3500` → deploy fails (reserved Dapr port).

*Secret store*

1. Deploy the secret store test app (component allowed to read only `allowed`). `curl $(route_url ...)/secret/allowed` → `hello`; `curl .../secret/denied` → `403` or an error from Dapr, not `nope`.

*Configuration store*

1. Use `redis-cli` from the test app to set `feature-x` to `on`. `curl .../config/feature-x` → `on`; `curl .../config/missing` → empty result, `200`.

*Pub/sub*

1. Deploy the pub/sub test app (publisher with a route, headless subscriber with `appPort` callback). `curl -X POST .../publish?id=msg-$RANDOM` → `204`; `curl .../received` within 30 s lists that ID.
2. `az servicebus topic list --namespace-name aca-test-sb -g aca-test-rg -o table` → the topic exists; subscription for the subscriber only.

*Automated + cleanup*

 1. `make test-aca-e2e` passes (with Dapr enabled), and its group is gone afterwards. No keys with the run's prefix remain in the shared Redis. For the manual steps, delete the apps; `az containerapp env dapr-component list ...` should be empty. Then **delete** `aca-test-redis`, `aca-test-kv` (and purge it with `az keyvault purge -n aca-test-kv`) and `aca-test-sb`. They are the expensive part, and deleting `aca-test-rg` at the end (4.3) removes anything left.

---

### PR E: Docs and portability

**Scope:**

- Voting and Radius Dapr samples run in a nightly **samples** job instead of on every PR.
- `recipe-packs/azure-aca/README.md`, modeled on `recipe-packs/azure-aci/README.md`: prerequisites, parameters, recipes, support matrix, limits.
- Separate docs PR in radius-project/docs, matching the [ACI guide](https://docs.radapp.io/edge/management/container-platforms/aci/):
  - `management/container-platforms/aca/`: "How to deploy containers to Azure Container Apps" — prerequisites (Azure credentials, Environment with the Azure provider, **an existing ACA environment**), `rad deploy .../recipe-packs/azure-aca/azure-aca.bicep -p acaEnvironmentId=...`, `rad environment update --recipe-packs azure-aca`, deploy an app.
  - ACA row in "Choose a container platform" on [container-platforms](https://docs.radapp.io/edge/management/container-platforms/).
  - ACA in "Run containers on a cloud container platform" on [Configure AWS and Azure deployments](https://docs.radapp.io/edge/aws-and-azure/#run-containers-on-a-cloud-container-platform).
  - ACA-only sections: routes and exposure (`allowHttpRoutes`), Dapr components, unsupported fields.
- Portability: make the shared `test/app.bicep` files portable (removes D3 overrides where possible) and add a nightly job that deploys the same app definitions to Kubernetes and ACA.

**Manual test:**

1. **Docs, from scratch:** in a fresh resource group `aca-docs-rg` and a fresh kind cluster, follow only the new docs page — no steps from this plan. Every command works as written and the sample app ends up reachable. Note any step you had to guess; each is a docs bug.
2. Check the three docs locations render on the docs preview build: the ACA page, the platform table row, and the AWS-and-Azure section link to each other.
3. **Pack README:** every parameter in `azure-aca.bicep` appears in the README table with the same name and default (`grep param recipe-packs/azure-aca/azure-aca.bicep` vs the table).
4. **Portability:** deploy `Compute/containers/test/app.bicep` to the Kubernetes environment (`rad deploy ... -e kube`) and to ACA (`-e default`). For each, `rad resource show Radius.Compute/containers <name> -o json | jq .properties` — same connection variables (`CONNECTION_*`) and `hosts` keys; app responds the same through its route. Differences are listed in the README's "Platform differences" section.
5. **Nightly job:** trigger the samples workflow with `workflow_dispatch` on the PR branch (after approval). Voting and Radius Dapr should pass, and both the run's group and the Kubernetes test namespace are deleted afterwards.
6. **Cleanup:** `rad app delete` both portability apps; delete `aca-docs-rg` and purge its vaults; `make clean`.

## 5. Held back from this stack

| Item | Why | Where it goes |
| --- | --- | --- |
| Picture Analysis sample and the `Radius.Dapr/blobBindings` type | Out of scope for the repository; stays a proof of concept with the early-access customer. | Built with the customer outside this stack, on the early-access releases. |
| Native TCP delegation, `tcpIngress`, `appProtocol` on the containers schema, the Kubernetes routes change for TCP | Needs the unreleased runtime from radius#13772 and the delegated provisioning design radius#13481. Overlaps Brooke's TCP recipes (#509). | A separate TCP track after the delegated provisioning refinement is agreed. The `appProtocol` schema change should be its own PR because it affects every platform. |
| `validation/live.js` and fixtures (`compete.js`, `ownership.js`, `observe.*`, `rotation.js`, `private-probe.js`) | Replaced by the standard live workflow. | Revisit only if maintainers want the same-resource race test. |
| Dated live-run notes in the README (Dec 15–16) | Prototype evidence, not product docs. | Stays in #610. |
| Terraform parity, custom hostnames and certificates, header matching | Later roadmap phases. | Later PRs. |

## 6. Open risks

- **ACA reports success too early.** A deployment can finish before the new revision is healthy (see the private image negative test in PR C). The e2e always checks revision health and a real response. Whether the recipe itself should wait for readiness is a design question for PR A.
- **Route security.** In an internet-facing environment, any route is public with no sign-in. Keep `allowHttpRoutes` off by default and explain it in the docs.
- **Leftover resources.** A cancelled run or lost runner can skip cleanup. The fallback job, the nightly sweep and vault purging (4.4) cover this. The run fails if its group still exists at the end.
- **Quota and cost.** Each run uses one ACA environment, plus vaults and storage accounts. Use the ACI-style capacity slots if runs collide. Azure Managed Redis is the main cost; share it (D5).
- **Early-access customer migration.** The customer is on Will's year-old prototypes. Settle D8 and D9 early and ship migration notes with the first drop.
- **`platformOptions`.** The containers recipe rejects `platformOptions`, and no PR in this stack adds support for it. An `allowPlatformOptions` pack parameter is an open question, not a planned PR, until we know which ACA settings users need.
- **Redis certificate validation.** Microsoft still needs to confirm both Dapr Redis components validate the server certificate (open finding F02). Blocks PR D from GA, not from merging.
