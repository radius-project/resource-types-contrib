extension radius
extension containers

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Approved digest-pinned Linux Node.js image.')
param image string

@description('Enable the separately approved HTTP checks on disposable workloads.')
param allowHttpRoutes bool = false

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'aca-tcp'
  properties: { environment: environment }
}

resource server 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'tcp-server'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    containers: {
      cache: {
        image: image
        command: ['node', '-e']
        args: ['for (const p of [6379,6380]) require("node:net").createServer(s=>s.end("cache-"+p)).listen(p)']
        ports: { primary: { containerPort: 6379 }, alternate: { containerPort: 6380 } }
      }
      queue: {
        image: image
        command: ['node', '-e']
        args: ['require("node:net").createServer(s=>s.end("queue-9000")).listen(9000)']
        ports: { queue: { containerPort: 9000 } }
      }
    }
  }
}

resource cache 'Radius.Compute/routes@2025-08-01-preview' = {
  name: 'cache'
  properties: {
    environment: environment
    application: app.id
    kind: 'TCP'
    rules: [{
      matches: []
      destinationContainer: { resourceId: server.id, containerName: 'cache', containerPort: 6379 }
    }]
  }
}

resource queue 'Radius.Compute/routes@2025-08-01-preview' = {
  name: 'queue'
  properties: {
    environment: environment
    application: app.id
    kind: 'TCP'
    rules: [{
      matches: []
      destinationContainer: { resourceId: server.id, containerName: 'queue', containerPort: 9000 }
    }]
  }
}

resource primary 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'primary'
  properties: {
    environment: environment
    application: app.id
    containers: {
      web: {
        image: image
        command: ['node', '-e']
        args: ['require("node:http").createServer((q,r)=>r.end("primary tcp none\\n")).listen(8080)']
        ports: { http: { containerPort: 8080, appProtocol: 'http' } }
        env: {
          MARKER: { value: 'tcp' }
          CACHE_HOST: { value: cache.properties.listener.hostname }
          CACHE_PORT: { value: format('{0}', cache.properties.listener.port) }
        }
      }
    }
  }
}

resource peer 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'peer'
  properties: {
    environment: environment
    application: app.id
    containers: {
      web: {
        image: image
        command: ['node', '-e']
        args: ['require("node:http").createServer((q,r)=>r.end("peer tcp none\\n")).listen(8080)']
        ports: { http: { containerPort: 8080, appProtocol: 'http' } }
        env: { MARKER: { value: 'tcp' } }
      }
    }
  }
}

resource paths 'Radius.Compute/routes@2025-08-01-preview' = if (allowHttpRoutes) {
  name: 'check-one'
  properties: {
    environment: environment
    application: app.id
    kind: 'HTTP'
    rules: [
      {
        matches: [{ httpPath: '/' }]
        destinationContainer: { resourceId: primary.id, containerName: 'web', containerPort: 8080 }
      }
      {
        matches: [{ httpPath: '/peer' }]
        destinationContainer: { resourceId: peer.id, containerName: 'web', containerPort: 8080 }
      }
    ]
  }
}

resource defaultHttp 'Radius.Compute/routes@2025-08-01-preview' = if (allowHttpRoutes) {
  name: 'check-two'
  properties: {
    environment: environment
    application: app.id
    rules: [{
      matches: [{ httpPath: '/' }]
      destinationContainer: { resourceId: primary.id, containerName: 'web', containerPort: 8080 }
    }]
  }
}

output cacheListener object = cache.properties.listener
output queueListener object = queue.properties.listener
