# Contributing Resource Types and Recipes to Radius

This guide walks you through the process of creating and contributing Radius Resource Types and Recipes to this repository.

## Prerequisites

Before you begin, ensure you have a basic understanding of Radius concepts and the IaC languages you plan to use (Bicep or Terraform).

- Familiarize yourself with the [Radius](https://docs.radapp.io)
- Familiarize yourself with the [Resource Types](https://docs.radapp.io/concepts/resource-types/) and [Radius Recipes](https://docs.radapp.io/concepts/recipes/) concept

## Overview

Contributing a Resource Type and Recipe involves the following:

1. [**Resource Type Definition**](#resource-type-definition): Defines the structure and properties of your Resource Type
2. [**Recipes and Recipe Packs**](#recipes-and-recipe-packs): The Recipe that deploys the Resource Type, it could be a Recipe written from scratch or an existing module as Recipe added to the platform Recipe Packs
3. [**Documentation**](#document-your-resource-type-and-recipes): Providing clear usage examples and instructions
4. [**Testing**](testing-resource-types-recipes.md): Ensuring your Resource Type works as expected in a Radius Environment
5. [**Submission**](submitting-contribution.md): Creating a pull request with your changes

## Resource Type Definition

### 1. Choose a Resource Type

Identify the Resource Type you want to contribute. It could be a database, messaging service, or any other resource that fits within the Radius ecosystem. You can pick from the open issues in this repository or propose a new Resource Type.

### 2. Create a fork and clone this Repository

Create a fork of the `resource-types-contrib` repository on GitHub, then clone your fork to your local machine:

```bash
git clone https://github.com/<your-username>/resource-types-contrib.git
```

### 3. Create a new Resource Type directory

Create a new directory for your Resource Type under the appropriate category. Your Resource Type directory holds the schema definition, platform-engineer documentation, and a test application. The Recipes that deploy your Resource Type are added to the shared Recipe Packs at the repository root. For example, if you are contributing a new `redisCaches` Resource Type, the layout should look like this:

```
resource-types-contrib/
├── Data/
│   └── redisCaches/
│       ├── redisCaches.yaml         # Resource Type definition
│       ├── README.md                # Documentation for platform engineers
│       └── test/
│           └── app.bicep            # Developer-facing test application
└── recipe-packs/                      # Recipe Packs cover recipes for all types in the repo
    ├── azure-aks/                    # Azure AKS recipe pack (Azure services; containers on AKS)
    │       ├── README.md                  # Documentation for the Azure AKS recipe pack
    │       └── azure-aks.bicep            # Recipe pack wiring the Bicep recipes
    ├── azure-aci/                    # Azure ACI recipe pack (containers on ACI; Azure Files + Key Vault)
    │       ├── README.md                  # Documentation for the Azure ACI recipe pack
    │       └── azure-aci.bicep            # Recipe pack wiring the Bicep recipes
    ├── aws-eks/                      # AWS EKS recipe pack (AWS services; containers on EKS)
    │       ├── README.md                  # Documentation for the AWS EKS recipe pack
    │       └── aws-eks.bicep              # Recipe pack wiring the Bicep recipes
    ├── gcp-kubernetes/               # GCP recipe pack (Google Cloud services; containers on any Kubernetes)
    │       ├── README.md                  # Documentation for the GCP recipe pack
    │       ├── gcp-kubernetes.bicep       # Recipe pack wiring the Bicep recipes
    │       └── setup/gcp-setup.sh         # One-time Google Cloud setup
    └── kubernetes/           # Kubernetes recipe pack (zero-config, in-cluster)
            ├── README.md
            └── default.bicep
```

### 4. Define Your Resource Type Definition

For example, if you are contributing to a `redisCaches` Resource Type, create a `redisCaches.yaml` file that defines the `redisCaches` Resource Type. The initial version may look similar to:

```yaml
namespace: Radius.Data
types:
  redisCaches:
    apiVersions:
      '2025-08-01-preview':
        schema:
          type: object
          properties:
            environment:
              type: string
            application:
              type: string
            capacity:
              type: string
              enum: [S, M, L, XL]
            host:
              type: string
              readOnly: true
            port:
              type: string
              readOnly: true
            username:
              type: string
              readOnly: true
            secrets:
              type: object
              properties:
                password:
                  type: string
                  readOnly: true
        required:
            - environment
            - application
```

#### Schema Guidelines

The following guidelines should be followed when contributing new Resource Types:

- The `namespace` field follows the format `Radius.<Category>`, where `<Category>` is a high-level grouping (e.g., Data, Dapr, AI). Some examples might be `Radius.Data/*` or `Radius.Security/*`.

- The Resource Type name follows the camelCase convention and is in plural form, such as `redisCaches`, `sqlDatabases`, or `rabbitMQQueues`.

- Version should be the latest date and follow the format `YYYY-MM-DD-preview`. This is the date on which the contribution is made or when the Resource Type is tested and validated, e.g. `2025-07-20-preview`.

- The description property must be populated with developer documentation. The top-level descrption and each property's description are output by `rad resource-type show` and will be visible in the Radius Dashboard in the future. See documentation section for more details.

- Each Resource Type will have one or more common properties:
  - `environment` must always be a required property (include in the `required` property).
  - `application` may be a required or property:
    - Required: Use when a resource must always be part of an application. For example, a Container will always be part of an application.
    - Not required: Do not include in the `required` property for resources that may be deployed to an Environment without an application with the intention of being a shared resource. A blob store, for example, may be shared across multiple containers and applications.

- Each additional properties must:
  - Follow the camelCase naming convention.
  - Include a description for each property (see documentation section for more details).
  - Properties that are required must be listed in the `required` block.
  - Properties that are set by the Recipe only after the resource is deployed must be marked as `readOnly: true`.
  - Have a `type`. Valid types are:`integer`, `string`, `object`, `enum`, and `array`.
  - Properties that contain sensitive data such as passwords, tokens, or keys must be marked with `x-radius-sensitive: true`. This annotation can be applied to properties of type `string` or `object`. Radius will encrypt the data using the `radius-encryption-key` secret and store it temporarily in the Radius data store; it will be deleted during deployment processing.

- Resource Types are made for developers and must be application-oriented. Avoid infrastructure-specific or platform-specific properties. Make sure the schema is simple and intuitive, avoiding unnecessary complexity.

### 5. Add a Resource Type Icon

Add a monochrome SVG icon named `<resourceTypeName>.svg` to the Resource Type directory, next to its YAML definition. The icon must support both light and dark mode.

Radius treats icons as untrusted content and validates them against a small SVG allowlist. Icons **must not** contain a `<style>` element or a `style` attribute, because CSS can carry network-capable constructs such as `@import` and `url()`. An icon that violates this is rejected at registration time. Presentation attributes such as `fill` and `stroke` are the supported way to style an icon.

Because CSS is unavailable, express the icon as a luminance `<mask>` and paint it with `currentColor`:

```svg
<svg width="500" height="500" viewBox="0 0 500 500" fill="none" xmlns="http://www.w3.org/2000/svg">
  <mask id="<resourceTypeName>-icon" maskUnits="userSpaceOnUse" x="0" y="0" width="500" height="500">
    <!-- Artwork. White is the visible ink, black is a transparent knockout. -->
    <path d="..." fill="white"/>
    <path d="..." fill="black"/>
  </mask>
  <rect x="0" y="0" width="500" height="500" fill="currentColor" mask="url(#<resourceTypeName>-icon)"/>
</svg>
```

Inside the mask, white areas become visible ink and black areas become transparent holes. The single `<rect>` paints that silhouette in `currentColor`, so the icon inherits the surrounding text color: dark ink on a light surface and light ink on a dark one. Nothing in the icon is painted an opaque white, so the host background always shows through the knockouts.

Two rules follow from this structure:

- Give the mask an `id` derived from the icon file name. Icons are often inlined into the same page, and duplicate `id` values collide across documents.
- Never fill a shape with an opaque `white` to knock out detail. Put it in the mask as `black` instead, so the hole is genuinely transparent rather than white.

Verify the icon on a light background with dark surrounding text and on a dark background with light surrounding text. Run `make validate-icons` for a fast preflight; the full resource type build performs authoritative Radius validation.

## Document Your Resource Type and Recipes

Each Resource Type has two types of documentation written specifically for developers, and separately, for platform engineers.

### Developers

Developer documentation is embedded in the Resource Type definition. Each Resource Type definition must have documentation on how and when to use the resource in the top-level description property. When writing developer documentation, use Markdown. This is especially important for code blocks which must be quoted using triple backquotes. Every code block must include a language annotation immediately after the opening backticks (for example ` ```bicep `, ` ```json `, or ` ```yaml `) so it renders with correct syntax highlighting on docs.radapp.io. Most code blocks in a description are Bicep examples and should use ` ```bicep `. Output from `rad resource-type show` is shown in text only, but the Radius Dashboard formats the Markdown property including the ability to single-click copy code blocks.

Each property must also include:

- The overall description of the property including example values.
- Whether the property is required or optional.

When setting the description of properties:

- **Prefix each description** with `(Required)`, `(Optional)`, or `(Read Only)` to match how the property is defined in the schema. Keep the prefix in sync with the schema's `required` array and `readOnly` flag.
- **Wrap literal values in backticks**: enum members, defaults, property names, type names, and file names (for example `` `false` ``, `` `Radius.Core/environments` ``). Leave ordinary words unquoted.
- **State the default, if any**, at the end of the description as `` Defaults to `<value>` if not specified. `` This applies to all property types.
- **Don't restate the schema.** For enums, omit the list of accepted values; they surface through IntelliSense in VS Code and in the resource type schema. Describe what the property does, not what values it accepts.
- **Keep descriptions unquoted.** Write property descriptions as plain, unquoted text. Do not use `:` or `#`. Ordinary punctuation such as commas, hyphens, parentheses, periods, and slashes are acceptable. If a description needs a colon or other special punctuation, use a `description: |` block.

For example, the initial `redisCaches` Resource Type from above must be enhanced with developer documentation:

```yaml
namespace: Radius.Data
types:
  redisCaches:
    description: |
      The Radius.Data/redisCaches Resource Type adds a Redis cache to an application. Start by adding a redisCaches resource to your application definition Bicep file:

      ```bicep
      resource redis 'Radius.Data/redisCaches@2025-08-01-preview' = {
        name: 'redis'
        properties: {
          application: todolist.id
          environment: environment
          capacity: 'M'
        }
      }
      ```

      Then add a connection from a Container resource to the Redis resource.

      ```bicep
      resource myContainer 'Radius.Compute/containers@2025-08-01-preview' = {
        name: 'myContainer'
        properties: { ... }
        connections: {
          redis: {
            source: redis.id
          }
        }
      }
      ```
    apiVersions:
      '2025-08-01-preview':
        schema:
          type: object
          properties:
            environment:
              type: string
              description: (Required) The Radius Environment ID. Typically set by the rad CLI. Typically value should be `environment`.
            application:
              type: string
              description: (Required) The Radius Application ID. `todolist.id` for example.
            capacity:
              type: string
              enum: [S, M, L, XL]
              description: (Optional) The capacity of the Redis cache.
            host:
              type: string
              readOnly: true
              description: (Read Only) The hostname used to connect to the Redis server.
            port:
              type: string
              readOnly: true
              description: (Read Only) The network port used to connect of the Redis server.
            username:
              type: string
              readOnly: true
              description: (Read Only) The username used to connect to Redis server.
            secrets:
              type: object
              properties:
                password:
                  type: string
                  readOnly: true
                  description: (Read Only) The password used to connect to the Redis server.
          required:
            - environment
            - application
```

### Platform Engineers

Documentation for platform engineers must be provided in a `README.md` file in the Resource Type directory. This README should focus on describing the Recipes provided for the Resource Type across the platform Recipe Packs and the requirements for authoring a custom Recipe. This file should include:

```
## Overview

A brief description of the Resource Type and its purpose.

## Recipes

A list of the Recipes provided for this Resource Type, including the platform Recipe Pack that contains each one and the module the Recipe points to:

| Platform | Recipe Pack | Module Source |
|---|---|---|
| Azure | recipe-packs/azure-aks/azure-aks.bicep | mcr.microsoft.com/bicep/avm/res/cache/redis-enterprise |
| AWS (planned) | recipe-packs/aws-eks/aws-eks.bicep | ... |
| Kubernetes | recipe-packs/kubernetes/default.bicep | ghcr.io/radius-project/kube-recipes/... |

## Recipe Input Properties

A list of properties set by developers and a description of their purpose when authoring a Recipe.

## Recipe Output Properties

A list of read-only properties which are required to be set by the Recipe.
```

Create a `README.md` file in each Recipe directory to provide specific instructions for using that Recipe. Include:

```
## Recipe Description
A brief description of what the Recipe does and how to use it.

## Usage Instructions

```

### Documentation Guidelines

- Include overview of the Resource Type and its purpose
- Provide clear instructions for using the Resource Type and Recipes
- Document any special requirements or limitations
- Provide troubleshooting guidance
- Link to relevant external documentation

## Recipes and Recipe Packs

Recipes for a Resource Type are added to the platform Recipe Packs under `recipe-packs/` at the repository root. Each pack has its own folder (`azure-aks/`, `azure-aci/`, `aws-eks/`, `gcp-kubernetes/`, and `kubernetes/` today, with `aws-ecs/` planned) containing a Bicep file named after the pack (for example `azure-aks/azure-aks.bicep`) that wires its recipes. Each Recipe Pack file declares only a `Radius.Core/recipePacks` resource whose `recipes` map contains an entry for each Resource Type it covers. Environment creation, provider configuration, and Recipe Pack association are separate deployment responsibilities.

Today Radius supports Bicep and Terraform Recipe drivers, so a Recipe can be a Bicep template or a Terraform configuration. It can also point to well-maintained community modules like the [Azure Verified Modules](https://azure.github.io/Azure-Verified-Modules/) or the [AWS Terraform modules](https://registry.terraform.io/namespaces/terraform-aws-modules). When pointing at a standard module, Radius resolves any `{{context.*}}` expressions in the Recipe's `parameters` against the resource being deployed and maps the module's outputs onto the resource's read-only properties via the `outputs` field, so no Radius-specific wrapping is required.

For Azure resources whose names must be globally unique, `{{context.azure.resourceNameHash}}` returns the first 16 lowercase hexadecimal characters of a SHA-256 hash over the lowercased Azure resource-group ID and Radius resource ID. This gives Recipes a stable suffix that meets the naming restrictions of the Azure services in this Recipe Pack.

- Familiarize yourself with the IaC language of your choice, [Bicep](https://learn.microsoft.com/en-us/azure/azure-resource-manager/bicep/overview?tabs=bicep) or [Terraform](https://developer.hashicorp.com/terraform)
- Familiarize yourself with the Radius [Recipe](https://docs.radapp.io/guides/recipes) concept
- Follow this [how-to guide](https://docs.radapp.io/guides/recipes/howto-author-recipes/) to write your first Recipe

### Example Recipe Pack

The example below shows an Azure Recipe Pack (`recipe-packs/azure-aks/azure-aks.bicep`) that registers a Recipe for `Radius.Data/redisCaches` pointing at a standard Azure Verified Module, and a Recipe for `Radius.Compute/containers` using a published Kubernetes container recipe. The developer-authored `size` property is mapped onto a concrete SKU, and the module's outputs are mapped back onto the resource's `host`, `port`, and `url` properties.

```bicep
extension radius

resource recipes 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'redis-azure-avm'
  properties: {
    recipes: {
      'Radius.Data/redisCaches': {
        kind: 'bicep'
        // Standard Azure Verified Module, version pinned with `:<tag>`
        source: 'mcr.microsoft.com/bicep/avm/res/cache/redis-enterprise:0.5.1'
        parameters: {
          // Redis Enterprise names are global, so use a stable hash-based name
          // prefixed with the Cloud Adoption Framework abbreviation (amr = Azure Managed Redis)
          name: 'amr-{{context.azure.resourceNameHash}}'
          // Map the developer-authored `size` enum onto a concrete SKU
          skuName: '{{context.resource.properties.size == "S" ? "Balanced_B0" : "Balanced_B1"}}'
          database: {
            name: 'default'
            accessKeysAuthentication: 'Enabled'
          }
          publicNetworkAccess: 'Enabled'
          enableTelemetry: false
        }
        // Map module outputs onto the resource's read-only properties
        outputs: {
          host: 'hostName'
          port: 'port'
          url: 'primaryConnectionString'
        }
      }
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containers:latest'
      }
    }
  }
}
```

### Recipe Guidelines

- Published Bicep recipes use `edge` for main and `latest` for the newest stable Radius release. A namespace release (`pin_only`) publishes only the immutable source SHA. Neither a namespace nor a Recipe Pack release moves `latest`. The one exception: a Recipe Pack release creates `latest` for an in-repo image the pack references as `:latest` that has never had one, from the image's signed tag for the commit being released. Don't create that first `latest` by hand ([Recipe Pack step 5](../../recipe-packs/README.md#how-to-create-a-new-recipe-pack)).
- Source publications rebuild each recipe into `build-<source-sha>`, compare the digest reported by `rad` with the registry readback, and reject conflicting source-SHA or full-version tags. A [planned Radius final](#publishing-for-a-radius-release) promotes these digests without rebuilding.
- Prefer standard, versioned modules (for example, Azure Verified Modules) where available, and pin the version with the `:<tag>` syntax so deployments are reproducible.
- Recipes should be idempotent, meaning they can be run multiple times without causing issues.
- Map developer-authored properties (such as `size`) onto concrete infrastructure settings using `{{context.*}}` parameter expressions rather than exposing platform-specific properties on the Resource Type.
- Map every read-only property of the Resource Type from a module output via the `outputs` field so consumers can connect to the provisioned resource. See [When a module has no output for a property](#when-a-module-has-no-output-for-a-property) for what to do when the module does not expose one.
- Handle secrets securely: mark sensitive properties `x-radius-sensitive: true` on the Resource Type and never log or expose credentials.
- The Kubernetes Recipe Pack should be self-contained (in-cluster, no cloud provider configuration) so it can serve as the zero-config `kubernetes/` pack.

### Publishing for a Radius release

After a stable Radius release is public, Radius dispatches **Publish Bicep Recipes** on `main`. The run title is `bicep-recipes / <release_identifier>`.

| Dispatch input | Value |
| --- | --- |
| `release_version` | Stable `X.Y.Z`, without `v` |
| `release_identifier` | `vX.Y.Z-<40-hex Radius release commit>` |
| `recipe_source_commit` | 40-hex contrib commit from the Radius plan's top-level `recipeSourceCommit` |

The workflow verifies the public release and tag, reads `.github/release-plans/vX.Y.Z.yaml` at the tag's **commit**, and requires the recipe source to be reachable from contrib `main`. A main push signs one build inventory containing every recipe name and digest and a `recipe-source.txt` subject (the source SHA plus a newline). The final run verifies that statement's workflow identity, main ref and source commit. It never checks out or executes the frozen source, and does not sign old digests as builds of the dispatch commit.

Before freezing the first automated final, set `pin` to the SHA of a successful main build that ran this workflow. Inspect its actual signed recipe names and digests without dispatching a release or writing any tags:

```bash
repo=radius-project/resource-types-contrib
locator=$(mktemp)
printf '%s\n' "$pin" >"$locator"
gh attestation verify "$locator" --repo "$repo" \
  --signer-workflow "$repo/.github/workflows/publish-bicep-recipes.yaml" \
  --source-ref refs/heads/main --source-digest "$pin" --signer-digest "$pin" \
  --deny-self-hosted-runners --format json --jq '.[].verificationResult.statement.subject'
rm -f "$locator"
```

All source tags must still resolve to their signed digests. A missing `X.Y.Z` tag is created by digest; an existing one must match. Only after every version tag succeeds can `latest` move, and a newer stable tag prevents rollback. Retain the version tags. If provenance is missing or a publication fails, repair the original build and retry with the same inputs; **do not substitute current main**.

Manual runs without a version still refresh `edge`. A version-only manual run uses the frozen pin if the stable release plan has one; historical releases without a pin retain the checked-out build path. A manual prerelease may publish its full-version tag, never `latest`. Run `make test-release-automation` with Bash, jq and yq v4 for offline verification and registry retry tests.

### When a module has no output for a property

Each value in `outputs` is the **name of an output the module declares** — not a literal and not a `{{context.*}}` expression, which are resolved only for `parameters`. Two consequences are worth knowing before you add a mapping:

- Naming an output the module does not declare fails validation before the deployment is submitted, so the Recipe cannot be used at all.
- A non-string value such as `port: 3306` is dropped when the Recipe Pack is converted, leaving the property unset with no error at any point.

So a property that a standard module never emits cannot be filled in from `outputs`. When that happens, pick one of these instead of leaving the Resource Type promising a value it will not get:

1. **The value is the same for every Recipe you expect to exist.** Declare the property as an ordinary optional property with a schema `default` instead of `readOnly: true`. Radius materializes the default when the application definition leaves the property unset, and a Recipe that does report the value still overwrites it after deployment. Two things to keep in mind:
   - A `default` on a `readOnly: true` property is ignored, so the property has to be a writable one.
   - Nothing stops an application definition from setting a value the platform will not honor, so the description has to say the value is informational.

   `port` on `Radius.Data/mySqlDatabases`, `Radius.Data/postgreSqlDatabases`, and `Radius.Data/sqlServerDatabases` works this way: the Azure Verified Modules for those services expose no port output, while the services themselves are fixed to the engine's standard port.
2. **The value varies per deployment.** Replace the direct module reference with a Recipe authored in this repository that wraps the module and emits the output itself, under `<Category>/<resourceTypeName>/recipes/<platform>/`. Adding the file is not enough on its own: a Recipe Pack entry resolves its `source` from a registry, so the Recipe also needs to be published as an OCI artifact (see `.github/workflows/publish-bicep-recipes.yaml`) and the pack entry pointed at the published reference.
3. **Neither fits.** Remove the property from the Resource Type. A property the platform cannot populate is worse than an absent one: consumers build connection strings from `CONNECTION_<NAME>_<PROPERTY>` and get a malformed one with no deploy-time error.

Whichever you pick, a Recipe that provisions the resource on something other than the declared default **must** report it as an output. Radius does not detect the mismatch, so the resource would otherwise advertise a value the infrastructure does not use.

### AWS IAM permissions for connected containers

Some AWS services, such as Amazon S3 and Amazon SQS, authorize apps with IAM credentials instead of a password the Recipe returns. A Resource Type for such a service grants access through the `awsIamPolicy` property:

- Declare `awsIamPolicy` as an optional `string` property with `readOnly: true`, and add `awsIamPolicy` to the outputs of every Recipe that creates the AWS resource.
- Set it to a JSON IAM policy document, for example from `string({ Version: '2012-10-17', Statement: [...] })` in Bicep. The value must be a string, not an object, because the `aws-eks` containers Recipe calls `json()` on it.
- List only the actions an app needs, on only the resources the Recipe created. Don't use `"Resource": "*"`.
- The containers Recipe reads only `Statement`. It drops each statement's `Sid`, because IAM rejects duplicate `Sid` values and two connections can return the same one.

When a container connects to the resource, the `aws-eks` containers Recipe adds these statements to the container's IAM role. The role's permissions boundary, set by the platform engineer, caps what they can grant. The Kubernetes Bicep containers Recipe doesn't turn `awsIamPolicy` into an environment variable. For the role and its limits, see [AWS credentials for containers](../../recipe-packs/aws-eks/README.md#aws-credentials-for-containers).

### AWS permissions for Radius Canvas deployments

Radius Canvas deploys AWS Recipes with a deploy role that has PowerUser-style access limited to the environment's region, and no IAM administration. The policy is `buildAwsEnvironmentPermissionPolicy` in `packages/core/src/platforms/aws-identity.ts` in [radius-project/ai-extensions](https://github.com/radius-project/ai-extensions).

The role can create service-linked roles only for Amazon RDS (which Amazon DocumentDB also uses), Amazon ElastiCache, Amazon OpenSearch Service, and, after [radius-project/ai-extensions#1370](https://github.com/radius-project/ai-extensions/pull/1370), Amazon MQ. If your Recipe's service creates another service-linked role on first use, or calls a global endpoint that the region limit blocks, such as Amazon Route 53, Canvas deploys fail until the policy allows it.

Open an issue or pull request in radius-project/ai-extensions alongside your Recipe, and state the permission in the Recipe Pack README, as the [Amazon MQ section](../../recipe-packs/aws-eks/README.md#rabbitmq-requirements-and-limitations) does. That pull request is an example.

## Testing Your Contribution

After creating your Resource Type and Recipes, test them locally using the provided `make` commands.

### Quick Testing Workflow

1. **Set up your environment** (one-time setup):

   ```bash
   make install-radius-cli
   make create-radius-cluster
   ```

2. **Build your Resource Type**:

   ```bash
   make build-resource-type TYPE_FOLDER=Data/redisCaches
   ```

3. **Create the Environment, then deploy and associate the Recipe Pack**:

   A Recipe Pack declares only the reusable `Radius.Core/recipePacks` resource. Add your Resource Type's Recipe to the pack for your target platform, create or configure the target Environment separately, deploy the pack into that Environment, and explicitly associate it. For example, the Azure AKS pack (`recipe-packs/azure-aks/azure-aks.bicep`) holds the Recipe definitions for all Azure-provisioned types:

   ```bash
   # Configure the Radius Azure provider credentials (requires AZURE_* env vars:
   # AZURE_SUBSCRIPTION_ID, AZURE_RESOURCE_GROUP, AZURE_LOCATION, AZURE_TENANT_ID, AZURE_CLIENT_ID)
   AZURE_ENVIRONMENT_NAME=default make configure-azure-provider

   # Deploy the Recipe Pack, supplying only Recipe parameters
   rad deploy recipe-packs/azure-aks/azure-aks.bicep \
     --environment default \
     --parameters routesGatewayName=<gateway-name> \
     --parameters containerImagesRegistry=<registry-path>

   # Associate the deployed pack with the existing Environment
   rad env update default \
     --recipe-packs azure-aks
   ```

4. **Deploy the test application**:

   Deploy your Resource Type's test application against the configured Environment:

   ```bash
   rad deploy Data/redisCaches/test/app.bicep --environment default
   ```

5. **Run the automated tests**:

  ```bash
  make test ENVIRONMENT=default
  ```

For detailed testing instructions, see [Testing Resource Types and Recipes](testing-resource-types-recipes.md).

## Integration with CI/CD Testing

Automated test coverage in the repository's CI/CD pipeline is required for Resource Types and their Recipe Packs. The contribution guide with the steps to follow to update the automated tests can be found in [Contributing Tests for Resource Types](contributing-resource-types-tests.md)

## Making a Resource Type a default in Radius

Every Resource Type in this repository can be registered on demand via `rad resource-type create`. A subset are also registered as defaults in Radius, so they are available out of the box without any user action, paired with the zero-config `kubernetes/` Recipe Pack. The list of default Resource Types is managed in the [Radius repository](https://github.com/radius-project/radius) via [`deploy/manifest/defaults.yaml`](https://github.com/radius-project/radius/blob/main/deploy/manifest/defaults.yaml).

To make a Resource Type available out of the box as a default:

1. Add the Resource Type manifest to this repository and merge the PR.
2. In the [Radius repository](https://github.com/radius-project/radius), add the Resource Type to [`deploy/manifest/defaults.yaml`](https://github.com/radius-project/radius/blob/main/deploy/manifest/defaults.yaml), run `make update-resource-types`, and create a PR. Once this PR is merged, the type is available and the Bicep extension is published.
