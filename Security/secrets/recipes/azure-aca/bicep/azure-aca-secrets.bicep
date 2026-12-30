@description('Radius secret context, including the secret values.')
@secure()
param context object

@description('Azure region of the Container Apps environment. Leave empty to use the Azure provider resource group region.')
param acaLocation string = ''

var props = context.resource.properties
var data = items(props.?data ?? {})
var keys = map(data, entry => entry.key)
var previousKeys = map(items(props.?status.?computedValues.?keyVaultUrls ?? {}), entry => entry.key)
var packParameters = ['acalocation']
var overrides = filter(map(items(props.?recipe.?parameters ?? {}), p => p.key), key => contains(packParameters, toLower(key)))
var entries = !empty(overrides)
  ? fail('The resource cannot override Recipe Pack parameters: ${join(overrides, ', ')}.')
  : (props.?kind ?? 'generic') != 'generic' || empty(data) || contains(keys, '')
    ? fail('ACA requires a generic secret with nonempty data keys.')
    : !empty(filter(previousKeys, key => !contains(keys, key)))
      ? fail('Removing or renaming Key Vault keys in place is unsupported. Use a new Radius secret.')
      : data
var names = map(entries, entry => 'key-${uniqueString(entry.key)}')
var suffix = context.azure.resourceNameHash
var location = empty(acaLocation) ? resourceGroup().location : acaLocation

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: length(union(names, [])) == length(names) ? 'kv-${suffix}' : fail('Key Vault secret names collide.')
  location: location
  tags: {
    'radapp.io-application': context.application.?name ?? ''
    // Azure preserves vault tags on soft delete, after the test group is gone.
    ...(empty(resourceGroup().?tags.?rtcAcaRun ?? '') ? {} : { rtcAcaRun: resourceGroup().tags.rtcAcaRun })
  }
  properties: {
    tenantId: subscription().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
  }
}

resource secrets 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = [for (entry, i) in entries: {
  parent: vault
  name: names[i]
  properties: {
    value: (entry.value.?encoding ?? 'string') == 'string' && !empty(entry.value.?value ?? '')
      ? entry.value.value
      : fail('ACA requires a nonempty string secret, not base64.')
  }
}]

resource reader 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-${suffix}'
  location: location
  tags: {
    'radapp.io-application': context.application.?name ?? ''
  }
}

// Key Vault Secrets User, scoped to this vault only.
var secretsUser = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '4633458b-17de-408a-b874-0445c86b69e6')
resource grant 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vault.id, reader.id, secretsUser)
  scope: vault
  properties: {
    roleDefinitionId: secretsUser
    principalId: reader.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

var indices = range(0, length(entries))
var secretIds = [for i in indices: secrets[i].id]

output result object = {
  resources: concat([grant.id], secretIds, [vault.id, reader.id])
  values: {
    keyVaultUrls: toObject(indices, i => keys[i], i => '${vault.properties.vaultUri}secrets/${names[i]}')
    userAssignedIdentityId: reader.id
  }
}
