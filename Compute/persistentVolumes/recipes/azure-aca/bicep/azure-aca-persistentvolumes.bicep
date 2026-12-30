@description('Radius persistent volume context.')
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment. Leave empty to use the Azure provider resource group region.')
param acaLocation string = ''

var environmentName = last(split(acaEnvironmentId, '/'))
var props = context.resource.properties
var packParameters = ['acaenvironmentid', 'acalocation']
var overrides = filter(map(items(props.?recipe.?parameters ?? {}), p => p.key), key => contains(packParameters, toLower(key)))
var suffix = context.azure.resourceNameHash

resource managedEnvironment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', environmentName)
    ? environmentName
    : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
}

resource account 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: !empty(overrides)
    ? fail('The resource cannot override Recipe Pack parameters: ${join(overrides, ', ')}.')
    : 'stp${suffix}'
  location: empty(acaLocation) ? resourceGroup().location : acaLocation
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  tags: {
    'radapp.io-application': context.application.?name ?? ''
  }
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: true
  }
}

resource files 'Microsoft.Storage/storageAccounts/fileServices@2023-05-01' existing = {
  parent: account
  name: 'default'
}

resource share 'Microsoft.Storage/storageAccounts/fileServices/shares@2023-05-01' = {
  parent: files
  name: 'data'
  properties: {
    shareQuota: props.sizeInGib > 0 && (props.?allowedAccessModes ?? 'ReadWriteMany') == 'ReadWriteMany'
      ? props.sizeInGib
      : fail('ACA requires a positive sizeInGib and supports only ReadWriteMany.')
    enabledProtocols: 'SMB'
    accessTier: 'TransactionOptimized'
  }
}

resource binding 'Microsoft.App/managedEnvironments/storages@2025-01-01' = {
  parent: managedEnvironment
  name: 'files-${suffix}'
  properties: {
    azureFile: {
      accountName: account.name
      accountKey: account.listKeys().keys[0].value
      shareName: share.name
      accessMode: 'ReadWrite'
    }
  }
}

output result object = {
  resources: [
    binding.id
    share.id
    account.id
  ]
  values: {
    acaEnvironmentId: managedEnvironment.id
    storageName: binding.name
  }
}
