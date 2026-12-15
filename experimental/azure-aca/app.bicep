extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('A disposable, nonempty value supplied at deployment.')
@secure()
@minLength(1)
param token string

@description('Non-secret marker to change when testing a new backend revision.')
param release string = 'v1'

@description('Independently updatable frontend revision marker.')
param frontendRelease string = 'v1'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'files-demo'
  properties: {
    environment: environment
  }
}

resource credentials 'Radius.Security/secrets@2025-08-01-preview' = {
  name: 'demo-credentials'
  properties: {
    environment: environment
    application: app.id
    kind: 'generic'
    data: {
      token: { value: token }
    }
  }
}

resource disk 'Radius.Compute/persistentVolumes@2025-08-01-preview' = {
  name: 'demo-files'
  properties: {
    environment: environment
    application: app.id
    sizeInGib: 1
    allowedAccessModes: 'ReadWriteMany'
  }
}

resource backend 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'demo-web'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    connections: {
      credentials: { source: credentials.id, disableDefaultEnvVars: true }
      files: { source: disk.id, disableDefaultEnvVars: true }
    }
    volumes: {
      data: {
        persistentVolume: { resourceId: disk.id, accessMode: 'ReadWriteMany' }
      }
    }
    containers: {
      web: {
        image: 'docker.io/library/busybox:1.37.0'
        ports: {
          http: { containerPort: 8080, protocol: 'TCP' }
        }
        readinessProbe: {
          httpGet: { path: '/', port: 8080, scheme: 'http' }
          periodSeconds: 5
        }
        livenessProbe: {
          tcpSocket: { port: 8080 }
          initialDelaySeconds: 10
        }
        resources: {
          requests: { cpu: '0.25', memoryInMib: 512 }
        }
        env: {
          RELEASE: { value: release }
          TOKEN: {
            valueFrom: {
              secretKeyRef: { secretName: credentials.name, key: 'token' }
            }
          }
        }
        volumeMounts: [
          { volumeName: 'data', mountPath: '/data' }
        ]
        command: ['sh', '-ec']
        args: [
          '''
test -n "$TOKEN"
unset TOKEN
if [ ! -f /data/first ]; then printf '%s\n' "$RELEASE" > /data/first; fi
mkdir -p /tmp/site
{ printf 'secret=present current=%s first=' "$RELEASE"; cat /data/first; } > /tmp/site/index.html
exec httpd -f -p 8080 -h /tmp/site
'''
        ]
      }
    }
  }
}

resource frontend 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'demo-frontend'
  properties: {
    environment: environment
    application: app.id
    connections: {
      backend: { source: backend.id }
    }
    containers: {
      frontend: {
        image: 'docker.io/library/node:24-alpine'
        ports: {
          http: { containerPort: 8080, protocol: 'TCP' }
        }
        env: {
          FRONTEND_RELEASE: { value: frontendRelease }
        }
        command: ['node', '-e']
        args: [
          '''
const { web } = JSON.parse(process.env.CONNECTION_BACKEND_HOSTS)
if (!web) throw new Error('Missing backend host')
require('node:http').createServer(async (req, res) => {
  try {
    const reply = await fetch('https://' + web + '/', { redirect: 'error', signal: AbortSignal.timeout(5000) })
    const status = await reply.text()
    if (!reply.ok || !/^secret=present current=[\w.-]+ first=[\w.-]+\n$/.test(status)) throw new Error()
    res.end('frontend=' + process.env.FRONTEND_RELEASE + ' ' + status)
  } catch {
    res.writeHead(502).end('Backend unavailable')
  }
}).listen(8080)
'''
        ]
      }
    }
  }
}
