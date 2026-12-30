# Radius.Messaging/queues

## Overview

The **Radius.Messaging/queues** resource type represents a message queue that apps send messages to and receive them from. Developers do not supply keys. Apps read `protocol` to choose a client.

Developer documentation is embedded in the resource type definition YAML file and is accessible via the `rad resource-type show Radius.Messaging/queues` command.

## Properties

| Property | Type | Access | Description |
| --- | --- | --- | --- |
| `environment` | string | Required | The Radius Environment ID. Typically set by the `rad` CLI. |
| `application` | string | Optional | The Radius Application ID. |
| `protocol` | string | Read only | The messaging API served by the recipe. The Google Cloud recipe returns `pubsub`, and the Scaleway recipe returns `sqs`. |
| `queueName` | string | Read only | What apps send messages to. On Pub/Sub, the topic's full name, `projects/<project>/topics/<topic>`. On SQS, the queue's URL. |
| `subscriptionName` | string | Read only | What apps receive messages from. On Pub/Sub, the subscription's full name, `projects/<project>/subscriptions/<subscription>`. On SQS, the queue's URL. |

A connection named `jobs` injects `CONNECTION_JOBS_PROTOCOL`, `CONNECTION_JOBS_QUEUENAME`, and `CONNECTION_JOBS_SUBSCRIPTIONNAME`.

## Recipe Packs

| Platform | Recipe Pack | Recipe source |
| --- | --- | --- |
| Google Cloud | [`recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep`](../../recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep) | [`recipes/gcp/bicep/gcp-pubsub-queues.bicep`](recipes/gcp/bicep/gcp-pubsub-queues.bicep), a Pub/Sub topic and one subscription. See [Queues on Pub/Sub](../../recipe-packs/gcp-kubernetes/README.md#queues-on-pubsub). |
| Scaleway | [`recipe-packs/scaleway-kubernetes/scaleway-kubernetes.bicep`](../../recipe-packs/scaleway-kubernetes/scaleway-kubernetes.bicep) | [`recipes/scaleway/bicep/scaleway-queues.bicep`](recipes/scaleway/bicep/scaleway-queues.bicep), one queue that speaks the Amazon SQS API. |

No other pack has a Recipe for this type yet, so an Environment without one of these packs can't deploy it.

## Registering the type

No Radius release includes this type yet. Register it in the Environment before you deploy a Recipe Pack that references it:

```bash
rad resource-type create queues --from-file Messaging/queues/queues.yaml
```

The published `radius` Bicep extension doesn't have the type either, so build a local extension for the application template and map it in `bicepconfig.json`:

```bash
rad bicep publish-extension --from-file Messaging/queues/queues.yaml --target queues.tgz
```

```json
{
  "extensions": {
    "queues": "./queues.tgz"
  }
}
```

Then add `extension queues` to the template. See [`test/app.bicep`](test/app.bicep).
