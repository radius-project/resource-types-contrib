import { azureResource, checkedComponent } from './aca-dapr.bicep'

@description('Radius context for the Dapr store.')
@secure()
param context object

@description('Full ARM ID of the Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-approved Dapr store binding including an existing Azure Managed Redis instance and user-assigned identity.')
param binding object

@description('Dapr Redis component type selected by the calling Recipe.')
@allowed(['state.redis', 'configuration.redis'])
param componentType string

var approved = checkedComponent(context, binding, acaEnvironmentId, componentType)
var cache = azureResource(binding.?redisId ?? '', 'Microsoft.Cache/redisEnterprise')
var identity = azureResource(binding.?identityId ?? '', 'Microsoft.ManagedIdentity/userAssignedIdentities')

resource environment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
    ? last(split(acaEnvironmentId, '/'))
    : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
}

resource reader 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: identity.name
  scope: resourceGroup(identity.subscription, identity.group)
}

resource redis 'Microsoft.Cache/redisEnterprise@2025-04-01' existing = {
  name: cache.name
  scope: resourceGroup(cache.subscription, cache.group)
}

resource database 'Microsoft.Cache/redisEnterprise/databases@2025-04-01' existing = {
  parent: redis
  name: 'default'
}

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approved.name
  properties: {
    componentType: componentType
    version: 'v1'
    ignoreErrors: false
    scopes: approved.scopes
    metadata: [
      {
        name: 'redisHost'
        value: endsWith(redis.properties.hostName, '.redis.azure.net') && database.properties.clientProtocol == 'Encrypted' && database.properties.port == 10000
          ? '${redis.properties.hostName}:10000'
          : fail('Use an Azure Managed Redis endpoint with TLS on port 10000.')
      }
      {
        name: 'redisType'
        value: contains(['EnterpriseCluster', 'NoCluster'], database.properties.clusteringPolicy)
          ? 'node'
          : fail('Use the EnterpriseCluster or NoCluster policy with the ACA Dapr Redis store.')
      }
      { name: 'enableTLS', value: 'true' }
      { name: 'insecureSkipTLSVerify', value: 'false' }
      { name: 'useEntraID', value: 'true' }
      { name: 'azureClientId', value: reader.properties.clientId }
    ]
  }
}

output result object = {
  resources: [component.id]
  values: { componentName: component.name }
}
