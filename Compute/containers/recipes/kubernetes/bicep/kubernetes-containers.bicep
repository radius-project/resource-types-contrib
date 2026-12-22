@description('Radius context object passed into the recipe.')
param context object

@description('Service account that the Recipe creates and runs the pods as. Leave empty to use the namespace default service account.')
param serviceAccountName string = ''

// Recipes that wrap this one, such as the gcp-kubernetes containers Recipe,
// use these to give every pod platform settings, such as cloud credentials.
@description('Kubernetes pod volumes to add to the pod, in pod spec form.')
param extraVolumes array = []

@description('Kubernetes volume mounts to add to every container, in container spec form.')
param extraVolumeMounts array = []

@description('Kubernetes environment variables to add to every container, in container spec form. A variable the container or a connection sets keeps its value.')
param extraEnv array = []

extension kubernetes with {
  kubeConfig: ''
  namespace: context.runtime.kubernetes.namespace
} as kubernetes

var resourceName = context.resource.name
var namespace = context.runtime.kubernetes.namespace
var normalizedName = toLower(resourceName)

var resourceProperties = context.resource.?properties ?? {}
var containerItems = items(resourceProperties.?containers ?? {})

var daprSidecar = resourceProperties.?extensions.?daprSidecar
var hasDaprSidecar = daprSidecar != null
var effectiveDaprAppId = hasDaprSidecar && daprSidecar.?appId != null && string(daprSidecar.?appId) != '' ? string(daprSidecar.?appId) : normalizedName
var podAnnotations = hasDaprSidecar ? union(
  {
    'dapr.io/enabled': 'true'
    'dapr.io/app-id': effectiveDaprAppId
  },
  daprSidecar.?appPort != null ? { 'dapr.io/app-port': string(daprSidecar.?appPort) } : {},
  (daprSidecar.?config != null && string(daprSidecar.?config) != '') ? { 'dapr.io/config': string(daprSidecar.?config) } : {}
) : {}

var environmentSegments = resourceProperties.environment != null ? split(string(resourceProperties.environment), '/') : []
var environmentLabel = length(environmentSegments) > 0 ? last(environmentSegments) : ''

// Labels
var labels = {
  'radapp.io/resource': resourceName
  'radapp.io/environment': environmentLabel
  'radapp.io/application': context.application == null ? '' : context.application.name
}

// Extract connection data from linked resources (merged with resource properties)
var resourceConnections = context.resource.?connections ?? {}
var connectionDefinitions = context.resource.properties.?connections ?? {}

// Properties to exclude from connection environment variables. awsIamPolicy is
// read by the aws-eks Recipe for the pod's IAM role.
var excludedProperties = ['recipe', 'secrets', 'status', 'provisioningState', 'awsIamPolicy']
var topLevelExcludedProperties = ['recipe', 'secrets', 'status', 'provisioningState', 'properties', 'secretName']

// Identify direct Radius secret connections from resolved resource metadata.
var isSecretsResource = reduce(items(resourceConnections), {}, (acc, conn) => union(acc, {
  '${conn.key}': string(conn.value.?type ?? '') == 'Radius.Security/secrets' || (contains(connectionDefinitions, conn.key) && contains(string(connectionDefinitions[conn.key].?source ?? ''), 'Radius.Security/secrets'))
}))

// Resolved and declared connection maps can briefly differ while dependencies update.
var disableDefaultEnvVars = reduce(items(resourceConnections), {}, (acc, conn) => union(acc, {
  '${conn.key}': contains(connectionDefinitions, conn.key)
    ? connectionDefinitions[conn.key].?disableDefaultEnvVars == true
    : false
}))

// A direct Radius.Security/secrets connection injects each declared data key.
var directSecretEnvVars = reduce(items(resourceConnections), [], (acc, conn) =>
  disableDefaultEnvVars[conn.key] || !isSecretsResource[conn.key]
    ? acc
    : concat(
        acc,
        reduce(items(conn.value.?properties.?data ?? {}), [], (envAcc, secret) => concat(envAcc, [{
          name: toUpper('CONNECTION_${conn.key}_${secret.key}')
          valueFrom: {
            secretKeyRef: {
              name: last(split(string(connectionDefinitions[conn.key].source), '/'))
              key: secret.key
            }
          }
        }]))
      )
)

