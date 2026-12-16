extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Independent target in the dedicated validation application.')
@allowed(['primary', 'peer'])
param target string

@description('Linux Node.js 24 image. Supply a digest for positive checks.')
param image string

@description('Nonsecret marker to identify the running revision.')
param marker string = 'v1'

@description('Choose one behavior to test at a time.')
@allowed(['fixed', 'headless', 'http', 'cpu', 'memory', 'unready', 'unhealthy', 'seed', 'storage'])
param mode string = 'fixed'

@description('UTC Unix timestamp when the liveness fault stops, even after a restart.')
param failUntil int = 0

resource app 'Radius.Core/applications@2025-08-01-preview' existing = {
  name: 'aca-check'
}

// Radius resolves existing dependencies even when a conditional spread omits their references.
var storage = !contains(['seed', 'storage'], mode) ? false
  : target == 'primary' ? true : fail('Mount the test shares on primary only.')

resource pair 'Radius.Security/secrets@2025-08-01-preview' existing = if (storage) {
  name: 'check-keys'
}

resource left 'Radius.Compute/persistentVolumes@2025-08-01-preview' existing = if (storage) {
  name: 'check-left'
}

resource right 'Radius.Compute/persistentVolumes@2025-08-01-preview' existing = if (storage) {
  name: 'check-right'
}

var mounts = [
  { volumeName: 'left', mountPath: '/left' }
  { volumeName: 'right', mountPath: '/right' }
]
var runtime = {
  image: image
  command: ['node', '-e']
  args: [loadTextContent('fixture.js')]
}
var settings = {
  TARGET: { value: target }
  MARKER: { value: marker }
  MODE: { value: mode }
  FAIL_UNTIL: { value: mode == 'unhealthy' && failUntil <= 0 ? fail('Provide the liveness cutoff.') : string(failUntil) }
}
var init = {
  ...runtime
  initContainer: true
  volumeMounts: mounts
}
var scaling = contains(['cpu', 'memory', 'http'], mode)

resource workload 'Radius.Compute/containers@2025-08-01-preview' = {
  name: target
  properties: {
    environment: environment
    application: app.id
    replicas: mode == 'http' ? 0 : 1
    ...(scaling ? {
      autoScaling: {
        maxReplicas: 2
        metrics: [
          mode == 'http'
            ? { kind: 'custom', customMetric: 'httpConcurrency', target: { averageValue: 1 } }
            : { kind: mode == 'cpu' ? 'cpu' : 'memory', target: { averageUtilization: 25 } }
        ]
      }
    } : {})
    ...(storage ? {
      connections: {
        keys: { source: pair!.id, disableDefaultEnvVars: true }
        left: { source: left!.id, disableDefaultEnvVars: true }
        right: { source: right!.id, disableDefaultEnvVars: true }
      }
      volumes: {
        left: { persistentVolume: { resourceId: left!.id, accessMode: 'ReadWriteMany' } }
        right: { persistentVolume: { resourceId: right!.id, accessMode: 'ReadWriteMany' } }
      }
    } : {})
    containers: {
      ...(storage ? {
        'init-20': { ...init, env: { ...settings, STEP: { value: 'second' } } }
        'init-10': { ...init, env: { ...settings, STEP: { value: 'first' } } }
      } : {})
      web: {
        ...runtime
        ...(mode == 'headless' ? {} : { ports: { http: { containerPort: 8080 } } })
        readinessProbe: {
          httpGet: { path: '/ready', port: 8080 }
          periodSeconds: 5
          failureThreshold: 3
        }
        livenessProbe: {
          httpGet: { path: '/live', port: 8080 }
          initialDelaySeconds: 15
          periodSeconds: 5
          failureThreshold: 3
        }
        ...(storage ? { volumeMounts: mounts } : {})
        env: {
          ...settings
          ...(storage ? {
            FIRST: { valueFrom: { secretKeyRef: { secretName: pair!.name, key: 'first' } } }
            SECOND: { valueFrom: { secretKeyRef: { secretName: pair!.name, key: 'second' } } }
          } : {})
        }
      }
    }
  }
}
