# ACA Recipe Pack: remaining roadmap and findings

## 1. Remaining phases

| Phase | Priority | Scope |
| --- | --- | --- |
| 1C.4.5 | P1 | Resolve the remaining validation findings |
| 1C.5 | P2 | Verify hosted offline checks, live Azure validation and diagnostics |
| 1C exit | P2 | Obtain maintainer review and agree on promotion criteria |
| 1D | P2 | Verify cross-platform application portability |
| 1E | P3 | Validate native TCP and delegated provisioning on Azure |
| 1F | P3 | Extend Layer 7 networking |
| 1G | P3 | Verify Picture Analysis privately and evaluate additional Dapr capabilities |
| 1H | P3 | Implement Terraform parity |
| 2 | P4 | Release the production Recipe Pack |

## 2. Phase 1C.4.5: Remaining validation findings

| ID | Priority | Remaining action |
| --- | --- | --- |
| F01 | P1 | Capture a clean live [same-resource race and separate serial control](README.md#1c45-competing-updates-to-one-resource). Verify both serial revisions, the final private response and peer isolation. Record a race conflict or two accepted replacements as observed. |
| F02 | P1 | Obtain Microsoft confirmation that both `state.redis` and `configuration.redis` validate the Redis server certificate chain and hostname for the deployed ACA build. Check the implementation, not just [API compatibility](https://learn.microsoft.com/azure/container-apps/dapr-overview#versioning). |

## 3. Phase 1C.5: CI integration

**Goal (F10):** Let contributors run validation without manual coordination. Keep live checks opt-in to control Azure costs.

### 1C.5.1: GitHub-hosted offline validation

Verify that the [offline ACA workflow](../../.github/workflows/validate-azure-aca.yaml) runs `make test-azure-aca` successfully on a fresh GitHub-hosted runner without Azure credentials or deployments. Record the run and tested commit.

### 1C.5.2: Live Azure validation

Have the platform operator review the [manual CI setup](README.md#manual-ci-on-a-dedicated-platform). Verify the trusted runner, federated identities, approved module digests, quotas and private caller. Run both samples privately on a dedicated platform, including the current Voting results image.

### 1C.5.3: Lifecycle automation

Exercise the lifecycle workflow live, including recovery, concurrency, scaling, persistence and rotation. Obtain separate approval before testing synthetic routes. Confirm that only run-owned resources are removed.

### 1C.5.4: Diagnostics and evidence

Review the hosted evidence on success and failure. Verify redaction, orphan detection and the operator recovery procedure for interrupted runs and uncertain writes.

## 4. Phase 1C exit: Close the prototype milestone

**Goal:** Obtain maintainer design approval for [radius-project/radius#13377](https://github.com/radius-project/radius/issues/13377).

Review the [support matrix and design tradeoffs](README.md#phase-1c-prototype-review) with maintainers. Attach hosted evidence, decide which limitations block promotion and assign owners to unresolved findings.

## 5. Phase 1D: Cross-platform portability

**Goal:** Prove that developers can deploy the same logical Radius application definition to different platforms by changing the environment and Recipe Pack.

Run Voting and Radius Dapr on Kubernetes and AKS. Compare their application definitions, image references, environment variables and computed outputs with ACA. Check container and Dapr connections, secret consumption, storage persistence, lifecycle and cleanup. Document platform differences without adding ACA-specific application contracts.

## 6. Phase 1E: Native TCP and delegated provisioning

**Goal:** Support workloads that require direct TCP communication and independent scaling.

The [experimental Bicep pack](README.md#internal-tcp-delegation) selects native internal TCP by route kind. The environment allows target ports and optional remaps, while the workload identifies HTTP with `appProtocol`. The destination owns ingress and port mappings. HTTP routes still own independent environment children. Snapshots cover two applications under one policy, the [same declarations on Kubernetes](validation/portable.bicep), and mixed ingress with up to five additional TCP ports.

Before promotion, verify authorized grouped operations, one initial app write, private FQDN traffic, peer isolation, retries, and empty Radius and Azure inventories after cleanup. Use the `native_tcp` workflow input for the separate-app fixture and obtain separate approval for HTTP exposure. Verify mixed ingress on Azure independently. External TCP and Terraform parity remain separate work.

### Upstream dependencies

- Delegated provisioning design: [radius-project/radius#13481](https://github.com/radius-project/radius/pull/13481).
- Runtime and planner: [radius-project/radius#13772](https://github.com/radius-project/radius/pull/13772).
- Route-to-container relationships: [#508](https://github.com/radius-project/resource-types-contrib/pull/508).
- Native TCP recipes: [#509](https://github.com/radius-project/resource-types-contrib/pull/509).

## 7. Phase 1F: Advanced L7 networking

**Goal:** Expand the current HTTP routing implementation toward the full [approved core specification](https://github.com/radius-project/radius/pull/13233).

Define DNS ownership, certificate renewal and cleanup for custom and wildcard hostnames with managed or operator-supplied certificates. Evaluate ACA support for header, HTTP method and query parameter matching. Document the platform limit on additional HTTP listener ports.

## 8. Phase 1G: Extended Dapr and Picture Analysis

**Goal:** Evaluate workloads that need additional bindings, state management and messaging.

### Dapr capabilities

Decide whether to standardize the experimental Blob binding. Evaluate other input/output bindings, actors, workflows and resiliency policies beyond the [Dapr MVP](https://github.com/radius-project/radius/issues/13245). Write migration guidance for legacy `Applications.Dapr` resources.

### Picture Analysis

Obtain authorized Linux AMD64 image digests and a known-positive fixture for [Picture Analysis](README.md#picture-analysis). Run the [private acceptance check](README.md#private-acceptance-and-cleanup) against the [upstream service contracts](https://github.com/fabistb/dapr-picture-analysis). Verify scoped identities, Blob encoding, directional topic access, delivery, isolation and cleanup. Decide how to correlate notifications under concurrency and migrate from Vision 3.2 Categories before retirement.

## 9. Phase 1H: Terraform parity

**Goal:** Provide equivalent Bicep and Terraform implementations.

Implement Container Apps, HTTP routes, Key Vault secrets, Azure Files, Dapr components, managed identities, scaling and health probes in Terraform. Evaluate AzAPI for full Container App ownership. Do not let AzureRM and AzAPI independently modify the same resource. Share acceptance tests for both implementations, including ownership and deletion.

## 10. Phase 2: Production Recipe Pack

**Goal:** Meet the acceptance criteria of [radius-project/radius#13015](https://github.com/radius-project/radius/issues/13015).

| Phase | Deliverable |
| --- | --- |
| 2.1 | Final technical design and maintainer approval |
| 2.2 | Move experimental recipes into the standard repository structure |
| 2.3 | Standard Recipe Pack registration and discovery |
| 2.4 | Production identity and permission model |
| 2.5 | Versioning and upgrade compatibility |
| 2.6 | Release pipelines and approved OCI registry publication |
| 2.7 | Documentation, examples and migration guidance |
| 2.8 | Production acceptance and release |