// Producer Recipe secrets arrive as reference metadata, separate from ordinary properties.
var managedSecretEnvVars = reduce(items(resourceConnections), [], (acc, conn) =>
  disableDefaultEnvVars[conn.key] || isSecretsResource[conn.key]
    ? acc
    : concat(
        acc,
        reduce(items(conn.value.?secrets ?? {}), [], (envAcc, secret) => concat(envAcc, [{
          name: toUpper('CONNECTION_${conn.key}_${secret.key}')
          valueFrom: {
            secretKeyRef: {
              name: last(split(string(secret.value.source), '/'))
              key: string(secret.value.key)
            }
          }
        }]))
      )
)

var secretConnectionEnvVars = concat(directSecretEnvVars, managedSecretEnvVars)
var secretConnectionEnvVarNames = map(secretConnectionEnvVars, envVar => envVar.name)
var validatedSecretConnectionEnvVars = length(secretConnectionEnvVarNames) == length(union(secretConnectionEnvVarNames, secretConnectionEnvVarNames))
  ? secretConnectionEnvVars
  : fail('Connection secret keys must produce unique environment variable names after uppercasing.')

// When a connection has a secretName property, inject all secret keys via envFrom.secretRef
var secretNameEnvFrom = reduce(items(resourceConnections), [], (acc, conn) =>
  disableDefaultEnvVars[conn.key]
    ? acc
    : contains(conn.value ?? {}, 'secretName')
      ? concat(acc, [{
          prefix: toUpper('CONNECTION_${conn.key}_')
          secretRef: {
            name: string(conn.value.secretName)
          }
        }])
      : contains(conn.value.?properties ?? {}, 'secretName')
        ? concat(acc, [{
            prefix: toUpper('CONNECTION_${conn.key}_')
            secretRef: {
              name: string(conn.value.properties.secretName)
            }
          }])
        : acc
)

// Ordinary top-level scalar values and nested producer properties become
// CONNECTION_<CONNECTION_NAME>_<PROPERTY_NAME>.
// Null-valued properties are skipped: sensitive properties (e.g. a database
// password marked x-radius-sensitive) are redacted to null on reads, and
// string(null) fails ARM template validation with "InvalidTemplate".
var rawConnectionEnvVars = reduce(items(resourceConnections), [], (acc, conn) =>
  isSecretsResource[conn.key] || disableDefaultEnvVars[conn.key]
    ? acc
    : concat(
        acc,
        reduce(items(conn.value ?? {}), [], (envAcc, prop) =>
          (contains(topLevelExcludedProperties, prop.key) || prop.value == null)
            ? envAcc
            : concat(envAcc, [{
                name: toUpper('CONNECTION_${conn.key}_${prop.key}')
                value: string(prop.value)
              }])
        ),
        reduce(items(conn.value.?properties ?? {}), [], (envAcc, prop) =>
          (prop.key == 'secretName' || contains(excludedProperties, prop.key) || prop.value == null)
            ? envAcc
            : concat(envAcc, [{
                name: toUpper('CONNECTION_${conn.key}_${prop.key}')
                value: string(prop.value)
              }])
        )
      )
)

// Managed secret references take precedence over an ordinary output with the same name.
var connectionEnvVars = filter(rawConnectionEnvVars, envVar => !contains(secretConnectionEnvVarNames, envVar.name))
var connectionEnvVarNames = concat(secretConnectionEnvVarNames, map(connectionEnvVars, envVar => envVar.name))

// Use replicas from properties, default to 1 if not specified
var replicaCount = resourceProperties.?replicas != null ? int(resourceProperties.replicas) : 1

