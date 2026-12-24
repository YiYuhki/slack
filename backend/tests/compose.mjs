// Smoke test of the running `docker compose --profile calls up`, through the web container.
// Usage: node backend/tests/compose.mjs [before|after]   ("after" a restart, data must be there)
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync } from 'node:fs';

const WEB = 'http://localhost:3000';
const STATE = '/tmp/maru-compose.json';
const call = async (token, method, path, body) => {
  const form = body instanceof FormData;
  const r = await fetch(`${WEB}/api${path}`, {
    method,
    headers: {
      ...(token && { authorization: `Bearer ${token}` }),
      ...(body && !form && { 'content-type': 'application/json' }),
    },
    body: form ? body : body && JSON.stringify(body),
  });
  const text = await r.text();
  assert.ok(r.ok, `${method} ${path}: ${r.status} ${text}`);
  return r.headers.get('content-type')?.includes('json') ? JSON.parse(text) : text;
};

if (process.argv[2] === 'after') {
  const { token, channel, file } = JSON.parse(readFileSync(STATE));
  const [m] = (await call(token, 'GET', `/channels/${channel}/messages`)).slice(-1);
  assert.equal(m.body, '안녕하세요');
  assert.equal(await call(token, 'GET', `/files/${file}`), 'content');
  console.log('data survived the restart');
  process.exit();
}

const page = await fetch(WEB);
assert.match(await page.text(), /flutter_bootstrap\.js/);
assert.match(page.headers.get('content-security-policy'), /default-src 'self'/);
const app = await fetch(`${WEB}/main.dart.js`, { headers: { 'accept-encoding': 'gzip' } });
assert.deepEqual([app.status, app.headers.get('content-encoding')], [200, 'gzip']);

const config = await call(null, 'GET', '/config');
assert.deepEqual([config.calls, config.email, config.ai], [true, false, false]);
const { token } = await call(null, 'POST', '/auth/register', {
  email: `compose${Date.now()}@example.com`, password: 'password123', display_name: '가람',
});
const ws = await call(token, 'POST', '/workspaces', { name: '컨테이너' });
const [channel] = await call(token, 'GET', `/workspaces/${ws.id}/channels`);

const form = new FormData();
form.append('file', new Blob(['content'], { type: 'text/plain' }), 'a.txt');
const file = await call(token, 'POST', '/files', form);
const send = () => call(token, 'POST', `/channels/${channel.id}/messages`, { body: '안녕하세요', file_ids: [file.id] });

const live = new WebSocket(`${WEB.replace('http', 'ws')}/ws`);
const heard = new Promise((resolve, reject) => {
  setTimeout(() => reject(new Error('no live event')), 10_000).unref();
  live.onopen = () => live.send(JSON.stringify({ type: 'auth', token }));
  live.onmessage = (e) => {
    const event = JSON.parse(e.data);
    if (event.type === 'ready') send();
    if (event.type === 'message_created') resolve(event.message);
  };
});
assert.equal((await heard).files[0].id, file.id);
live.close();

const joined = await call(token, 'POST', `/channels/${channel.id}/call`);
assert.ok(joined.token, JSON.stringify(joined));
const media = await fetch(`http://localhost:7880/rtc/validate?access_token=${joined.token}`);
assert.equal(media.status, 200, await media.text());
writeFileSync(STATE, JSON.stringify({ token, channel: channel.id, file: file.id }));
console.log('all containers work together');
