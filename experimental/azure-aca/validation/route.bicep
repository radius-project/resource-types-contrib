extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Each test route owns its own listener.')
@allowed(['check-one', 'check-two'])
param routeName string

@description('Literal path to the primary workload.')
param path string = '/'

@description('Also send the more specific /peer path to the peer workload.')
param includePeer bool = false

resource app 'Radius.Core/applications@2025-08-01-preview' existing = {
  name: 'aca-check'
}

resource primary 'Radius.Compute/containers@2025-08-01-preview' existing = {
  name: 'primary'
}

resource peer 'Radius.Compute/containers@2025-08-01-preview' existing = if (includePeer) {
  name: 'peer'
}

resource route 'Radius.Compute/routes@2025-08-01-preview' = {
  name: routeName
  properties: {
    environment: environment
    application: app.id
    kind: 'HTTP'
    rules: [
      {
        matches: [{ httpPath: path }]
        destinationContainer: { resourceId: primary.id, containerName: 'web', containerPort: 8080 }
      }
      ...(includePeer ? [{
        matches: [{ httpPath: '/peer' }]
        destinationContainer: { resourceId: peer!.id, containerName: 'web', containerPort: 8080 }
      }] : [])
    ]
  }
}
