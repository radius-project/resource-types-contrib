extension radius
extension configurationStores

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'dapr-configurationstores-test'

@description('Configuration key seeded by the test runner.')
param configKey string = 'radius-test-key'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

// No componentType is set, so the Recipe deploys Redis and a configuration.redis
// component. Only the client app ID can load the component.
resource configStore 'Radius.Dapr/configurationStores@2025-08-01-preview' = {
  name: 'configstore'
  properties: {
    environment: environment
    application: app.id
    scopes: [
      'dapr-config-client'
    ]
  }
}

// The client becomes ready only after it reads the value that the test runner seeds.
resource configClient 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'daprconfigclient'
  properties: {
    environment: environment
    application: app.id
    containers: {
      client: {
        image: 'python:3.13-alpine'
        command: [
          'python'
          '-u'
          '-c'
        ]
        args: [
          '${loadTextContent('../../dapr-test-client.py')}\n${loadTextContent('dapr-client.py')}'
        ]
        env: {
          CONFIG_KEY: { value: configKey }
        }
        readinessProbe: {
          httpGet: { port: 8080, path: '/ready' }
          periodSeconds: 5
          timeoutSeconds: 5
          failureThreshold: 10
        }
      }
    }
    connections: {
      configstore: {
        source: configStore.id
      }
    }
    extensions: {
      daprSidecar: {
        appId: 'dapr-config-client'
      }
    }
  }
}
