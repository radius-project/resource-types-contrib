# Radius.Storage/objectStorage

This type represents one object container. `containerName` defaults to `data`.
`environment` is required; `application` is optional. The API version remains
`2025-08-01-preview`.

## Protocol contract

Select one backend for this type in an Environment. Blob remains the default.
Blob and S3 are different APIs. A recipe change does not convert an application
or move its data.

| Output | Blob recipes | Explicit RustFS recipes |
| --- | --- | --- |
| `protocol` | `azureBlob` (older recipes can omit it) | `s3` |
| `endpoint` | Blob account endpoint | `http://<service>.<namespace>.svc.cluster.local:9000` |
| `accountName` | Blob account name | Absent |
| `secrets.accountKey` | Blob account key | Absent |
| `secrets.connectionString` | Azure Blob connection string | Absent |
| `accessKeyId` | Absent | S3 access key ID |
| `region` | Absent | `us-east-1` |
| `forcePathStyle` | Absent | `true` |
| `secrets.secretAccessKey` | Absent | S3 secret access key |

`secrets.name` is reserved for the Radius-managed Secret name. Secret outputs go
only into that managed Secret. They are not ordinary resource properties.
No S3 output contains a password in a URL or a fake Azure connection string.
All protocol-specific outputs are optional in the shared schema.

