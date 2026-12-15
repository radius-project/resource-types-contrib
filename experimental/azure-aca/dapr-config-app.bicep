extension radius
extension configurationStores

@description('Radius environment ID supplied by rad deploy.')
param environment string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'config-demo'
  properties: { environment: environment }
}

resource store 'Radius.Dapr/configurationStores@2025-08-01-preview' = {
  name: 'demo-config'
  properties: {
    environment: environment
    application: app.id
    scopes: ['demo-config-client']
  }
}

resource client 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'demo-config-client'
  properties: {
    environment: environment
    application: app.id
    extensions: { daprSidecar: { appId: 'demo-config-client' } }
    connections: { config: { source: store.id } }
    containers: {
      client: {
        image: 'docker.io/library/node:24-alpine'
        ports: { http: { containerPort: 8080 } }
        command: ['node', '-e']
        args: [loadTextContent('dapr-config-client.js')]
      }
    }
  }
}
