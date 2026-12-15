@description('Radius secret context, including the secret values.')
@secure()
param context object

@description('Azure region of the Container Apps environment.')
param acaLocation string

var props = context.resource.properties
var data = items(props.?data ?? {})
var keys = map(data, entry => entry.key)
var previous = props.?status.?computedValues ?? {}
// Radius preserves status on PUT. Use it to keep "value" with the original key even if the sort order changes.
var legacyKey = previous.?secretKey ?? (length(data) == 1 ? data[0].key : '')
var previousKeys = map(items(previous.?keyVaultUrls ?? {}), entry => entry.key)
var removed = filter(previousKeys, key => !contains(keys, key))
var entries = (props.?kind ?? 'generic') != 'generic' || empty(data) || contains(keys, '')
  ? fail('ACA requires a generic secret with nonempty data keys.')
  : !empty(removed) || (!empty(legacyKey) && !contains(keys, legacyKey))
    ? fail('Removing or renaming Key Vault keys in place is unsupported. Use a new Radius secret.')
    : data
var names = map(entries, entry => entry.key == legacyKey ? 'value' : 'key-${uniqueString(entry.key)}')
var suffix = context.azure.resourceNameHash

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: length(union(names, [])) == length(names) ? 'kv-${suffix}' : fail('Key Vault secret names collide.')
  location: acaLocation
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
  location: acaLocation
}

// Key Vault Secrets User, limited to this resource's dedicated vault.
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
var urls = toObject(indices, i => keys[i], i => '${vault.properties.vaultUri}secrets/${names[i]}')

output result object = {
  resources: concat([grant.id], secretIds, [vault.id, reader.id])
  values: union({
    keyVaultUrls: urls
    userAssignedIdentityId: reader.id
  }, empty(legacyKey) ? {} : {
    secretKey: legacyKey
    keyVaultUrl: '${vault.properties.vaultUri}secrets/value'
  })
}
