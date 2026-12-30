// Default Radius recipe pack
//
// Deploy into an existing Environment (see README.md for the bicepconfig.json
// prerequisite and for when `rad env update` is needed):
//   rad deploy recipe-packs/kubernetes/default.bicep --group default --environment default
//
// Deploying to this ID overwrites Radius's built-in default pack:
// /planes/radius/local/resourceGroups/default/providers/Radius.Core/recipePacks/default

extension radius

resource kubernetesRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'default'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containers:latest'
      }
      'Radius.Compute/containerImages': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containerimages:latest'
        parameters: {
          registry: 'localhost:31500'
          registrySecretName: ''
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
      'Radius.Storage/objectStorage': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/objectstorage:latest'
      }
      'Radius.Dapr/stateStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprstatestores:latest'
      }
      'Radius.Dapr/pubSubBrokers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprpubsubbrokers:latest'
      }
      'Radius.Dapr/secretStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprsecretstores:latest'
      }
      'Radius.Dapr/configurationStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprconfigurationstores:latest'
      }
    }
  }
}
