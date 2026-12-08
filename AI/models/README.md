# Radius.AI/models

## Overview

The **Radius.AI/models** resource type represents an LLM inference model endpoint. It allows developers to provision and connect to a managed model service as part of their Radius applications. The resource has no developer-authored credentials; the platform Recipe provisions the concrete model service and maps its endpoint and API key back onto read-only resource properties for connections.

Developer documentation is embedded in the resource type definition YAML file and is accessible via the `rad resource-type show Radius.AI/models` command.

## Properties

| Property | Type | Access | Description |
| --- | --- | --- | --- |
| `environment` | string | Required | The Radius Environment ID. Typically set by the `rad` CLI. |
| `application` | string | Optional | The Radius Application ID. |
| `model` | string | Optional | The model deployment to provision. Defaults to `gpt-5-mini`. |
| `modelVersion` | string | Optional | The model version to provision. Defaults to `2025-08-07` for `gpt-5-mini`. Choose a version supported by the selected model and Azure region. |
| `endpoint` | string | Read only | The base URL used to call the model inference endpoint. Set from the Recipe module's output. |
| `region` | string | Read only | The AWS Region to call Amazon Bedrock in. Set by the Amazon Bedrock recipe. |
| `awsIamPolicy` | string | Read only | The JSON IAM policy that lets a connected container call the Bedrock model. Set by the Amazon Bedrock recipe. |
| `secrets` | object | Read only | Recipe secrets. `secrets.name` references the managed `Radius.Security/secrets` resource; `secrets.apiKey` is the secret key (delivered via that managed secret, never stored on the resource). |

## Recipe Packs

Recipes for this resource type are provided through the platform Recipe Packs at the repository root under [`recipe-packs/`](../../recipe-packs). A platform engineer configures an Environment by deploying the Recipe Pack for their target platform, which registers the Recipe for `Radius.AI/models` along with the Recipes for every other Resource Type on that platform.

| Platform | Recipe Pack | Recipe source |
| --- | --- | --- |
| Azure | [`recipe-packs/azure-aks/azure-aks.bicep`](../../recipe-packs/azure-aks/azure-aks.bicep) | Direct module — Azure Verified Module `mcr.microsoft.com/bicep/avm/res/cognitive-services/account:0.19.3` |
| AWS | [`recipe-packs/aws-eks/aws-eks.bicep`](../../recipe-packs/aws-eks/aws-eks.bicep) | [`recipes/aws/bicep/aws-bedrock-models.bicep`](recipes/aws/bicep/aws-bedrock-models.bicep), an Amazon Bedrock model. See [Models on Amazon Bedrock](../../recipe-packs/aws-eks/README.md#models-on-amazon-bedrock). |

Use account module `0.19.3` or later. Earlier versions read the account keys while the model deployment is still provisioning, which can fail with `RequestConflict` ([Azure/bicep-registry-modules#7612](https://github.com/Azure/bicep-registry-modules/issues/7612)).

The Azure Recipe maps `model` and `modelVersion` to the deployment's model name
and version. The version is not inferred from the model name. If you change
`model`, also set a supported `modelVersion`.

The AWS Recipe creates no AWS resource and returns no API key. It replaces
`model` with the Bedrock model ID that the pack's `modelsBedrockModelId` sets,
and ignores `modelVersion`. Apps call the model through their own IAM role with a
Bedrock Runtime client.

This mapping requires Radius v0.60.0 or later to apply schema defaults and a
registered `Radius.AI` namespace that includes `modelVersion`. Register the
updated namespace before deploying the updated pack, then redeploy existing
applications to apply the default. The pack does not register Resource Types.

## Using the resource type

To pass a version at deployment time, declare an application parameter and use
it in the model resource:

```bicep
@description('Version of the selected model to provision.')
param modelVersion string = '2025-08-07'

resource model 'Radius.AI/models@2025-08-01-preview' = {
  name: 'model'
  properties: {
    environment: environment
    application: app.id
    model: 'gpt-5-mini'
    modelVersion: modelVersion
  }
}
```

For example, `rad deploy app.bicep --parameters modelVersion=2025-08-07`
passes that value to the Recipe. If `modelVersion` is omitted from the resource,
the schema default keeps the existing `gpt-5-mini` version, `2025-08-07`.

Add a `models` resource to your application and connect a container to it. With Radius control-plane support from `radius-project/radius#12709` and Kubernetes Container Recipe support from `resource-types-contrib#300` or later, one connection named `llm` injects ordinary `CONNECTION_LLM_MODEL` and `CONNECTION_LLM_ENDPOINT` values plus the secret-backed `CONNECTION_LLM_APIKEY`. No second managed-Secret connection is needed on compatible Kubernetes versions. For custom or backward-compatible Kubernetes configuration, `model.properties.secrets.name` remains available as the `secretName` for an explicitly authored `secretKeyRef`. See [`test/app.bicep`](test/app.bicep) for the gradual-adoption example.
