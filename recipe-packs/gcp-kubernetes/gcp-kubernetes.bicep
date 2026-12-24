extension radius

@description('Full name of the workload identity pool provider that trusts the cluster, projects/<project number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>. Radius.Compute/containers gives pods credentials from it. Leave empty on GKE, where the metadata server gives pods credentials. See recipe-packs/gcp-kubernetes/README.md.')
param workloadIdentityProvider string = ''

@description('Start of the name of every Cloud Storage bucket that Radius.Storage/objectStorage creates, such as contoso-dev-radius, and of every Pub/Sub topic and subscription that Radius.Messaging/queues creates. Apps get access to buckets whose names start with it followed by a hyphen. Lowercase, at most 49 characters. See recipe-packs/gcp-kubernetes/README.md.')
param objectStorageBucketNamePrefix string

@description('Name of the Kubernetes Gateway resource that Radius.Compute/routes attach to. Must already exist in the cluster.')
param routesGatewayName string

@description('Namespace where the Kubernetes Gateway resource for Radius.Compute/routes is located.')
param routesGatewayNamespace string = 'default'

@description('Registry path (e.g. ghcr.io/my-org) that Radius.Compute/containerImages pushes built images to.')
param containerImagesRegistry string

@description('Name of the Kubernetes Secret holding registry credentials for Radius.Compute/containerImages. Leave empty for an unauthenticated registry.')
param containerImagesRegistrySecretName string = ''

resource gcpKubernetesRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'gcp-kubernetes'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/gcp-kubernetes-recipes/containers:latest'
        parameters: {
          workloadIdentityProvider: workloadIdentityProvider
        }
      }
      'Radius.Storage/objectStorage': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/gcp-kubernetes-recipes/objectstorage:latest'
        parameters: {
          bucketNamePrefix: objectStorageBucketNamePrefix
        }
      }
      'Radius.Messaging/queues': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/gcp-kubernetes-recipes/queues:latest'
        parameters: {
          namePrefix: objectStorageBucketNamePrefix
        }
      }
      'Radius.Compute/containerImages': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containerimages:latest'
        parameters: {
          registry: containerImagesRegistry
          registrySecretName: containerImagesRegistrySecretName
        }
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/persistentvolumes:latest'
      }
      'Radius.Compute/routes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/routes:latest'
        parameters: {
          gatewayName: routesGatewayName
          gatewayNamespace: routesGatewayNamespace
        }
      }
      'Radius.Security/secrets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/secrets:latest'
      }
      'Radius.Data/mySqlDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/mysqldatabases:latest'
      }
      'Radius.Data/mongoDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/mongodatabases:latest'
      }
      'Radius.Data/postgreSqlDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/postgresqldatabases:latest'
      }
      'Radius.Data/redisCaches': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/rediscaches:latest'
      }
      'Radius.Data/sqlServerDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/sqlserverdatabases:latest'
      }
      'Radius.Messaging/kafka': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/kafka:latest'
      }
      'Radius.Messaging/rabbitMQ': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/rabbitmq:latest'
      }
    }
  }
}
