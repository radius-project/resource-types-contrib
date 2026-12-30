@description('Radius context for the Dapr state store.')
@secure()
param context object

@description('Full ARM ID of the Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-approved Dapr state store binding.')
param daprStateStore object = {}

module store '../../../../aca-redis.bicep' = {
  name: 'dapr-state-${context.azure.resourceNameHash}'
  params: {
    context: context
    acaEnvironmentId: acaEnvironmentId
    binding: daprStateStore
    componentType: 'state.redis'
  }
}

output result object = store.outputs.result
