extension radius
extension pubSubBrokers

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'dapr-pubsubbrokers-test'

@description('Use distinct publisher and subscriber clients.')
param aca bool = false

var clientScript = '${loadTextContent('../../dapr-test-client.py')}\n${loadTextContent('dapr-client.py')}'
var readiness = {
  httpGet: { port: 8080, path: '/ready' }
  periodSeconds: 5
  timeoutSeconds: 5
  failureThreshold: 10
}

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

// No componentType is set, so the Recipe deploys Redis and a pubsub.redis
// component. Only the client app ID can load the component.
resource pubSub 'Radius.Dapr/pubSubBrokers@2025-08-01-preview' = {
  name: 'pubsub'
  properties: {
    environment: environment
    application: app.id
    scopes: aca ? [
      'dapr-pubsub-client'
      'dapr-publisher'
    ] : [
      'dapr-pubsub-client'
    ]
  }
}

// The client subscribes to a topic and becomes ready only after it receives
// the message that it publishes through Dapr.
resource pubSubClient 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'daprpubsubclient'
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
          clientScript
        ]
        env: {
          APP_PORT: {
            value: '3000'
          }
          PUBSUB_ROLE: { value: aca ? 'subscribe' : 'both' }
          TEST_MESSAGE: { value: applicationName }
        }
        ports: {
          web: {
            containerPort: 3000
          }
        }
        readinessProbe: readiness
      }
    }
    connections: {
      pubsub: {
        source: pubSub.id
      }
    }
    extensions: {
      daprSidecar: {
        appId: 'dapr-pubsub-client'
        appPort: 3000
      }
    }
  }
}

resource publisher 'Radius.Compute/containers@2025-08-01-preview' = if (aca) {
  name: 'daprpublisher'
  properties: {
    environment: environment
    application: app.id
    containers: {
      client: {
        image: 'python:3.13-alpine'
        command: ['python', '-u', '-c']
        args: [clientScript]
        env: {
          PUBSUB_ROLE: { value: 'publish' }
          TEST_MESSAGE: { value: applicationName }
        }
        readinessProbe: readiness
      }
    }
    connections: {
      pubsub: { source: pubSub.id }
    }
    extensions: {
      daprSidecar: { appId: 'dapr-publisher' }
    }
  }
}
