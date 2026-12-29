# GCP Kubernetes Recipe Pack

This folder contains the **GCP Kubernetes Recipe Pack**, a prototype that provisions Radius Resource Types on Google Cloud while application containers run on any Kubernetes cluster, such as kind. Deploying the pack creates only a reusable `Radius.Core/recipePacks` resource. Create and configure the target Radius Environment separately, then associate the pack with it.

| File | Description |
| --- | --- |
| `gcp-kubernetes.bicep` | Recipe Pack wiring the Bicep recipes for the Google Cloud and Kubernetes types. |
| `setup/gcp-setup.sh` | One-time Google Cloud setup that lets pods use Google credentials, on a cluster without a metadata server or on GKE. |

## Recipes in this pack

| Resource Type | Kind | Source |
| --- | --- | --- |
| `Radius.Compute/containers` | Bicep | `ghcr.io/radius-project/gcp-kubernetes-recipes/containers` (Kubernetes Deployment with Google credentials) |
| `Radius.Storage/objectStorage` | Bicep | `ghcr.io/radius-project/gcp-kubernetes-recipes/objectstorage` (Cloud Storage bucket) |
| `Radius.Messaging/queues` | Bicep | `ghcr.io/radius-project/gcp-kubernetes-recipes/queues` (Pub/Sub topic and subscription) |
| `Radius.Compute/containerImages` | Bicep | `ghcr.io/radius-project/kube-recipes/containerimages` |
| `Radius.Compute/persistentVolumes` | Bicep | `ghcr.io/radius-project/kube-recipes/persistentvolumes` |
| `Radius.Compute/routes` | Bicep | `ghcr.io/radius-project/kube-recipes/routes` |
| `Radius.Security/secrets` | Bicep | `ghcr.io/radius-project/kube-recipes/secrets` |
| `Radius.Data/mySqlDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/mysqldatabases` |
| `Radius.Data/mongoDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/mongodatabases` |
| `Radius.Data/postgreSqlDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/postgresqldatabases` |
| `Radius.Data/redisCaches` | Bicep | `ghcr.io/radius-project/kube-recipes/rediscaches` |
| `Radius.Data/sqlServerDatabases` | Bicep | `ghcr.io/radius-project/kube-recipes/sqlserverdatabases` |
| `Radius.Messaging/kafka` | Bicep | `ghcr.io/radius-project/kube-recipes/kafka` |
| `Radius.Messaging/rabbitMQ` | Bicep | `ghcr.io/radius-project/kube-recipes/rabbitmq` |

The Google Cloud Recipe sources are [`Compute/containers/recipes/gcp/bicep/gcp-kubernetes-containers.bicep`](../../Compute/containers/recipes/gcp/bicep/gcp-kubernetes-containers.bicep), [`Storage/objectStorage/recipes/gcp/bicep/gcp-storage-objectstorage.bicep`](../../Storage/objectStorage/recipes/gcp/bicep/gcp-storage-objectstorage.bicep), and [`Messaging/queues/recipes/gcp/bicep/gcp-pubsub-queues.bicep`](../../Messaging/queues/recipes/gcp/bicep/gcp-pubsub-queues.bicep). The other types run in the cluster with the Kubernetes Recipes. `Radius.Messaging/kafka` and `Radius.Messaging/rabbitMQ` stay on Kubernetes, because they are wire protocols that Pub/Sub doesn't serve.

## Parameters

| Parameter | Description |
| --- | --- |
| `workloadIdentityProvider` | Full name of the workload identity pool provider that trusts the cluster, `projects/<project number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>`. `setup/gcp-setup.sh` prints it. Leave it empty on a cluster whose metadata server gives pods Google credentials, such as GKE with Workload Identity Federation for GKE. Optional; defaults to empty. |
| `objectStorageBucketNamePrefix` | Start of every bucket name, such as `contoso-dev-radius`: 1 to 49 lowercase letters, digits, and hyphens that don't start with `goog` or contain `google`. Apps get access to buckets whose names start with it and a hyphen, so use the value you gave `setup/gcp-setup.sh`. `Radius.Messaging/queues` starts its topic and subscription names with it too, and needs it to start with a letter. A follow-up will rename it to a prefix that isn't specific to buckets. |
| `routesGatewayName` | Name of the existing Kubernetes Gateway resource that `Radius.Compute/routes` attach to. |
| `routesGatewayNamespace` | Namespace of the Gateway resource for `Radius.Compute/routes`. Defaults to `default`. |
| `containerImagesRegistry` | Registry path that `Radius.Compute/containerImages` pushes built images to. |
| `containerImagesRegistrySecretName` | Name of the Kubernetes Secret with registry credentials for `Radius.Compute/containerImages`. Leave empty for an unauthenticated registry. |

