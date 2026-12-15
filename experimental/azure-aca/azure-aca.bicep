extension radius

@description('OCI registry and repository prefix for the published modules. Omit br: and the trailing slash.')
param recipeRepository string

@description('Tag shared by all published modules you enable.')
param recipeTag string

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment.')
param acaLocation string

@description('Allow HTTP routes in the environment to expose selected internal apps without changing app ingress.')
param allowHttpRoutes bool = false

@description('Full Radius container ID to expose directly. Use only for a standalone workload without routes.')
param externalIngressContainerId string = ''

@description('Optional ACR login server for workload images, without a scheme or repository path.')
param acrLoginServer string = ''

@description('Full ARM ID of an existing user-assigned identity with pull access to the workload registry.')
param acrPullIdentityId string = ''

@sealed()
type StoreBinding = {
  environmentId: string
  applicationId: string
  storeId: string
  consumers: { *: string }
  vaultName: string
  identityName: string
}

@description('Optional platform binding for one Dapr secret store. Map each Dapr app ID to its approved Radius container ID.')
param daprStore StoreBinding?

@sealed()
type RedisBinding = {
  environmentId: string
  applicationId: string
  storeId: string
  consumers: { *: string }
  redisName: string
  identityName: string
}

@description('Optional state store binding. Specify an existing Azure Managed Redis instance and the approved consumers.')
param daprStateStore RedisBinding?

@description('Optional read-only configuration store binding. Specify an existing Azure Managed Redis instance and the approved consumers.')
param daprConfigurationStore RedisBinding?

@sealed()
type BrokerBinding = {
  environmentId: string
  applicationId: string
  brokerId: string
  consumers: { *: string }
  namespaceName: string
  topicName: string
  identityName: string
}

@description('Optional pub/sub binding. Specify an existing, dedicated Service Bus topic and the approved consumers.')
param daprPubSub BrokerBinding?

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
          ...(daprStore != null ? { daprStore: daprStore } : {})
          ...(daprStateStore != null ? { daprStateStore: daprStateStore } : {})
          ...(daprConfigurationStore != null ? { daprConfigurationStore: daprConfigurationStore } : {})
          ...(daprPubSub != null ? { daprPubSub: daprPubSub } : {})
          acrLoginServer: empty(acrLoginServer) == empty(acrPullIdentityId)
            ? acrLoginServer
            : fail('Supply acrLoginServer and acrPullIdentityId together.')
          acrPullIdentityId: acrPullIdentityId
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
      ...(daprStore != null ? {
        'Radius.Dapr/secretStores': {
          kind: 'bicep'
          source: '${recipeRepository}/secretstores:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprStore: daprStore
          }
        }
      } : {})
      ...(daprStateStore != null ? {
        'Radius.Dapr/stateStores': {
          kind: 'bicep'
          source: '${recipeRepository}/statestores:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprStateStore: daprStateStore
          }
        }
      } : {})
      ...(daprConfigurationStore != null ? {
        'Radius.Dapr/configurationStores': {
          kind: 'bicep'
          source: '${recipeRepository}/statestores:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprConfigurationStore: daprConfigurationStore
          }
        }
      } : {})
      ...(daprPubSub != null ? {
        'Radius.Dapr/pubSubBrokers': {
          kind: 'bicep'
          source: '${recipeRepository}/pubsubbrokers:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprPubSub: daprPubSub
          }
        }
      } : {})
    }
  }
}
