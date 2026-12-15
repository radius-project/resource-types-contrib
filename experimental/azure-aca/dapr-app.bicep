extension radius
extension secretStores

@description('Radius environment ID supplied by rad deploy.')
param environment string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'dapr-demo'
  properties: { environment: environment }
}

resource store 'Radius.Dapr/secretStores@2025-08-01-preview' = {
  name: 'demo-store'
  properties: {
    environment: environment
    application: app.id
    scopes: ['demo-reader']
  }
}

resource client 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'demo-client'
  properties: {
    environment: environment
    application: app.id
    extensions: { daprSidecar: { appId: 'demo-reader' } }
    connections: { store: { source: store.id } }
    containers: {
      client: {
        image: 'docker.io/library/node:24-alpine'
        ports: { http: { containerPort: 8080 } }
        command: ['node', '-e']
        args: [loadTextContent('dapr-client.js')]
      }
    }
  }
}