The Azure pack uses the Azure Verified Module for managed Blob Storage.
The Kubernetes Blob recipes and default-pack integration are supplied by
[PR517](https://github.com/radius-project/resource-types-contrib/pull/517).
The RustFS alternative is in [`recipes/kubernetes-rustfs`](recipes/kubernetes-rustfs).

## RustFS development backend

The paired Bicep and Terraform recipes use RustFS `1.0.0`, pinned to the same
multi-platform image digest (Linux AMD64 and ARM64). A single `Recreate`
Deployment uses a 1 GiB `ReadWriteOnce` PVC. The full Radius resource ID determines
the object names and selectors. Equal display names do not share data or traffic.
Both recipes track the owned Secret, PVC, Deployment and Service for cleanup.

This is a development server: plain HTTP, root credentials, one replica, no
high availability, and no backup. Deleting the Radius resource deletes its PVC
and data. A Pod restart keeps the PVC. Do not use this recipe for production data.

Bucket initialization uses signed S3 requests. Readiness requires authenticated
access to the bucket. Initialization stops after at most 30 attempts. Each
request has a three-second timeout. Permanent HTTP errors fail immediately;
network errors, conflicts, throttling and server failures have bounded retries.
Invalid bucket names or credentials fail without printing credential values.
Kubernetes can restart a failed Pod; it does not mark a bad configuration ready.

### Credential ownership

Bicep takes only `objectStorageS3CredentialsSecretName`, default
`<resource-name>-s3-credentials`. An operator creates this Secret in the existing
runtime namespace with `data.accessKeyId` and `data.secretAccessKey` (base64-encoded
Kubernetes Secret data). The access ID must contain 8-128 ASCII letters/digits;
the secret must contain 32-128 ASCII letters/digits. Do not use `rustfsadmin`.
Use a cryptographic generator for both values. Missing Secret/key access fails.
The runtime must support reading an `existing core/Secret@v1`; compilation alone
does not prove that operation works on a particular Radius installation.

The recipe copies the keys to an owned Secret. It never writes or deletes the
source Secret and never returns its ID for cleanup. Only the source name goes
into Recipe Pack or Environment parameters, which are readable. `@secure()`
does not protect a credential copied into those properties.

Unchanged Bicep source credentials survive redeployment. A deliberate source
Secret update changes the Pod template on the next deployment and restarts the
server. Consumers must then restart to read the new managed Secret value.
Terraform generates a stable ID from the full resource ID and retains a
48-character cryptographic secret in random-provider state. The result is
sensitive, but state still contains the secret: encrypt it and restrict access.
Use deliberate random-resource replacement for Terraform key rotation.

Both recipes accept `objectStorageS3StorageSize` (default `1Gi`) and
`objectStorageS3StorageClassName` (Bicep empty / Terraform null uses the default).
Changing recipe language is not a state or data migration.

### Pack selection and delivery

[`recipe-packs/kubernetes/s3.bicep`](../../recipe-packs/kubernetes/s3.bicep) creates
the distinct `kubernetes-s3` pack. It includes the non-storage Kubernetes
defaults; it is not an AWS or Azure managed-cloud pack. Supply the immutable
RustFS recipe source and source Secret name. Attach it only to an Environment
whose applications use S3.

For generated local packs, set `RECIPE_PLATFORM_FILTER=kubernetes` and
`OBJECT_STORAGE_PROTOCOL=s3`. The selector defaults to `azureBlob`, rejects an
unknown protocol or missing selected backend, and rejects duplicate type entries.
The Bicep publication input uses `objectstorage-rustfs`, not the legacy ambiguous
`objectstorage` alias. Integration with PR517 must keep Blob publication separate.
Do not move an existing Blob alias to S3.

The local Terraform build script produces `objectStorage-kubernetes-rustfs.zip`
for its cluster module server. This is not a public Terraform release or registry.
No public Terraform source is claimed by this draft.

## Application connection

Use the existing [`test/app.bicep`](test/app.bicep), with
`objectStorageProtocol=s3` for RustFS. The default remains Azure; the resource
name `store`, bucket `data`, and default Blob Secret bindings do not change.
The demo image is a wiring fixture, not an S3 client. Real API tests use a
separate verifier process, not a second application.

An AWS SDK for JavaScript v3 client uses:

```javascript
const client = new S3Client({
  endpoint: process.env.STORAGE_ENDPOINT,
  region: process.env.STORAGE_REGION,
  forcePathStyle: process.env.STORAGE_FORCEPATHSTYLE === 'true',
  credentials: {
    accessKeyId: process.env.STORAGE_ACCESSKEYID,
    secretAccessKey: process.env.STORAGE_SECRETACCESSKEY,
  },
});
// Use STORAGE_CONTAINERNAME as Bucket in each operation.
```

Bind `STORAGE_SECRETACCESSKEY` with `secretKeyRef`, using
`store.properties.secrets.name` and key `secretAccessKey`. On compatible
Container Recipes, a connection named `storage` injects the corresponding
`CONNECTION_STORAGE_*` variables, including the managed secret reference.
Do not bind Blob secret keys for an S3 resource.

## Migration and rollback

Create a **new destination resource** with the chosen protocol and new storage.
Update the application's SDK, endpoint, credentials, region and path-style
settings. Copy objects explicitly with tools that support both source and
destination APIs. Check object counts, contents and metadata. Pause writes,
copy the final changes, then switch the application. Keep the source and its
backup until the rollback window ends. To roll back, restore the application's
old configuration and reconcile writes made after cutover.

Never reuse the old PVC for a different protocol or assume automatic conversion.
This draft also changes the object naming and credential contract from
[PR366](https://github.com/radius-project/resource-types-contrib/pull/366).
Do not apply it in place to an existing PR366 deployment with data. Create a
new destination and use the copy and rollback process above.

## Checks

Run the focused checks from the repository root:

```bash
node --test .github/scripts/tests/test-rustfs-contract.js .github/scripts/tests/test-rustfs-local.js
terraform -chdir=Storage/objectStorage/recipes/kubernetes-rustfs/terraform init -backend=false -input=false
terraform -chdir=Storage/objectStorage/recipes/kubernetes-rustfs/terraform validate
terraform -chdir=Storage/objectStorage/recipes/kubernetes-rustfs/terraform test
bash .github/scripts/tests/test-objectstorage-pack-selection.sh
```

The Node tests need the Radius-bundled compiler at `~/.rad/bin/bicep` (or `BICEP`)
and Docker. They use unique local containers and volumes, then remove them.
Terraform mocks only Kubernetes; its real random provider proves state retains
the secret across applies. Publish the updated object storage and containers
schema extensions and register their local `objectStorage` and `containers`
aliases before compiling the sole app. Keep the `radius` alias for Core types.

`test/kubernetes-rustfs/test.sh` requires a dedicated
Radius test Environment with the RustFS pack already selected. It never changes
the namespace or pack of an existing Environment. Live checks must prove Secret
GET, managed-secret projection, credentials on redeployment, PVC persistence,
same-name resource isolation and cleanup on the target Radius version.
Run it with `OBJECT_STORAGE_RUSTFS_DEDICATED_TEST=1` and five arguments: recipe
directory, `bicep` or `terraform`, full Environment ID, workspace, and existing
namespace. For Bicep, select the default source name `store-s3-credentials`.
The hook creates that fixture through JSON on standard input and refuses to
overwrite an existing Secret. It removes only its own fixture after it verifies
Radius left it in place.
