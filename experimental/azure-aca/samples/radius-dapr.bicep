extension radius
extension stateStores

@description('Radius environment ID supplied by rad deploy.')
param environment string

var backendId = 'dapr-backend'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'dapr'
  properties: { environment: environment }
}

resource orders 'Radius.Dapr/stateStores@2025-08-01-preview' = {
  name: 'orders'
  properties: {
    environment: environment
    application: app.id
    scopes: [backendId]
  }
}

resource backend 'Radius.Compute/containers@2025-08-01-preview' = {
  name: backendId
  properties: {
    environment: environment
    application: app.id
    extensions: { daprSidecar: { appId: backendId, appPort: 3000 } }
    connections: { orders: { source: orders.id } }
    containers: {
      backend: {
        image: 'ghcr.io/radius-project/samples/dapr-backend@sha256:c8c81d6eb1f194f865b2efa155ea193cc38e35374f5f31a01665ad3ad3d66a62'
        ports: { http: { containerPort: 3000 } }
        env: { DAPR_HTTP_PORT: { value: '3500' } }
      }
    }
  }
}

resource frontend 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'dapr-frontend'
  properties: {
    environment: environment
    application: app.id
    extensions: { daprSidecar: { appId: 'dapr-frontend', appPort: 8080 } }
    connections: { backend: { source: backend.id, disableDefaultEnvVars: true } }
    containers: {
      frontend: {
        image: 'ghcr.io/radius-project/samples/dapr-frontend@sha256:ec56721d986dd06889d0404d58163ed00953de90554c41f408c46b9a5a2e8095'
        ports: { http: { containerPort: 8080 } }
        env: {
          ASPNETCORE_URLS: { value: 'http://*:8080' }
          CONNECTION_BACKEND_APPID: { value: backendId }
        }
      }
    }
  }
}
