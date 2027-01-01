extension radius
extension containers

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Distinct application and workload prefix for each deployment in the same environment.')
param applicationName string

@description('Approved Linux image with Node.js on the path.')
param image string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: { environment: environment }
}

resource server 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: '${applicationName}-server'
  properties: {
    environment: environment
    application: app.id
    containers: {
      api: {
        image: image
        command: ['node', '-e']
        args: ['require("node:http").createServer((q,r)=>r.end("ready")).listen(8080); require("node:net").createServer(s=>s.end("private")).listen(9000)']
        ports: {
          web: { containerPort: 8080, appProtocol: 'http' }
          events: { containerPort: 9000, protocol: 'TCP' }
        }
      }
    }
  }
}

resource events 'Radius.Compute/routes@2025-08-01-preview' = {
  name: '${applicationName}-events'
  properties: {
    environment: environment
    application: app.id
    kind: 'TCP'
    rules: [{
      matches: []
      destinationContainer: { resourceId: server.id, containerName: 'api', containerPort: 9000 }
    }]
  }
}
