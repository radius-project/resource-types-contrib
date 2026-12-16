# ACA Recipe Pack: remaining roadmap and findings

As of December 15, 2026, **Phase 1A, Phase 1B and Phase 1C through 1C.4.4 have passed their planned live validation.** The PoC works with real applications. The remaining work focuses on reliability, automation, portability and production readiness.

The current implementation is in `radius-project/resource-types-contrib`, branch `dariuszporowski-aca-phase-1a-recipe-pack`, at `6c3616a`. The latest README update remains uncommitted.

## 1. Remaining phases

These are our proposed engineering milestones, grouped by priority.

| Phase | Priority | Scope | Status |
|---|---|---|---|
| 1C.4.5 | P1 | Resolve remaining validation findings | Next recommended |
| 1C.5 | P2 | CI integration and automated validation | Pending |
| 1C exit | P2 | Prototype assessment and support matrix | Pending |
| 1D | P2 | Cross-platform application portability | Deferred |
| 1E | P3 | Native TCP and delegated provisioning | Blocked by upstream |
| 1F | P3 | Advanced L7 networking | Deferred |
| 1G | P3 | Extended Dapr capabilities and Picture Analysis | Deferred |
| 1H | P3 | Terraform implementation | Deferred |
| 2 | P4 | Production Recipe Pack | Pending |

## 2. Phase 1C.4.5: Remaining validation findings

I recommend adding this small phase before CI integration.

| ID | Finding | Priority | Required action |
|---|---|---|---|
| F01 | Concurrent updates to the same resource remain untested | P1 | Establish conflict handling and verify no lost updates |
| F02 | Managed Dapr Redis TLS certificate enforcement remains unverified | P1 | Establish whether the managed runtime honors certificate verification |
| F03 | Radius reports successful deployment when an ACA revision is unhealthy | P1 | Define readiness and deployment success criteria |
| F04 | Radius reports successful deployment when an image cannot be pulled | P1 | Include revision health and image-pull diagnostics |
| F05 | Voting image has 14 existing dependency findings | P1 | Address upstream dependencies before allowing public exposure |
| F06 | Azure Files deletion produced an `AccountNotFound` error during parent deletion | P2 | Verify deletion ordering and consistent handling of already-removed children |
| F07 | Temporary OCI registry uses ephemeral storage and a short-lived certificate | P2 | Define a repeatable registry setup for validation |
| F08 | Automated Key Vault refresh timing is not guaranteed | P2 | Document expected behavior and establish bounded validation |
| F09 | Upstream Node.js 24 build needs comparison against our published image | P2 | Verify the official build before replacing the current digest |
| F10 | Live validation still requires manual orchestration | P2 | Automate in Phase 1C.5 |

F03 and F04 are particularly important. They require a decision about whether readiness belongs in the recipe, Radius runtime, deployment tooling or validation harness.

## 3. Phase 1C.5: CI integration

**Goal:** Make the validation repeatable by other contributors without manual coordination.

### 1C.5.1: Offline validation

- Dedicated ACA validation target.
- Bicep compilation and snapshot checks.
- Recipe contract and computed output checks.
- Negative configuration scenarios.
- Sample compilation.
- Pull request validation without Azure credentials.

### 1C.5.2: Live Azure validation

- Manually triggered GitHub Actions workflow.
- Explicit `azure-aca` platform filter.
- Federated authentication.
- Subscription, provider, permissions and quota checks.
- Isolated Radius groups and Azure resources.
- Voting and Dapr application verification.

### 1C.5.3: Lifecycle automation

- Repeat deployment and idempotency.
- Independent container and route updates.
- Failure recovery.
- Concurrent operations.
- Scaling and cold starts.
- Secret rotation and storage persistence.
- Resource ownership and cleanup.

### 1C.5.4: Diagnostics and evidence

- Capture Radius error codes and correlation IDs.
- Capture ACA revision health and relevant system events.
- Capture diagnostics before cleanup.
- Publish sanitized test evidence.
- Detect orphaned resources.
- Apply bounded waits and retries.

Keep live validation opt-in to control Azure costs.

## 4. Phase 1C exit: Close the prototype milestone

