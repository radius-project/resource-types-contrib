# Radius.Messaging/rabbitMQ

## Overview

The **Radius.Messaging/rabbitMQ** resource type represents a RabbitMQ message broker that speaks AMQP 0-9-1. It allows developers to create and connect to a queue as part of their Radius applications.

Developer documentation is embedded in the resource type definition YAML file and is accessible via the `rad resource-type show Radius.Messaging/rabbitMQ` command.

## Properties

| Property | Type | Access | Description |
| --- | --- | --- | --- |
| `environment` | string | Required | The Radius Environment ID. Typically set by the `rad` CLI. |
| `application` | string | Optional | The Radius Application ID. |
| `queue` | string | Optional | The name of the queue to pre-provision on the broker. The Recipe creates this durable queue when the broker starts. Defaults to `jobs`. |
| `username` | string | Optional | The username the broker is provisioned with. Defaults to `radius`. Avoid `guest` (loopback-only in RabbitMQ). Not sensitive; exposed as a read-only connection value. |
| `password` | string | Optional | The resource ID of a `Radius.Security/secrets` resource containing the broker password under key `password`. If omitted, the Kubernetes Recipe generates a random password and returns it through a managed secret. The AWS Recipe requires it. |
| `host` | string | Read only | The host name used to connect to the broker. The Kubernetes Recipe sets the Service DNS name; the AWS Recipe sets the Amazon MQ broker endpoint. |
| `port` | integer | Read only | The port used to connect to the broker over AMQP 0-9-1: 5672 on Kubernetes, or 5671 on Amazon MQ, which accepts only AMQP over TLS. |
| `secrets` | object | Read only | Managed Recipe secrets created when `password` is omitted. Use `secrets.name` as the `secretName` and `password` as the key in a container `secretKeyRef`. |

## Recipe Packs

Recipes for this resource type are provided through the platform Recipe Packs at the repository root under [`recipe-packs/`](../../recipe-packs/). A platform engineer configures an Environment by deploying the Recipe Pack for their target platform, which registers the Recipe for `Radius.Messaging/rabbitMQ` along with the Recipes for every other Resource Type on that platform.

