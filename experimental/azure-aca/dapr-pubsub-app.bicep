extension radius
extension pubSubBrokers

@description('Radius environment ID supplied by rad deploy.')
param environment string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'pubsub-demo'
  properties: { environment: environment }
}

resource broker 'Radius.Dapr/pubSubBrokers@2025-08-01-preview' = {
  name: 'demo-broker'
  properties: {
    environment: environment
    application: app.id
    scopes: ['demo-pubsub-client']
  }
}

resource client 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'demo-pubsub-client'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    extensions: { daprSidecar: { appId: 'demo-pubsub-client', appPort: 8081 } }
    connections: { broker: { source: broker.id } }
    containers: {
      client: {
        image: 'docker.io/library/node:24-alpine'
        ports: { http: { containerPort: 8080 } }
        command: ['node', '-e']
        args: [loadTextContent('dapr-pubsub-client.js')]
      }
    }
  }
}
