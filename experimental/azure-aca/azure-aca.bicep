extension radius

@description('OCI registry and repository prefix containing the three published modules, without br: or a trailing slash.')
param recipeRepository string

@description('Tag published for all three modules.')
param recipeTag string

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of that Container Apps environment.')
param acaLocation string

@description('Allow HTTPS callers outside the Container Apps environment. Applies to every app using this pack.')
param externalIngress bool = false

resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'azure-aca'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: '${recipeRepository}/containers:${recipeTag}'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          acaLocation: acaLocation
          externalIngress: externalIngress
        }
      }
      'Radius.Security/secrets': {
        kind: 'bicep'
        source: '${recipeRepository}/secrets:${recipeTag}'
        parameters: {
          acaLocation: acaLocation
        }
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'bicep'
        source: '${recipeRepository}/persistentvolumes:${recipeTag}'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          acaLocation: acaLocation
        }
      }
    }
  }
}
