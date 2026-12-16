# ACA Recipe Pack: remaining roadmap and findings

## 1. Remaining phases

| Phase | Priority | Scope |
| --- | --- | --- |
| 1C.4.5 | P1 | Resolve the remaining validation findings |
| 1C.5 | P2 | Automate validation and diagnostics in CI |
| 1C exit | P2 | Review the prototype and publish a support matrix |
| 1D | P2 | Verify cross-platform application portability |
| 1E | P3 | Add native TCP when upstream delegation is available |
| 1F | P3 | Extend Layer 7 networking |
| 1G | P3 | Evaluate extended Dapr capabilities and Picture Analysis |
| 1H | P3 | Implement Terraform parity |
| 2 | P4 | Release the production Recipe Pack |

## 2. Phase 1C.4.5: Remaining validation findings

| ID | Priority | Remaining action |
| --- | --- | --- |
| F01 | P1 | Capture a clean live [same-resource race and separate serial control](README.md#1c45-competing-updates-to-one-resource). Verify both serial revisions, the final private response and peer isolation. Record a race conflict or two accepted replacements as observed. |
| F02 | P1 | Obtain Microsoft confirmation that both `state.redis` and `configuration.redis` validate the Redis server certificate chain and hostname for the deployed ACA build. Check the implementation, not just [API compatibility](https://learn.microsoft.com/azure/container-apps/dapr-overview#versioning). |
| F05 | P1 | Resolve the Voting results image dependency findings upstream. Verify the released image and its behavior before changing the digest. Keep Voting private until then. |

## 3. Phase 1C.5: CI integration

**Goal (F10):** Let contributors run validation without manual coordination. Keep live checks opt-in to control Azure costs.

### 1C.5.1: Offline validation

Add a dedicated ACA target that runs on pull requests without Azure credentials. Include Bicep compilation, both samples, snapshots, recipe contracts, computed outputs and invalid configurations.

### 1C.5.2: Live Azure validation

Add a manually triggered GitHub Actions workflow with an explicit `azure-aca` filter and federated authentication. Check subscription, providers, permissions and quotas. Isolate Radius groups and Azure resources, then verify Voting and Radius Dapr privately.

### 1C.5.3: Lifecycle automation

Automate repeat deployments, independent container and route updates, failure recovery, concurrent operations, scaling, cold starts, secret rotation and storage persistence. Check resource ownership before cleanup and verify that cleanup leaves no orphans.

### 1C.5.4: Diagnostics and evidence

Capture Radius error codes, correlation IDs, ACA revision health and relevant system events before cleanup. Publish sanitized evidence. Bound waits and retries without replaying uncertain writes.

## 4. Phase 1C exit: Close the prototype milestone

**Goal:** Obtain maintainer design approval for [radius-project/radius#13377](https://github.com/radius-project/radius/issues/13377).

Provide CI evidence, publish a property-by-property support matrix, consolidate design decisions and tradeoffs, and assign owners to unresolved findings.

## 5. Phase 1D: Cross-platform portability

**Goal:** Prove that developers can deploy the same logical Radius application definition to different platforms by changing the environment and Recipe Pack.

Run Voting and Radius Dapr on Kubernetes and AKS. Compare their application definitions, image references, environment variables and computed outputs with ACA. Check container and Dapr connections, secret consumption, storage persistence, lifecycle and cleanup. Document platform differences without adding ACA-specific application contracts.

## 6. Phase 1E: Native TCP and delegated provisioning

**Goal:** Support workloads that require direct TCP communication and independent scaling.

Add native TCP ingress, multiple listeners, port remapping and internal TCP service discovery. Define route-to-container references and delegated ownership so TCP routes can change or be deleted without conflicting writes. Preserve independent HTTP provisioning for the same Radius resource type.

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

Evaluate Blob storage and other input/output bindings, actors, workflows and resiliency policies beyond the [Dapr MVP](https://github.com/radius-project/radius/issues/13245). Write migration guidance for legacy `Applications.Dapr` resources.

### Picture Analysis

Evaluate [Picture Analysis](https://github.com/fabistb/dapr-picture-analysis) separately. Confirm private image availability, Blob storage bindings, multiple Service Bus topics, Dapr component naming, Cognitive Services integration, managed identities and permissions. Check compatibility with the upstream ACA implementation without adding application-specific exceptions to the pack.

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
