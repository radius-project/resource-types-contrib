extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Path segment prefix exposed on the route listener.')
param path string = '/demo'

resource app 'Radius.Core/applications@2025-08-01-preview' existing = {
  name: 'files-demo'
}

resource frontend 'Radius.Compute/containers@2025-08-01-preview' existing = {
  name: 'demo-frontend'
}

resource route 'Radius.Compute/routes@2025-08-01-preview' = {
  name: 'demo-route'
  properties: {
    application: app.id
    environment: environment
    kind: 'HTTP'
    rules: [
      {
        matches: [{ httpPath: path }]
        destinationContainer: {
          resourceId: frontend.id
          containerName: 'frontend'
          containerPort: 8080
        }
      }
    ]
  }
}
