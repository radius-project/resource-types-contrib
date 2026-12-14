@description('Radius secret context, including the sensitive data value.')
@secure()
param context object

@description('Azure region of the Container Apps environment.')
param acaLocation string

var props = context.resource.properties
var entries = items(props.?data ?? {})
var entry = (props.?kind ?? 'generic') == 'generic' && length(entries) == 1
  ? entries[0]
  : fail('ACA requires one generic secret with exactly one data key.')
var suffix = context.azure.resourceNameHash

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: 'kv-${suffix}'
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

// A stable physical name keeps the vault single-secret even if the Radius key changes.
resource secret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: vault
  name: 'value'
  properties: {
    value: (entry.value.?encoding ?? 'string') == 'string' && !empty(entry.value.?value ?? '')
      ? entry.value.value
      : fail('ACA requires a nonempty string secret, not base64.')
  }
}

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

output result object = {
  resources: [
    grant.id
    secret.id
    vault.id
    reader.id
  ]
  values: {
    secretKey: entry.key
    keyVaultUrl: '${vault.properties.vaultUri}secrets/${secret.name}'
    userAssignedIdentityId: reader.id
  }
}
