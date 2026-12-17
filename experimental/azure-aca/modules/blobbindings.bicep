import { approvedComponent, componentScopes, matchesScopes, validLabelCharacters } from './dapr.bicep'

@description('Radius Dapr Blob binding context.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-owned Blob bindings with existing containers, identities and approved consumers.')
param daprBlobBindings array

var candidates = filter(daprBlobBindings, entry => entry.bindingId =~ context.resource.id)
var binding = length(candidates) == 1 ? first(candidates) : fail('Expected exactly one approved Blob binding.')
var approved = componentScopes(binding)
var scopes = matchesScopes(context.resource.properties.?scopes ?? [], approved)
  ? approved
  : fail('Declare nonempty, distinct Dapr scopes matching the platform-approved app IDs.')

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

var accountName = binding.accountName
var containerName = binding.containerName
resource account 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: length(accountName) >= 3 && length(accountName) <= 24 && validLabelCharacters(accountName) && !contains(accountName, '-')
    ? accountName
    : fail('Invalid storage account name.')
}

resource service 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' existing = {
  parent: account
  name: 'default'
}

resource container 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' existing = {
  parent: service
  name: length(containerName) >= 3 && length(containerName) <= 63 && validLabelCharacters(containerName) && !startsWith(containerName, '-') && !endsWith(containerName, '-') && !contains(containerName, '--')
    ? containerName
    : fail('Invalid Blob container name.')
}

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approvedComponent(context, binding, acaEnvironmentId, 'bindings.azure.blobstorage')
  properties: {
    componentType: 'bindings.azure.blobstorage'
    version: 'v1'
    ignoreErrors: false
    scopes: scopes
    metadata: [
      { name: 'accountName', value: account.name }
      { name: 'containerName', value: container.properties.publicAccess == 'None' ? container.name : fail('An existing private Blob container is required.') }
      { name: 'azureClientId', value: reader.properties.clientId }
      { name: 'decodeBase64', value: binding.decodeBase64 ? 'true' : 'false' }
      { name: 'disableEntityManagement', value: 'true' }
    ]
  }
}

output result object = {
  resources: [component.id]
  values: {
    componentName: component.name
    acaEnvironmentId: environment.id
    userAssignedIdentityId: reader.id
    accountName: account.name
    containerName: container.name
    decodeBase64: binding.decodeBase64
    scopes: scopes
  }
}
