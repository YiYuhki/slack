// End-to-end API test. Run it with tests/e2e.sh, which starts two backend instances wired to
// the fake mail, Google, Firebase and web servers below.
import { createHmac } from 'node:crypto';
import { createServer } from 'node:http';
import { createServer as createTcp } from 'node:net';
import assert from 'node:assert/strict';
import { after, test } from 'node:test';

const BASE = process.env.BASE ?? 'http://localhost:18080';
const OTHER = process.env.OTHER ?? 'http://localhost:18081';
const FAKE = 'http://127.0.0.1:19099';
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

const until = async (find, what) => {
  for (let i = 0; i < 100; i++) {
    const found = await find();
    if (found) return found;
    await new Promise((r) => setTimeout(r, 100));
  }
  assert.fail(`timed out waiting for ${what}`);
};

// ---- fakes ----
const mails = []; // { to, code }
const smtp = createTcp((c) => {
  let data = null;
  let to = '';
  c.write('220 fake\r\n');
  c.on('error', () => {});
  let buffer = '';
  c.on('data', (d) => {
    buffer += d;
    for (let i; (i = buffer.indexOf('\r\n')) >= 0; ) {
      const line = buffer.slice(0, i);
      buffer = buffer.slice(i + 2);
      if (data !== null) {
        if (line !== '.') { data += line + '\n'; continue; }
        const body = data.slice(data.indexOf('\n\n'));
        const text = /base64/i.test(data) ? Buffer.from(body, 'base64').toString()
          : body.replace(/=\n/g, '').replace(/=([0-9A-F]{2})/g, '');
        mails.push({ to, code: text.match(/\d{8}/)?.[0] });
        data = null;
        c.write('250 ok\r\n');
      } else if (/^DATA/i.test(line)) { data = ''; c.write('354 go\r\n');
      } else if (/^QUIT/i.test(line)) { c.end('221 bye\r\n');
      } else {
        if (/^RCPT/i.test(line)) to = line.match(/<(.+)>/)[1];
        c.write('250 ok\r\n');
      }
    }
  });
}).listen(19025);
const mailTo = (email) => until(() => {
  const i = mails.findIndex((m) => m.to === email);
  return i >= 0 && mails.splice(i, 1)[0].code;
}, `mail to ${email}`);

const requests = []; // { path, headers, body }
let googleIdentity;
let hookReply = {};
const web = createServer((req, res) => {
  let body = '';
  req.on('data', (d) => (body += d));
  req.on('end', () => {
    const path = req.url;
    requests.push({ path, headers: req.headers, body });
    const json = (v, status = 200) => {
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(JSON.stringify(v));
    };
    if (path === '/page') {
      res.writeHead(200, { 'content-type': 'text/html' });
      res.end('<title>x</title><meta property="og:title" content="미리보기 제목">');
    } else if (path === '/google') {
      const part = Buffer.from(JSON.stringify(googleIdentity)).toString('base64url');
      json({ id_token: `h.${part}.s` });
    } else if (path === '/fcm-token') json({ access_token: 'fcm' });
    else if (path.startsWith('/v1/projects/')) json({}, body.includes('dead-device') ? 404 : 200);
    else if (path === '/bot') json(hookReply);
    else json({}, 404);
  });
}).listen(19099);
after(() => { smtp.close(); web.close(); web.closeAllConnections(); });
const requested = (path, match = () => true) =>
  until(() => requests.find((r) => r.path === path && match(r)), path);

async function person(name) {
  const email = `${name}-${run}@example.com`.toLowerCase();
  const first = await call(null, 'POST', '/auth/register', {
    email, password: 'password123', display_name: name,
  });
  assert.deepEqual(first, { needs_verification: true });
  const { token, user } = await call(null, 'POST', '/auth/verify', { email, code: await mailTo(email) });
  const api = (m, p, b, s) => call(token, m, p, b, s);
  return { token, id: user.id, email: user.email, api };
}

