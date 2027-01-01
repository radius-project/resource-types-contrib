import { approvedComponent, componentScopes, matchesScopes, redisBinding, validLabelCharacters } from './dapr.bicep'

@description('Radius Dapr state or configuration store context.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-approved state store binding: owners, consumers, Azure Managed Redis instance name, and identity name.')
param daprStateStore object = {}

@description('Platform-approved configuration store binding: owners, consumers, Azure Managed Redis instance name, and identity name.')
param daprConfigurationStore object = {}

var isConfiguration = context.resource.type =~ 'Radius.Dapr/configurationStores'
var componentType = isConfiguration ? 'configuration.redis' : 'state.redis'
var binding = isConfiguration && !empty(daprConfigurationStore) && empty(daprStateStore)
  ? redisBinding(daprConfigurationStore, context.resource.type)
  : context.resource.type =~ 'Radius.Dapr/stateStores' && !empty(daprStateStore) && empty(daprConfigurationStore)
    ? redisBinding(daprStateStore, context.resource.type)
    : fail('Supply exactly the platform binding for the requested Radius Dapr store type.')
var scopes = componentScopes(binding)

resource environment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
    ? last(split(acaEnvironmentId, '/'))
    : fail('The ACA environment must be in the Azure provider resource group.')
}

resource reader 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: !empty(binding.identityName) && !contains(binding.identityName, '/')
    ? binding.identityName
    : fail('Supply an existing user-assigned identity name in the Azure provider resource group.')
}

var redisName = toLower(binding.redisName)
resource redis 'Microsoft.Cache/redisEnterprise@2025-04-01' existing = {
  name: !empty(redisName) && length(redisName) <= 60 && validLabelCharacters(redisName) && !startsWith(redisName, '-') && !endsWith(redisName, '-') && !contains(redisName, '--')
    ? redisName
    : fail('Supply an Azure Managed Redis instance name, not a URL or connection string.')
}

resource database 'Microsoft.Cache/redisEnterprise/databases@2025-04-01' existing = {
  parent: redis
  name: 'default'
}

// Check the database policy because OSSCluster needs a cluster-aware client that connects to the shards.
var host = redis.properties.hostName
var db = database.properties
var region = split(host, '.')[?1] ?? ''
var validHost = !empty(region) && validLabelCharacters(region) && host == '${redis.name}.${region}.redis.azure.net'
var endpoint = validHost && db.clientProtocol == 'Encrypted' && db.port == 10000
  ? '${host}:10000'
  : fail('Azure Managed Redis requires its regional redis.azure.net endpoint and TLS on port 10000.')

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approvedComponent(context, binding, acaEnvironmentId, componentType)
  properties: {
    componentType: componentType
    version: 'v1'
    ignoreErrors: false
    scopes: matchesScopes(context.resource.properties.?scopes ?? [], scopes)
      ? scopes
      : fail('Declare nonempty, distinct Dapr scopes matching the platform-approved app IDs.')
    metadata: [
      { name: 'redisHost', value: endpoint }
      {
        name: 'redisType'
        value: contains(['EnterpriseCluster', 'NoCluster'], db.clusteringPolicy)
          ? 'node'
          : fail('Use EnterpriseCluster or NoCluster with this single-endpoint Dapr Redis store.')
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
  values: {
    componentName: component.name
    acaEnvironmentId: environment.id
    userAssignedIdentityId: reader.id
    redisName: binding.redisName
    scopes: scopes
  }
}
