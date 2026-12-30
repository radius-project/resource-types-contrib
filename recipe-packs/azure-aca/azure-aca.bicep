extension radius

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment. Leave empty to use the region of the Azure provider resource group.')
param acaLocation string = ''

@description('Allow Radius.Compute/routes to expose internal apps through the environment\'s public endpoint.')
param allowHttpRoutes bool = false

@description('Optional Azure Container Registry login server for private images. Set together with acrPullIdentityId.')
param acrLoginServer string = ''

@description('Full ARM ID of the user-assigned managed identity with pull access to acrLoginServer.')
param acrPullIdentityId string = ''

@description('Platform-approved Dapr state store, its consumers and its Azure Managed Redis binding.')
param daprStateStore object = {}

@description('Platform-approved Dapr configuration store, its consumers and its Azure Managed Redis binding.')
param daprConfigurationStore object = {}

@description('Platform-approved Dapr secret store, its consumers and its Key Vault binding.')
param daprVault object = {}

@description('Platform-approved Dapr pub/sub broker, its consumers and its Service Bus topic binding.')
param daprPubSub object = {}

resource azureAcaRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'azure-aca'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/containers:latest'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          acaLocation: acaLocation
          acrLoginServer: acrLoginServer
          acrPullIdentityId: acrPullIdentityId
          daprStateStore: daprStateStore
          daprConfigurationStore: daprConfigurationStore
          daprVault: daprVault
          daprPubSub: daprPubSub
        }
      }
      'Radius.Compute/routes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/routes:latest'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          allowHttpRoutes: allowHttpRoutes
        }
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/persistentvolumes:latest'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          acaLocation: acaLocation
        }
      }
      'Radius.Security/secrets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/secrets:latest'
        parameters: {
          acaLocation: acaLocation
        }
      }
      'Radius.Dapr/stateStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/statestores:latest'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          daprStateStore: daprStateStore
        }
      }
      'Radius.Dapr/configurationStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/configurationstores:latest'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          daprConfigurationStore: daprConfigurationStore
        }
      }
      'Radius.Dapr/secretStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/secretstores:latest'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          daprVault: daprVault
        }
      }
      'Radius.Dapr/pubSubBrokers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/azure-aca-recipes/pubsubbrokers:latest'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          daprPubSub: daprPubSub
        }
      }
    }
  }
}
