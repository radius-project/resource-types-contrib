"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const { randomBytes } = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");

const folder = path.resolve(__dirname, "../../../Storage/objectStorage/recipes/kubernetes-rustfs/terraform");
const script = fs.readFileSync(path.join(folder, "start-rustfs.sh"), "utf8");
const probe = fs.readFileSync(path.join(folder, "probe-rustfs.sh"), "utf8");
const image = "rustfs/rustfs:1.0.0@sha256:8cc9801755448b71a786705ce76692c77e14936cccd87cf2fc31842e58f4d1ff";
const credentials = { RUSTFS_ACCESS_KEY: randomBytes(12).toString("hex"), RUSTFS_SECRET_KEY: randomBytes(24).toString("hex") };
const env = { ...process.env, ...credentials, BUCKET_NAME: "data", RUSTFS_VOLUMES: "/data", RUSTFS_ADDRESS: ":9000", RUSTFS_CONSOLE_ENABLE: "false", RUSTFS_CHECK_UPDATE: "false", RUSTFS_OBS_LOG_DIRECTORY: "" };
const envArgs = Object.keys(env).filter(k => k.startsWith("RUSTFS_") || k === "BUCKET_NAME").flatMap(k => ["--env", k]);
function docker(args, options = {}) {
  const result = spawnSync("docker", args, { encoding: "utf8", timeout: 120000, env, ...options });
  assert.equal(result.error, undefined, result.error?.message);
  return result;
}
function ok(args) {
  const result = docker(args);
  assert.equal(result.status, 0, result.stderr);
  return result.stdout.trim();
}

test("invalid inputs and permanent initialization errors fail without leaking keys", { timeout: 120000 }, () => {
  const run = (source, overrides = {}) => docker(["run", "--rm", ...envArgs, "--entrypoint", "sh", image, "-c", source], { env: { ...env, ...overrides } });
  for (const bucket of ["a", "UPPER", "bad..name", "a.-b", "192.168.1.1", "xn--bucket", "bucket--x-s3", "rustfs", "valid\nbad", "valid\r"]) {
    const result = run(script, { BUCKET_NAME: bucket });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Invalid S3 bucket name/);
  }
  for (const secret of ["", "short", "has:colon".repeat(5), " ".repeat(48), `${"a".repeat(48)}\ninvalid`, `${"a".repeat(48)}\r`]) {
    const result = run(script, { RUSTFS_SECRET_KEY: secret });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Invalid S3 credentials/);
  }
  for (const accessKeyId of ["", "short", "rustfsadmin", "validid8\ninvalid"]) {
    const result = run(script, { RUSTFS_ACCESS_KEY: accessKeyId });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Invalid S3 credentials/);
  }
  // Keep the real loop/traps; replace only external server and HTTP boundaries.
  const fakeServer = script.replace("/entrypoint.sh rustfs &", "/bin/sleep 300 &");
  for (const [status, count, message] of [
    ["400", 1, /HTTP 400/], ["401", 1, /HTTP 401/], ["403", 1, /HTTP 403/],
    ["404", 2, /HTTP 404/], ["503", 30, /timed out/], ["409", 30, /timed out/], ["000", 30, /timed out/],
  ]) {
    const source = `curl() { echo request >&2; printf '${status}'; }\nsleep() { :; }\n${fakeServer}`;
    const result = run(source);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, message);
    assert.equal((result.stderr.match(/^request$/gm) ?? []).length, count);
    assert.ok(!result.stderr.includes(credentials.RUSTFS_SECRET_KEY));
  }
});

test("pinned RustFS authenticates CRUD and retains bucket/data across restarts and recreation", { timeout: 240000 }, async () => {
  const suffix = randomBytes(6).toString("hex");
  const name = `rtc-rustfs-${suffix}`;
  const volume = `${name}-data`;
  ok(["volume", "create", volume]);
  const start = () => ok(["run", "--detach", "--name", name, ...envArgs, "--mount", `type=volume,source=${volume},target=/data`, "--entrypoint", "sh", image, "-c", script]);
  const exec = source => ok(["exec", name, "sh", "-c", source]);
  const ready = async () => {
    for (let attempt = 0; attempt < 60; attempt++) {
      if (docker(["exec", name, "sh", "-c", probe]).status === 0) return;
      await new Promise(resolve => setTimeout(resolve, 1000));
    }
    assert.fail("RustFS readiness timed out");
  };
  const signed = `curl -fsS --max-time 5 --aws-sigv4 aws:amz:us-east-1:s3 --user "$RUSTFS_ACCESS_KEY:$RUSTFS_SECRET_KEY"`;
  try {
    start();
    await ready();
    exec(`${signed} -X PUT --data-binary 'radius-s3-roundtrip' http://127.0.0.1:9000/data/probe`);
    assert.equal(exec(`${signed} http://127.0.0.1:9000/data/probe`), "radius-s3-roundtrip");
    assert.match(exec(`${signed} 'http://127.0.0.1:9000/data?list-type=2'`), /<Key>probe<\/Key>/);
    for (const auth of ["", '--aws-sigv4 aws:amz:us-east-1:s3 --user wrongkey:wrongsecret']) {
      assert.equal(exec(`curl -s -o /dev/null -w '%{http_code}' --max-time 5 ${auth} http://127.0.0.1:9000/data/probe`), "403");
    }
    ok(["restart", name]);
    await ready();
    assert.equal(exec(`${signed} http://127.0.0.1:9000/data/probe`), "radius-s3-roundtrip");
    ok(["rm", "--force", name]);
    start();
    await ready();
    assert.equal(exec(`${signed} http://127.0.0.1:9000/data/probe`), "radius-s3-roundtrip");
    ok(["rm", "--force", name]);
    env.RUSTFS_SECRET_KEY = randomBytes(24).toString("hex");
    start();
    await ready();
    assert.equal(exec(`${signed} http://127.0.0.1:9000/data/probe`), "radius-s3-roundtrip");
    exec(`${signed} -X DELETE http://127.0.0.1:9000/data/probe`);
    assert.equal(exec(`${signed} -o /dev/null -w '%{http_code}' -X DELETE http://127.0.0.1:9000/data`), "204");
  } finally {
    ok(["rm", "--force", name]);
    ok(["volume", "rm", volume]);
  }
});