**Goal:** Provide sufficient evidence for the design and prototype review under [#13377](https://github.com/radius-project/radius/issues/13377).

| Deliverable | Status |
|---|---|
| Working Bicep Recipe Pack | ✅ Complete |
| Four core Radius resource mappings | ✅ Implemented subset |
| Four native Dapr component mappings | ✅ Complete for ACA PoC |
| Two independent real-world samples | ✅ Complete |
| Live application validation | ✅ Complete |
| Update and deletion scenarios | ✅ Tested within current scope |
| Advanced ACA validation | ✅ Complete within current scope |
| Automated CI validation | Pending |
| Property-by-property support matrix | Pending |
| Consolidated design decisions and tradeoffs | Pending |
| Remaining findings assigned to follow-up work | Pending |
| Maintainer design approval | Pending |

The existing prototype issue remains open.

## 5. Phase 1D: Cross-platform portability

**Goal:** Prove that developers can deploy the same logical Radius application definition to different platforms by changing the environment and Recipe Pack.

| Capability | Kubernetes | AKS | ACA |
|---|---|---|---|
| Voting application | Validate | Validate | Passed |
| Radius Dapr application | Validate | Validate | Passed |
| Container connections | Compare | Compare | Passed |
| Secret consumption | Compare | Compare | Passed |
| Persistent storage | Compare | Compare | Passed |
| Dapr component connections | Compare | Compare | Passed |
| Lifecycle and cleanup | Compare | Compare | Passed |

Compare application definitions, image references, environment variables, computed outputs and platform-specific behavior.

This supports the original Radius portability goal without introducing ACA-specific application contracts.

## 6. Phase 1E: Native TCP and delegated provisioning

**Goal:** Support workloads that require direct TCP communication and independent scaling.

This is where Brooke's implementation becomes most useful.

- Native TCP ingress.
- Multiple TCP listeners.
- Port remapping.
- Internal TCP service discovery.
- Route-to-container resource references.
- Delegated resource ownership.
- Independent route updates and deletion.
- Protection against conflicting writes.

### Upstream dependencies

| Dependency | Current status |
|---|---|
| [#13481: Delegated provisioning ADR](https://github.com/radius-project/radius/pull/13481) | Open |
| [#13772: Radius runtime implementation](https://github.com/radius-project/radius/pull/13772) | Draft |
| [#508: Route-to-container relationships](https://github.com/radius-project/resource-types-contrib/pull/508) | Open |
| [#509: Native TCP recipes](https://github.com/radius-project/resource-types-contrib/pull/509) | Open |

The main architectural question is how one Recipe Pack supports independent HTTP route provisioning and delegated TCP provisioning for the same Radius resource type.

**Keep our current HTTP implementation.** It has already passed live validation without runtime changes.

## 7. Phase 1F: Advanced L7 networking

**Goal:** Expand the current HTTP routing implementation toward the full [approved core specification](https://github.com/radius-project/radius/pull/13233).

| Capability | Status |
|---|---|
| HTTPS listener | ✅ Passed |
| Path-based routing | ✅ Passed |
| Path segment boundaries | ✅ Passed |
| Multi-target routing | ✅ Passed |
| Independent route updates | ✅ Passed |
| Route deletion and recreation | ✅ Passed |
| Custom hostnames | Pending |
| Wildcard hostnames | Pending |
| Managed certificates | Pending |
| Operator-supplied certificates | Pending |
| Header matching | Evaluate ACA support |
| HTTP method matching | Evaluate ACA support |
| Query parameter matching | Evaluate ACA support |
| Additional HTTP listener ports | ACA platform limitation |

DNS ownership, certificate renewal and cleanup require explicit design decisions.

## 8. Phase 1G: Extended Dapr and Picture Analysis

**Goal:** Support more complex enterprise applications, particularly the scenarios identified in the original ACA handoff.

### Dapr capabilities

| Capability | Status |
|---|---|
| Managed Dapr sidecar | ✅ Passed |
| State stores | ✅ Passed |
| Secret stores | ✅ Passed |
| Pub/sub brokers | ✅ Passed |
| Configuration stores | ✅ Passed |
| Service invocation through the upstream sample | ✅ Passed |
| Blob storage bindings | Deferred |
| Input/output bindings | Deferred |
| Actors | Deferred |
| Workflows | Deferred |
| Resiliency policies | Deferred |
| Legacy `Applications.Dapr` migration guidance | Pending |

The additional capabilities are outside the current [Dapr MVP #13245](https://github.com/radius-project/radius/issues/13245).

### Picture Analysis

The [Picture Analysis application](https://github.com/fabistb/dapr-picture-analysis) remains the proposed third validation sample.

It requires coordination around:

- Private workload images.
- Custom Blob storage bindings.
- Multiple Service Bus topics.
- Dapr component naming.
- Cognitive Services integration.
- Managed identities and platform permissions.
- Compatibility with the existing upstream ACA implementation.

I would retain this as a separate milestone and avoid adding application-specific exceptions to the generic pack.

## 9. Phase 1H: Terraform parity

**Goal:** Provide equivalent Bicep and Terraform implementations.

- Container Apps.
- HTTP routes.
- Key Vault secrets.
- Azure Files.
- Dapr components.
- Managed identities.
- Scaling and health probes.
- Resource ownership and deletion.
- Shared acceptance tests for both implementations.

Brooke's use of AzAPI for complete Container App ownership is worth adopting here. Avoid having AzureRM and AzAPI independently modify the same resource.

## 10. Phase 2: Production Recipe Pack

**Goal:** Meet the acceptance criteria of [#13015](https://github.com/radius-project/radius/issues/13015).

| Phase | Deliverable |
|---|---|
| 2.1 | Final technical design and maintainer approval |
| 2.2 | Move experimental recipes into the standard repository structure |
| 2.3 | Standard Recipe Pack registration and discovery |
| 2.4 | Production identity and permission model |
| 2.5 | Versioning and upgrade compatibility |
| 2.6 | Release pipelines and approved OCI registry publication |
| 2.7 | Documentation, examples and migration guidance |
| 2.8 | Production acceptance and release |

The prototype currently remains outside automatic discovery and publication.

## 11. Findings already resolved

These no longer need implementation work.

| Finding | Resolution |
|---|---|
| L7 ingress ownership conflict | Independent environment-level `httpRouteConfigs` |
| Missing headless workload support | Explicit null ingress and empty hosts |
| Equivalent CPU decimals rejected | Exact decimal normalization |
| Optional Dapr parameter registration failed | Shared parameter file with explicit null values |
| Voting results used Node.js 18 | Node.js 24 image and merged [samples PR #2768](https://github.com/radius-project/samples/pull/2768) |
| Optional fixture dependencies caused `NotFound` | Conditional existing resource declarations |
| Multi-target route behavior was unproven | Live path precedence and boundary checks |
| Private ACR recovery was unproven | Missing-tag failure and successful recovery |
| Secret rotation was unproven | Automatic refresh confirmed after 29m36s |
| Independent concurrent updates were unproven | Both updates preserved; unrelated application unaffected |

## 12. Infrastructure still running

You requested that the validation infrastructure remain available for review.

| Resource | Last verified state |
|---|---|
| [ACA services group](https://portal.azure.com/#resource/subscriptions/250f3bc8-9cd5-4fd8-acef-c29668099bd3/resourceGroups/rg-aca-1c-011ffc07/overview) | Retained |
| [AKS runner group](https://portal.azure.com/#resource/subscriptions/250f3bc8-9cd5-4fd8-acef-c29668099bd3/resourceGroups/rg-aca-1c-runner-011ffc07/overview) | Retained |
| Azure Managed Redis | Running |
| Private ACR | Retained |
| Radius control plane | Running |
| Test applications and public routes | Removed |
| Application-owned permissions | Removed |

The retained infrastructure continues to incur charges. The temporary in-cluster registry certificate expires **December 16, 2026, at 14:11 PST**.

---

## Recommended execution order

1. **1C.4.5:** Resolve the remaining high-priority findings.
2. **1C.5:** Automate validation and diagnostics.
3. **1C exit:** Finalize the prototype documentation and design review.
4. **1D:** Prove cross-platform portability.
5. **1E:** Integrate native TCP when the upstream dependencies are ready.
6. **1F–1H:** Expand networking, Dapr and Terraform support.
7. **Phase 2:** Production packaging and release.

I would prioritize reliability and automation over adding more features. The current PoC already covers enough functionality to demonstrate the ACA platform's viability.