// Build container specs once and partition into workload/init sets
var containerSpecs = reduce(containerItems, [], (acc, item) => concat(acc, [{
  isInit: item.value.?initContainer ?? false
  spec: union(
    {
      name: toLower(item.key)
      image: item.value.image
    },
    // Add ports if they exist
    contains(item.value, 'ports') ? {
      ports: reduce(items(item.value.ports), [], (portAcc, port) => concat(portAcc, [{
        name: toLower(port.key)
        containerPort: port.value.containerPort
        protocol: port.value.?protocol ?? 'TCP'
      }]))
    } : {},
    // Add environment variables from container definition and connections
    // Connection environment variables are automatically added from output values
    (contains(item.value, 'env') || length(connectionEnvVars) > 0 || length(validatedSecretConnectionEnvVars) > 0 || length(extraEnv) > 0) ? {
      // Kubelet expands $(VAR) in an env var's value ONLY against env vars defined
      // earlier in this container's ordered env list. Emit secret/valueFrom env vars
      // FIRST so plain value env vars can compose them via $(VAR) without leaking
      // plaintext through Radius state. (items() sorts by key, so a single mixed list
      // would order secrets vs values by name only, which is not a real guarantee.)
      env: concat(
        // 1. Container-defined secret-backed (valueFrom.secretKeyRef) env vars.
        reduce(items(item.value.?env ?? {}), [], (envAcc, envItem) =>
          (contains(envItem.value, 'valueFrom') && contains(envItem.value.valueFrom, 'secretKeyRef'))
            ? concat(envAcc, [{
                name: envItem.key
                valueFrom: {
                  secretKeyRef: {
                    name: envItem.value.valueFrom.secretKeyRef.secretName
                    key: envItem.value.valueFrom.secretKeyRef.key
                  }
                }
              }])
            : envAcc),
        // 2. Connection secret variables, unless an explicit variable uses the same name.
        filter(validatedSecretConnectionEnvVars, envVar => !contains(item.value.?env ?? {}, envVar.name)),
        // 3. Container-defined plain value env vars (may reference the secrets above).
        reduce(items(item.value.?env ?? {}), [], (envAcc, envItem) =>
          contains(envItem.value, 'value')
            ? concat(envAcc, [{
                name: envItem.key
                value: envItem.value.value
              }])
            : envAcc),
        // 4. Ordinary connection values, unless an explicit variable uses the same name.
        filter(connectionEnvVars, envVar => !contains(item.value.?env ?? {}, envVar.name)),
        // 5. Variables of a wrapping Recipe, unless the container or a connection sets the same name.
        filter(extraEnv, envVar => !contains(item.value.?env ?? {}, envVar.name) && !contains(connectionEnvVarNames, envVar.name))
      )
    } : {},
    // Connections that surface secretName still inject that Kubernetes Secret via envFrom.
    length(secretNameEnvFrom) > 0 ? {
      envFrom: secretNameEnvFrom
    } : {},
    // Add volume mounts if they exist
    (contains(item.value, 'volumeMounts') || length(extraVolumeMounts) > 0) ? {
      volumeMounts: concat(reduce(item.value.?volumeMounts ?? [], [], (vmAcc, vm) => concat(vmAcc, [{
        name: toLower(vm.volumeName)
        mountPath: vm.mountPath
      }])), extraVolumeMounts)
    } : {},
    // Add command if specified
    contains(item.value, 'command') ? { command: item.value.command } : {},
    // Add args if specified
    contains(item.value, 'args') ? { args: item.value.args } : {},
    // Add working directory if specified
    contains(item.value, 'workingDir') ? { workingDir: item.value.workingDir } : {},
    // Add resources if specified
    contains(item.value, 'resources') ? {
      resources: union(
        contains(item.value.resources, 'limits') ? {
          limits: union(
            contains(item.value.resources.limits, 'cpu') ? { cpu: item.value.resources.limits.cpu } : {},
            contains(item.value.resources.limits, 'memoryInMib') ? { memory: '${item.value.resources.limits.memoryInMib}Mi' } : {}
          )
        } : {},
        contains(item.value.resources, 'requests') ? {
          requests: union(
            contains(item.value.resources.requests, 'cpu') ? { cpu: item.value.resources.requests.cpu } : {},
            contains(item.value.resources.requests, 'memoryInMib') ? { memory: '${item.value.resources.requests.memoryInMib}Mi' } : {}
          )
        } : {}
      )
    } : {},
    // Add liveness probe if specified and this is not an init container
    (!(item.value.?initContainer ?? false) && contains(item.value, 'livenessProbe')) ? {
      livenessProbe: union(
        contains(item.value.livenessProbe, 'exec') ? {
          exec: { command: item.value.livenessProbe.exec.command }
        } : {},
        contains(item.value.livenessProbe, 'httpGet') ? {
          httpGet: union(
            { port: item.value.livenessProbe.httpGet.port },
            contains(item.value.livenessProbe.httpGet, 'path') ? { path: item.value.livenessProbe.httpGet.path } : {},
            contains(item.value.livenessProbe.httpGet, 'scheme') ? { scheme: toUpper(string(item.value.livenessProbe.httpGet.scheme)) } : {},
            contains(item.value.livenessProbe.httpGet, 'httpHeaders') ? { httpHeaders: item.value.livenessProbe.httpGet.httpHeaders } : {}
          )
        } : {},
        contains(item.value.livenessProbe, 'tcpSocket') ? {
          tcpSocket: { port: item.value.livenessProbe.tcpSocket.port }
        } : {},
        contains(item.value.livenessProbe, 'initialDelaySeconds') ? { initialDelaySeconds: item.value.livenessProbe.initialDelaySeconds } : {},
        contains(item.value.livenessProbe, 'periodSeconds') ? { periodSeconds: item.value.livenessProbe.periodSeconds } : {},
        contains(item.value.livenessProbe, 'timeoutSeconds') ? { timeoutSeconds: item.value.livenessProbe.timeoutSeconds } : {},
        contains(item.value.livenessProbe, 'failureThreshold') ? { failureThreshold: item.value.livenessProbe.failureThreshold } : {},
        contains(item.value.livenessProbe, 'successThreshold') ? { successThreshold: item.value.livenessProbe.successThreshold } : {},
        contains(item.value.livenessProbe, 'terminationGracePeriodSeconds') ? { terminationGracePeriodSeconds: item.value.livenessProbe.terminationGracePeriodSeconds } : {}
      )
    } : {},
    // Add readiness probe if specified and this is not an init container
    (!(item.value.?initContainer ?? false) && contains(item.value, 'readinessProbe')) ? {
      readinessProbe: union(
        contains(item.value.readinessProbe, 'exec') ? {
          exec: { command: item.value.readinessProbe.exec.command }
        } : {},
        contains(item.value.readinessProbe, 'httpGet') ? {
          httpGet: union(
            { port: item.value.readinessProbe.httpGet.port },
            contains(item.value.readinessProbe.httpGet, 'path') ? { path: item.value.readinessProbe.httpGet.path } : {},
            contains(item.value.readinessProbe.httpGet, 'scheme') ? { scheme: toUpper(string(item.value.readinessProbe.httpGet.scheme)) } : {},
            contains(item.value.readinessProbe.httpGet, 'httpHeaders') ? { httpHeaders: item.value.readinessProbe.httpGet.httpHeaders } : {}
          )
        } : {},
        contains(item.value.readinessProbe, 'tcpSocket') ? {
          tcpSocket: { port: item.value.readinessProbe.tcpSocket.port }
        } : {},
        contains(item.value.readinessProbe, 'initialDelaySeconds') ? { initialDelaySeconds: item.value.readinessProbe.initialDelaySeconds } : {},
        contains(item.value.readinessProbe, 'periodSeconds') ? { periodSeconds: item.value.readinessProbe.periodSeconds } : {},
        contains(item.value.readinessProbe, 'timeoutSeconds') ? { timeoutSeconds: item.value.readinessProbe.timeoutSeconds } : {},
        contains(item.value.readinessProbe, 'failureThreshold') ? { failureThreshold: item.value.readinessProbe.failureThreshold } : {},
        contains(item.value.readinessProbe, 'successThreshold') ? { successThreshold: item.value.readinessProbe.successThreshold } : {},
        contains(item.value.readinessProbe, 'terminationGracePeriodSeconds') ? { terminationGracePeriodSeconds: item.value.readinessProbe.terminationGracePeriodSeconds } : {}
      )
    } : {}
  )
}]))

