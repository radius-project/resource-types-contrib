# Radius.Storage/objectStorage

## Overview

The **Radius.Storage/objectStorage** resource type represents an object storage
container. The Azure and Kubernetes recipes support the Azure Blob API through
managed Azure Storage or Azurite on Kubernetes. The AWS recipe creates an
Amazon S3 bucket, and the Google Cloud recipe creates a Cloud Storage bucket.
Developers do not supply account keys.
Managed Azure Storage generates its keys. For the Kubernetes Bicep recipe, the
platform engineer supplies an existing Secret name; Terraform retains generated
keys in state. On AWS, apps reach the bucket with their own IAM role and get no keys.
On Google Cloud, apps reach the bucket through workload identity and get no keys.

Developer documentation is embedded in the resource type definition YAML file and is accessible via the `rad resource-type show Radius.Storage/objectStorage` command.

## Properties

| Property | Type | Access | Description |
| --- | --- | --- | --- |
| `environment` | string | Required | The Radius Environment ID. Typically set by the `rad` CLI. |
| `application` | string | Optional | The Radius Application ID. |
| `containerName` | string | Optional | The object container (blob container / S3 bucket) name to create inside the storage account. Defaults to `data`. The Amazon S3 and Cloud Storage recipes replace it with the name of the bucket they create. |
| `protocol` | string | Read only | The API served by the recipe. Kubernetes Blob recipes return `azureBlob`, the Amazon S3 and Scaleway recipes return `s3`, and the Cloud Storage recipe returns `gcs`. Older recipes can omit it. |
| `endpoint` | string | Read only | The object storage endpoint. Set from the Recipe module's `primaryBlobEndpoint` output, the regional S3 endpoint on AWS and Scaleway, or `https://storage.googleapis.com` on Google Cloud. |
| `region` | string | Read only | The cloud region of the bucket. Set by the Amazon S3, Cloud Storage, and Scaleway recipes. |
| `awsIamPolicy` | string | Read only | The JSON IAM policy that lets a connected container use the S3 bucket. Set by the Amazon S3 recipe. |
| `secrets` | object | Read only | Recipe secrets. `secrets.name` references the managed `Radius.Security/secrets` resource; `secrets.connectionString`, `secrets.accountKey` are the secret keys (delivered via that managed secret, never stored on the resource). |
| `accountName` | string | Read only | The Azure Storage account name. Set from the Recipe module's `name` output. |

