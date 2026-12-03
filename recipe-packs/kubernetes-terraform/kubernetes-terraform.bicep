extension radius

@description('Registry path for container image builds, for example ghcr.io/myorg.')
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
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/containers/recipes/kubernetes/terraform?ref=c559e26e73e1964421e8b9b9c0a551dd47ce3372'
      }
      'Radius.Compute/containerImages': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/containerImages/recipes/kubernetes/terraform?ref=c559e26e73e1964421e8b9b9c0a551dd47ce3372'
        parameters: {
          registry: containerImagesRegistry
          registrySecretName: containerImagesRegistrySecretName
        }
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/persistentVolumes/recipes/kubernetes/terraform?ref=c559e26e73e1964421e8b9b9c0a551dd47ce3372'
      }
      'Radius.Compute/routes': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Compute/routes/recipes/kubernetes/terraform?ref=c559e26e73e1964421e8b9b9c0a551dd47ce3372'
        parameters: {
          gateway_name: routesGatewayName
          gateway_namespace: routesGatewayNamespace
        }
      }
      'Radius.Security/secrets': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Security/secrets/recipes/kubernetes/terraform?ref=c559e26e73e1964421e8b9b9c0a551dd47ce3372'
      }
      'Radius.Data/mySqlDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/mySqlDatabases/recipes/kubernetes/terraform?ref=bee1a01b755ea02af6d19fb24ed4f054cda37202'
      }
      'Radius.Data/mongoDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/mongoDatabases/recipes/kubernetes/terraform?ref=b3d0c1a72d03ebaa5050aa7906030ebccf3d4f00'
        parameters: mongoCredentialsSecretName == '' ? {} : {
          mongoCredentialsSecretName: mongoCredentialsSecretName
        }
      }
      'Radius.Data/postgreSqlDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/postgreSqlDatabases/recipes/kubernetes/terraform?ref=c559e26e73e1964421e8b9b9c0a551dd47ce3372'
      }
      'Radius.Data/redisCaches': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/redisCaches/recipes/kubernetes/terraform?ref=c559e26e73e1964421e8b9b9c0a551dd47ce3372'
      }
      'Radius.Data/sqlServerDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/sqlServerDatabases/recipes/kubernetes/terraform?ref=b5f560f348228f88ed4d1ca2f0029558bcfbb161'
        parameters: sqlServerAcceptEula == 'Y' ? {
          sqlServerAcceptEula: sqlServerAcceptEula
        } : {}
      }
      'Radius.Messaging/kafka': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Messaging/kafka/recipes/kubernetes/terraform?ref=d2df0b83e651a5077499b6574475645e67a22c9e'
      }
      'Radius.Messaging/rabbitMQ': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Messaging/rabbitMQ/recipes/kubernetes/terraform?ref=04cc3f27d93553c2a48c4f051552e29eafd1981e'
      }
      'Radius.Storage/objectStorage': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Storage/objectStorage/recipes/kubernetes/terraform?ref=252c987a7464f964afae2a04001b3c07346b2d0c'
      }
    }
  }
}
