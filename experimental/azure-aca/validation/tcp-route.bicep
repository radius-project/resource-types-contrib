extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Change only the cache listener on the existing workload.')
@allowed([6379, 6380])
param cachePort int

resource app 'Radius.Core/applications@2025-08-01-preview' existing = {
  name: 'aca-tcp'
}

resource server 'Radius.Compute/containers@2025-08-01-preview' existing = {
  name: 'tcp-server'
}

resource cache 'Radius.Compute/routes@2025-08-01-preview' = {
  name: 'cache'
  properties: {
    environment: environment
    application: app.id
    kind: 'TCP'
    rules: [{
      matches: []
      destinationContainer: { resourceId: server.id, containerName: 'cache', containerPort: cachePort }
    }]
  }
}

output listener object = cache.properties.listener
