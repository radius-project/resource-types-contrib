// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

// Votes through the Docker Voting sample's public route and checks that the
// result page's Socket.IO feed reports each change: 0:0, then Cats 1:0, then
// the same voter switches to Dogs 0:1.
// Usage: node verify-aca-voting.js https://<route hostname>/
const { on } = require('node:events');

const request = async (origin, path, options) => {
  const response = await fetch(new URL(path, origin), { ...options, redirect: 'error', signal: AbortSignal.timeout(10000) });
  if (response.status !== 200) throw new Error(`${options?.method ?? 'GET'} ${path} returned HTTP ${response.status}`);
  return response;
};

// Retry <attempt> until it succeeds, five minutes pass, or canRetry() is false.
// A new route and the app's upstream containers can take a few minutes to serve.
async function retry(attempt, canRetry = () => true) {
  const deadline = Date.now() + 5 * 60 * 1000;
  for (;;) {
    try {
      return await attempt();
    } catch (error) {
      if (Date.now() > deadline || !canRetry()) throw error;
      console.log(`Waiting for the sample: ${error.message}`);
      await new Promise(resolve => setTimeout(resolve, 10000));
    }
  }
}

async function pages(origin) {
  const page = await request(origin, '/');
  const cookie = page.headers.getSetCookie().find(value => value.startsWith('voter_id='))?.split(';')[0];
  if (!cookie || cookie === 'voter_id=' || !(await page.text()).includes('name="vote"')) throw new Error('Vote form unavailable');
  if (!(await (await request(origin, '/results')).text()).includes('socket.io.js')) throw new Error('Result page unavailable');
  return cookie;
}

// Follow the result page's Socket.IO feed and post each vote after the previous
// score appears. state.step counts the votes posted so far.
async function watch(origin, cookie, state) {
  const socket = new WebSocket(`wss://${origin.host}/socket.io/?EIO=4&transport=websocket`);
  const controller = new AbortController();
  socket.addEventListener('error', () => controller.abort());
  const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(60000)]);
  const scores = ['0:0', '1:0', '0:1'];
  try {
    for await (const [message] of on(socket, 'message', { signal, close: ['close'] })) {
      const packet = message.data;
      // Engine.IO open packet: join the default namespace. Answer pings to keep the socket open.
      if (packet.startsWith('0')) socket.send('40');
      if (packet === '2') socket.send('3');
      if (!packet.startsWith('42')) continue;
      const [event, data] = JSON.parse(packet.slice(2));
      if (event !== 'scores') continue;
      const { a, b } = JSON.parse(data);
      const score = `${a}:${b}`;
      if (score === scores[state.step - 1]) continue;
      if (score !== scores[state.step]) throw new Error(`Unexpected score ${score}; expected ${scores[state.step]}`);
      console.log(`Result page shows Cats ${a}, Dogs ${b}`);
      if (state.step === 2) return;
      // Post each choice once, with the same voter cookie, so the second vote changes the first.
      const response = await request(origin, '/', {
        method: 'POST', headers: { Cookie: cookie }, body: new URLSearchParams({ vote: state.step === 0 ? 'a' : 'b' }),
      });
      await response.body.cancel();
      state.step++;
    }
    throw new Error('Socket closed before the final score');
  } finally {
    socket.close();
  }
}

async function vote(origin) {
  const cookie = await retry(() => pages(origin));
  const state = { step: 0 };
  // Reconnecting is safe until the first vote is posted; after that, a retry could repeat a vote.
  await retry(() => watch(origin, cookie, state), () => state.step === 0);
}

let url;
try {
  url = new URL(process.argv[2]);
} catch {
  url = null;
}
if (url?.protocol !== 'https:' || url.pathname !== '/') {
  console.error('Usage: node verify-aca-voting.js https://<route hostname>/');
  process.exit(2);
}
vote(url).then(() => console.log('Voting sample verified')).catch(err => {
  console.error(`Voting check failed: ${err.message}`);
  process.exitCode = 1;
});