function connect(token, base = BASE) {
  const ws = new WebSocket(`${base.replace('http', 'ws')}/ws`);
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

test('pages around and after a message', async () => {
  const c = await ann.api('POST', `/workspaces/${ws.id}/channels`, { name: 'jump' });
  const ids = [];
  for (let i = 0; i < 70; i++) {
    ids.push((await ann.api('POST', `/channels/${c.id}/messages`, { body: `${i}` })).id);
  }
  const page = async (q) => (await ann.api('GET', `/channels/${c.id}/messages?${q}`)).map((m) => +m.body);
  const around = await page(`around=${ids[35]}`);
  assert.deepEqual([around[0], around.at(-1), around.length], [10, 60, 51]);
  const next = await page(`after=${ids[60]}`);
  assert.deepEqual(next, [61, 62, 63, 64, 65, 66, 67, 68, 69]);
});

test('password reset signs out every device', async () => {
  const p = await person('Reset');
  const live = connect(p.token);
  await live.next((e) => e.type === 'ready');
  const closed = new Promise((r) => { live.ws.onclose = r; });
  await call(null, 'POST', '/auth/forgot', { email: 'nobody@example.com' }, 204);
  await call(null, 'POST', '/auth/forgot', { email: p.email }, 204);
  const code = await mailTo(p.email);
  const wrong = String((+code + 1) % 1e8).padStart(8, '0');
  await call(null, 'POST', '/auth/reset', { email: p.email, code: wrong, password: 'newpassword' }, 400);
  const r = await call(null, 'POST', '/auth/reset', { email: p.email, code, password: 'newpassword' });
  await call(null, 'POST', '/auth/reset', { email: p.email, code, password: 'again-again' }, 400);
  await closed;
  await p.api('GET', '/me', undefined, 401);
  await call(r.token, 'GET', '/me');
  await call(null, 'POST', '/auth/login', { email: p.email, password: 'password123' }, 401);
  const changed = await call(r.token, 'PUT', '/me/password', { current: 'newpassword', new: 'thirdpassword' });
  await call(r.token, 'GET', '/me', undefined, 401);
  await call(changed.token, 'GET', '/me');
  // Guessing a code is limited to five tries, even if the last is right.
  await call(null, 'POST', '/auth/forgot', { email: p.email }, 204);
  const next = await mailTo(p.email);
  const bad = String((+next + 1) % 1e8).padStart(8, '0');
  for (let i = 0; i < 5; i++) {
    await call(null, 'POST', '/auth/reset', { email: p.email, code: bad, password: 'newpassword' }, 400);
  }
  await call(null, 'POST', '/auth/reset', { email: p.email, code: next, password: 'newpassword' }, 400);
});

test('repeated sign-in attempts are blocked', async () => {
  const email = `brute-${run}@example.com`;
  for (let i = 0; i < 10; i++) await call(null, 'POST', '/auth/login', { email, password: 'x' }, 401);
  await call(null, 'POST', '/auth/login', { email, password: 'x' }, 429);
});

test('google sign-in', async () => {
  const signIn = async (identity) => {
    googleIdentity = { aud: 'google-client', email_verified: true, ...identity };
    const { flow_id, url } = await call(null, 'POST', '/auth/google');
    const state = new URL(url).searchParams.get('state');
    const page = await (await fetch(`${BASE}/api/auth/google/callback?state=${state}&code=x`)).text();
    return { flow_id, code: page.match(/<h1>(\d{8})</)?.[1] };
  };
  const flow = await signIn({ email: `goog-${run}@example.com`, name: '구글' });
  await call(null, 'POST', '/auth/google/finish', { flow_id: flow.flow_id, code: '00000000' }, 400);
  const r = await call(null, 'POST', '/auth/google/finish', flow);
  assert.equal(r.user.display_name, '구글');
  await call(null, 'POST', '/auth/google/finish', flow, 400);
  await call(null, 'POST', '/auth/login', { email: r.user.email, password: '' }, 401);
  assert.equal((await signIn({ email: 'x@y.z', email_verified: false })).code, undefined);
  assert.equal((await signIn({ email: 'x@y.z', aud: 'someone-else' })).code, undefined);
  // An unverified squatter loses the account to the address's real owner.
  const email = `squat-${run}@example.com`;
  await call(null, 'POST', '/auth/register', { email, password: 'password123', display_name: 'S' });
  await call(null, 'POST', '/auth/google/finish', await signIn({ email }));
  await call(null, 'POST', '/auth/login', { email, password: 'password123' }, 401);
});

test('roles, removal and invite rotation', async () => {
  const [own, adm, mem] = [await person('Own'), await person('Adm'), await person('Mem')];
  const w = await own.api('POST', '/workspaces', { name: 'Roles' });
  for (const p of [adm, mem]) await p.api('POST', '/workspaces/join', { invite_code: w.invite_code });
  const at = (p) => `/workspaces/${w.id}/members/${p.id}`;
  await adm.api('PATCH', at(adm), { role: 'admin' }, 403);
  await own.api('PATCH', at(adm), { role: 'admin' }, 204);
  await adm.api('PATCH', at(mem), { role: 'admin' }, 403);
  await mem.api('POST', `/workspaces/${w.id}/invite`, undefined, 403);
  await mem.api('DELETE', at(adm), undefined, 403);
  await adm.api('DELETE', at(own), undefined, 400);
  const dm = await own.api('POST', `/workspaces/${w.id}/dms`, { user_ids: [mem.id] });
  const live = connect(mem.token);
  await live.next((e) => e.type === 'ready');
  await adm.api('DELETE', at(mem), undefined, 204);
  await live.next((e) => e.type === 'workspaces_changed');
  await mem.api('GET', `/channels/${dm.id}/messages`, undefined, 404);
  await own.api('POST', `/channels/${dm.id}/messages`, { body: 'private' });
  await new Promise((r) => setTimeout(r, 300));
  assert.ok(!live.events.some((e) => e.type === 'message_created'));
  live.ws.close();
  await mem.api('POST', '/workspaces/join', { invite_code: w.invite_code }, 400);
  await own.api('PATCH', at(adm), { role: 'owner' }, 204);
  await own.api('PATCH', at(adm), { role: 'member' }, 403);
  await own.api('DELETE', at(own), undefined, 204);
});

test('events and presence reach other instances', async () => {
  const a = connect(ann.token);
  await a.next((e) => e.type === 'ready');
  const b = connect(bob.token, OTHER);
  await b.next((e) => e.type === 'ready');
  await a.next((e) => e.type === 'presence' && e.user_id === bob.id && e.online);
  await ann.api('POST', `/channels/${general.id}/messages`, { body: 'across' });
  await b.next((e) => e.type === 'message_created' && e.message.body === 'across');
  const members = await ann.api('GET', `/workspaces/${ws.id}/members`);
  assert.equal(members.find((m) => m.id === bob.id).online, true);
  b.ws.close();
  await a.next((e) => e.type === 'presence' && e.user_id === bob.id && !e.online);
  a.ws.close();
});

test('notification levels, quiet hours and push', async () => {
  const live = connect(bob.token);
  await live.next((e) => e.type === 'ready');
  const notified = async (body, extra) => {
    const m = await ann.api('POST', `/channels/${general.id}/messages`, { body, ...extra });
    return (await live.next((e) => e.message?.id === m.id && e.type === 'message_created')).notify.includes(bob.id);
  };
  const level = (l) => bob.api('PUT', `/channels/${general.id}/notify`, { level: l }, 204);
  const quiet = (q) => bob.api('PUT', '/me/quiet', { start: null, end: null, utc_offset: 0, snooze_until: null, ...q });
  const mention = `<@${bob.id}> hi`;
  assert.deepEqual([await notified('plain'), await notified(mention)], [false, true]);
  await level('all');
  assert.equal(await notified('plain'), true);
  await level('none');
  assert.equal(await notified(mention), false);
  await level('mentions');
  const now = new Date();
  const minute = now.getUTCHours() * 60 + now.getUTCMinutes();
  // 9 hours ahead of UTC, in a window that may wrap around midnight.
  const local = (d) => (minute + 540 + d + 1440) % 1440;
  await quiet({ start: local(-5), end: local(5), utc_offset: 540 });
  assert.equal(await notified(mention), false);
  await quiet({ start: local(5), end: local(10), utc_offset: 540 });
  assert.equal(await notified(mention), true);
  await quiet({ snooze_until: new Date(Date.now() + 60_000).toISOString() });
  assert.equal(await notified(mention), false);
  await quiet({});
  const root = await bob.api('POST', `/channels/${general.id}/messages`, { body: 'thread root' });
  assert.equal(await notified('reply', { parent_id: root.id }), true);

  await bob.api('POST', '/me/devices', { token: 'dead-device' }, 204);
  await bob.api('POST', '/me/devices', { token: 'phone' }, 204);
  assert.equal(await notified(`<@${bob.id}> 푸시`), true);
  const sent = await requested('/v1/projects/fake/messages:send', (r) => r.body.includes('푸시') && r.body.includes('"phone"'));
  assert.equal(sent.headers.authorization, 'Bearer fcm');
  assert.equal(JSON.parse(sent.body).message.notification.body, '@Bob 푸시');
  live.ws.close();
});

test('scheduled messages and reminders', async () => {
  const live = connect(bob.token);
  await live.next((e) => e.type === 'ready');
  const soon = () => new Date(Date.now() + 1000).toISOString();
  const later = new Date(Date.now() + 3600_000).toISOString();
  const path = `/channels/${general.id}/scheduled`;
  await bob.api('POST', path, { body: 'x', send_at: '2020-01-01T00:00:00Z' }, 400);
  await bob.api('POST', path, { body: '예약됨', send_at: soon() });
  const far = await bob.api('POST', path, { body: 'far', send_at: later });
  await ann.api('DELETE', `/scheduled/${far.id}`, undefined, 404);
  await bob.api('DELETE', `/scheduled/${far.id}`, undefined, 204);
  await bob.api('POST', `/workspaces/${ws.id}/reminders`, { body: '회의', remind_at: soon() });
  // Two instances run the jobs; each item must still be delivered once.
  await new Promise((r) => setTimeout(r, 4500));
  const count = (f) => live.events.filter(f).length;
  assert.equal(count((e) => e.type === 'message_created' && e.message.body === '예약됨'), 1);
  assert.equal(count((e) => e.type === 'reminder' && e.reminder.body === '회의'), 1);
  assert.deepEqual(await bob.api('GET', `/workspaces/${ws.id}/scheduled`), []);
  const [r] = await bob.api('GET', `/workspaces/${ws.id}/reminders`);
  assert.equal(r.delivered, true);
  await bob.api('DELETE', `/reminders/${r.id}`, undefined, 204);
  live.ws.close();
});

test('webhooks, bots and link previews', async () => {
  const c = await ann.api('POST', `/workspaces/${ws.id}/channels`, { name: 'hooks' });
  await bob.api('POST', `/channels/${c.id}/join`);
  const hook = await bob.api('POST', `/channels/${c.id}/webhooks`, { name: 'CI' });
  await call(null, 'POST', `/hooks/${hook.secret}`, { text: `빌드 완료 ${FAKE}/page`, username: 'Builder' }, 204);
  const last = async () => (await ann.api('GET', `/channels/${c.id}/messages`)).at(-1);
  const m = await until(async () => { const x = await last(); return x.previews.length && x; }, 'preview');
  assert.deepEqual([m.bot_name, m.previews[0].title], ['Builder', '미리보기 제목']);
  await bob.api('PATCH', `/messages/${m.id}`, { body: 'x' }, 403);
  const res = await fetch(`${BASE}/api/hooks/${hook.secret}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-github-event': 'ping' },
    body: JSON.stringify({ repository: { full_name: 'a/b' } }),
  });
  assert.equal(res.status, 204);
  assert.match((await last()).body, /a\/b/);
  await call(null, 'POST', '/hooks/nope', { text: 'x' }, 404);

  await bob.api('POST', `/channels/${c.id}/webhooks`, { name: 'Bot', url: `${FAKE}/bot` }, 403);
  const out = await ann.api('POST', `/channels/${c.id}/webhooks`, { name: 'Bot', url: `${FAKE}/bot` });
  hookReply = { text: 'pong' };
  await bob.api('POST', `/channels/${c.id}/messages`, { body: 'ping' });
  const got = await requested('/bot');
  const mac = createHmac('sha256', out.secret).update(got.body).digest('hex');
  assert.equal(got.headers['x-maru-signature'], `sha256=${mac}`);
  assert.deepEqual([JSON.parse(got.body).text, JSON.parse(got.body).user_name], ['ping', 'Bob']);
  await until(async () => (await last()).body === 'pong', 'bot reply');
  await new Promise((r) => setTimeout(r, 300));
  assert.equal(requests.filter((r) => r.path === '/bot').length, 1);
  assert.equal((await bob.api('GET', `/channels/${c.id}/webhooks`)).length, 1);
  await bob.api('DELETE', `/webhooks/${out.id}`, undefined, 404);
  await ann.api('DELETE', `/webhooks/${hook.id}`, undefined, 204);
});

test('avatars, custom emoji and search filters', async () => {
  const image = async (type = 'image/png') => {
    const form = new FormData();
    form.append('file', new Blob(['png'], { type }), 'a.png');
    return (await ann.api('POST', '/files', form)).id;
  };
  const file = await image();
  await bob.api('PUT', '/me/avatar', { file_id: file }, 400);
  await ann.api('PUT', '/me/avatar', { file_id: await image('image/svg+xml') }, 400);
  await ann.api('PUT', '/me/avatar', { file_id: file });
  assert.equal(await bob.api('GET', `/files/${file}`), 'png');
  await eve.api('GET', `/files/${file}`, undefined, 404);

  await ann.api('POST', `/workspaces/${ws.id}/emoji`, { name: ':maru_곰:', file_id: await image() }, 204);
  const m = await ann.api('POST', `/channels/${general.id}/messages`, { body: 'needle here' });
  const r = await bob.api('POST', `/messages/${m.id}/reactions`, { emoji: ':maru_곰:' });
  assert.equal(r.reactions[0].emoji, ':maru_곰:');
  await bob.api('POST', `/messages/${m.id}/reactions`, { emoji: ':nope:' }, 400);
  await bob.api('DELETE', `/workspaces/${ws.id}/emoji/${encodeURIComponent('maru_곰')}`, undefined, 403);

  const search = async (q) => (await bob.api('GET', `/workspaces/${ws.id}/search?${q}`)).length;
  assert.equal(await search('q=needle'), 1);
  assert.equal(await search(`q=needle&from=${ann.id}&channel=${general.id}`), 1);
  assert.equal(await search(`q=needle&from=${bob.id}`), 0);
  assert.equal(await search('q=needle&before=2020-01-01T00:00:00Z'), 0);
  assert.equal(await search('q=needle&has_file=true'), 0);
});

test('calls', async () => {
  const live = connect(bob.token);
  await live.next((e) => e.type === 'ready');
  await eve.api('POST', `/channels/${general.id}/call`, undefined, 404);
  const { token } = await ann.api('POST', `/channels/${general.id}/call`);
  const claims = JSON.parse(Buffer.from(token.split('.')[1], 'base64url'));
  assert.deepEqual([claims.sub, claims.video.room], [ann.id, general.id]);
  const e = await live.next((x) => x.type === 'call_changed');
  assert.deepEqual([e.user_ids, e.started_by], [[ann.id], ann.id]);
  await ann.api('DELETE', `/channels/${general.id}/call`, undefined, 204);
  assert.deepEqual((await live.next((x) => x.type === 'call_changed')).user_ids, []);
  live.ws.close();
});
