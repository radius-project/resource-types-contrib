import { approvedComponent, componentScopes, matchesScopes, validLabelCharacters } from './dapr.bicep'

@description('Radius Dapr secret store context.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-approved binding: Radius owners, consumers, existing key vault name, and existing identity name.')
param daprStore object

var props = context.resource.properties
var binding = daprStore
var scopes = componentScopes(binding)
var vaultName = binding.vaultName
var validVault = length(vaultName) >= 3 && length(vaultName) <= 24 && validLabelCharacters(toLower(vaultName))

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

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approvedComponent(context, binding, acaEnvironmentId, 'secretstores.azure.keyvault')
  properties: {
    componentType: 'secretstores.azure.keyvault'
    version: 'v1'
    ignoreErrors: false
    scopes: matchesScopes(props.?scopes ?? [], scopes)
      ? scopes
      : fail('Declare nonempty, distinct Dapr scopes matching the platform-approved app IDs.')
    metadata: [
      {
        name: 'vaultName'
        value: validVault && contains('abcdefghijklmnopqrstuvwxyz', toLower(take(vaultName, 1))) && !endsWith(vaultName, '-') && !contains(vaultName, '--')
          ? vaultName
          : fail('Supply a valid existing Key Vault name.')
      }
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
    vaultName: vaultName
    scopes: scopes
  }
}
