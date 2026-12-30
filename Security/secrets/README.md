## Overview

The Radius.Security/secrets Resource Type stores sensitive data such as tokens, passwords, keys, and certificates. It is used by developers as part of their applications as well as by platform engineers to configure authentication for Radius to access Bicep Recipes stored in OCI registries and Terraform Recipes stored in Git repositories.

Developer documentation is embedded in the Resource Type definition YAML file. Developer documentation is accessible via `rad resource-type show Radius.Security/secrets`.

## Recipes

A list of available Recipes for this Resource Type, including links to the Bicep and Terraform templates:

| Platform | IaC Language | Recipe Name | Stage |
| --- | --- | --- | --- |
| Kubernetes | Bicep | recipes/kubernetes/bicep/kubernetes-secrets.bicep | Alpha |
| Kubernetes | Terraform | recipes/kubernetes/terraform/main.tf | Alpha |
| Azure (ACI) | Bicep | recipes/azure/bicep/azure-keyvault-secrets.bicep | Alpha |
| Azure Container Apps | Bicep | recipes/azure-aca/bicep/azure-aca-secrets.bicep | Alpha |

## Recipe Input Properties

Properties for the Secrets resource are provided to the recipe via the [Recipe Context](https://docs.radapp.io/reference/context-schema/) object. These properties include:

- `context.resource.properties.kind` (string, optional): The kind of content of the Secret. This optional property allows the developer to specify what kind of data is stored in the Secret. When not specified, Recipes should assume `generic`. Recipes may store Secrets as key-value pairs or use secret store-specific features to store as other types. For example, certificates may be stored as Kubernetes secrets of type `tls`.

- `context.resource.properties.data` (object, required): A map of secret names to objects containing values and optional encoding. Each key in the `data` object maps to an object with:
  - `value` (string, required): The secret value. This field is annotated with `x-radius-sensitive`, which means Radius will encrypt it before database storage and redact it during deployment.
  - `encoding` (string, optional): Content encoding of the value. Recipes should assume `string` unless `base64` is specified.

## Using Secrets with Containers

On Kubernetes, a Container can connect directly to a user-authored `Radius.Security/secrets` resource. The Container Recipes inject every data key through a Kubernetes `secretKeyRef` using the uppercased name `CONNECTION_<CONNECTION-NAME>_<SECRET-KEY>`. For example, a connection named `credentials` to a Secret containing `username` and `apiKey` creates `CONNECTION_CREDENTIALS_USERNAME` and `CONNECTION_CREDENTIALS_APIKEY` in every regular and init container. This intentionally differs from the previous `envFrom` behavior: the full generated name is now uppercase instead of preserving the Secret data key's casing.

Set `disableDefaultEnvVars: true` on the connection to disable injection. An explicitly declared container environment variable takes precedence over an automatically generated variable with the same name. Names that collide after uppercasing are rejected. The Azure Recipe stores values in Key Vault and is unchanged by this Kubernetes behavior.

## Recipe Output Properties

The Secrets resource does not have any properties which must be set by a Recipe.

### Azure Container Apps Recipe

The [ACA Recipe Pack](../../recipe-packs/azure-aca/README.md) creates one RBAC-enabled Key Vault per Radius secret. It accepts `kind: 'generic'` (the default) and nonempty string values in `data`; other kinds and base64 values are rejected. Use a secure Bicep parameter for secret values. Values can change and keys can be added; to remove or rename a key, create a new Radius secret and update its consumers.

The Recipe returns `keyVaultUrls` (a map of data keys to versionless URLs) and `userAssignedIdentityId` (a reader with Key Vault Secrets User scoped to this vault) as computed values. It never outputs the secret values. To use it, [connect the secret to a container](../../Compute/containers/README.md#azure-container-apps-recipe). Deleting the Radius app deletes its vault and identity. Azure reserves the soft-deleted vault's name until its retention period ends, so redeploying the same Radius secret into the same group fails. An authorized operator can purge that specific vault, or the app can use a new Radius secret name.

### Azure ACI Key Vault Recipe Outputs

The Azure ACI recipe (`azure-keyvault-secrets.bicep`) provisions an Azure Key Vault and a User Assigned Managed Identity (UAI) with Key Vault Administrator access. It outputs the following values via the Radius `result` object:

| Output Property | Description |
| --- | --- |
| `keyVaultId` | Resource ID of the created Azure Key Vault |
| `keyVaultUri` | URI of the Key Vault (used by Azure SDK to connect) |
| `userAssignedIdentityId` | Resource ID of the UAI |
| `userAssignedIdentityClientId` | Client ID of the UAI (used in application code) |
| `userAssignedIdentityPrincipalId` | Principal (object) ID of the UAI |

### Azure ACI Recipe Details

- **Key Vault naming**: `kv-<first 7 chars of resource name>-<uniqueString>` (stays within the 3–24 char limit)
- **RBAC authorization**: Enabled on the Key Vault (role assignments, not access policies)
- **Soft delete**: Enabled by default
- **Secret kind validation**: The recipe validates required fields per kind:
  - `certificate-pem`: requires `tls.crt` and `tls.key`
  - `basicAuthentication`: requires `username` and `password`
  - `azureWorkloadIdentity`: requires `clientId` and `tenantId`
  - `awsIRSA`: requires `roleARN`
- **Encoding support**: If a secret entry specifies `encoding: 'base64'`, the value is base64-encoded before storage
- **Parameters**: Accepts an optional `location` parameter (defaults to `resourceGroup().location`)

### Azure Terraform deletion

Radius redacts secret values on delete. The recipe supplies an empty value so
Terraform can evaluate the destroy configuration without writing replacement
values. A lifecycle precondition rejects missing or null inputs on create/update.
Purge and Recover permissions allow the Azure provider to remove soft-deleted
secrets during destroy.

Keep this workaround for
[radius-project/radius#13330](https://github.com/radius-project/radius/issues/13330).
Older Terraform state needs a valid-input redeploy on the fixed runtime before
deletion can use saved inputs.

To consume this fix, update the registered Terraform Recipe source to a Git
revision containing the change in
[`recipes/azure/terraform/main.tf`](recipes/azure/terraform/main.tf), or rebuild
and redistribute the module package through your existing delivery channel.
The `Radius.Security` release archive contains YAML manifests and READMEs,
not Terraform modules, and the namespace release workflow publishes Bicep
recipes only. Registering that archive alone does not update a Terraform
Recipe. The repository's Terraform ZIP publishing helper serves a test-cluster
module server; it is not a public release channel. This Terraform change also
does not fix separate Radius Bicep runtime issues.

Run the focused tests with Terraform 1.7 or later:

```sh
make test-azure-secret-inputs
```

The target runs in a temporary copy, so provider downloads and lock files do not
enter the recipe package. CI runs the same target without Azure credentials.

## Non-developer Use Cases

Secrets are also used by platform engineers to configure authentication for Radius to access Bicep templates stored in OCI registries and Terraform templates stored in Git repositories. This functionality uses the `basicAuthentication`, `awsIRSA`, and `azureWorkloadIdentity` kinds. These Secret kinds should only be used by platform engineers and may change in the future.

See the Radius documentation on [private Bicep registries](https://docs.radapp.io/guides/recipes/howto-private-bicep-registry/) and [private Git repositories](https://docs.radapp.io/guides/recipes/terraform/howto-private-registry/) for details on using these Secret kinds.
