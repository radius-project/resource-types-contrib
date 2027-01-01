extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Existing application with a frontend listening on port 8080.')
param applicationName string

resource app 'Radius.Core/applications@2025-08-01-preview' existing = {
  name: applicationName
}

resource frontend 'Radius.Compute/containers@2025-08-01-preview' existing = {
  name: '${applicationName}-frontend'
}

resource route 'Radius.Compute/routes@2025-08-01-preview' = {
  name: '${applicationName}-route'
  properties: {
    application: app.id
    environment: environment
    kind: 'HTTP'
    rules: [
      {
        matches: [{ httpPath: '/' }]
        destinationContainer: {
          resourceId: frontend.id
          containerName: 'frontend'
          containerPort: 8080
        }
      }
    ]
  }
}
