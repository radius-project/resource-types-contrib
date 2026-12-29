extension radius
extension containers

@description('The ID of the Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'aca-containers-testapp'

@description('Image for the web container. The live test changes it to prove that a new revision becomes ready.')
param webImage string = 'docker.io/library/nginx:1.27-alpine'

@description('Working directory for the web container. The live test sets it to prove that the Recipe rejects unsupported fields.')
param webWorkingDir string = ''

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource web 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'web'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    containers: {
      web: {
        image: webImage
        command: ['/bin/sh', '-c']
        args: ['printf "%s" "$READINESS_BODY" > /usr/share/nginx/html/radius-ready && exec nginx -g "daemon off;"']
        env: {
          READINESS_BODY: { value: 'ready' }
        }
        ports: {
          http: { containerPort: 80 }
        }
        resources: {
          requests: { cpu: '0.25', memoryInMib: 512 }
        }
        readinessProbe: {
          httpGet: { port: 80, path: '/radius-ready' }
          periodSeconds: 5
        }
        livenessProbe: {
          tcpSocket: { port: 80 }
        }
        ...(empty(webWorkingDir) ? {} : { workingDir: webWorkingDir })
      }
    }
  }
}

// Headless: no ports, so the Recipe creates no ingress. It receives the web host through its connection.
resource worker 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'worker'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    connections: {
      web: { source: web.id }
    }
    containers: {
      worker: {
        image: 'docker.io/library/nginx:1.27-alpine'
        readinessProbe: {
          tcpSocket: { port: 80 }
        }
      }
    }
  }
}
