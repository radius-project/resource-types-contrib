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
    }
  }
}
