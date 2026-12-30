@description('Radius context for the Dapr configuration store.')
@secure()
param context object

@description('Full ARM ID of the Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-approved Dapr configuration store binding.')
param daprConfigurationStore object = {}

module store '../../../../aca-redis.bicep' = {
  name: 'dapr-config-${context.azure.resourceNameHash}'
  params: {
    context: context
    acaEnvironmentId: acaEnvironmentId
    binding: daprConfigurationStore
    componentType: 'configuration.redis'
  }
}

output result object = store.outputs.result
