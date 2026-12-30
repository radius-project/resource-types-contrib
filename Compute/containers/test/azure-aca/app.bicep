extension radius
extension containers
extension routes

@description('The ID of the Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'aca-containers-testapp'

@description('Image for the web container. The live test changes it to prove that a new revision becomes ready.')
param webImage string = 'docker.io/library/nginx:1.27-alpine'

@description('Working directory for the web container. The live test sets it to prove that the Recipe rejects unsupported fields.')
param webWorkingDir string = ''

@description('Test-only value. The route returns a digest, not the value.')
@secure()
param password string

@description('Choose whether to use the original keys, add a key, or try to rename a key.')
@allowed(['original', 'expanded', 'renamed'])
param keySet string = 'original'

@description('Enable the HTTP route when the environment pack permits routes.')
@allowed(['off', 'on'])
param enableRoute string = 'off'

@description('Azure Files path. The lifecycle test supplies a bad path to check validation.')
param dataMountPath string = '/data'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource credentials 'Radius.Security/secrets@2025-08-01-preview' = {
  name: 'creds-${take(uniqueString(applicationName), 8)}'
  properties: {
    environment: environment
    application: app.id
    data: {
      password: { value: password }
      ...(keySet == 'renamed' ? { user: { value: 'test-user' } } : { username: { value: 'test-user' } })
      ...(keySet == 'original' ? {} : { token: { value: 'test-token' } })
    }
  }
}

resource data 'Radius.Compute/persistentVolumes@2025-08-01-preview' = {
  name: 'testvolume'
  properties: {
    environment: environment
    application: app.id
    sizeInGib: 1
    allowedAccessModes: 'ReadWriteMany'
  }
}

resource web 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: 'web'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    connections: {
      creds: { source: credentials.id }
      files: { source: data.id }
    }
    volumes: {
      data: { persistentVolume: { resourceId: data.id, accessMode: 'ReadWriteMany' } }
      secrets: { secretName: credentials.name }
    }
    containers: {
      web: {
        image: webImage
        command: ['/bin/sh', '-c']
        args: [
          '''
          set -eu
          test "$APP_PASSWORD" = "$CONNECTION_CREDS_PASSWORD"
          test "$APP_PASSWORD" = "$(cat /run/app-secrets/password)"
          test -s /data/marker || cat /proc/sys/kernel/random/uuid > /data/marker
          cd /usr/share/nginx/html
          printf '%s' "$(cat /data/marker)" > marker
          digest="$(printf '%s' "$APP_PASSWORD" | sha256sum | cut -d ' ' -f 1)"
          printf '%s' "$digest" > digest
          printf '%s' "$READINESS_BODY" > radius-ready
          exec nginx -g 'daemon off;'
          '''
        ]
        env: {
          READINESS_BODY: { value: 'ready' }
          APP_PASSWORD: {
            valueFrom: { secretKeyRef: { secretName: credentials.name, key: 'password' } }
          }
        }
        volumeMounts: [
          { volumeName: 'data', mountPath: dataMountPath }
          { volumeName: 'secrets', mountPath: '/run/app-secrets' }
        ]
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

resource route 'routes:Radius.Compute/routes@2025-08-01-preview' = if (enableRoute == 'on') {
  name: 'route'
  properties: {
    environment: environment
    application: app.id
    kind: 'HTTP'
    rules: [
      {
        matches: [{ httpPath: '/' }]
        destinationContainer: { resourceId: web.id, containerName: 'web', containerPort: 80 }
      }
    ]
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
