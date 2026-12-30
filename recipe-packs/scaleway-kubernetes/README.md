# scaleway-kubernetes Recipe Pack

Object storage and queues on Scaleway, with application containers on any Kubernetes cluster, such as kind. The other types use the Kubernetes Recipes.

This pack is a prototype. It needs Radius with plugins, the Scaleway plugin, and Recipes that aren't published yet.

| Type | Recipe |
| --- | --- |
| `Radius.Storage/objectStorage` | [`scaleway-objectstorage.bicep`](../../Storage/objectStorage/recipes/scaleway/bicep/scaleway-objectstorage.bicep), a private `Scaleway.ObjectStorage/Bucket` |
| `Radius.Messaging/queues` | [`scaleway-queues.bicep`](../../Messaging/queues/recipes/scaleway/bicep/scaleway-queues.bicep), a `Scaleway.Queues/Queue` |
| Everything else | The Kubernetes Recipes |

## Set up

1. Install the Scaleway plugin and register an API key with `rad cloud install` and `rad credential register cloud scaleway`. The plugin's README lists the permissions the key needs.
2. Give the Environment a Scaleway project and region. The Recipes read them from `context.clouds.scaleway`:

   ```bash
   rad env update <environment> --cloud-scope scaleway=projects/<project ID>/regions/<region>
   ```

3. Deploy the pack, and add it to the Environment:

   ```bash
   rad deploy recipe-packs/scaleway-kubernetes/scaleway-kubernetes.bicep \
     --parameters routesGatewayName=<gateway> --parameters containerImagesRegistry=<registry>
   rad env update <environment> --recipe-packs scaleway-kubernetes
   ```

## What an app gets

| Type | Property | Value |
| --- | --- | --- |
| `Radius.Storage/objectStorage` | `protocol` | `s3` |
| | `containerName` | The bucket's name |
| | `endpoint` | `https://s3.<region>.scw.cloud` |
| | `region` | The Environment's region |
| `Radius.Messaging/queues` | `protocol` | `sqs` |
| | `queueName` and `subscriptionName` | The queue's URL. SQS has no subscriptions, so both are the same |

The Recipes return no keys, and Scaleway has no workload identity that gives a pod access. An app that calls the bucket or the queue needs keys from somewhere else: a Scaleway API key for the bucket, and an SQS credential for the queue.

## Good to know

- Scaleway refuses to delete a bucket that has objects, so deleting the app fails until the bucket is empty.
- Names have a hash of the project, the Environment's Kubernetes namespace, and the resource's ID, so a redeploy keeps them. Changing `namePrefix` replaces the bucket and the queue.
- Queues have no tags on Scaleway, so only the bucket names its application, environment, and resource.
