extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('First synthetic key. Omit both keys for lifecycle checks.')
@secure()
param firstKey string = ''

@description('Second synthetic key. Supply both keys to enable the storage and rotation checks.')
@secure()
param secondKey string = ''

var storage = empty(firstKey) == empty(secondKey) ? !empty(firstKey) : fail('Supply both test keys or neither.')

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'aca-check'
  properties: { environment: environment }
}

resource pair 'Radius.Security/secrets@2025-08-01-preview' = if (storage) {
  name: 'check-keys'
  properties: {
    environment: environment
    application: app.id
    kind: 'generic'
    data: {
      first: { value: firstKey }
      second: { value: secondKey }
    }
  }
}

resource shares 'Radius.Compute/persistentVolumes@2025-08-01-preview' = [for name in ['check-left', 'check-right']: if (storage) {
  name: name
  properties: {
    environment: environment
    application: app.id
    sizeInGib: 1
    allowedAccessModes: 'ReadWriteMany'
  }
}]
