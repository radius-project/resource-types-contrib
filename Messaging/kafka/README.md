# Radius.Messaging/kafka

## Overview

The **Radius.Messaging/kafka** resource type represents a Kafka-compatible messaging namespace. It allows developers to create a topic and easily connect containers to the messaging endpoint as part of their Radius applications. The developer provides only the `topic` property; the platform Recipe provisions the backing service and maps read-only connection properties such as `host` and `connectionString` back onto the resource.

Developer documentation is embedded in the resource type definition YAML file and is accessible via the `rad resource-type show Radius.Messaging/kafka` command.

## Properties

| Property | Type | Access | Description |
| --- | --- | --- | --- |
| `environment` | string | Required | The Radius Environment ID. Typically set by the `rad` CLI. |
| `application` | string | Optional | The Radius Application ID. |
| `topic` | string | Optional | The Kafka topic/Event Hub name to create. Defaults to `events`. |
| `host` | string | Read only | The host name used to connect to the Kafka-compatible endpoint. Set from the Recipe module's output. |
| `secrets` | object | Read only | Recipe secrets. `secrets.name` references the managed `Radius.Security/secrets` resource; `secrets.connectionString` is the secret key (delivered via that managed secret, never stored on the resource). |

## Recipe Packs

Recipes for this resource type are provided through the platform Recipe Packs at the repository root under [`recipe-packs/`](../../recipe-packs/). A platform engineer configures an Environment by deploying the Recipe Pack for their target platform, which registers the Recipe for `Radius.Messaging/kafka` along with the Recipes for every other Resource Type on that platform.

| Platform | Recipe Pack | Recipe source |
| --- | --- | --- |
| Azure | [`recipe-packs/azure-aks/azure-aks.bicep`](../../recipe-packs/azure-aks/azure-aks.bicep) | Direct module — Azure Verified Module `avm/res/event-hub/namespace` |
| Kubernetes | Register either recipe below in your Environment's Recipe Pack | [Bicep](recipes/kubernetes/bicep/kubernetes-kafka.bicep) or [Terraform](recipes/kubernetes/terraform/main.tf) |

## Kubernetes development recipes

Both recipes run one Apache Kafka 3.9.1 broker and KRaft controller, with a
ClusterIP Service and a 1 GiB ReadWriteOnce PVC in the Environment's Kubernetes
namespace. A default StorageClass with dynamic volume provisioning is required.
No extra recipe parameters or Kafka operator are required. The Pod runs as UID
and GID 1000; the storage driver must support `fsGroup: 1000`.

These recipes are for development only. They use plaintext with no authentication,
TLS, access control, or high availability. Use a private, trusted cluster and
restrict network access. Do not use these recipes for sensitive or production data.
The controller listener binds only to `127.0.0.1:9093`, not the Pod IP. Topic creation and
readiness use a separate listener bound and advertised only on
`127.0.0.1:19092`. They do not need the Service endpoint before Kubernetes
publishes the Pod IP. The Service exposes only ready client endpoints on port
9092. Clients must retry connections during startup and updates.