## Google credentials for containers

The `Radius.Compute/containers` Recipe deploys the same Kubernetes resources as the Kubernetes Recipe, and runs the pods as a service account of their own, named `radius-app-<name>`. When `workloadIdentityProvider` is set, it also gives the pods Google credentials through [workload identity federation](https://cloud.google.com/iam/docs/workload-identity-federation-with-kubernetes):

1. A projected service account token at `/var/run/secrets/radapp.io/gcp/token`, with the provider's default allowed audience, `https://iam.googleapis.com/<provider>`. The kubelet renews it before it expires.
2. A ConfigMap named `radius-app-<name>-gcp` with an `external_account` credential configuration that reads that token. It holds no secret.
3. `GOOGLE_APPLICATION_CREDENTIALS`, set to the configuration's path, and `GOOGLE_CLOUD_PROJECT`, set to the Environment's project, in every container, init containers included. A variable the container sets keeps its value.

A Google Cloud client library finds the configuration as Application Default Credentials and exchanges the token with Google STS for a short-lived access token. No keys are stored. Without `workloadIdentityProvider`, the Recipe adds only the service account and `GOOGLE_CLOUD_PROJECT`.

The pods' permissions come from `setup/gcp-setup.sh`, which grants them to every pod in the Environment's namespace. Unlike the AWS EKS pack, connections don't change a pod's permissions, because the `gcp` Bicep extension has no IAM types yet.

### Container requirements and limitations

- The cluster's provider in the pool must have the cluster's current signing keys. kind makes new keys each time it creates a cluster, so run `setup/gcp-setup.sh` again after you recreate the cluster.
- Every pod in the Environment's namespace has the same permissions, including pods that Radius didn't create.
- Federated identities can't sign Cloud Storage URLs.
- Client libraries need `external_account` support, for example the Go `cloud.google.com/go/auth` and `golang.org/x/oauth2/google` packages, and current Python, Java, and Node.js libraries.

## Object storage on Cloud Storage

The `Radius.Storage/objectStorage` Recipe creates one regional Cloud Storage bucket in the Environment's region, with the `STANDARD` storage class, uniform bucket-level access, and public access prevention enforced. Workload identity federation requires uniform bucket-level access. The bucket has the labels `radapp-io-application`, `radapp-io-environment`, and `radapp-io-resource`, set to the lowercase names. The Recipe returns no keys.

| Property | Value |
| --- | --- |
| `protocol` | `gcs` |
| `containerName` | The bucket name |
| `endpoint` | `https://storage.googleapis.com` |
| `region` | The Environment's region |

The bucket is named `<objectStorageBucketNamePrefix>-<hash>`. The hash covers the project, the Environment's Kubernetes namespace, and the Radius resource ID, because Radius resource IDs repeat across installations and bucket names are global. The Recipe can't use the developer's `containerName`; it returns the bucket name as `containerName` instead. Pass it to the Cloud Storage client.

### Object storage requirements and limitations

- The Environment needs a `Radius.Storage/objectStorage` type whose `protocol` allows `gcs`. Until a Radius release includes it, register it from this repository with `rad resource-type create objectStorage --from-file Storage/objectStorage/objectStorage.yaml`.
- The Environment needs a Google Cloud project and region. Otherwise the deploy fails before any Google Cloud call.
- Cloud Storage's always free tier covers regional buckets only in `us-central1`, `us-east1`, and `us-west1`.
- Changing `containerName` or the region doesn't change the bucket. Changing the project or the Environment's Kubernetes namespace changes its name, so the next deploy creates an empty bucket and then deletes the old one.
- Cloud Storage deletes only empty buckets, and Radius doesn't empty a bucket before it deletes it. Empty the bucket, for example with `gcloud storage rm "gs://<bucket>/**"`, then delete again.
- The credentials Radius uses for Google Cloud need permission to create, read, update, and delete buckets.

## Queues on Pub/Sub

The `Radius.Messaging/queues` Recipe creates one Pub/Sub topic and one subscription to it, with a 20-second ack deadline. Both have the same `radapp-io-*` labels as the buckets. The Recipe returns no keys.

| Property | Value |
| --- | --- |
| `protocol` | `pubsub` |
| `queueName` | The topic's full name, `projects/<project>/topics/<topic>` |
| `subscriptionName` | The subscription's full name, `projects/<project>/subscriptions/<topic>-sub` |

The topic is named `<objectStorageBucketNamePrefix>-<resource name>-<hash>`, and the subscription adds `-sub`. The hash covers the project, the Environment's Kubernetes namespace, and the Radius resource ID, because Pub/Sub names are unique per project and Radius resource IDs repeat across Environments and installations.

The Recipe grants no permissions. `setup/gcp-setup.sh` grants the pods in each Environment namespace `roles/pubsub.publisher` and `roles/pubsub.subscriber` on the whole project, because IAM conditions can't limit Pub/Sub by name. Grants on one topic and subscription need IAM types in the `gcp` Bicep extension.

### Queue requirements and limitations

- Register the type first: `rad resource-type create queues --from-file Messaging/queues/queues.yaml`. No Radius release has it, and the pack references it.
- Application templates need a local Bicep extension for the type. See [Registering the type](../../Messaging/queues/README.md#registering-the-type).
- The Environment needs a Google Cloud project and region. Otherwise the deploy fails before any Google Cloud call.
- Changing the project or the Environment's Kubernetes namespace changes the names, so the next deploy creates a new topic and subscription and deletes the old ones with their messages.
- The credentials Radius uses for Google Cloud need permission to create, read, update, and delete topics and subscriptions.

## One-time Google Cloud setup

[`setup/gcp-setup.sh`](setup/gcp-setup.sh) prepares a project for this pack on a cluster without a metadata server. Run it with `gcloud` signed in as a project owner and `kubectl` pointed at the cluster:

```bash
recipe-packs/gcp-kubernetes/setup/gcp-setup.sh \
  --project <project-id> \
  --bucket-prefix <bucket-prefix> \
  --namespace <environment-namespace> \
  --context <kubectl-context>
```

It does the following, and is safe to run again:

1. Enables the IAM, IAM credentials, STS, Resource Manager, Cloud Storage, and Pub/Sub APIs.
2. Creates the workload identity pool `radius`, or restores it if it was deleted in the last 30 days.
3. Creates or updates the OIDC provider `kubernetes` with the cluster's issuer and its current signing keys, read with `kubectl get --raw /openid/v1/jwks`. The cluster doesn't need a public issuer. The provider maps `google.subject` to the token's subject and `attribute.namespace` to its namespace.
4. Grants the pods in each `--namespace` `roles/storage.objectUser` on buckets whose names start with the prefix and a hyphen, and `roles/pubsub.publisher` and `roles/pubsub.subscriber` on the project. IAM conditions can't limit Pub/Sub by name, so the Pub/Sub grants cover every topic and subscription in the project.
5. Grants UCP's service account, `radius-system/ucp`, `roles/storage.admin` and `roles/pubsub.editor`, so Radius can use the same provider. UCP's pod needs a projected token with the same audience.

It prints the pack parameters. `--dry-run` reads nothing from Google Cloud, and prints the `gcloud` commands that change it instead of running them. Pass `--project-number` to fill in the project number; otherwise the commands show `PROJECT_NUMBER`. Run `recipe-packs/gcp-kubernetes/setup/gcp-setup.sh --help` for the other options.

`--remove`, with the same options, deletes the app grants of each `--namespace` that setup added, and skips the ones the project's policy doesn't have. It keeps the pool, the provider, and UCP's grants, which other Environments can share.

### Setup on GKE

On GKE, pods get Google credentials from the GKE metadata server through [Workload Identity Federation for GKE](https://cloud.google.com/kubernetes-engine/docs/concepts/workload-identity), so add `--gke` with the cluster's name and location, and leave `workloadIdentityProvider` empty:

```bash
recipe-packs/gcp-kubernetes/setup/gcp-setup.sh --gke \
  --cluster <cluster> --location <region-or-zone> \
  --project <project-id> \
  --bucket-prefix <bucket-prefix> \
  --namespace <environment-namespace>
```

It creates no pool or provider and reads no cluster keys. It checks that the cluster uses the project's pool, `<project-id>.svc.id.goog`, and that every node pool of a Standard cluster runs the GKE metadata server, and otherwise fails with the `gcloud` command that fixes it. It then grants every pod in each namespace, `principalSet://iam.googleapis.com/projects/<project number>/locations/global/workloadIdentityPools/<project-id>.svc.id.goog/namespace/<namespace>`, `roles/storage.objectUser` on buckets whose names start with the prefix and a hyphen, and `roles/pubsub.publisher` and `roles/pubsub.subscriber` on the project. These are the grants Radius Canvas makes for a GKE Environment, so either can remove the other's. It grants nothing to UCP.

Workload identity federation, STS, and IAM have no charge.

## Deploying

Create and configure the Environment first. `rad env create` needs the Kubernetes namespace to exist:

```bash
kubectl create namespace <namespace>

rad env create default \
  --kubernetes-namespace <namespace> \
  --cloud-scope gcp=projects/<project-id>/locations/us-central1
```

Deploy the Recipe Pack into that existing Environment, supplying the values that `setup/gcp-setup.sh` printed:

```bash
rad deploy recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep \
  --environment default \
  --parameters workloadIdentityProvider=<provider> \
  --parameters objectStorageBucketNamePrefix=<bucket-prefix> \
  --parameters routesGatewayName=<gateway-name> \
  --parameters containerImagesRegistry=<registry-path>
```

Finally, associate the pack with the Environment:

```bash
rad env update default \
  --recipe-packs gcp-kubernetes
```

### Using Recipes from a local registry

The `gcp-kubernetes-recipes` images aren't published yet. To use Recipes from this checkout on a kind cluster that pulls from a local registry, publish them and write a copy of the pack that points at them. The Recipes use `extension gcp`, so first add the `gcp` Bicep extension to `bicepconfig.json`. `rad cloud install` writes it, `gcp.tgz`, when it installs the GCP cloud definition:

```bash
rad cloud install <radius-cloud-gcp checkout> --extension <dir>/gcp.tgz
GCP_BICEP_EXTENSION=<dir>/gcp.tgz ./.github/scripts/update-bicepconfig.sh

RECIPE_REGISTRY_HOST=localhost:5011 RECIPE_REGISTRY_CLUSTER_HOST=gcp-demo-registry:5000 \
  bash .github/scripts/prepare-local-recipe-pack.sh \
  recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep \
  recipe-packs/gcp-kubernetes/gcp-kubernetes.local.bicep
```

`RECIPE_REGISTRY_HOST` is where the Recipes are pushed from this machine, and `RECIPE_REGISTRY_CLUSTER_HOST` is the same registry as Radius reaches it from the cluster. Deploy `gcp-kubernetes.local.bicep` as above, then delete it.

## Testing

Pull requests evaluate the containers Recipe with `bicep snapshot` and check that every container, init containers too, runs as its own service account and reads a token with the provider's audience through the credential configuration, that a variable the container sets keeps its value, that the Recipe adds no credentials without a provider, and that a malformed provider fails before any change. They test `setup/gcp-setup.sh` against stub `gcloud` and `kubectl` commands for a missing, active, and deleted pool and provider, for GKE clusters with and without the project's pool and the GKE metadata server, and for `--remove`, and check that `--dry-run` runs no `gcloud`. They also deploy and activate the pack on a local cluster. Run these with `make test-gcp-recipe-pack`.

The object storage Recipe check needs the `gcp` Bicep extension, which isn't published yet, so it runs only locally: `GCP_BICEP_EXTENSION=<dir>/gcp.tgz make test-gcp-objectstorage`. It checks the bucket settings and labels, the outputs, that names keep their prefix, fit 63 characters, and don't change with `containerName` or the region, and that bad prefixes and an Environment without Google Cloud fail before any Google Cloud call. The queues Recipe check works the same way, with `GCP_BICEP_EXTENSION=<dir>/gcp.tgz make test-gcp-queues`. It checks the topic, the subscription to it, the labels, the outputs, that names don't change and hash the project, namespace, and resource ID, and that bad prefixes and an Environment without Google Cloud fail before any Google Cloud call. All three checks also confirm that the pack passes exactly the parameters each Recipe declares.

The pack was deployed by hand on a kind cluster running Radius with a GCP fake in place of Google Cloud. A connected container got the bucket's name, `protocol` `gcs`, and Google credentials, and its token had the provider's audience and the container's own service account. An unchanged redeploy only read the bucket. Neither Recipe has been deployed against a real Google Cloud project yet.
