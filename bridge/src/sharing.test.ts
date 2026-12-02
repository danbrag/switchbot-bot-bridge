import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { FetchLike, SharingClient, SharingError, decodeEnrollment } from './sharing';

const ID = '6f1d6b0e-3a58-4c0a-9a55-1b2f3c4d5e6f';
const TOKEN = 'ab'.repeat(32);
const code = (o: unknown, prefix = 'bot-controller-v1:') => prefix + Buffer.from(JSON.stringify(o)).toString('base64url');
const enroll = { server: 'https://timing.example.com', id: ID, token: TOKEN };

describe('decodeEnrollment', () => {
  it('decodes a valid code', () => {
    assert.deepEqual(decodeEnrollment(code(enroll)), enroll);
    assert.deepEqual(decodeEnrollment('  ' + code({ ...enroll, server: 'https://Timing.Example.com:443/' }) + '\n'), enroll);
    assert.equal(decodeEnrollment(code({ ...enroll, server: 'timing.example.com' })).server, 'https://timing.example.com');
  });
  it('rejects http and other bad servers', () => {
    assert.throws(() => decodeEnrollment(code({ ...enroll, server: 'http://timing.example.com' })), SharingError);
    assert.throws(() => decodeEnrollment(code({ ...enroll, server: 'https://u:p@timing.example.com' })), SharingError);
    assert.throws(() => decodeEnrollment(code({ ...enroll, server: 'https://x.example.com/?q=1' })), SharingError);
  });
  it('rejects malformed codes', () => {
    assert.throws(() => decodeEnrollment(''), SharingError);
    assert.throws(() => decodeEnrollment(code(enroll, 'other:')), SharingError);
    assert.throws(() => decodeEnrollment('bot-controller-v1:!!!'), SharingError);
    assert.throws(() => decodeEnrollment('bot-controller-v1:' + Buffer.from('nope').toString('base64url')), SharingError);
    assert.throws(() => decodeEnrollment(code({ ...enroll, id: 'not-a-uuid' })), SharingError);
    assert.throws(() => decodeEnrollment(code({ ...enroll, token: 'abc' })), SharingError);
    assert.throws(() => decodeEnrollment(code({ server: enroll.server })), SharingError);
    assert.throws(() => decodeEnrollment('bot-controller-v1:' + 'A'.repeat(5000)), SharingError);
  });
  it('does not accept padded base64', () => {
    assert.throws(() => decodeEnrollment(code(enroll) + '='), SharingError);
  });
});

interface Seen { url: string; method: string; auth: string; body: any; redirect: string; hasSignal: boolean }

function harness(reply: (op: string) => { status: number; body?: string }) {
  const seen: Seen[] = [];
  let now = 1000;
  const fetch: FetchLike = async (url, init) => {
    seen.push({ url, method: init.method, auth: init.headers.Authorization, body: JSON.parse(init.body), redirect: init.redirect, hasSignal: !!init.signal });
    const r = reply(url.split('/').pop()!);
    return { status: r.status, text: async () => r.body ?? '' };
  };
  const client = new SharingClient(decodeEnrollment(code(enroll)), { fetch, clock: () => now });
  return { client, seen, advance: (ms: number) => { now += ms; } };
}

describe('SharingClient requests', () => {
  it('verify posts {} with a bearer token, refusing redirects', async () => {
    const h = harness(() => ({ status: 204 }));
    await h.client.verify();
    assert.equal(h.seen[0].url, `https://timing.example.com/v1/bots/${ID}/verify`);
    assert.equal(h.seen[0].method, 'POST');
    assert.equal(h.seen[0].auth, `Bearer ${TOKEN}`);
    assert.deepEqual(h.seen[0].body, {});
    assert.equal(h.seen[0].redirect, 'error');
    assert.equal(h.seen[0].hasSignal, true);
  });

  it('claim sends a lowercase uuid request_id and builds a monotonic lease', async () => {
    const h = harness(() => ({ status: 200, body: JSON.stringify({ lease_ms: 30000, recent_activity: true }) }));
    const lease = await h.client.claim();
    assert.match(h.seen[0].body.request_id, /^[0-9a-f-]{36}$/);
    assert.equal(lease.requestId, h.seen[0].body.request_id);
    assert.equal(lease.recentActivity, true);
    assert.equal(lease.deadline, 1000 + 30000);
    lease.requireCurrent();
    h.advance(28_999);
    lease.requireCurrent();
    h.advance(2); // 1 s margin reached
    assert.throws(() => lease.requireCurrent(), (e: SharingError) => e.kind === 'expired');
  });

  it('claim rejects out-of-range leases', async () => {
    for (const lease_ms of [0, 90001, 'x']) {
      const h = harness(() => ({ status: 200, body: JSON.stringify({ lease_ms, recent_activity: false }) }));
      await assert.rejects(h.client.claim(), (e: SharingError) => e.kind === 'unavailable');
    }
  });

  it('finish body: possible_write, direction only when possible_write', async () => {
    const h = harness((op) => op === 'claim' ? { status: 200, body: '{"lease_ms":5000,"recent_activity":false}' } : { status: 204 });
    const lease = await h.client.claim();
    await h.client.finish(lease, true, 'on');
    await h.client.finish(lease, false, 'on');
    await h.client.finish(lease, true);
    assert.deepEqual(h.seen[1].body, { request_id: lease.requestId, possible_write: true, direction: 'on' });
    assert.deepEqual(h.seen[2].body, { request_id: lease.requestId, possible_write: false });
    assert.deepEqual(h.seen[3].body, { request_id: lease.requestId, possible_write: true });
  });

  it('status parses fields and tolerates old servers', async () => {
    const full = { manual_state: { id: 'm1', direction: 'off', recorded_ms: 5 }, last_confirmed: { direction: 'on', recorded_ms: 9, request_id: 'r1' }, bridge_seen_ms: 77 };
    let body: unknown = full;
    const h = harness(() => ({ status: 200, body: JSON.stringify(body) }));
    assert.deepEqual(await h.client.status(), {
      manual: { id: 'm1', direction: 'off', recordedMs: 5 },
      lastConfirmed: { direction: 'on', recordedMs: 9, requestId: 'r1' },
      bridgeSeenMs: 77,
    });
    assert.deepEqual(h.seen[0].body, {});
    body = { manual_state: null };
    assert.deepEqual(await h.client.status(), { manual: null, lastConfirmed: null, bridgeSeenMs: null });
  });

  it('presence posts {} and expects 204', async () => {
    const h = harness(() => ({ status: 204 }));
    await h.client.presence();
    assert.ok(h.seen[0].url.endsWith(`/${ID}/presence`));
  });
});