Both formats derive the same fixed-length identity from the full, lowercased
Radius resource ID: `kafka-` plus a 32-character UUIDv5 value without hyphens.
Bicep uses `guid()`; Terraform uses `uuidv5()` with Bicep's namespace UUID
`11fb06fb-712d-4ddd-98c7-e71bbd588830`. Deployment and Service names are 38
characters; the PVC adds `-data` for 43 characters. Pod labels and both selectors
use this identity, so resources with the same name in different Radius groups
do not share objects or traffic in the same Kubernetes namespace. Service links
are disabled to prevent injected `KAFKA_*` Service variables from becoming broker
settings. These isolation measures adapt the work in
[#361](https://github.com/radius-project/resource-types-contrib/pull/361), with
bounded names and equivalent behavior in Terraform.

The broker advertises `<generated-name>.<namespace>.svc.cluster.local:9092`,
not localhost. Clients must run in the same cluster, with the `cluster.local`
DNS domain. `values.host` is the Service FQDN. `secrets.connectionString` is
`<host>:9092`, a native Kafka `bootstrap.servers` value. Radius delivers it through
the managed secret described above, even though it contains no credentials.
It is **not** an Azure Event Hubs SAS connection string: clients must use the
Kafka protocol with `security.protocol=PLAINTEXT`, not the Event Hubs SDK or
Event Hubs SASL settings. The existing Azure sample container is not a native
Kafka round-trip test.

Both recipes check the raw `topic` before Kubernetes writes: use 1-249 ASCII
letters, digits, dots, underscores or hyphens, but not `.`, `..`,
`__consumer_offsets`, `__transaction_state` or `__cluster_metadata`. Other
double-underscore names, such as `__orders`, are valid. Invalid updates fail
before the `Recreate` Deployment can stop a healthy broker. In particular,
`$(KAFKA_NODE_ID)` is rejected before Kubernetes can expand it.

The startup hook waits for Kafka, then creates `topic` (default `events`) with one
partition and replication factor one. It also checks topic syntax as a safeguard,
and does not recreate an existing topic. Readiness lists topics and checks the
exact name, so `orderXevents` cannot satisfy readiness for `order.events`.
Changing `topic` rolls the Pod and creates the new topic; it does not delete old
topics. Automatic topic creation is disabled. Each resource's UUIDv5 identity is
encoded as a 22-character base64url Kafka cluster ID. Both formats produce the
same ID; it stays stable across restarts and differs between Radius resources.
Kafka keeps the cluster ID stored on an existing PVC: this update does not
reformat or rewrite stored metadata. A volume first formatted by the earlier
fixed-ID recipe keeps that old ID. To give such a broker a distinct cluster ID,
export its messages and restore them into a new volume; do not edit `meta.properties`.

The requested topic uses 16 MiB log segments, a 128 MiB retention budget per
partition and 24-hour retention. The roll interval is five minutes; Kafka checks
retention every 30 seconds. Metadata uses 8 MiB segments and a 32 MiB retention
budget. The offsets and transaction logs each use one partition. These settings
leave room on the 1 GiB claim for active segments, internal logs and cleanup.
Retention is asynchronous, not a hard disk quota: extra topics, changed topic
settings, many consumer groups or compaction can still fill the disk. Monitor
free space and remove unneeded data. Use a sized, managed Kafka service for larger
workloads rather than treating this development recipe as a capacity guarantee.

The Deployment uses `Recreate`, so updates cause downtime but do not start two
brokers on the same data. The PVC preserves data across Pod replacement. Radius
tracks the Deployment, Service, and PVC for cleanup. Deleting the Radius resource
deletes the claim; the StorageClass reclaim policy controls whether the underlying
volume is deleted or retained. This is not a backup.

### Upgrading from bare resource names

The identity change renames the Deployment, Service, and PVC. It does **not**
move data from an earlier `<resource-name>-data` PVC. A new claim starts with
empty Kafka storage, and the Service hostname changes. Do not apply this update
to a deployment with data you need without a backup and a planned migration.
Recipe replacement or Radius cleanup can delete the old claim; its reclaim
policy controls whether the underlying volume survives. Stop writers, back up
or export messages, and test restore into the new broker before removing the old
deployment. Refresh clients from the Radius connection outputs rather than
keeping the previous hostname. There is no automatic data migration.

### Validation

Run these checks from the repository root:

```bash
node --test .github/scripts/tests/test-kafka-kubernetes.js
make test-kafka-inputs
shellcheck Messaging/kafka/recipes/kubernetes/{bicep,terraform}/{create-topic,check-topic}.sh
```

The Terraform module supports 1.5 or later; the mock tests require 1.7 or later.
The Make target copies the module to a temporary directory, then runs `init`,
`validate`, and `test -test-directory=contract-tests`. The tests are outside the
default `tests` directory so older Terraform versions can initialize the module.
Do not run `terraform init` in the source recipe directory: publication archives
the whole directory, and provider binaries in `.terraform` can exceed the
Kubernetes ConfigMap size limit.

In a dedicated local test environment with an OCI registry on port 5000, publish
the Bicep recipe using the Radius-bundled compiler:

```bash
rad bicep publish --file Messaging/kafka/recipes/kubernetes/bicep/kubernetes-kafka.bicep \
  --target br:localhost:5000/radius-recipes/messaging/kafka/recipes/kubernetes/bicep/kubernetes-kafka:latest --plain-http
```

Register either published recipe in a Recipe Pack and attach it to the test
Environment. Deploy a `Radius.Messaging/kafka@2025-08-01-preview` resource with
`topic: 'events'`. From a separate Pod using `apache/kafka:3.9.1`, use
`/opt/kafka/bin/kafka-console-producer.sh` and
`/opt/kafka/bin/kafka-console-consumer.sh` with `--bootstrap-server <host>:9092`
and `--topic events` to send and read a unique message. Record the message text,
replace the broker Pod, and wait for readiness. Do not send another message
after replacement. From the client Pod, read the stored message with:

```bash
/opt/kafka/bin/kafka-console-consumer.sh \
  --bootstrap-server <host>:9092 --topic events \
  --group "persistence-$(date +%s)-$RANDOM" \
  --from-beginning --timeout-ms 30000
```

Check that the output contains the exact recorded message. The fresh group and
`--from-beginning` read existing records; a fresh group alone starts at the end.
The consumer exits after 30 seconds with no new records, which bounds the check.
Repeat deployment without changes to check idempotence. Delete the Radius
resource and check that its Deployment, Service, and PVC are removed.

## Using the resource type

Add a `kafka` resource to your application and connect a container to it. With Radius control-plane support from `radius-project/radius#12709` and Kubernetes Container Recipe support from `resource-types-contrib#300` or later, one connection named `kafka` injects the ordinary `CONNECTION_KAFKA_HOST` value plus the secret-backed `CONNECTION_KAFKA_CONNECTIONSTRING`. No second managed-Secret connection is needed on compatible Kubernetes versions. For custom or backward-compatible Kubernetes configuration, `kafka.properties.secrets.name` remains available as the `secretName` for an explicitly authored `secretKeyRef`. See [`test/app.bicep`](test/app.bicep) for the gradual-adoption example.