var podContainers = reduce(containerSpecs, [], (acc, container) => !(container.isInit ?? false) ? concat(acc, [container.spec]) : acc)
var podInitContainers = reduce(containerSpecs, [], (acc, container) => (container.isInit ?? false) ? concat(acc, [container.spec]) : acc)

// Add volume mounts
var volumeItems = items(resourceProperties.?volumes ?? {})
var podVolumes = concat(reduce(volumeItems, [], (acc, vol) => concat(acc, [union(
  {
    name: toLower(vol.key)
  },
  contains(vol.value, 'persistentVolume') ? {
    persistentVolumeClaim: {
      // Extract the PVC name from the resourceId (last segment of the path)
      claimName: last(split(string(vol.value.persistentVolume.resourceId), '/'))
    }
  } : {},
  contains(vol.value, 'secretName') ? {
    secret: {
      secretName: vol.value.secretName
    }
  } : {},
  contains(vol.value, 'emptyDir') ? {
    emptyDir: contains(vol.value.emptyDir, 'medium') ? {
      medium: vol.value.emptyDir.medium == 'memory' ? 'Memory' : ''
    } : {}
  } : {}
)])), extraVolumes)

resource serviceAccount 'core/ServiceAccount@v1' = if (!empty(serviceAccountName)) {
  metadata: {
    name: serviceAccountName
    namespace: namespace
    labels: labels
  }
}

