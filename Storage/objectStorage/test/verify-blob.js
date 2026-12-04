// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License").
// You may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const http = require('node:http');

async function verify() {
  const settings = Object.fromEntries(process.env.STORAGE_CONNECTIONSTRING.split(';')
    .filter(Boolean).map(part => {
      const separator = part.indexOf('=');
      return [part.slice(0, separator), part.slice(separator + 1)];
    }));
  assert.equal(settings.AccountKey, process.env.STORAGE_ACCOUNTKEY);
  const endpoint = new URL(settings.BlobEndpoint);
  assert.equal(endpoint.protocol, 'http:');
  const object = '/data/rtc-' + crypto.randomBytes(8).toString('hex');
  const payload = 'Radius Blob consumer check';
  async function request(method, body = '') {
    const date = new Date().toUTCString();
    const headers = { 'x-ms-date': date, 'x-ms-version': '2021-12-02' };
    if (method === 'PUT') headers['x-ms-blob-type'] = 'BlockBlob';
    const canonical = Object.keys(headers).sort().map(name => name + ':' + headers[name] + '\n').join('');
    const pathname = endpoint.pathname.replace(/\/$/, '') + object;
    const message = [method, '', '', body ? Buffer.byteLength(body) : '', '', '',
      '', '', '', '', '', ''].join('\n') + '\n' + canonical + '/' + settings.AccountName + pathname;
    headers.Authorization = 'SharedKey ' + settings.AccountName + ':' +
      crypto.createHmac('sha256', Buffer.from(settings.AccountKey, 'base64')).update(message).digest('base64');
    headers['Content-Length'] = Buffer.byteLength(body);
    return new Promise((resolve, reject) => {
      const req = http.request({ hostname: endpoint.hostname, port: endpoint.port,
        path: pathname, method, headers }, response => {
        let data = '';
        response.on('data', chunk => { data += chunk; });
        response.on('end', () => resolve({ status: response.statusCode, data }));
      });
      req.setTimeout(5000, () => req.destroy(new Error('Blob consumer request timed out')));
      req.on('error', () => reject(new Error('Blob consumer request failed')));
      req.end(body);
    });
  }
  assert.equal((await request('PUT', payload)).status, 201);
  assert.deepEqual(await request('GET'), { status: 200, data: payload });
  assert.equal((await request('DELETE')).status, 202);
}

verify().then(() => console.log('Blob consumer check passed'), () => {
  // Never print assertion values: connection settings contain credentials.
  console.error('Blob consumer check failed');
  process.exitCode = 1;
});
