extension radius

@description('Registry path for container image builds, for example ghcr.io/example.')
param containerImagesRegistry string

@description('Name of an existing Kubernetes Secret with username and password keys for image builds. Empty selects an unauthenticated registry.')
param containerImagesRegistrySecretName string = ''

@description('Name of the existing Gateway used by routes.')
param routesGatewayName string = 'radius'

@description('Namespace of the existing Gateway used by routes.')
param routesGatewayNamespace string = 'radius-system'

@description('Name of an existing MongoDB credential Secret with a password key. Empty uses credentials retained in protected Terraform state.')
param mongoCredentialsSecretName string = ''

@description('Set to Y only after the operator accepts the Microsoft SQL Server license terms. Empty does not pass consent and SQL Server deployment fails.')
@allowed([
  ''
  'Y'
])
param sqlServerAcceptEula string = ''

resource kubernetesTerraformRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'kubernetes-terraform'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/containers/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Compute/containerImages': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/containerImages/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
        parameters: {
          registry: containerImagesRegistry
          registrySecretName: containerImagesRegistrySecretName
        }
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/persistentVolumes/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Compute/routes': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/routes/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
        parameters: {
          gateway_name: routesGatewayName
          gateway_namespace: routesGatewayNamespace
        }
      }
      'Radius.Security/secrets': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Security/secrets/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Data/mySqlDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/mySqlDatabases/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Data/mongoDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/mongoDatabases/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
        parameters: mongoCredentialsSecretName == '' ? {} : {
          mongoCredentialsSecretName: mongoCredentialsSecretName
        }
      }
      'Radius.Data/postgreSqlDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/postgreSqlDatabases/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Data/redisCaches': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/redisCaches/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Data/sqlServerDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/sqlServerDatabases/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
        parameters: sqlServerAcceptEula == 'Y' ? {
          sqlServerAcceptEula: sqlServerAcceptEula
        } : {}
      }
      'Radius.Messaging/kafka': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Messaging/kafka/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Messaging/rabbitMQ': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Messaging/rabbitMQ/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Storage/objectStorage': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Storage/objectStorage/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Dapr/stateStores': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Dapr/stateStores/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Dapr/pubSubBrokers': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Dapr/pubSubBrokers/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Dapr/secretStores': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Dapr/secretStores/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
      'Radius.Dapr/configurationStores': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Dapr/configurationStores/recipes/kubernetes/terraform?ref=14a0f2370eb153e6de73a4505929d1a25a8ecdfc'
      }
    }
  }
}