resource deployment 'apps/Deployment@v1' = {
  dependsOn: [serviceAccount]
  metadata: {
    name: normalizedName
    namespace: namespace
    labels: labels
  }
  spec: {
    replicas: replicaCount
    selector: {
      matchLabels: {
        'radapp.io/resource': resourceName
      }
    }
    template: {
      metadata: union(
        {
          labels: labels
        },
        hasDaprSidecar ? { annotations: podAnnotations } : {}
      )
      spec: union(
        {
          containers: podContainers
          // Disable K8s service env var injection to prevent collisions with app env vars.
          // Kubernetes auto-injects <SERVICE_NAME>_PORT=tcp://<ip>:<port> for every service in the namespace,
          // which can override app-defined env vars that developers explicitly set.
          // DNS-based service discovery (the modern K8s approach) is unaffected by this setting.
          enableServiceLinks: false
        },
        length(podInitContainers) > 0 ? { initContainers: podInitContainers } : {},
        length(podVolumes) > 0 ? { volumes: podVolumes } : {},
        contains(resourceProperties, 'restartPolicy') ? { restartPolicy: resourceProperties.restartPolicy } : {},
        empty(serviceAccountName) ? {} : { serviceAccountName: serviceAccountName }
      )
    }
  }
}

// Build service ports - one service per container that has ports
var servicesConfig = reduce(containerItems, [], (acc, item) => 
  contains(item.value, 'ports') && length(items(item.value.ports)) > 0 ? concat(acc, [{
    containerName: item.key
    normalizedContainerName: toLower(item.key)
    ports: reduce(items(item.value.ports), [], (portAcc, port) => concat(portAcc, [{
      name: toLower(port.key)
      port: port.value.containerPort
      targetPort: port.value.containerPort
      protocol: port.value.?protocol ?? 'TCP'
    }]))
  }]) : acc
)

resource services 'core/Service@v1' = [for svc in servicesConfig: {
  metadata: {
    name: '${normalizedName}-${svc.normalizedContainerName}'
    namespace: namespace
    labels: union(labels, {
      container: svc.containerName
    })
  }
  spec: {
    type: 'ClusterIP'
    selector: {
      'radapp.io/resource': resourceName
    }
    ports: svc.ports
  }
}]

