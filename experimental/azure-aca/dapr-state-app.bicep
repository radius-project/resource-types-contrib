extension radius
extension stateStores

@description('Radius environment ID supplied by rad deploy.')
param environment string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'state-demo'
  properties: { environment: environment }
}

resource store 'Radius.Dapr/stateStores@2025-08-01-preview' = {
  name: 'demo-state'
  properties: {
    environment: environment
    application: app.id
    scopes: ['demo-state-client']
  }
}

resource client 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'demo-state-client'
  properties: {
    environment: environment
    application: app.id
    extensions: { daprSidecar: { appId: 'demo-state-client' } }
    connections: { state: { source: store.id } }
    containers: {
      client: {
        image: 'docker.io/library/node:24-alpine'
        ports: { http: { containerPort: 8080 } }
        command: ['node', '-e']
        args: [loadTextContent('dapr-state-client.js')]
      }
    }
  }
}
