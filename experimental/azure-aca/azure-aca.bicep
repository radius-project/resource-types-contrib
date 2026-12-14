extension radius

@description('OCI registry and repository prefix containing the four published modules, without br: or a trailing slash.')
param recipeRepository string

@description('Tag published for all four modules.')
param recipeTag string

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of that Container Apps environment.')
param acaLocation string

@description('Allow environment HTTP routes to expose selected internal apps. Does not change app ingress.')
param allowHttpRoutes bool = false

@description('For a standalone workload only, the full Radius Container ID to expose directly instead of using routes.')
param externalIngressContainerId string = ''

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
          externalIngressContainerId: allowHttpRoutes && !empty(externalIngressContainerId)
            ? fail('Choose HTTP routes or direct ingress, not both.')
            : externalIngressContainerId
        }
      }
      'Radius.Compute/routes': {
        kind: 'bicep'
        source: '${recipeRepository}/routes:${recipeTag}'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          allowHttpRoutes: allowHttpRoutes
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
