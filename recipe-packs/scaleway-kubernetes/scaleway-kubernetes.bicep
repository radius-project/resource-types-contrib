extension radius

@description('Start of the name of every bucket and queue the Recipes create. The Recipes add a hash, so the default works for every Environment. Lowercase letters, digits, and hyphens.')
@minLength(1)
@maxLength(24)
param namePrefix string = 'radius'

@description('Name of the Kubernetes Gateway resource that Radius.Compute/routes attach to. Must already exist in the cluster.')
param routesGatewayName string

@description('Namespace where the Kubernetes Gateway resource for Radius.Compute/routes is located.')
param routesGatewayNamespace string = 'default'

@description('Registry path (e.g. ghcr.io/my-org) that Radius.Compute/containerImages pushes built images to.')
param containerImagesRegistry string

@description('Name of the Kubernetes Secret holding registry credentials for Radius.Compute/containerImages. Leave empty for an unauthenticated registry.')
param containerImagesRegistrySecretName string = ''

resource scalewayKubernetesRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'scaleway-kubernetes'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containers:latest'
      }
      'Radius.Storage/objectStorage': {
        kind: 'bicep'
        // A local test copy, until the Scaleway recipes are published to ghcr.io.
        source: 'localhost:5012/recipes/objectstorage:video2'
        plainHttp: true
        parameters: {
          bucketNamePrefix: namePrefix
        }
      }
      'Radius.Messaging/queues': {
        kind: 'bicep'
        // A local test copy, until the Scaleway recipes are published to ghcr.io.
        source: 'localhost:5012/recipes/queues:video2'
        plainHttp: true
        parameters: {
          namePrefix: namePrefix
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