S3 and Cloud Storage use different APIs. The Amazon S3 recipe returns
`protocol: s3`, and the Cloud Storage recipe returns `protocol: gcs`. Apps need
a client for that API. Changing a pack does not translate API requests or
move data. RustFS/S3 changes on Kubernetes belong in a separate draft follow-up to
[#366](https://github.com/radius-project/resource-types-contrib/pull/366), not in
these Blob recipes. Neither in-cluster service is a managed cloud storage service.

## Recipe Packs

Recipes for this resource type are provided through the platform Recipe Packs at the repository root under [`recipe-packs/`](../../recipe-packs/). A platform engineer configures an Environment by deploying the Recipe Pack for their target platform, which registers the Recipe for `Radius.Storage/objectStorage` along with the Recipes for every other Resource Type on that platform.

| Platform | Recipe Pack | Recipe source |
| --- | --- | --- |
| Azure | [`recipe-packs/azure-aks/azure-aks.bicep`](../../recipe-packs/azure-aks/azure-aks.bicep) | Direct module — Azure Verified Module `mcr.microsoft.com/bicep/avm/res/storage/storage-account:0.32.1` |
| AWS | [`recipe-packs/aws-eks/aws-eks.bicep`](../../recipe-packs/aws-eks/aws-eks.bicep) | [`recipes/aws/bicep/aws-s3-objectstorage.bicep`](recipes/aws/bicep/aws-s3-objectstorage.bicep), an Amazon S3 bucket. See [Object storage on Amazon S3](../../recipe-packs/aws-eks/README.md#object-storage-on-amazon-s3). |
| Google Cloud | [`recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep`](../../recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep) | [`recipes/gcp/bicep/gcp-storage-objectstorage.bicep`](recipes/gcp/bicep/gcp-storage-objectstorage.bicep), a Cloud Storage bucket. See [Object storage on Cloud Storage](../../recipe-packs/gcp-kubernetes/README.md#object-storage-on-cloud-storage). |
| Scaleway | [`recipe-packs/scaleway-kubernetes/scaleway-kubernetes.bicep`](../../recipe-packs/scaleway-kubernetes/scaleway-kubernetes.bicep) | [`recipes/scaleway/bicep/scaleway-objectstorage.bicep`](recipes/scaleway/bicep/scaleway-objectstorage.bicep), a Scaleway Object Storage bucket. See [What an app gets](../../recipe-packs/scaleway-kubernetes/README.md#what-an-app-gets). |

## Using the resource type

Add an `objectStorage` resource to your application and connect a container to it. With Radius control-plane support from `radius-project/radius#12709` and Kubernetes Container Recipe support from `resource-types-contrib#300` or later, one connection named `storage` injects ordinary `CONNECTION_STORAGE_ENDPOINT`, `CONNECTION_STORAGE_ACCOUNTNAME`, and `CONNECTION_STORAGE_CONTAINERNAME` values plus secret-backed `CONNECTION_STORAGE_CONNECTIONSTRING` and `CONNECTION_STORAGE_ACCOUNTKEY`. No second managed-Secret connection is needed on compatible Kubernetes versions. For custom or backward-compatible Kubernetes configuration, `store.properties.secrets.name` remains available as the `secretName` for an explicitly authored `secretKeyRef`. See [`test/app.bicep`](test/app.bicep) for the gradual-adoption example.

## Kubernetes development recipes

The [Bicep recipe](recipes/kubernetes/bicep/kubernetes-objectstorage.bicep) and
[Terraform recipe](recipes/kubernetes/terraform/main.tf) run Azurite **3.35.0**
with the Azure Blob API. They do not provide S3 or GCS APIs. Only the Blob service
is started; Queue and Table services are not exposed. Use an Azure Blob SDK or
client which supports an explicit HTTP Blob endpoint and Azurite's supported
[API versions and operations](https://github.com/Azure/Azurite/tree/v3.35.0#support-matrix).
The startup probe uses API version `2021-12-02`. Newer unsupported API versions
fail rather than bypassing Azurite's version check.

Both recipes create the developer's `containerName` (default `data`) through an
authenticated request before the Pod becomes ready. The name must have 3 to 63
lowercase letters, digits, or hyphens; it must start and end with a letter or
digit and must not contain consecutive hyphens. An invalid name or failed
authentication keeps the Pod unready. Existing containers are kept on redeploy.
Changing `containerName` creates a new container but does not delete the old one.

### Platform parameters

| Parameter | Variant | Default | Description |
| --- | --- | --- | --- |
| `objectStorageCredentialsSecretName` | Bicep only | `<resource-name>-blob-credentials` | Name of an existing Secret in the runtime namespace. Its `accountKey` entry holds the base64 encoding of 64 random bytes. |
| `objectStorageStorageSize` | Both | `1Gi` | PVC capacity. The cluster needs a volume provisioner or a matching pre-provisioned volume. |
| `objectStorageStorageClassName` | Both | Empty | Use the cluster default StorageClass. Set a name to use a specific class. |

**Never put an account key in Recipe Pack or developer recipe parameters.**
Radius stores these parameters without encryption or redaction; a Bicep
`@secure()` parameter would not protect their stored values.

Before deploying Bicep, create the named Secret directly in the runtime namespace
through a trusted platform setup process. Generate its key with a cryptographic
random generator, keep it stable across deployments, and do not use the public
Azurite key. The `accountKey` value is an 88-character base64 string with no
trailing newline. When authoring a Secret manifest, Kubernetes `data.accountKey`
is the base64 encoding of that string (two encoding layers); `stringData.accountKey`
is the string itself. The deployment identity needs permission to read the Secret.
Only the Secret name is passed through recipe parameters. Missing Secrets or
`accountKey` entries fail the deployment; no public-key fallback is used.
The recipe creates a separate managed `accounts` Secret for the Pod and does not
delete or overwrite the operator's source Secret.

Terraform has no credential parameter. It generates 64 random bytes with the
`hashicorp/random` provider and keeps them in the recipe's Terraform state.
Repeated applies preserve the key. State loss or explicit resource replacement
generates a different key; keep state storage encrypted and access restricted.
The Terraform `result` is sensitive, but state still contains the secret values.
Do not pass a generated key back into a Recipe Pack parameter.

Use different source Secrets for stores that need separate access. Reusing the
same key grants access to every Azurite instance that uses it. Both variants
return credentials in the required `result.secrets` contract; do not print or
retain raw recipe deployment outputs. No random Bicep default is used: Radius
does not pass previous resolved defaults to each recipe deployment, so
`newGuid()` would not preserve a key.

The Bicep source Secret is still a **zero-configuration default-pack integration
requirement**: platform setup must create it before the recipe can run.

### Output and storage contract

`result.values` contains `protocol: azureBlob`, `accountName: radiusstorage`, and
`endpoint: http://<generated-name>.<namespace>.svc.cluster.local:10000/radiusstorage`.
`result.secrets` contains `accountKey` and
`connectionString: DefaultEndpointsProtocol=http;AccountName=radiusstorage;AccountKey=<key>;BlobEndpoint=<endpoint>;`.
The developer property `containerName` remains on the Radius resource. It is not
part of the account endpoint. Use the returned connection string rather than
`UseDevelopmentStorage=true`, which would select localhost and the public key.

Both variants name their managed Kubernetes objects `os-` followed by a
32-character UUID derived from the full, lowercase Radius resource ID. Names are
35 characters long, including for long developer names. Stores in different
resource groups have different names. A dedicated `radapp.io/objectstorage-id`
label isolates Service and Deployment selectors from other resource types.
The operator-owned source Secret name is unchanged. If its name equals the
generated managed name, Bicep adds `-managed` only to the copied credentials
Secret. The source Secret is never included in cleanup IDs.

The server loads the same custom key from a Kubernetes Secret. The connection
string includes a path-style Blob endpoint; `--disableProductStyleUrl` prevents
Azurite from treating the Kubernetes DNS name as an account name. The Service
is `ClusterIP` only. It has no public endpoint, TLS, or network policy. HTTP traffic
is not encrypted. Restrict access to trusted development workloads.

A single Deployment uses `Recreate` and a `ReadWriteOnce` PVC mounted at `/data`.
The PVC keeps Blob data and metadata across Pod restarts and recipe updates.
For Bicep key rotation, update the source Secret and redeploy the Radius resource;
the source Secret is read at deployment time, not watched. The recipe then updates
the managed Secret and restarts the Pod. Key changes invalidate previous client
credentials; refresh all consumers. There is no high availability, backup, production durability
guarantee, Azure identity integration, or production performance support.
Use Azure Blob Storage for production workloads.

`result.resources` tracks the managed Secret, PVC, Deployment, and Service for Radius
cleanup. Deleting the Radius resource deletes the claim and can delete all data,
subject to the StorageClass reclaim policy. A `Retain` policy requires manual
volume cleanup. PVC size decreases and StorageClass changes are not supported;
create a new resource and migrate data instead. The external Bicep credentials
Secret is operator-owned and is not included in cleanup IDs.

### Publication and validation

The Bicep source is
`Storage/objectStorage/recipes/kubernetes/bicep/kubernetes-objectstorage.bicep`.
The central publication workflow must register this source before a production
GHCR recipe URI can be used. The Terraform source is the complete directory
`Storage/objectStorage/recipes/kubernetes/terraform`; the local module-server
publisher produces `objectStorage-kubernetes.zip`. These recipes do not themselves
change the default pack or the central publication workflow.

Run local contract checks from the repository root with Radius Bicep, Node.js,
Python 3, Bash, and Terraform 1.7 or later:

```bash
make test-objectstorage-contract
make test-objectstorage-inputs
```

The Terraform target copies the module to a temporary directory, runs init,
format, validation and tests there, then removes the copy. Do not initialize
providers in the recipe source directory: the module publisher archives that
directory, so local provider files would be included in the published module.
CI runs the contract target in the Bicep matrix leg and the Terraform target in
the Terraform leg.

The Node suite compiles the existing Secret reference and checks Bicep snapshots
and probe parity with Terraform. Snapshots substitute only the external Secret
read; they evaluate base64 decoding and resource properties with a fixture key.
The compiled template checks cover the output contract, but do not prove a live
Kubernetes Secret GET. The shell
suite checks direct Secret setup, name-only app parameters, ownership-safe
cleanup, and failure handling without a cluster. Terraform tests use mocked
Kubernetes objects but the real random provider to check key persistence across
repeated applies. To also
test real container creation, Blob upload/list/download/delete, anonymous access
rejection, invalid credentials, and data retention after an Azurite restart,
install Azurite 3.35.0 in a temporary
directory and set `AZURITE_CLI` to its `node_modules/azurite/dist/src/blob/main.js`.
Then run the same Node command. The service test binds localhost port `10000`;
that port must be free. It removes its temporary data and stops its own process.
Without `AZURITE_CLI`, only this service test is skipped.

For end-to-end Radius validation, use a dedicated test cluster with a default
StorageClass. Publish the Bicep recipe with `rad bicep publish` and publish the
Terraform directory with `make build-terraform-recipe`. Register each variant in
turn in a Recipe Pack without any secret-valued parameters, attach the pack to the
test Environment, then run `make test-recipe` with this variant's `RECIPE_PATH`.
For Bicep, the runner dispatches to `test/test-kubernetes.sh <workspace> <environment>`.
This helper creates a unique resource name and its matching source Secret by
piping a generated manifest directly to `kubectl create -f -`. It passes only
`objectStorageResourceName` to the shared `test/app.bicep`, then deletes the source
Secret only after confirmed creation. Use the default Secret-name parameter for
this test. The helper does not change the Environment namespace or Recipe Pack.
See the [testing guide](../../docs/contributing/testing-resource-types-recipes.md).
All platforms use the same `test/app.bicep`, which checks provisioning and consumer
secret wiring with `containerName: 'data'`. Its storage resource name defaults to
`store`, preserving Azure and Terraform defaults. The Kubernetes Bicep helper
supplies a unique name to match its source Secret. Before the shared helper
cleans up a Kubernetes test app, its object storage assertion copies the demo
consumer's managed Secret references into a temporary verification Pod. A bounded
Node client checks that its connection string and key agree, then writes, reads
and deletes a Blob. It does not read or print credential values in the runner.
The assertion applies to both recipe languages and removes only its owned Pod,
including on failure. Azure test behavior is unchanged.
