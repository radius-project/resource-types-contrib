## Overview

The Radius.Compute/routes Resource Type defines network routes for responding to external clients. It is always part of a Radius Application. It is analogous to a Kubernetes HTTPRoute, TCPRoute, TLSRoute, or UDPRoute resource. 

Developer documentation is embedded in the Resource Type definition YAML file. Developer documentation is accessible via `rad resource-type show Radius.Compute/routes`.

## Recipes

A list of available Recipes for this Resource Type, including links to the Bicep and Terraform templates:

| Platform | IaC Language | Recipe Name | Stage |
| --- | --- | --- | --- |
| Kubernetes | Bicep | recipes/kubernetes/bicep/kubernetes-routes.bicep | Alpha |
| Kubernetes | Terraform | recipes/kubernetes/terraform/main.tf | Alpha |
| Azure Container Apps | Bicep | recipes/azure-aca/bicep/azure-aca-routes.bicep | Alpha |

## Recipe Input Properties

The Kubernetes Bicep and Terraform recipes accept the following parameters. They default to the Gateway installed by the standard Radius Kubernetes environment. Override them when using a different Gateway. The Gateway controller and Gateway resource must exist before deploying a Radius.Compute/routes resource.

- `gatewayName` / `gateway_name`: Name of the Gateway resource the routes attach to. Defaults to `radius`.
- `gatewayNamespace` / `gateway_namespace`: Namespace where that Gateway exists. Defaults to `radius-system`.

| Radius Property | Kubernetes Property |
|---|---|
| context.resource.properties.kind | Used by Recipe to determine which Kubernetes resource type to create (HTTPRoute, TCPRoute, TLSRoute, or UDPRoute). |
| context.resource.properties.hostnames[] | HTTPRoute.spec.hostnames[] |
| context.resource.properties.rules[] | HTTPRoute.spec.rules[] |
| context.resource.properties.rules[].matches[] | HTTPRoute.spec.rules[].matches[] |
| context.resource.properties.rules[].matches[].httpHeaders[].* | HTTPRoute.spec.rules[].matches[].headers[].* |
| context.resource.properties.rules[].matches[].httpMethod | HTTPRoute.spec.rules[].matches[].method |
| context.resource.properties.rules[].matches[].httpPath | HTTPRoute.spec.rules[].matches[].path.value |
| context.resource.properties.rules[].matches[].httpQueryParams[].* | HTTPRoute.spec.rules[].matches[].queryParams[].* |
| context.resource.properties.rules[].destinationContainer | N/A |
| context.resource.properties.rules[].destinationContainer.resourceId |  N/A |
| context.resource.properties.rules[].destinationContainer.containerName |  N/A |
| context.resource.properties.rules[].destinationContainer.containerPort |  N/A |

## Recipe Output Properties

### result.listener

- result.listener.hostname: The hostname of the listener. The listener hostname plus the paths defined by the developer constitute the URL.
- result.listener.port: The port of the listener
- result.listener.protocol: The protocol of the listener

## Azure Container Apps Recipe

The Azure Container Apps (ACA) Recipe exposes apps created by the ACA containers Recipe on the public endpoint of their Container Apps environment. Each route owns one `httpRouteConfigs` child of the environment that the [ACA Recipe Pack](../../recipe-packs/azure-aca/README.md) names with `acaEnvironmentId`. Routes are off by default: deploying one fails until a platform engineer sets the pack parameter `allowHttpRoutes` to `true`.

Supported: `kind: 'HTTP'` with rules whose matches use literal absolute `httpPath` values. A path matches whole segments, so `/b` serves `/b` and `/b/x` but not `/bx`. `/` matches every request that no longer path matches. Each destination must be a `Radius.Compute/containers` resource in the same application and environment, and `containerName` and `containerPort` must name its container and its one port.

Rejected with an error: other kinds, `hostnames`, header, method and query parameter matches, relative paths, the same path twice, and destinations without internal ingress in the configured environment, and a `recipe.parameters` override of the pack's `acaEnvironmentId` or `allowHttpRoutes`. The Recipe reads the destination's Radius resource to check these, so a route fails rather than send traffic to the wrong app.

Changing or deleting a route doesn't create new revisions of the destination apps. Deleting it stops traffic to them; the apps keep running.

Output: `listener.hostname` is the route's host on the environment's public endpoint, with `port` 443 and `protocol` `HTTPS`.
