// End-to-end API test. Needs Node 22+ and a running server:
//   node --test tests/e2e.mjs        (BASE=http://localhost:8080 by default)
import assert from 'node:assert/strict';
import { test } from 'node:test';

const BASE = process.env.BASE ?? 'http://localhost:8080';
const run = Date.now().toString(36);

async function call(token, method, path, body, expected = 200) {
  const form = body instanceof FormData;
  const res = await fetch(`${BASE}/api${path}`, {
    method,
    headers: {
      ...(token && { authorization: `Bearer ${token}` }),
      ...(body && !form && { 'content-type': 'application/json' }),
    },
    body: form ? body : body && JSON.stringify(body),
  });
  const text = await res.text();
  assert.equal(res.status, expected, `${method} ${path}: ${text}`);
  try { return JSON.parse(text); } catch { return text; }
}

async function person(name) {
  const { token, user } = await call(null, 'POST', '/auth/register', {
    email: `${name}-${run}@example.com`, password: 'password123', display_name: name,
  });
  const api = (m, p, b, s) => call(token, m, p, b, s);
  return { token, id: user.id, email: user.email, api };
}

function connect(token) {
  const ws = new WebSocket(`${BASE.replace('http', 'ws')}/ws`);
  const events = [];
  const waiters = [];
  ws.onopen = () => ws.send(JSON.stringify({ type: 'auth', token }));
  ws.onmessage = (m) => {
    events.push(JSON.parse(m.data));
    waiters.splice(0).forEach((w) => w());
  };
  const next = async (match) => {
    const deadline = Date.now() + 3000;
    for (;;) {
      const i = events.findIndex(match);
      if (i >= 0) return events.splice(i, 1)[0];
      assert.ok(Date.now() < deadline, `event not received; got ${JSON.stringify(events)}`);
      await Promise.race([new Promise((r) => waiters.push(r)), new Promise((r) => setTimeout(r, 200))]);
    }
  };
  return { ws, events, next };
}

const ann = await person('Ann');
const bob = await person('Bob');
const eve = await person('Eve'); // never joins the workspace
const ws = await ann.api('POST', '/workspaces', { name: 'Acme' });
await bob.api('POST', '/workspaces/join', { invite_code: ws.invite_code });
const channels = await bob.api('GET', `/workspaces/${ws.id}/channels`);
const general = channels.find((c) => c.name === '전체');

test('auth', async () => {
  await call(null, 'GET', '/me', undefined, 401);
  await call('junk', 'GET', '/me', undefined, 401);
  await call(null, 'POST', '/auth/login', { email: ann.email, password: 'wrong-password' }, 401);
  const r = await call(null, 'POST', '/auth/login', { email: ann.email.toUpperCase(), password: 'password123' });
  assert.equal(r.user.id, ann.id);
  await call(null, 'POST', '/auth/register', { email: ann.email, password: 'password123', display_name: 'x' }, 409);
});

test('outsiders see nothing', async () => {
  await eve.api('GET', `/workspaces/${ws.id}/channels`, undefined, 403);
  await eve.api('GET', `/workspaces/${ws.id}/search?q=a`, undefined, 403);
  await eve.api('GET', `/channels/${general.id}/messages`, undefined, 404);
  await eve.api('POST', `/channels/${general.id}/join`, undefined, 404);
  await eve.api('POST', '/workspaces/join', { invite_code: 'nope' }, 400);
});

test('messages, threads, reactions and unread counts arrive live', async () => {
  const live = connect(bob.token);
  await live.next((e) => e.type === 'ready');
  const send = (body, extra) => ann.api('POST', `/channels/${general.id}/messages`, { body, ...extra });

  const root = await send(`안녕하세요 <@${bob.id}>`);
  const got = await live.next((e) => e.type === 'message_created');
  assert.equal(got.message.id, root.id);
  assert.deepEqual(got.mentioned, [bob.id]);

  const unread = async () =>
    (await bob.api('GET', `/workspaces/${ws.id}/channels`)).find((c) => c.id === general.id);
  assert.deepEqual([(await unread()).unread_count, (await unread()).mention_count], [1, 1]);
  await bob.api('POST', `/channels/${general.id}/read`, undefined, 204);
  assert.equal((await unread()).unread_count, 0);

  const reply = await send('첫 답글', { parent_id: root.id });
  const parent = await live.next((e) => e.type === 'message_updated');
  assert.equal(parent.message.reply_count, 1);
  await ann.api('POST', `/channels/${general.id}/messages`, { body: 'nested', parent_id: reply.id }, 400);
  await send('채널에도', { parent_id: root.id, broadcast: true });
  const visible = await bob.api('GET', `/channels/${general.id}/messages`);
  assert.deepEqual(visible.map((m) => m.body).slice(-1), ['채널에도']);
  assert.ok(!visible.some((m) => m.id === reply.id));
  assert.equal((await bob.api('GET', `/messages/${root.id}/thread`)).length, 3);
  assert.equal((await ann.api('GET', `/workspaces/${ws.id}/threads`)).length, 1);

  let m = await bob.api('POST', `/messages/${root.id}/reactions`, { emoji: '👍' });
  assert.deepEqual(m.reactions, [{ emoji: '👍', user_ids: [bob.id] }]);
  m = await bob.api('POST', `/messages/${root.id}/reactions`, { emoji: '👍' });
  assert.deepEqual(m.reactions, []);

  await bob.api('PATCH', `/messages/${root.id}`, { body: 'hacked' }, 403);
  await bob.api('DELETE', `/messages/${root.id}`, undefined, 403);
  m = await ann.api('PATCH', `/messages/${root.id}`, { body: '수정됨 50%' });
  assert.ok(m.edited_at);

  await bob.api('PUT', `/messages/${root.id}/save`, { value: true }, 204);
  await bob.api('PUT', `/messages/${root.id}/pin`, { value: true });
  assert.equal((await bob.api('GET', `/workspaces/${ws.id}/saved`)).length, 1);
  assert.equal((await ann.api('GET', `/workspaces/${ws.id}/saved`)).length, 0);
  assert.equal((await ann.api('GET', `/channels/${general.id}/pins`)).length, 1);
  const search = (q) => bob.api('GET', `/workspaces/${ws.id}/search?q=${encodeURIComponent(q)}`);
  assert.equal((await search('정됨')).length, 1);
  assert.equal((await search('50%')).length, 1);
  assert.equal((await search('5%m')).length, 0);

  await ann.api('DELETE', `/messages/${reply.id}`, undefined, 204);
  const [after] = await bob.api('GET', `/messages/${root.id}/thread`);
  assert.equal(after.reply_count, 1);
  live.ws.close();
});

