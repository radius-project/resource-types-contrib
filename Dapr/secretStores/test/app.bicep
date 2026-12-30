extension radius
extension secretStores

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'dapr-secretstores-test'

@description('Use the harness-provisioned RBAC Key Vault rather than Radius-managed Kubernetes Secrets.')
param aca bool = false

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

// The Kubernetes Secret Recipe creates a Kubernetes secret with the resource name.
resource allowedSecret 'Radius.Security/secrets@2025-08-01-preview' = if (!aca) {
  name: 'dapr-allowed-secret'
  properties: {
    environment: environment
    application: app.id
    data: {
      token: {
        value: 'dapr-allowed-value'
      }
    }
  }
}

resource deniedSecret 'Radius.Security/secrets@2025-08-01-preview' = if (!aca) {
  name: 'dapr-denied-secret'
  properties: {
    environment: environment
    application: app.id
    data: {
      token: {
        value: 'dapr-denied-value'
      }
    }
  }
}

// No componentType is set, so the Recipe deploys a secretstores.kubernetes
// component. Only the allowed client app ID can load the component. The test
// runner gives the default ServiceAccount read access to the allowed secret only.
resource secretStore 'Radius.Dapr/secretStores@2025-08-01-preview' = {
  name: 'secretstore'
  properties: {
    environment: environment
    application: app.id
    scopes: [
      'dapr-secret-client'
    ]
  }
}

// Ready only after it reads the allowed secret and the backend denies the other secret.
resource allowedClient 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'daprsecretclient'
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
          ROLE: {
            value: 'allowed'
          }
          ALLOWED_SECRET: {
            value: aca ? 'dapr-allowed-secret' : allowedSecret!.name
          }
          DENIED_SECRET: {
            value: aca ? 'dapr-denied-secret' : deniedSecret!.name
          }
          SECRET_VALUE_KEY: { value: aca ? 'dapr-allowed-secret' : 'token' }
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
      secretstore: {
        source: secretStore.id
      }
    }
    extensions: {
      daprSidecar: {
        appId: 'dapr-secret-client'
      }
    }
  }
}

// ACA denies an unapproved connection at deployment time. Pass only the name
// there so the unscoped client can still attempt to use the Dapr API.
resource deniedClient 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'daprsecretdenied'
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
          ROLE: {
            value: 'denied'
          }
          ALLOWED_SECRET: {
            value: aca ? 'dapr-allowed-secret' : allowedSecret!.name
          }
          DENIED_SECRET: {
            value: aca ? 'dapr-denied-secret' : deniedSecret!.name
          }
          ...(aca ? {
            CONNECTION_SECRETSTORE_COMPONENTNAME: { value: secretStore.properties.componentName }
          } : {})
        }
        readinessProbe: {
          httpGet: { port: 8080, path: '/ready' }
          periodSeconds: 5
          timeoutSeconds: 5
          failureThreshold: 10
        }
      }
    }
    connections: aca ? {} : {
      secretstore: {
        source: secretStore.id
      }
    }
    extensions: {
      daprSidecar: {
        appId: 'dapr-secret-denied'
      }
    }
  }
}
