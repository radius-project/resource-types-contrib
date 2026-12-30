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

@description('Exercise a fixed replica count, HTTP scale to zero, or resource-driven autoscaling.')
@allowed(['fixed', 'http', 'cpu', 'memory'])
param scaleMode string = 'fixed'

@description('Enable ordered init containers, optionally with an invalid port.')
@allowed(['off', 'ordered', 'invalidPort'])
param initMode string = 'off'

@description('Image for init containers. Can point at the same private registry as webImage.')
param initImage string = 'docker.io/library/busybox:1.37'

var loadTest = contains(['cpu', 'memory'], scaleMode)
// Node 24 Alpine from the Docker Official Images mirror.
var loadImage = 'public.ecr.aws/docker/library/node@sha256:deb5d6677935319519001805859a80efb24b45a7e9e291f574809f3b938eba6f'
var initMounts = [{ volumeName: 'data', mountPath: '/data' }]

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
    replicas: scaleMode == 'http' ? 0 : 1
    ...(scaleMode == 'fixed' ? {} : {
      autoScaling: {
        maxReplicas: 2
        metrics: scaleMode == 'http' ? [{
          kind: 'custom'
          customMetric: 'httpConcurrency'
          target: { averageValue: 10 }
        }] : [{
          kind: scaleMode
          target: { averageUtilization: 25 }
        }]
      }
    })
    connections: {
      creds: { source: credentials.id }
      files: { source: data.id }
    }
    volumes: {
      data: { persistentVolume: { resourceId: data.id, accessMode: 'ReadWriteMany' } }
      secrets: { secretName: credentials.name }
    }
    containers: {
      ...(initMode == 'off' ? {} : {
        'init-02': {
          initContainer: true
          image: initImage
          command: ['/bin/sh', '-ec']
          args: ['printf ",init-02" >> /data/order']
          volumeMounts: initMounts
        }
        'init-01': {
          initContainer: true
          image: initImage
          command: ['/bin/sh', '-ec']
          args: ['printf "init-01" > /data/order']
          volumeMounts: initMounts
          ...(initMode == 'invalidPort' ? { ports: { http: { containerPort: 81 } } } : {})
        }
      })
      web: {
        image: loadTest ? loadImage : webImage
        command: loadTest ? ['node', '-e'] : ['/bin/sh', '-c']
        args: loadTest ? [
          '''
          const {createServer} = require('node:http');
          const {Worker} = require('node:worker_threads');
          createServer((_, res) => res.end('ready')).listen(80);
          // A bounded startup load on each replica; the main thread keeps serving probes.
          setTimeout(() => {
            const worker = new Worker(`
              if (process.env.SCALE_METRIC === 'cpu') {
                for (const end = Date.now() + 180_000; Date.now() < end;) {}
              } else {
                const memory = Buffer.alloc(224 * 1024 * 1024, 1);
                setTimeout(() => { if (!memory[0]) process.exit(1); }, 180_000);
              }
            `, {eval: true});
            worker.on('error', error => { throw error; });
          }, 45_000);
          '''
        ] : [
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
          if [ "$CHECK_INIT" = ordered ]; then cp /data/order order; fi
          exec nginx -g 'daemon off;'
          '''
        ]
        env: {
          READINESS_BODY: { value: 'ready' }
          CHECK_INIT: { value: initMode }
          SCALE_METRIC: { value: scaleMode }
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