| Platform | Recipe Pack | Recipe source |
| --- | --- | --- |
| AWS | [`recipe-packs/aws-eks/aws-eks.bicep`](../../recipe-packs/aws-eks/aws-eks.bicep) | Amazon MQ for RabbitMQ broker [`recipes/aws`](recipes/aws). See [RabbitMQ on Amazon MQ](../../recipe-packs/aws-eks/README.md#rabbitmq-on-amazon-mq) for how it differs from the Kubernetes Recipe |
| Azure | [`recipe-packs/azure-aks/azure-aks.bicep`](../../recipe-packs/azure-aks/azure-aks.bicep) | In-cluster RabbitMQ `Deployment` + `Service` on AKS [`recipes/kubernetes`](recipes/kubernetes) |
| Kubernetes | [`recipe-packs/kubernetes/default.bicep`](../../recipe-packs/kubernetes/default.bicep) | In-cluster RabbitMQ `Deployment` + `Service` [`recipes/kubernetes`](recipes/kubernetes) |

## Using the resource type

Add a `rabbitMQ` resource and connect a container to it. With Radius control-plane support from `radius-project/radius#12709` and Kubernetes Container Recipe support from `resource-types-contrib#300` or later, omitting `password` lets one connection named `rabbitmq` inject ordinary `CONNECTION_RABBITMQ_HOST`, `CONNECTION_RABBITMQ_PORT`, and `CONNECTION_RABBITMQ_USERNAME` values plus the Recipe-generated, secret-backed `CONNECTION_RABBITMQ_PASSWORD`. In that case, `queue.properties.secrets.name` remains available for explicitly authored custom or backward-compatible `secretKeyRef` wiring.

If `password` supplies a user-authored `Radius.Security/secrets` resource, the RabbitMQ Recipe emits no managed secret, so the `rabbitmq` connection has no `CONNECTION_RABBITMQ_PASSWORD`. Connect the container directly to the supplied Secret to inject its keys; the test example uses connection `credentials`, which produces `CONNECTION_CREDENTIALS_PASSWORD` on compatible Kubernetes versions. See [`test/app.bicep`](test/app.bicep).

## Kubernetes recipes

Both [`Bicep`](recipes/kubernetes/bicep/kubernetes-rabbitmq.bicep) and
[`Terraform`](recipes/kubernetes/terraform/main.tf) run one RabbitMQ 4 Alpine
broker in the namespace from `context.runtime.kubernetes.namespace`. The recipes
create a ClusterIP Service on port 5672 and import the user and durable queue
before the broker becomes ready. Queue and user names are serialized as JSON.
The password comes from a Secret, not a literal Pod environment value.

These are development recipes. They do not provide TLS, persistent storage, or
high availability. Queue data is lost when the Pod is replaced. `Recreate`
prevents old and new brokers from serving the same Service during an update.

`result.values` contains `host`, `port`, and `username`. With no `password` input,
`result.secrets.password` contains a generated password. Terraform keeps this
password in its state for repeat deployments. Bicep generates a new password on
each deployment unless the operator supplies the secure `generatedPassword`
parameter. A supplied Secret must be in the same namespace and contain a
`password` key. The recipes do not copy, return, or delete that Secret.

`result.resources` tracks the Deployment, Service, ConfigMap, and, only when
generated, the credentials Secret through Kubernetes UCP IDs. Terraform marks
the result sensitive; protect its state because it contains the generated password.

The existing Bicep publication source is
`ghcr.io/radius-project/kube-recipes/rabbitmq:<tag>`. The Terraform module source
directory is `Messaging/rabbitMQ/recipes/kubernetes/terraform`; the local build
script publishes it as `rabbitMQ-kubernetes.zip`. Registration and publication of
the default Recipe Pack are maintained separately.

### Focused checks

Run these commands from the repository root. They require Node.js, the Radius
Bicep compiler, Bash, ShellCheck, and Terraform 1.7 or later. Mock tests do not
contact a cluster. Run Terraform in a temporary module copy. The local build
script archives the whole source directory; an in-place `terraform init` would
include provider binaries and can exceed the ConfigMap size limit.

```bash
(
  set -euo pipefail
  node --test Messaging/rabbitMQ/test/recipes.test.js
  module=$(mktemp -d)
  trap 'rm -rf -- "$module"' EXIT
  cp -R Messaging/rabbitMQ/recipes/kubernetes/terraform/. "$module/"
  cd "$module"
  terraform init -backend=false -input=false
  terraform fmt -check -recursive
  terraform validate
  terraform test
)
```

### Deployment checks

Use an existing, dedicated preview Environment and its configured namespace.
Do not run these commands against a shared cluster or change the Environment's
namespace. The local registry and Terraform module server must already be set up
as described in the [testing guide](../../docs/contributing/testing-resource-types-recipes.md).
The selected kubectl context must point to the dedicated cluster, and the Radius
workspace's default resource group must match `group` below.

Run the following in Bash from the repository root, once with `kind=bicep` and
then with `kind=terraform`. Set `workspace`, `environment`, and `group` to the
dedicated test scope. Build all Kubernetes recipes so that the generated pack
also has the Container and Secret recipes used by the existing test app.

```bash
set -euo pipefail
export RADIUS_PREVIEW=true
kind=bicep # Repeat with terraform.
workspace=rabbitmq-test
environment=rabbitmq-test
group=rabbitmq-test
pack="rabbitmq${kind}test"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

rad workspace switch "$workspace"
RECIPE_PLATFORM_FILTER=kubernetes make build-kubernetes-recipes
RECIPE_PLATFORM_FILTER=kubernetes bash .github/scripts/generate-recipe-pack.sh \
  "$PWD" "$pack" "$scratch/pack.bicep"
jq '.extensions = {radius: .extensions.radius}' bicepconfig.json > "$scratch/bicepconfig.json"
# The generator chooses Terraform when the pack name contains "terraform".
rad deploy "$scratch/pack.bicep" --workspace "$workspace" --group "$group" \
  --environment "$environment"
rad env update "$environment" --preview --workspace "$workspace" --group "$group" \
  --recipe-packs "$pack"
rad env show "$environment" --preview --workspace "$workspace" --group "$group" -o json
rad recipe-pack show "$pack" --workspace "$workspace" --group "$group" -o json
```

Before running the test, inspect the two `show` results. The Environment
must reference only the selected test pack. Its `Radius.Messaging/rabbitMQ`
entry must have the selected `kind` and the matching local source:

| Kind | Expected RabbitMQ source |
| --- | --- |
| Bicep | `reciperegistry:5000/radius-recipes/messaging/rabbitmq/kubernetes/bicep/kubernetes-rabbitmq:latest` |
| Terraform | `http://tf-module-server.radius-test-tf-module-server.svc.cluster.local/rabbitMQ-kubernetes.zip` |

Stop if the source differs. A recipe directory argument alone does not select
which implementation Radius deploys. After this check, run:

```bash
RADIUS_WORKSPACE_OVERRIDE="$workspace" bash .github/scripts/test-recipe.sh \
  "Messaging/rabbitMQ/recipes/kubernetes/$kind" "$environment"
```

The script reuses `test/app.bicep`;
there is no separate app for either language. Check the broker's readiness on
a constrained test node as part of live validation; the CLI probe has a
five-second timeout in both recipes.
