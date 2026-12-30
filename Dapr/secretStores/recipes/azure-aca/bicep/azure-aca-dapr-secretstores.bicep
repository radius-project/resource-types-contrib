import { azureResource, checkedComponent } from '../../../../aca-dapr.bicep'

@description('Radius context for the Dapr secret store.')
@secure()
param context object

@description('Full ARM ID of the Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-approved Dapr secret store binding including an existing Key Vault and user-assigned identity.')
param daprVault object = {}

var approved = checkedComponent(context, daprVault, acaEnvironmentId, 'secretstores.azure.keyvault')
var vault = azureResource(daprVault.?vaultId ?? '', 'Microsoft.KeyVault/vaults')
var identity = azureResource(daprVault.?identityId ?? '', 'Microsoft.ManagedIdentity/userAssignedIdentities')

resource environment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
    ? last(split(acaEnvironmentId, '/'))
    : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
}

resource reader 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: identity.name
  scope: resourceGroup(identity.subscription, identity.group)
}

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approved.name
  properties: {
    componentType: 'secretstores.azure.keyvault'
    version: 'v1'
    ignoreErrors: false
    scopes: approved.scopes
    metadata: [
      { name: 'vaultName', value: vault.name }
      { name: 'azureClientId', value: reader.properties.clientId }
    ]
  }
}

output result object = {
  resources: [component.id]
  values: { componentName: component.name }
}
