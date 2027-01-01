#!/usr/bin/env node
/*
Copyright 2026 The Radius Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

"use strict";

const { spawn } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const { isIP } = require("node:net");

const LIMITS = { totalMs: 90000, requestMs: 10000, requests: 24, items: 20, bytes: 2 * 1024 * 1024 };
const ACTIVITY_PAGES = 4;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TOKEN = /^[a-z0-9_.:/-]{1,256}$/i;
const TIME = /^\d{4}-\d\d-\d\dT[\d:.]+Z$/;
const OPERATION_STATE = /^(Accepted|Running|InProgress|Enqueued|Dequeued|Succeeded|Failed|Canceled|Cancelled|Creating|Updating|Deleting)$/i;
const COSMOS_API_VERSION = "2025-04-15";
const COSMOS_OPERATIONS = 4;
const IMAGE = /^(?:[a-z0-9.-]+(?::[0-9]+)?\/)?[a-z0-9_./-]+(?::[a-zA-Z0-9_.-]+)?(?:@sha256:[a-f0-9]{64})?$/;
const LISTS = [
  ["Microsoft.ContainerInstance/ngroups", "2024-11-01-preview"],
  ["Microsoft.ContainerInstance/containerGroupProfiles", "2024-11-01-preview"],
  ["Microsoft.ContainerInstance/containerGroups", "2024-11-01-preview"],
  ["Microsoft.Network/virtualNetworks", "2024-05-01"],
  ["Microsoft.Network/natGateways", "2024-05-01"],
  ["Microsoft.Network/loadBalancers", "2024-05-01"],
  ["Microsoft.Network/publicIPAddresses", "2024-05-01"],
];
const SERVICE_LISTS = [
  ["Microsoft.CognitiveServices/accounts", "2025-06-01"],
  ["Microsoft.DocumentDB/databaseAccounts", "2024-11-15"],
  ["Microsoft.DBforPostgreSQL/flexibleServers", "2024-08-01"],
];

const text = (value, pattern = TOKEN) =>
  typeof value === "string" && value.length <= 2048 && pattern.test(value) ? value : null;
const integer = (value) => Number.isSafeInteger(value) ? value : null;
const object = (value) => value && typeof value === "object" && !Array.isArray(value) ? value : {};
const array = (value) => Array.isArray(value) ? value.slice(0, LIMITS.items) : [];

function state(value) {
  const v = object(value);
  return {
    state: text(v.state), exitCode: integer(v.exitCode),
    startTime: text(v.startTime, TIME), finishTime: text(v.finishTime, TIME),
  };
}

function instanceView(value) {
  const v = object(value);
  return {
    available: value !== null && typeof value === "object" && !Array.isArray(value),
    state: text(v.state), restartCount: integer(v.restartCount),
    currentState: state(v.currentState), previousState: state(v.previousState),
    events: array(v.events).map((event) => {
      const e = object(event);
      return {
        name: text(e.name), type: text(e.type), count: integer(e.count),
        firstTimestamp: text(e.firstTimestamp, TIME), lastTimestamp: text(e.lastTimestamp, TIME),
      };
    }),
    eventsTruncated: Array.isArray(v.events) && v.events.length > LIMITS.items,
  };
}

function scopedId(value, scope) {
  return typeof scope === "string" && typeof value === "string" &&
    value.toLowerCase().startsWith(`${scope.toLowerCase()}/providers/`) &&
    /^\/[a-z0-9_./()-]+$/i.test(value) && value.length <= 2048 &&
    !value.split("/").some((part) => part === "." || part === "..") ? value : null;
}

// Activity Log records can target the resource group itself, for example its delete.
function scopedActivityId(value, scope) {
  return typeof scope === "string" && typeof value === "string" &&
    value.toLowerCase() === scope.toLowerCase() ? value : scopedId(value, scope);
}

function radiusId(value) {
  const id = text(value,
    /^\/planes\/(?:radius|kubernetes)\/local\/(?:resourcegroups|namespaces)\/[a-z0-9_()-]+\/providers\/[a-z0-9_.-]+(?:\/[a-z0-9_().-]+){2,}$/i);
  return id && !id.split("/").some((part) => part === "." || part === "..") ? id : null;
}

function resource(value, scope) {
  const v = object(value);
  const p = object(v.properties);
  const containers = (items) => array(items).map((item) => {
    const c = object(item);
    const cp = object(c.properties);
    return { name: text(c.name), image: text(cp.image, IMAGE), instanceView: instanceView(cp.instanceView) };
  });
  return {
    id: scopedId(v.id, scope), type: text(v.type), name: text(v.name), location: text(v.location),
    ...(/\/providers\/Microsoft\.DBforPostgreSQL\/flexibleServers\/[^/]+$/i.test(scopedId(v.id, scope) ?? "") ? {
      sku: {
        name: text(object(v.sku).name, /^Standard_[a-z0-9_]{1,80}$/i),
        tier: text(object(v.sku).tier, /^(Burstable|GeneralPurpose|MemoryOptimized)$/),
      },
    } : {}),
    provisioningState: text(p.provisioningState) ?? text(v.provisioningState), state: text(p.state),
    instanceView: instanceView(p.instanceView),
    containers: containers(p.containers), initContainers: containers(p.initContainers),
    containersTruncated: [p.containers, p.initContainers].some((v) => Array.isArray(v) && v.length > LIMITS.items),
    containerGroupProfileId: scopedId(object(p.containerGroupProfile).id, scope),
    dnsServers: array(object(p.dhcpOptions).dnsServers)
      .filter((value) => typeof value === "string" && value.length <= 45 && /^[a-f0-9:.]+$/i.test(value) && isIP(value)),
    profiles: array(p.containerGroupProfiles).map((item) => {
      const profile = object(item);
      return {
        id: scopedId(object(profile.resource).id, scope), revision: integer(profile.revision),
        subnetIds: array(object(profile.containerGroupProperties).subnetIds)
          .map((subnet) => scopedId(object(subnet).id, scope)),
      };
    }),
    subnets: array(p.subnets).map((item) => {
      const subnet = object(item);
      const sp = object(subnet.properties);
      return {
        id: scopedId(subnet.id, scope), provisioningState: text(sp.provisioningState),
        natGatewayId: scopedId(object(sp.natGateway).id, scope),
        networkSecurityGroupId: scopedId(object(sp.networkSecurityGroup).id, scope),
        routeTableId: scopedId(object(sp.routeTable).id, scope),
      };
    }),
    subnetIds: array(p.subnetIds).map((subnet) => scopedId(object(subnet).id, scope)),
  };
}

function activity(value, scope) {
  const v = object(value);
  return {
    resourceId: scopedActivityId(v.resourceId, scope),
    eventTimestamp: text(v.eventTimestamp, TIME),
    correlationId: text(v.correlationId, UUID), operationId: text(v.operationId, UUID),
    eventDataId: text(v.eventDataId, UUID),
    serviceRequestId: text(object(v.properties).serviceRequestId, UUID),
    operation: text(object(v.operationName).value),
    status: text(object(v.status).value), subStatus: text(object(v.subStatus).value),
    errorCodes: errorCodes(object(v.properties).statusMessage),
  };
}

function selectActivity(values, scope) {
  const important = (event) => event.errorCodes.length > 0 || /^(failed|canceled|cancelled)$/i.test(event.status);
  const recentFirst = (a, b) => (Date.parse(b.eventTimestamp) || 0) - (Date.parse(a.eventTimestamp) || 0);
  const events = values.map((value) => activity(value, scope)).filter((event) => event.resourceId)
    .sort((a, b) => Number(important(b)) - Number(important(a)) || recentFirst(a, b));
  const seen = new Set();
  const distinct = [];
  const repeats = [];
  for (const event of events) {
    // Keep distinct failure/state evidence before repeated progress or retries.
    const key = JSON.stringify([
      event.resourceId.toLowerCase(), event.operation?.toLowerCase(), event.status?.toLowerCase(),
      event.subStatus?.toLowerCase(), [...event.errorCodes].sort(),
    ]);
    if (seen.has(key)) repeats.push(event);
    else { seen.add(key); distinct.push(event); }
  }
  return [...distinct, ...repeats].slice(0, LIMITS.items).sort(recentFirst);
}

function collectionOutcome(report, file) {
  if (report.errors.length) {
    return { exitCode: 1, message: `Failure diagnostics incomplete; see ${file} errors and truncations.` };
  }
  if (report.truncations.length || (report.resources ?? []).some((item) => nestedTruncations(item).length)) {
    return { exitCode: 1, message: `Failure diagnostics truncated; reads succeeded but evidence is incomplete. See ${file} truncations.` };
  }
  return { exitCode: 0, message: null };
}

function activityNextPage(value, initial) {
  if (typeof value !== "string" || value.length > 8192) return null;
  const expected = new URL(initial);
  let next;
  try { next = new URL(value); } catch { return null; }
  // ARM paths are case-insensitive; the origin must still match exactly.
  const prefix = `${expected.origin}${expected.pathname}?`;
  if (!value.toLowerCase().startsWith(prefix.toLowerCase()) ||
      next.origin !== expected.origin || next.pathname.toLowerCase() !== expected.pathname.toLowerCase() ||
      next.username || next.password || value.includes("#")) return null;
  // Azure returns `$skipToken`; accept any letter case of that one name.
  const isToken = (key) => key.toLowerCase() === "$skiptoken";
  const keys = [...next.searchParams.keys()];
  if (keys.filter(isToken).length !== 1) return null;
  for (const key of keys) {
    if (isToken(key)) continue;
    if (!expected.searchParams.has(key) || next.searchParams.getAll(key).length !== 1 ||
        next.searchParams.get(key) !== expected.searchParams.get(key)) return null;
  }
  // Send the token exactly as Azure encoded it, and keep the original query
  // encoding, scope and time filter even when Azure omits them.
  const part = value.slice(prefix.length).split("&").find((item) => isToken(item.split("=", 1)[0]));
  const separator = part?.indexOf("=") ?? -1;
  if (separator < 1) return null;
  const name = part.slice(0, separator);
  const raw = part.slice(separator + 1);
  if (!raw || raw.length > 4096 || !/^[A-Za-z0-9._~%+/=;:-]+$/.test(raw)) return null;
  let token;
  try { token = decodeURIComponent(raw); } catch { return null; }
  return { url: `${initial}&${name}=${raw}`, token };
}

function resourceStates(item) {
  const states = [`provisioning=${item.provisioningState ?? "not returned"}`];
  if (item.state) states.push(`state=${item.state}`);
  if (item.instanceView?.available) states.push(`instance=${item.instanceView.state ?? "not returned"}`);
  return states.join("; ");
}

function nestedTruncations(item) {
  const name = item.id ?? item.name ?? "unidentified resource";
  const found = [];
  if (item.containersTruncated) found.push(`${name}:containers`);
  if (item.instanceView?.eventsTruncated) found.push(`${name}:events`);
  for (const container of [...(item.containers ?? []), ...(item.initContainers ?? [])]) {
    if (container.instanceView?.eventsTruncated) found.push(`${name}/${container.name ?? "unnamed"}:events`);
  }
  return found;
}

function diagnosticSummary(report) {
  const lines = [
    "Failure diagnostic summary",
    `Application: ${report.app}`,
    `Window: ${report.deploymentStarted} to ${report.collectedAt}`,
    `Capture: ${report.captureMode}`,
    `Scope: ${report.scope ?? "Radius logs only"}`,
    "Resource-group membership does not prove application ownership.",
    "If collection was stopped, read errors and truncations can be incomplete. Check the collector exit status.",
    "",
  ];
  const codes = new Set([
    ...report.activity.flatMap((event) => event.errorCodes),
    ...report.radiusLogs.flatMap((log) => log.records.flatMap((record) => record.errorCodes)),
    ...report.cosmosOperations.flatMap((operation) => operation.errorCodes ?? []),
  ]);
  lines.push(`Observed error codes: ${[...codes].join(", ") || "none in this bounded snapshot"}`);
  if (report.platform === "azure") {
    lines.push(
      "ACI registry root cause: unknown; ARM and Radius HTTP statuses are not registry HTTP statuses.",
      "",
      "Resource states and network links:",
    );
    for (const item of report.resources) {
      lines.push(`${item.id}: ${resourceStates(item)}`);
      for (const [label, list] of [["Container", item.containers ?? []], ["Init container", item.initContainers ?? []]]) {
        for (const container of list) {
          const view = container.instanceView;
          if (!view?.available) continue;
          lines.push(`  ${label} ${container.name ?? "unnamed"}: current=${view.currentState.state ?? "not returned"}; previous=${view.previousState.state ?? "not returned"}; restarts=${view.restartCount ?? "not returned"}`);
        }
      }
      for (const subnet of item.subnets) {
        const link = (value) => value ?? "not returned or outside the resource group";
        lines.push(`  Subnet ${subnet.id}: NAT=${link(subnet.natGatewayId)}; NSG=${link(subnet.networkSecurityGroupId)}; routes=${link(subnet.routeTableId)}`);
      }
      if (item.dnsServers.length) lines.push(`  Custom DNS: ${item.dnsServers.join(", ")}`);
    }
    if (!report.resources.length) lines.push("No resource state available in this capture.");
    lines.push("", "Activity timeline (newest first):");
    for (const event of report.activity) {
      lines.push(`${event.eventTimestamp ?? "unknown time"} ${event.operation ?? "unknown operation"} ${event.status ?? "unknown status"} ${event.errorCodes.join(", ")} resource=${event.resourceId} correlation=${event.correlationId ?? "not returned"} request=${event.serviceRequestId ?? "not returned"}`);
    }
    if (!report.activity.length) lines.push("No events returned; delayed or missing events do not prove that no operation occurred.");
    lines.push(
      "",
      "Evidence limits:",
      "- Original Azure response headers and registry HTTP responses require engine/provider evidence.",
      "- NGroups-managed child events may not be exposed by the containerGroups API.",
      "- Provisioned network resources do not prove connectivity on the ACI image-pull path.",
      "- Radius logs are bounded tails, not a complete operation trace.",
    );
  }
  lines.push(
    `Failed reads: ${report.errors.map((error) => `${error.operation}:${error.reason}`).join(", ") || "none"}`,
    `Truncated collections: ${[...report.truncations, ...report.resources.flatMap(nestedTruncations)].join(", ") || "none reported"}`,
  );
  if (report.platform === "azure") {
    lines.push("When available, use deployment-error.json from the pre-cleanup artifact for CLI trace IDs and ACI error-target IDs.");
  }
  return `${lines.join("\n")}\n`;
}

function errorCodes(value) {
  if (typeof value === "string") {
    try { value = JSON.parse(value); } catch { return []; }
  }
  const codes = new Set();
  function visit(item, depth) {
    if (depth > 16 || codes.size >= LIMITS.items) return;
    if (Array.isArray(item)) {
      for (const child of item.slice(0, LIMITS.items)) visit(child, depth + 1);
    } else if (item && typeof item === "object") {
      const code = text(item.code, /^(?=.{1,128}$)[a-z][a-z0-9_.-]*(?:\/[a-z][a-z0-9_.-]*)*$/i);
      if (code) codes.add(code);
      visit(item.error, depth + 1);
      visit(item.details, depth + 1);
    }
  }
  visit(value, 0);
  return [...codes];
}

function deploymentErrors(transcript, scope) {
  const errors = new Map();
  let truncated = false;
  function objects(input) {
    const values = [];
    let start = -1;
    let depth = 0;
    let quoted = false;
    let escaped = false;
    for (let i = 0; i < input.length; i++) {
      const char = input[i];
      if (start < 0) {
        if (char === "{") { start = i; depth = 1; }
        continue;
      }
      if (quoted) {
        if (escaped) escaped = false;
        else if (char === "\\") escaped = true;
        else if (char === '"') quoted = false;
      } else if (char === '"') quoted = true;
      else if (char === "{") depth++;
      else if (char === "}" && --depth === 0) {
        try {
          const value = JSON.parse(input.slice(start, i + 1));
          if (values.length >= LIMITS.items) { truncated = true; break; }
          values.push(value);
        }
        catch { truncated = true; }
        start = -1;
      }
    }
    if (start >= 0) truncated = true;
    return values;
  }
  function visit(value, resourceId = null, depth = 0) {
    if (depth > 16) { truncated = true; return; }
    if (Array.isArray(value)) {
      if (value.length > LIMITS.items) truncated = true;
      for (const child of array(value)) visit(child, resourceId, depth + 1);
      return;
    }
    const v = object(value);
    if (typeof v.target === "string" && v.target.startsWith("/")) {
      const target = scopedId(v.target, scope);
      resourceId = target && /^\/providers\/Microsoft\.ContainerInstance\/ngroups\/[a-z0-9_-]+$/i.test(target.slice(scope.length))
        ? target : null;
    }
    const code = "AzureContainerInstance/RegistryErrorResponse";
    if (resourceId && v.code === code) {
      const key = resourceId.toLowerCase();
      if (!errors.has(key) && errors.size >= LIMITS.items) { truncated = true; return; }
      const record = errors.get(key) ?? { code, resourceId, errorTargets: [] };
      errors.set(key, record);
      if (typeof v.target === "string" && !v.target.startsWith("/")) {
        if (v.target.length > 2048) { truncated = true; return; }
        for (const target of v.target.split(",").map((id) => id.trim())) {
          if (!UUID.test(target) || record.errorTargets.includes(target.toLowerCase())) continue;
          if (record.errorTargets.length >= LIMITS.items) { truncated = true; break; }
          record.errorTargets.push(target.toLowerCase());
        }
      }
    }
    if (v.error !== undefined) visit(v.error, resourceId, depth + 1);
    if (v.details !== undefined) visit(v.details, resourceId, depth + 1);
  }
  for (const value of objects(transcript)) visit(value);
  const traceIds = [];
  for (const match of transcript.matchAll(/^TraceId:[ \t]*([a-f0-9]{32})[ \t]*\r?$/gmi)) {
    const id = match[1].toLowerCase();
    if (traceIds.includes(id)) continue;
    if (traceIds.length >= LIMITS.items) { truncated = true; break; }
    traceIds.push(id);
  }
  return { errors: [...errors.values()], traceIds, truncated };
}

function saveDeploymentErrors([transcriptFile, directory, subscription, group, app, started]) {
  if (!UUID.test(subscription) || !/^[a-z0-9_-]{1,90}$/i.test(group) ||
      !/^[a-z0-9_-]{1,128}$/i.test(app) || !TIME.test(started)) {
    throw new Error("invalid-diagnostic-context");
  }
  const scope = `/subscriptions/${subscription}/resourceGroups/${group}`;
  const fd = fs.openSync(transcriptFile, "r");
  const buffer = Buffer.alloc(LIMITS.bytes + 1);
  let bytes = 0;
  try {
    while (bytes < buffer.length) {
      const read = fs.readSync(fd, buffer, bytes, buffer.length - bytes, null);
      if (read === 0) break;
      bytes += read;
    }
  } finally { fs.closeSync(fd); }
  const report = {
    schemaVersion: 1, app, scope, deploymentStarted: started, collectedAt: new Date().toISOString(),
    ...deploymentErrors(buffer.subarray(0, Math.min(bytes, LIMITS.bytes)).toString("utf8"), scope),
    transcriptTruncated: bytes > LIMITS.bytes,
    limitation: "ACI error codes and target IDs only; no registry HTTP response or original Azure response headers.",
  };
  fs.writeFileSync(path.join(directory, "deployment-error.json"), `${JSON.stringify(report, null, 2)}\n`, { mode: 0o600 });
}

function requestTarget(value, scope) {
  if (typeof value !== "string") return null;
  let url;
  try { url = new URL(value); } catch { return null; }
  if (url.protocol !== "https:" && url.protocol !== "http:") return null;
  if (url.username || url.password) return null;
  const azure = url.hostname === "management.azure.com" && scopedId(url.pathname, scope);
  const cosmos = url.protocol === "https:" && url.port === "" && !url.hash &&
    (value === `https://management.azure.com${url.pathname}` ||
      value.startsWith(`https://management.azure.com${url.pathname}?`)) &&
    cosmosOperation(url.pathname, scope);
  const radius = /^(ucp|dynamic-rp|applications-rp)\.radius-system$/.test(url.hostname) &&
    /^\/(?:apis\/api\.ucp\.dev\/v1alpha3\/)?planes\/radius\/local\/[a-z0-9_./()-]+$/i.test(url.pathname);
  return azure || radius || cosmos ? { host: url.hostname, path: url.pathname } : null;
}

function cosmosOperation(value, scope) {
  const subscription = typeof scope === "string" &&
    /^\/subscriptions\/([a-f0-9-]+)\/resourceGroups\/[a-z0-9_-]+$/i.exec(scope)?.[1];
  if (!subscription || !UUID.test(subscription) || typeof value !== "string") return null;
  const match = /^\/subscriptions\/([a-f0-9-]+)\/providers\/Microsoft\.DocumentDB\/locations\/([a-z0-9-]{1,64})\/operationsStatus\/([a-f0-9-]+)$/i.exec(value);
  return match && match[1].toLowerCase() === subscription.toLowerCase() && UUID.test(match[3])
    ? { location: match[2].toLowerCase(), operationId: match[3] } : null;
}

function operationState(value) {
  const v = object(value);
  return {
    status: text(v.status, OPERATION_STATE),
    provisioningState: text(object(v.properties).provisioningState, OPERATION_STATE),
    errorCodes: errorCodes(v.error),
  };
}

function recipeSource(value) {
  const image = text(value, IMAGE);
  if (image) return image;
  if (typeof value !== "string" || value.length > 2048 || /[?#]/.test(value)) return null;
  let url;
  try { url = new URL(value); } catch { return null; }
  return (url.protocol === "https:" || url.protocol === "http:") &&
    !url.username && !url.password &&
    text(url.hostname, /^[a-z0-9.-]+$/i) &&
    text(url.pathname, /^\/[a-z0-9_./()-]+$/i) ? value : null;
}

function logRecords(output, scope) {
  const records = [];
  let omitted = 0;
  for (const line of output.split("\n")) {
    if (!line.trim()) continue;
    let v;
    try { v = object(JSON.parse(line)); } catch { omitted++; continue; }
    if (records.length >= LIMITS.items * 100) { omitted++; continue; }
    const message = typeof v.message === "string" ? v.message : "";
    const recipe = /^Deploying recipe: "[a-z0-9._-]+", template: "([^"]+)"$/i.exec(message);
    const httpEvent = [
      ["Start processing HTTP request ", "logical-start"],
      ["Sending HTTP request ", "request-send"],
      ["Received HTTP response headers ", "response-headers"],
      ["End processing HTTP request ", "logical-end"],
    ].find(([prefix]) => message.startsWith(prefix))?.[1] ?? null;
    const resourceId = v.resourceId ?? v.ResourceId ?? v.resourceID;
    records.push({
      timestamp: text(v.timestamp, TIME), severity: text(v.severity),
      traceId: text(v.traceId, /^[a-f0-9]{32}$/i), spanId: text(v.spanId, /^[a-f0-9]{16}$/i),
      resourceId: scopedId(resourceId, scope) ?? radiusId(resourceId),
      operationId: text(v.operationId, UUID),
      operationType: text(v.operationType, /^[a-z0-9_./|()-]{1,256}$/i),
      operationName: text(v.OperationName),
      state: text(v.message, /^(Accepted|Running|Succeeded|Failed|Canceled|Creating|Updating|Deleting)$/),
      version: text(v.version),
      recipeSource: recipeSource(recipe?.[1]),
      httpEvent,
      logger: text(v.scope ?? v.name, /^[a-z0-9_.:/ -]{1,256}$/i),
      request: requestTarget(v.Uri, scope),
      method: text(v.HttpMethod), statusCode: integer(v.StatusCode),
      elapsedMilliseconds: integer(v.ElapsedMilliseconds),
      errorCodes: errorCodes(v.error),
    });
  }
  return { records, omitted };
}

// Never save CLI stderr: preview API errors can echo a resource body or credentials.
function runAz(args, timeoutMs, command = "az", prefix = [], parse = JSON.parse) {
  return new Promise((resolve) => {
    let child;
    let output = [];
    let bytes = 0;
    let finished = false;
    let timer;
    const finish = (result) => {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      resolve(result);
    };
    const stop = (reason) => {
      if (finished) return;
      // Azure CLI runs in its own process group on the Linux CI runners.
      if (process.platform !== "win32" && child.pid) {
        try { process.kill(-child.pid, "SIGKILL"); }
        catch (error) { if (error.code !== "ESRCH") child.kill("SIGKILL"); }
      } else {
        child.kill("SIGKILL");
      }
      finish({ error: reason });
    };
    child = spawn(command, [...prefix, ...args], {
      stdio: ["ignore", "pipe", "ignore"], detached: process.platform !== "win32",
      env: { ...process.env, AZURE_CORE_COLLECT_TELEMETRY: "0" },
    });
    timer = setTimeout(() => stop("request-timeout"), timeoutMs);
    child.on("error", () => finish({ error: "cli-unavailable" }));
    child.stdout.on("data", (chunk) => {
      if (finished) return;
      bytes += chunk.length;
      if (bytes > LIMITS.bytes) stop("response-size-limit");
      else output.push(chunk);
    });
    child.on("close", (code) => {
      if (finished) return;
      if (code !== 0) return finish({ error: "azure-cli-failed", exitCode: integer(code) });
      try { finish({ value: parse(Buffer.concat(output).toString("utf8")) }); }
      catch { finish({ error: "invalid-json" }); }
      output = [];
    });
  });
}

async function collect({ subscription, group, app, started, resourceType = "", platform = "azure",
  activityOnly = false,
  save, run = runAz, runKubernetes = (args, timeout, parse) => runAz(args, timeout, "kubectl", [], parse),
  now = Date.now }) {
  const deadline = now() + LIMITS.totalMs;
  let requests = 0;
  if (!/^[a-z0-9_-]{1,128}$/i.test(app) || !TIME.test(started) || (activityOnly && platform !== "azure")) {
    throw new Error("invalid-diagnostic-context");
  }
  const report = {
    schemaVersion: 1, app, resourceType, platform, scope: null, deploymentStarted: started,
    captureMode: activityOnly ? "activity-log-only" : "failure-snapshot",
    collectedAt: new Date(now()).toISOString(), limits: LIMITS,
    scopeNote: "Cluster log snapshot and optional Azure test resource group snapshot; records are not attributed to an app.",
    omitted: "Free-text messages, detailStatus, raw errors, headers, URL queries, tags, env, commands, credentials, deployment parameters and outputs.",
    providerLimitations: "The 2024-11-01-preview API has no NGroups child-list or NGroup instanceView. Resource-group containerGroups may not expose managed children. Activity Log records can be delayed; original PUT/poll headers and registry responses are not available through these reads. Cosmos operation reads are later snapshots, not the engine's response. Subscription-scoped operation paths and matching account regions do not prove account or app ownership.",
    resources: [], activity: [], radiusLogs: [], cosmosOperations: [], collections: [], errors: [], truncations: [],
  };
  save(report);
  // Older base workflows log in to Azure but do not export the subscription
  // to the test step. Read only the selected account ID, never credentials.
  if (platform === "azure" && subscription === "" && /^[a-z0-9_-]{1,90}$/i.test(group)) {
    requests++;
    const result = await run(["account", "show", "--query", "id", "--only-show-errors", "--output", "json"],
      LIMITS.requestMs);
    if (result.error || typeof result.value !== "string" || !UUID.test(result.value)) {
      report.errors.push({ operation: "azure-context", reason: "azure-subscription-context-unavailable" });
    } else {
      subscription = result.value;
    }
  }
  const scope = platform === "azure" && UUID.test(subscription) && /^[a-z0-9_-]{1,90}$/i.test(group)
    ? `/subscriptions/${subscription}/resourceGroups/${group}` : null;
  report.scope = scope;
  if (platform === "azure" && !scope && report.errors.length === 0) {
    report.errors.push({ operation: "azure-context", reason: "invalid-or-missing-azure-context" });
  }
  save(report);
  // Lower-priority reads keep two requests, and one request timeout each, for
  // one container-group instance view and the first Activity Log page. Reads
  // before the container-group list also keep one request for that list.
  const PRIORITY_RESERVE = scope ? 2 : 0;
  const GROUP_LIST = "Microsoft.ContainerInstance/containerGroups";
  const BEFORE_GROUP_LIST_RESERVE = scope ? PRIORITY_RESERVE + 1 : 0;
  async function kubernetes(label, args, parse = JSON.parse) {
    const limit = deadline - BEFORE_GROUP_LIST_RESERVE * LIMITS.requestMs;
    if (requests >= LIMITS.requests - BEFORE_GROUP_LIST_RESERVE || now() >= limit) {
      report.errors.push({ operation: label, reason: "collection-budget-exhausted" });
      save(report);
      return null;
    }
    requests++;
    const result = await runKubernetes(args, Math.min(LIMITS.requestMs, limit - now()), parse);
    if (result.error) {
      report.errors.push({ operation: label, reason: result.error, exitCode: result.exitCode ?? null });
      save(report);
      return null;
    }
    return result.value;
  }
  const pods = activityOnly ? null : await kubernetes("radius-pods", ["get", "pods", "-n", "radius-system", "-o", "json"]);
  if (pods !== null && !Array.isArray(object(pods).items)) {
    report.errors.push({ operation: "radius-pods", reason: "invalid-list-shape" });
    save(report);
  }
  const seen = new Set();
  if (Array.isArray(object(pods).items) && pods.items.length > LIMITS.items) {
    report.truncations.push("radius-pods");
  }
  for (const pod of array(object(pods).items)) {
    const name = object(object(pod).metadata).name;
    const component = typeof name === "string" &&
      /^(deployment-engine|bicep-de|dynamic-rp|applications-rp|ucp)-[a-z0-9-]+$/.exec(name)?.[1];
    if (!component) continue;
    seen.add(component);
    const logs = await kubernetes(`radius-logs:${component}`, [
      "logs", name, "-n", "radius-system", "--all-containers=true",
      `--since-time=${started}`, "--tail=2000", "--limit-bytes=524288",
    ], (output) => logRecords(output, scope));
    const images = array(object(pod.spec).containers).map((container) => text(object(container).image, IMAGE));
    const imageIds = array(object(pod.status).containerStatuses).map((container) => {
      const id = object(container).imageID;
      return typeof id === "string" ? text(id.replace(/^(docker-pullable|containerd|docker):\/\//, ""), IMAGE) : null;
    });
    report.radiusLogs.push({ component, pod: name, images, imageIds, tailOnly: true, ...(logs ?? { records: [], omitted: 0 }) });
    save(report);
  }
  if (pods !== null && seen.size === 0) {
    report.errors.push({ operation: "radius-pods", reason: "no-radius-pods" });
    save(report);
  }
  if (!scope) return report;
  // `reserve` keeps that many requests, and one request timeout each, for later reads.
  async function get(label, url, reserve = 0) {
    const limit = deadline - reserve * LIMITS.requestMs;
    if (requests >= LIMITS.requests - reserve || now() >= limit) {
      report.errors.push({ operation: label, reason: "collection-budget-exhausted" });
      save(report);
      return null;
    }
    requests++;
    const result = await run(["rest", "--method", "get", "--url", url, "--only-show-errors", "--output", "json"],
      Math.min(LIMITS.requestMs, limit - now()));
    if (result.error) {
      report.errors.push({ operation: label, reason: result.error, exitCode: result.exitCode ?? null });
      save(report);
      return null;
    }
    if (!result.value || typeof result.value !== "object" || Array.isArray(result.value)) {
      report.errors.push({ operation: label, reason: "invalid-response-shape" });
      save(report);
      return null;
    }
    return result.value;
  }
  async function collectActivityLog() {
    const filter = `eventTimestamp ge '${started}' and eventTimestamp le '${report.collectedAt}' and resourceGroupName eq '${group}'`;
    const select = "resourceId,eventTimestamp,correlationId,operationId,eventDataId,operationName,status,subStatus,properties";
    const initial = `https://management.azure.com/subscriptions/${subscription}/providers/microsoft.insights/eventtypes/management/values?api-version=2015-04-01&$filter=${encodeURIComponent(filter)}&$select=${select}`;
    const events = [];
    const seen = new Set();
    let url = initial;
    let pages = 0;
    let complete = false;
    while (pages < ACTIVITY_PAGES) {
      const log = await get("activity-log", url);
      if (log === null) break;
      if (!Array.isArray(log.value)) {
        report.errors.push({ operation: "activity-log", reason: "invalid-list-shape" });
        break;
      }
      pages++;
      for (const event of log.value) events.push(event);
      report.activity = selectActivity(events, scope);
      const entry = { operation: "activity-log", returned: events.length, kept: report.activity.length, pages };
      const index = report.collections.findIndex((item) => item.operation === "activity-log");
      if (index < 0) report.collections.push(entry);
      else report.collections[index] = entry;
      save(report);
      if (log.nextLink === undefined || log.nextLink === null || log.nextLink === "") { complete = true; break; }
      // Compare decoded tokens, so a re-encoded repeat cannot spend the page budget.
      const nextPage = activityNextPage(log.nextLink, initial);
      if (!nextPage || seen.has(nextPage.token)) {
        report.errors.push({ operation: "activity-log", reason: "invalid-or-repeated-continuation" });
        break;
      }
      seen.add(nextPage.token);
      url = nextPage.url;
    }
    if ((pages > 0 && !complete) || events.length > LIMITS.items) report.truncations.push("activity-log");
    save(report);
  }
  if (activityOnly) {
    await collectActivityLog();
    return report;
  }
  function page(label, response) {
    if (response === null) return [];
    if (!Array.isArray(response.value)) {
      report.errors.push({ operation: label, reason: "invalid-list-shape" });
      return [];
    }
    if (response.nextLink || response.value.length > LIMITS.items) report.truncations.push(label);
    report.collections.push({ operation: label, returned: response.value.length, kept: Math.min(response.value.length, LIMITS.items) });
    return array(response.value);
  }
  function recordResource(value) {
    const next = resource(value, scope);
    const previous = report.resources.find((item) => item.id.toLowerCase() === next.id.toLowerCase());
    if (previous) {
      Object.assign(previous, Object.fromEntries(Object.entries(next).filter(([, value]) => value !== null)));
    } else {
      report.resources.push(next);
    }
  }
  const groups = [];
  const inventory = await get("resource-inventory",
    `https://management.azure.com${scope}/resources?api-version=2021-04-01&$expand=provisioningState`,
    BEFORE_GROUP_LIST_RESERVE);
  for (const item of page("resource-inventory", inventory)) {
    if (scopedId(object(item).id, scope)) recordResource(item);
  }
  save(report);
  const children = [];
  let groupListRead = false;
  // These API-specific reads enrich the general inventory; they do not select
  // which applications or failures get logs.
  for (const [type, version] of [...LISTS, ...SERVICE_LISTS]) {
    const label = `list:${type}`;
    groupListRead ||= type === GROUP_LIST;
    const response = await get(label, `https://management.azure.com${scope}/providers/${type}?api-version=${version}`,
      groupListRead ? PRIORITY_RESERVE : BEFORE_GROUP_LIST_RESERVE);
    for (const item of page(label, response)) {
      const id = scopedId(object(item).id, scope);
      // Do not follow provider-supplied URLs or IDs outside this exact collection.
      const prefix = `${scope}/providers/${type}/`;
      if (!id || !id.toLowerCase().startsWith(prefix.toLowerCase()) ||
          id.slice(prefix.length).includes("/")) {
        report.errors.push({ operation: label, reason: "invalid-resource-id" });
        continue;
      }
      recordResource(item);
      if (type === GROUP_LIST) groups.push(id);
      if (type === "Microsoft.CognitiveServices/accounts") {
        children.push([`${id}/deployments`, version]);
      }
      if (type === "Microsoft.DocumentDB/databaseAccounts") {
        children.push([`${id}/mongodbDatabases`, version]);
      }
    }
    save(report);
  }
  for (const [collection, version] of children) {
    const label = `children:${collection}`;
    const response = await get(label, `https://management.azure.com${collection}?api-version=${version}`,
      PRIORITY_RESERVE);
    for (const item of page(label, response)) {
      const id = scopedId(object(item).id, scope);
      if (!id || !id.toLowerCase().startsWith(`${collection.toLowerCase()}/`) ||
          id.slice(collection.length + 1).includes("/")) {
        report.errors.push({ operation: label, reason: "invalid-resource-id" });
        continue;
      }
      recordResource(item);
    }
    save(report);
  }
  // The list API omits some instance-view data; GET each discovered child group.
  // Container events come first, with one request kept for the Activity Log.
  for (const id of groups) {
    const detail = await get("container-group-instance-view", `https://management.azure.com${id}?api-version=2024-11-01-preview`, 1);
    if (detail) {
      if (scopedId(detail.id, scope)?.toLowerCase() === id.toLowerCase()) {
        recordResource(detail);
      } else {
        report.errors.push({ operation: "container-group-instance-view", reason: "invalid-resource-id" });
      }
    }
    save(report);
  }
  await collectActivityLog();
  // Only read observed Cosmos status paths in this subscription and an
  // inventoried account region. Never follow a logged query or response URL.
  const candidates = new Map();
  for (const logs of report.radiusLogs) {
    if (!["deployment-engine", "bicep-de"].includes(logs.component)) continue;
    for (const record of logs.records) {
      if (record.method !== "GET" || record.request?.host !== "management.azure.com") continue;
      const target = cosmosOperation(record.request.path, scope);
      if (!target || !record.traceId || !record.timestamp ||
          !Number.isFinite(Date.parse(record.timestamp)) ||
          Date.parse(record.timestamp) < Date.parse(started)) continue;
      const accounts = report.resources.filter((item) =>
        item.type?.toLowerCase() === "microsoft.documentdb/databaseaccounts" &&
        item.location?.toLowerCase().replaceAll(" ", "") === target.location);
      if (!accounts.length) continue;
      const key = record.request.path.toLowerCase();
      const previous = candidates.get(key);
      if (!previous || Date.parse(previous.record.timestamp) <= Date.parse(record.timestamp)) {
        candidates.set(key, { record, target, accounts });
      }
    }
  }
  if (candidates.size > COSMOS_OPERATIONS) report.truncations.push("cosmos-operation-status");
  const latest = [...candidates.values()].sort((a, b) =>
    Date.parse(b.record.timestamp) - Date.parse(a.record.timestamp));
  for (const { record, target, accounts } of latest.slice(0, COSMOS_OPERATIONS)) {
    const response = await get("cosmos-operation-status",
      `https://management.azure.com${record.request.path}?api-version=${COSMOS_API_VERSION}`);
    const snapshot = {
      path: record.request.path, operationId: target.operationId,
      traceId: record.traceId, spanId: record.spanId, observedAt: record.timestamp,
      collectedAt: new Date(now()).toISOString(), apiVersion: COSMOS_API_VERSION,
      candidateAccountIds: accounts.map((item) => item.id),
      attribution: "Subscription and account region only; account/app ownership is not proved.",
      responseAvailable: response !== null,
      ...operationState(response),
    };
    report.cosmosOperations.push(snapshot);
    if (response && ((!snapshot.status && !snapshot.provisioningState) ||
        (response.status !== undefined && !snapshot.status) ||
        (object(response.properties).provisioningState !== undefined && !snapshot.provisioningState))) {
      report.errors.push({ operation: "cosmos-operation-status", reason: "missing-or-unrecognized-operation-state" });
    }
    save(report);
  }
  return report;
}

if (require.main === module) {
  if (process.argv[2] === "--deployment-error") {
    try { saveDeploymentErrors(process.argv.slice(3)); }
    catch {
      console.error("Deployment error capture failed: invalid context or input/output error. Raw error withheld.");
      process.exitCode = 1;
    }
  } else {
    const activityOnly = process.argv[2] === "--activity-log";
    const [directory, subscription, group, app, started, resourceType, platform = "azure"] = process.argv.slice(activityOnly ? 3 : 2);
    const file = activityOnly ? "activity.json" : platform === "azure" ? "azure.json" : "radius.json";
    collect({
      subscription, group, app, started, resourceType, platform, activityOnly,
      save: (report) => {
        fs.writeFileSync(path.join(directory, file), `${JSON.stringify(report, null, 2)}\n`, { mode: 0o600 });
        fs.writeFileSync(path.join(directory, "summary.txt"), diagnosticSummary(report), { mode: 0o600 });
      },
    }).then((report) => {
      const outcome = collectionOutcome(report, file);
      if (outcome.message) console.error(outcome.message);
      process.exitCode = outcome.exitCode;
    }).catch(() => {
      console.error("Failure diagnostics failed: invalid context or collector/output error. Raw error withheld.");
      process.exitCode = 1;
    });
  }
}

module.exports = { collect, runAz, resource, activity, logRecords, operationState, deploymentErrors, collectionOutcome,
  diagnosticSummary, LIMITS };
