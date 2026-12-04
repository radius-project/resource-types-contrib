"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");

const root = path.resolve(__dirname, "../../..");
const recipe = path.join(root, "Storage/objectStorage/recipes/kubernetes-rustfs");
const compiler = process.env.BICEP ?? path.join(os.homedir(), ".rad/bin", process.platform === "win32" ? "bicep.exe" : "bicep");
const compiled = spawnSync(compiler, ["build", path.join(recipe, "bicep/kubernetes-rustfs-objectstorage.bicep"), "--stdout"], { encoding: "utf8" });
assert.equal(compiled.status, 0, compiled.stderr);
const template = JSON.parse(compiled.stdout);

test("compiled recipe reads but does not own the source Secret", () => {
  const resources = template.resources;
  assert.equal(resources.credentialSource.existing, true);
  assert.deepEqual(Object.keys(resources.credentialSource.properties), ["metadata"]);
  const output = JSON.stringify(template.outputs.result);
  assert.doesNotMatch(output, /reference\('credentialSource'\).*metadata/);
  assert.doesNotMatch(JSON.stringify(template.outputs.result.value.resources), /credentialSource/);
  assert.match(JSON.stringify(resources.credentials), /base64ToString/);
  assert.equal(template.parameters.objectStorageS3CredentialsSecretName.type, "string");
  assert.doesNotMatch(JSON.stringify(template), /newGuid|generatedSecretKey/);
});

test("compiled output has only the S3 contract and four owned cleanup IDs", () => {
  const result = template.outputs.result.value;
  assert.deepEqual(Object.keys(result.values).sort(), ["accessKeyId", "endpoint", "forcePathStyle", "protocol", "region"]);
  assert.deepEqual(Object.keys(result.secrets), ["secretAccessKey"]);
  assert.equal(result.resources.length, 4);
  assert.equal(result.values.forcePathStyle, true);
  assert.equal(result.values.protocol, "s3");
  assert.doesNotMatch(result.values.endpoint, /@|BUCKET|containerName/);
  assert.match(template.variables.resourceName, /guid\(toLower\(parameters\('context'\).resource.id\)\)/);
});

test("compiled Pod keeps single-writer storage, rotation and authenticated probes", () => {
  const deployment = template.resources.store.properties.spec;
  assert.equal(deployment.replicas, 1);
  assert.equal(deployment.strategy.type, "Recreate");
  assert.deepEqual(template.resources.data.properties.spec.includes("ReadWriteOnce"), true);
  assert.match(deployment.template.metadata.annotations["radapp.io/credential-hash"], /guid.*credentialSource/);
  const container = deployment.template.spec.containers[0];
  assert.equal(container.startupProbe.failureThreshold, 60);
  assert.equal(container.readinessProbe.timeoutSeconds, 4);
  assert.equal(deployment.selector.matchLabels, template.resources.svc.properties.spec.selector);
  assert.match(container.image, /@sha256:[a-f0-9]{64}$/);
});

test("Bicep and Terraform preserve shell arguments through kubelet expansion", () => {
  for (const name of ["start", "probe"]) {
    const source = fs.readFileSync(path.join(recipe, `terraform/${name}-rustfs.sh`), "utf8");
    const podArgument = source.replaceAll("$", () => "$$");
    const expanded = podArgument.replaceAll("$$", () => "$");
    assert.ok(podArgument.includes("$$"));
    assert.equal(expanded, source);
    assert.match(template.variables[`${name}Script`], /replace.*'\$', '\$\$'/);
    assert.doesNotMatch(source, /\$\{/);
    assert.equal(template.variables[`$fxv#${name === "start" ? 0 : 1}`], source);
  }
});

test("the sole application keeps Blob defaults and selects S3 Secret keys only on request", () => {
  const app = fs.readFileSync(path.join(root, "Storage/objectStorage/test/app.bicep"), "utf8");
  assert.match(app, /param objectStorageProtocol string = 'azureBlob'/);
  assert.match(app, /name: 'store'/);
  assert.match(app, /containerName: 'data'/);
  const [, s3, blob] = app.split(/env: objectStorageProtocol == 's3' \? |} : \{/);
  assert.match(s3, /key: 'secretAccessKey'/);
  assert.doesNotMatch(s3, /key: '(accountKey|connectionString)'/);
  assert.match(blob, /key: 'accountKey'/);
  assert.match(blob, /key: 'connectionString'/);
  assert.equal(fs.readdirSync(path.join(root, "Storage/objectStorage/test")).filter(f => f.endsWith(".bicep")).length, 1);
});

test("live tests refuse cluster operations without the dedicated-environment guard", () => {
  const result = spawnSync("bash", [path.join(root, "Storage/objectStorage/test/kubernetes-rustfs/test.sh")], {
    encoding: "utf8", env: { ...process.env, OBJECT_STORAGE_RUSTFS_DEDICATED_TEST: "" },
  });
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /only for a dedicated RustFS test Environment/);
});
