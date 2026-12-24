extension radius
extension queues

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'queues-testapp'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource jobs 'Radius.Messaging/queues@2025-08-01-preview' = {
  name: 'jobs'
  properties: {
    environment: environment
    application: app.id
  }
}

resource worker 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'worker'
  properties: {
    environment: environment
    application: app.id
    containers: {
      worker: {
        image: 'ghcr.io/radius-project/magpiego:latest'
      }
    }
    connections: {
      jobs: {
        source: jobs.id
      }
    }
  }
}
