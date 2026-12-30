extension radius
extension containers
extension routes

@description('The ID of the Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'aca-routes-testapp'

@description('Add a /c rule for container b. The live test sets it to prove that a route change does not create app revisions.')
@allowed(['false', 'true'])
param routeToC string = 'false'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

// Each marker container answers every path with its own marker, so a response shows which app served it.
func marker(name string) object => {
  image: 'docker.io/library/nginx:1.27-alpine'
  command: ['/bin/sh', '-c']
  args: ['printf \'server { listen 80; location / { default_type text/plain; return 200 "marker-${name}"; } }\' > /etc/nginx/conf.d/default.conf && exec nginx -g "daemon off;"']
  ports: {
    http: { containerPort: 80 }
  }
  readinessProbe: {
    httpGet: { port: 80, path: '/' }
    periodSeconds: 5
  }
}

resource a 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'a'
  properties: {
    environment: environment
    application: app.id
    containers: {
      web: marker('a')
    }
  }
}

resource b 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'b'
  properties: {
    environment: environment
    application: app.id
    containers: {
      web: marker('b')
    }
  }
}

var toB = {
  resourceId: b.id
  containerName: 'web'
  containerPort: 80
}

resource route 'routes:Radius.Compute/routes@2025-08-01-preview' = {
  name: 'route'
  properties: {
    environment: environment
    application: app.id
    kind: 'HTTP'
    rules: concat([
      {
        matches: [{ httpPath: '/' }]
        destinationContainer: {
          resourceId: a.id
          containerName: 'web'
          containerPort: 80
        }
      }
      {
        matches: [{ httpPath: '/b' }]
        destinationContainer: toB
      }
    ], routeToC == 'true' ? [
      {
        matches: [{ httpPath: '/c' }]
        destinationContainer: toB
      }
    ] : [])
  }
}
