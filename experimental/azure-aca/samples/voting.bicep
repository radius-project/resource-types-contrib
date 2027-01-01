extension radius

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('A fresh random password for the disposable PostgreSQL database.')
@secure()
@minLength(20)
param postgresPassword string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'voting'
  properties: { environment: environment }
}

resource credentials 'Radius.Security/secrets@2025-08-01-preview' = {
  name: 'voting-db'
  properties: {
    environment: environment
    application: app.id
    kind: 'generic'
    data: { password: { value: postgresPassword } }
  }
}

var passwordRef = { valueFrom: { secretKeyRef: { secretName: credentials.name, key: 'password' } } }
var postgres = {
  POSTGRES_HOST: { value: '127.0.0.1' }
  POSTGRES_PASSWORD: passwordRef
}

resource frontend 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'voting-frontend'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    connections: {
      credentials: { source: credentials.id, disableDefaultEnvVars: true }
    }
    containers: {
      frontend: {
        image: 'docker.io/library/caddy:2.10.2-alpine@sha256:4c6e91c6ed0e2fa03efd5b44747b625fec79bc9cd06ac5235a779726618e530d'
        ports: { http: { containerPort: 8080 } }
        command: ['sh', '-ec']
        // Flask posts to /; the result page requests its scripts and Socket.IO at the same origin's root.
        args: [
          '''
exec caddy run --config - --adapter caddyfile <<'CADDY'
{
  admin off
}
:8080 {
  @vote path / /static/*
  handle @vote {
    header Content-Security-Policy "upgrade-insecure-requests"
    reverse_proxy 127.0.0.1:80
  }
  handle {
    @results path /results /results/
    rewrite @results /index.html
    reverse_proxy 127.0.0.1:4000
  }
}
CADDY
'''
        ]
      }
      vote: {
        image: 'ghcr.io/radius-project/samples/voting-app-vote@sha256:769d685aa967935abffe0add18688f65a7981d156b42b02505a3345cc18f9557'
        env: { REDIS_HOST: { value: '127.0.0.1' } }
      }
      redis: {
        image: 'ghcr.io/radius-project/samples/voting-app-redis@sha256:621bf77af3920abd1956aa833809b12297ed53350ac7a698ba4c437f944b38a6'
        args: ['redis-server', '--bind', '127.0.0.1']
      }
      worker: {
        image: 'ghcr.io/radius-project/samples/voting-app-worker@sha256:cea06a2b1611502c0286226eb08d0cdc84e94ef6c19330763a11e3bd2d7d3527'
        env: {
          ...postgres
          REDIS_HOST: { value: 'localhost' }
        }
      }
      db: {
        image: 'docker.io/library/postgres:15-alpine@sha256:d8b7ec839863b06e7767043b78fe457abac4a467d515669f33db72fa6a232f0d'
        args: ['postgres', '-c', 'listen_addresses=127.0.0.1']
        env: {
          POSTGRES_PASSWORD: passwordRef
          POSTGRES_INITDB_ARGS: { value: '--auth-host=scram-sha-256' }
        }
      }
      result: {
        image: 'ghcr.io/radius-project/samples/voting-app-result@sha256:683c901908cc052e2e8ffba9a3c7c56b25975a0b20a5b407b1820ffba1cf3667'
        env: {
          ...postgres
          PORT: { value: '4000' }
        }
      }
    }
  }
}