describe('SharingClient status mapping', () => {
  const kind = (op: () => Promise<unknown>) => op().then(() => 'ok', (e: SharingError) => e.kind);
  it('401/403 -> rejected', async () => {
    for (const status of [401, 403]) {
      const h = harness(() => ({ status }));
      assert.equal(await kind(() => h.client.claim()), 'rejected');
      assert.equal(await kind(() => h.client.verify()), 'rejected');
    }
  });
  it('409 on claim -> busy, other 409 -> expired', async () => {
    const h = harness(() => ({ status: 409 }));
    assert.equal(await kind(() => h.client.claim()), 'busy');
    const lease = { requestId: 'x', recentActivity: false, deadline: 0, requireCurrent() {} };
    assert.equal(await kind(() => h.client.finish(lease, true, 'on')), 'expired');
    assert.equal(await kind(() => h.client.status()), 'expired');
  });
  it('other statuses and network errors -> unavailable', async () => {
    const h = harness(() => ({ status: 500 }));
    assert.equal(await kind(() => h.client.verify()), 'unavailable');
    const c = new SharingClient(decodeEnrollment(code(enroll)), { fetch: async () => { throw new Error('redirect'); } });
    assert.equal(await kind(() => c.presence()), 'unavailable');
  });
  it('an unexpected success status is unavailable', async () => {
    const h = harness(() => ({ status: 200 }));
    assert.equal(await kind(() => h.client.verify()), 'unavailable');
  });
});

describe('SharingClient watch', () => {
  const CURSOR = 'ab'.repeat(32);
  const statusBody = { manual_state: { id: 'm1', direction: 'on', recorded_ms: 5 },
    last_confirmed: { direction: 'off', recorded_ms: 9, request_id: 'r1' }, bridge_seen_ms: 7 };

  it('posts the cursor to /watch and parses status plus cursor', async () => {
    const h = harness(() => ({ status: 200, body: JSON.stringify({ ...statusBody, cursor: CURSOR }) }));
    const reply = await h.client.watch(null, new AbortController().signal);
    assert.equal(h.seen[0].url, `https://timing.example.com/v1/bots/${ID}/watch`);
    assert.deepEqual(h.seen[0].body, { cursor: null });
    assert.equal(h.seen[0].auth, `Bearer ${TOKEN}`);
    assert.equal(h.seen[0].redirect, 'error');
    assert.equal(reply?.cursor, CURSOR);
    assert.deepEqual(reply?.status, {
      manual: { id: 'm1', direction: 'on', recordedMs: 5 },
      lastConfirmed: { direction: 'off', recordedMs: 9, requestId: 'r1' },
      bridgeSeenMs: 7,
    });
    await h.client.watch(CURSOR, new AbortController().signal);
    assert.deepEqual(h.seen[1].body, { cursor: CURSOR });
  });

  it('rejects a missing or malformed cursor', async () => {
    for (const cursor of [undefined, 'xyz', 'AB'.repeat(32), 5, null]) {
      const h = harness(() => ({ status: 200, body: JSON.stringify({ ...statusBody, cursor }) }));
      await assert.rejects(h.client.watch(null, new AbortController().signal), (e: SharingError) => e.kind === 'unavailable');
    }
  });

  it('treats 404 as an older server and 401 as rejected', async () => {
    const old = harness(() => ({ status: 404 }));
    assert.equal(await old.client.watch(null, new AbortController().signal), null);
    const bad = harness(() => ({ status: 401 }));
    await assert.rejects(bad.client.watch(null, new AbortController().signal), (e: SharingError) => e.kind === 'rejected');
    const busy = harness(() => ({ status: 503 }));
    await assert.rejects(busy.client.watch(null, new AbortController().signal), (e: SharingError) => e.kind === 'unavailable');
  });

  it('an abort rejects the request and status() still parses without a cursor', async () => {
    const controller = new AbortController();
    const fetch: FetchLike = (_url, init) => new Promise((_resolve, reject) => {
      init.signal!.addEventListener('abort', () => reject(new Error('aborted')), { once: true });
    });
    const client = new SharingClient(decodeEnrollment(code(enroll)), { fetch });
    const p = client.watch(null, controller.signal);
    controller.abort();
    await assert.rejects(p, SharingError);
    const h = harness(() => ({ status: 200, body: JSON.stringify({ ...statusBody, cursor: CURSOR }) }));
    assert.equal((await h.client.status()).bridgeSeenMs, 7);
  });
});
