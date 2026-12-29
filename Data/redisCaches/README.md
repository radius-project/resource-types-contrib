# Radius.Data/redisCaches

## Overview

The **Radius.Data/redisCaches** resource type represents a Redis cache. It allows developers to create and easily connect to a Redis cache as part of their Radius applications. Unlike database types, no credential has to be supplied — the platform's Recipe provisions a cache that generates its own access key, so no credentials need to be injected.

Developer documentation is embedded in the resource type definition YAML file and is accessible via the `rad resource-type show Radius.Data/redisCaches` command.

## Properties

| Property | Type | Access | Description |
| --- | --- | --- | --- |
| `environment` | string | Required | The Radius Environment ID. Typically set by the `rad` CLI. |
| `application` | string | Optional | The Radius Application ID. |
| `size` | string (`S`, `M`, `L`) | Optional | The size of the Redis cache. Defaults to `S`. The Recipe maps the size onto a concrete cloud SKU. |
| `host` | string | Read only | The host name used to connect to the cache. Set from the Recipe module's output. |
| `port` | integer | Read only | The connection port. Azure uses TLS on port 10000; AWS uses TLS on port 6379; Kubernetes uses port 6379 without TLS. |
| `secrets` | object | Read only | Recipe secrets. `secrets.name` references the managed `Radius.Security/secrets` resource. The other keys are delivered through that managed secret, never stored on the resource. The keys each cache has depend on its Recipe. See [Secret keys](#secret-keys). |

### Secret keys

| Key | Description | Mapped by |
| --- | --- | --- |
| `url` | Redis connection URL, with an access key when required. Azure returns the raw key without percent-encoding; see the client guidance below. | All Recipes. |
| `accessKey` | The access key on its own, for clients that take host, port, and password separately — it is the password such a client authenticates with. | Recipes that provision an authenticated cache. The in-cluster Kubernetes Recipe and the AWS Recipe provision a cache with no credential and do not map this key. |
| `connectionString` | StackExchange.Redis connection string with the access key and TLS settings. This is not a Redis URL. | Azure Recipe only. |

The Azure Recipe uses `avm/res/cache/redis-enterprise:0.5.1`. In that
module, `primaryConnectionString` is a `rediss://:<key>@<host>:<port>` URL,
not a StackExchange.Redis connection string. The Recipe maps it to `url`,
maps `primaryAccessKey` to `accessKey`, and maps
`primaryStackExchangeRedisConnectionString` to `connectionString`.
TLS and access-key authentication are enabled.

For Azure, prefer `host`, `port`, and the secret `accessKey` as a separate
password, with TLS enabled. The AVM output puts the raw access key in `url`;
it does not percent-encode characters such as `/`, `+`, and `=`.
Some URI parsers cannot read that value correctly.

If a client requires a URL, construct it at runtime from `host`, `port`,
and `accessKey`. Use a URL builder or percent-encode the password component
before placing it in `rediss://:<encoded-password>@<host>:<port>`. Encode
only the password, not the whole URL. Do not pass the raw Azure `url`
directly to Spring Data Redis, ioredis, redis-rb, or another URI-parsing
client without checking its parsing rules. The Kubernetes `url` has no
password and needs no credential encoding. The AWS `url` is
`rediss://<host>:<port>`, also without a password; clients that use `host`
and `port` must enable TLS.

Use `connectionString` for StackExchange.Redis. Bind each secret with
`secretKeyRef`; do not put its value in application properties or logs.

## Recipe Packs

Recipes for this resource type are provided through the platform Recipe Packs at the repository root under [`recipe-packs/`](../../recipe-packs/). A platform engineer configures an Environment by deploying the Recipe Pack for their target platform, which registers the Recipe for `Radius.Data/redisCaches` along with the Recipes for every other Resource Type on that platform.

| Platform | Recipe Pack | Recipe source |
| --- | --- | --- |
| Azure | [`recipe-packs/azure-aks/azure-aks.bicep`](../../recipe-packs/azure-aks/azure-aks.bicep) | Direct module — Azure Verified Module `avm/res/cache/redis-enterprise` |
| AWS | [`recipe-packs/aws-eks/aws-eks.bicep`](../../recipe-packs/aws-eks/aws-eks.bicep) | `ghcr.io/radius-project/aws-eks-recipes/rediscaches` (Amazon ElastiCache Serverless for Valkey). See [Redis on Amazon ElastiCache Serverless](../../recipe-packs/aws-eks/README.md#redis-on-amazon-elasticache-serverless). |
| Kubernetes | [`recipe-packs/kubernetes/default.bicep`](../../recipe-packs/kubernetes/default.bicep) | In-cluster Redis `Deployment` + `Service` [`recipes/kubernetes`](recipes/kubernetes) |

## Using the resource type

Add a `redisCaches` resource to your application and connect a container to it. With Radius control-plane support from `radius-project/radius#12709` and Kubernetes Container Recipe support from `resource-types-contrib#300` or later, one connection named `redis` injects ordinary `CONNECTION_REDIS_HOST` and `CONNECTION_REDIS_PORT` values plus a secret-backed variable for each key the selected Recipe returns in `result.secrets`: `CONNECTION_REDIS_URL`, and `CONNECTION_REDIS_ACCESSKEY` when the Recipe provides `accessKey`. For custom, older, or mixed-version Kubernetes deployments, bind the desired key explicitly with `secretKeyRef` using `redis.properties.secrets.name`; [`test/app.bicep`](test/app.bicep) retains this portable explicit wiring.

The Azure Recipe returns the `connectionString` secret. With the connection
support described above, Radius creates `CONNECTION_REDIS_CONNECTIONSTRING`
for StackExchange.Redis clients. The test app checks the URL with `redis-cli`.
Azure Recipe Pack tests also check the URL format, the StackExchange.Redis
format, and a TLS connection with the separate access key.
For the Azure URL check, the probe passes `--user default` after `-u`.
Without this option, `redis-cli` sends an empty user name from the AVM URL
and authentication fails even with the correct access key.
The URL probe checks `redis-cli`; it does not prove that other clients can
parse the raw Azure URL.

Run the real-client regression locally with Docker and OpenSSL:

```bash
make test-redis-connection-integration
```

This uses a temporary TLS certificate and synthetic credentials with the
same Redis client image as the test app. It has no cloud dependency, opens
no host ports, and disables the container's external network. Docker pulls
the image if it is not already present. The test removes its container
and local files after it runs. The Bicep validation job also runs this check.

To run this check against an existing Azure Environment with the updated
namespace and Recipe Pack:

```bash
RTC_TEST_PLATFORM=azure ./.github/scripts/test-recipe-pack-entry.sh Data/redisCaches default default
```

### Standalone and cluster Redis

The Kubernetes Recipe runs a standalone Redis server. The AWS Recipe's
ElastiCache Serverless cache speaks the Redis Cluster protocol. The connection
values are the same, but an app that runs on both must:

- Connect with a client in cluster mode on AWS, which is the only kind AWS
  supports on ElastiCache Serverless.
- Keep the keys of each multi-key command, transaction, and Lua script in one
  hash slot, with a hash tag such as `{user1}:cart` and `{user1}:profile`.
  `MGET foo bar` fails with `CROSSSLOT` on AWS.
- Use only database `0`.

See [Redis clients and commands](../../recipe-packs/aws-eks/README.md#redis-clients-and-commands).