// Add Horizontal Pod Autoscaler (if autoScaling specified)
var autoScaling = resourceProperties.?autoScaling
var hasAutoScaling = autoScaling != null

// Build HPA metrics
var hpaMetrics = hasAutoScaling && contains(autoScaling, 'metrics') ? reduce(autoScaling.metrics, [], (acc, metric) => concat(acc, [union(
  {
    type: metric.kind == 'cpu' || metric.kind == 'memory' ? 'Resource' : 'External'
  },
  metric.kind == 'cpu' || metric.kind == 'memory' ? {
    resource: {
      name: metric.kind
      target: union(
        {
          type: contains(metric.target, 'averageUtilization') ? 'Utilization' : contains(metric.target, 'averageValue') ? 'AverageValue' : 'Value'
        },
        contains(metric.target, 'averageUtilization') ? { averageUtilization: metric.target.averageUtilization } : {},
        contains(metric.target, 'averageValue') ? { averageValue: string(metric.target.averageValue) } : {},
        contains(metric.target, 'value') ? { value: string(metric.target.value) } : {}
      )
    }
  } : {},
  (metric.kind == 'custom' && contains(metric, 'customMetric')) ? {
    external: {
      metric: {
        name: metric.customMetric
      }
      target: union(
        {
          type: contains(metric.target, 'averageUtilization') ? 'Utilization' : contains(metric.target, 'averageValue') ? 'AverageValue' : 'Value'
        },
        contains(metric.target, 'averageUtilization') ? { averageUtilization: metric.target.averageUtilization } : {},
        contains(metric.target, 'averageValue') ? { averageValue: string(metric.target.averageValue) } : {},
        contains(metric.target, 'value') ? { value: string(metric.target.value) } : {}
      )
    }
  } : {}
)])) : []

resource hpa 'autoscaling/HorizontalPodAutoscaler@v2' = if (hasAutoScaling) {
  metadata: {
    name: normalizedName
    namespace: namespace
    labels: labels
  }
  spec: {
    scaleTargetRef: {
      apiVersion: 'apps/v1'
      kind: 'Deployment'
      name: normalizedName
    }
    minReplicas: hasAutoScaling && contains(autoScaling, 'minReplicas') ? int(autoScaling.minReplicas) : replicaCount
    maxReplicas: hasAutoScaling && contains(autoScaling, 'maxReplicas') ? int(autoScaling.maxReplicas) : 10
    metrics: hpaMetrics
  }
}

var deploymentResource = '/planes/kubernetes/local/namespaces/${namespace}/providers/apps/Deployment/${normalizedName}'
var serviceResources = reduce(servicesConfig, [], (acc, svc) => concat(acc, ['/planes/kubernetes/local/namespaces/${namespace}/providers/core/Service/${normalizedName}-${svc.normalizedContainerName}']))
var hpaResource = hasAutoScaling ? ['/planes/kubernetes/local/namespaces/${namespace}/providers/autoscaling/HorizontalPodAutoscaler/${normalizedName}'] : []

var serviceAccountResource = empty(serviceAccountName) ? [] : ['/planes/kubernetes/local/namespaces/${namespace}/providers/core/ServiceAccount/${serviceAccountName}']

var allResources = concat([deploymentResource], serviceResources, hpaResource, serviceAccountResource)

// Publish each port-exposing container's in-cluster Service DNS host as a read-only
// output so peers can address it by reference instead of hardcoding a Service name.
// `hosts` maps container name to its Service DNS host for every Service this resource
// creates, so peers reference `<peer>.properties.hosts.<containerName>`. The name is
// cluster-domain-independent (`<service>.<namespace>`), so it resolves regardless of
// the cluster's configured DNS domain.
var hostsMap = toObject(servicesConfig, svc => svc.containerName, svc => '${normalizedName}-${svc.normalizedContainerName}.${namespace}')

output result object = {
  resources: allResources
  values: empty(servicesConfig) ? {} : { hosts: hostsMap }
}
