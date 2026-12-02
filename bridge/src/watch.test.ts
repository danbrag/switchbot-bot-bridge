import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { SharedStatus, SharingError, WatchReply } from './sharing';
import { watchStatus } from './watch';

const C1 = '1'.repeat(64);
const C2 = '2'.repeat(64);
const status = (recordedMs: number): SharedStatus => ({
  manual: null, lastConfirmed: { direction: 'on', recordedMs, requestId: `r${recordedMs}` }, bridgeSeenMs: null,
});

/** Runs the loop with a scripted watch and a sleep that records requested delays and resolves at once. */
function run(script: Array<WatchReply | null | Error>, onCall?: (n: number, controller: AbortController) => void) {
  const controller = new AbortController();
  const cursors: Array<string | null> = [];
  const delays: number[] = [];
  const received: SharedStatus[] = [];
  let calls = 0;
  const watch = async (cursor: string | null) => {
    cursors.push(cursor);
    const n = calls++;
    onCall?.(n, controller);
    const next = script[n];
    if (next === undefined) { controller.abort(); throw new SharingError('unavailable'); }
    if (next instanceof Error) throw next;
    return next;
  };
  const sleep = async (ms: number) => { delays.push(ms); };
  const done = watchStatus(watch, controller.signal, (s) => received.push(s), sleep);
  return { done, cursors, delays, received, controller, calls: () => calls };
}

describe('watchStatus', () => {
  it('delivers replies and passes the cursor forward', async () => {
    const r = run([{ cursor: C1, status: status(1) }, { cursor: C2, status: status(2) }]);
    await r.done;
    assert.deepEqual(r.cursors, [null, C1, C2]);
    assert.deepEqual(r.received.map((s) => s.lastConfirmed?.recordedMs), [1, 2]);
    assert.deepEqual(r.delays, []);
  });

  it('waits 60 s when the server has no watch endpoint', async () => {
    const r = run([null, null]);
    await r.done;
    assert.deepEqual(r.delays, [60_000, 60_000]);
    assert.deepEqual(r.received, []);
  });

  it('backs off 1 s, 2 s, 4 s up to 30 s and resets after success', async () => {
    const err = new SharingError('unavailable');
    const script: Array<WatchReply | Error> = [err, err, err, err, err, err, err, { cursor: C1, status: status(1) }, err];
    const r = run(script);
    await r.done;
    assert.deepEqual(r.delays.slice(0, 7), [1000, 2000, 4000, 8000, 16000, 30000, 30000]);
    assert.equal(r.delays[7], 1000); // after the success the delay restarts
    assert.equal(r.cursors[8], C1); // cursor survives errors
  });

  it('stops without further calls once aborted', async () => {
    const r = run([{ cursor: C1, status: status(1) }, { cursor: C2, status: status(2) }], (n, c) => { if (n === 1) c.abort(); });
    await r.done;
    assert.equal(r.calls(), 2);
    assert.equal(r.received.length, 1); // reply that arrives after abort is dropped
  });

  it('does not call at all when already aborted, and aborts during sleep', async () => {
    const pre = new AbortController();
    pre.abort();
    let called = false;
    await watchStatus(async () => { called = true; return null; }, pre.signal, () => {});
    assert.equal(called, false);

    const c = new AbortController();
    let n = 0;
    const p = watchStatus(async () => { n++; return null; }, c.signal, () => {});
    await new Promise((r) => setImmediate(r));
    c.abort();
    await p;
    assert.equal(n, 1);
  });
});