test('typing and presence', async () => {
  const a = connect(ann.token);
  await a.next((e) => e.type === 'ready');
  const b = connect(bob.token);
  assert.equal((await a.next((e) => e.type === 'presence' && e.user_id === bob.id && e.online)).online, true);
  await b.next((e) => e.type === 'ready');
  b.ws.send(JSON.stringify({ type: 'typing', channel_id: general.id }));
  assert.equal((await a.next((e) => e.type === 'typing')).user_id, bob.id);
  b.ws.close();
  await a.next((e) => e.type === 'presence' && e.user_id === bob.id && !e.online);
  a.ws.close();
});

test('an unauthenticated socket is closed', async () => {
  const c = connect('junk');
  await new Promise((r) => { c.ws.onclose = r; });
  assert.deepEqual(c.events, []);
});

test('private channels and DMs stay private', async () => {
  const secret = await ann.api('POST', `/workspaces/${ws.id}/channels`, { name: 'Top Secret', private: true });
  assert.equal(secret.name, 'top-secret');
  await ann.api('POST', `/workspaces/${ws.id}/channels`, { name: 'top secret' }, 409);
  const msg = await ann.api('POST', `/channels/${secret.id}/messages`, { body: 'classified' });
  await bob.api('GET', `/channels/${secret.id}/messages`, undefined, 404);
  await bob.api('GET', `/messages/${msg.id}/thread`, undefined, 404);
  await bob.api('POST', `/messages/${msg.id}/reactions`, { emoji: '👍' }, 404);
  await bob.api('POST', `/channels/${secret.id}/join`, undefined, 404);
  assert.equal((await bob.api('GET', `/workspaces/${ws.id}/search?q=classified`)).length, 0);
  await ann.api('POST', `/channels/${secret.id}/members`, { user_ids: [eve.id] }, 400);
  await ann.api('POST', `/channels/${secret.id}/members`, { user_ids: [bob.id] }, 204);
  assert.equal((await bob.api('GET', `/channels/${secret.id}/messages`)).length, 1);
  await bob.api('POST', `/channels/${secret.id}/leave`, undefined, 204);
  await bob.api('GET', `/channels/${secret.id}/messages`, undefined, 404);

  const dm = await ann.api('POST', `/workspaces/${ws.id}/dms`, { user_ids: [bob.id] });
  const same = await bob.api('POST', `/workspaces/${ws.id}/dms`, { user_ids: [ann.id] });
  assert.equal(dm.id, same.id);
  assert.equal(dm.dm_user_ids.length, 2);
  await ann.api('POST', `/workspaces/${ws.id}/dms`, { user_ids: [eve.id] }, 400);
});

test('files are only served to people who can see the message', async () => {
  const form = new FormData();
  form.append('file', new Blob(['<script>'], { type: 'text/html' }), '보고서.html');
  const file = await ann.api('POST', '/files', form);
  assert.equal(file.filename, '보고서.html');
  await bob.api('GET', `/files/${file.id}`, undefined, 404);
  await bob.api('POST', `/channels/${general.id}/messages`, { body: '', file_ids: [file.id] }, 400);
  const msg = await ann.api('POST', `/channels/${general.id}/messages`, { body: '', file_ids: [file.id] });
  assert.equal(msg.files.length, 1);
  assert.equal(await bob.api('GET', `/files/${file.id}`), '<script>');
  await eve.api('GET', `/files/${file.id}`, undefined, 404);
  await ann.api('DELETE', `/messages/${msg.id}`, undefined, 204);
  await ann.api('GET', `/files/${file.id}`, undefined, 404);
});

test('history pages without gaps or repeats', async () => {
  const c = await ann.api('POST', `/workspaces/${ws.id}/channels`, { name: 'history' });
  for (let i = 0; i < 60; i++) await ann.api('POST', `/channels/${c.id}/messages`, { body: `${i}` });
  const last = await ann.api('GET', `/channels/${c.id}/messages`);
  const first = await ann.api('GET', `/channels/${c.id}/messages?before=${last[0].id}`);
  assert.deepEqual([...first, ...last].map((m) => m.body), [...Array(60).keys()].map(String));
});
