extension radius

@minLength(1)
@description('Published immutable RustFS Bicep recipe source, without br:. Use the objectstorage-rustfs alias, never the Blob alias. This draft does not publish artifacts.')
param objectStorageRustfsRecipeSource string

@minLength(1)
@description('Existing operator-owned Secret name with accessKeyId and secretAccessKey keys in the runtime namespace.')
param objectStorageS3CredentialsSecretName string

resource kubernetesS3RecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'kubernetes-s3'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containers:latest'
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/persistentvolumes:latest'
      }
      'Radius.Compute/routes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/routes:latest'
        parameters: {
          gatewayName: 'radius'
          gatewayNamespace: 'radius-system'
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
      'Radius.Data/postgreSqlDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/postgresqldatabases:latest'
      }
      'Radius.Data/redisCaches': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/rediscaches:latest'
      }
      'Radius.Messaging/rabbitMQ': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/rabbitmq:latest'
      }
      'Radius.Storage/objectStorage': {
        kind: 'bicep'
        source: objectStorageRustfsRecipeSource
        parameters: {
          objectStorageS3CredentialsSecretName: objectStorageS3CredentialsSecretName
        }
      }
    }
  }
}
