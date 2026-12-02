import assert from 'node:assert/strict';
import { beforeEach, describe, it } from 'node:test';
import { FakeTransport, OFF_HEX, ON_HEX, PRESS_HEX } from './ble/fake';
import { CommandFailed, SequenceDeps, sendSequence } from './sequence';
import { SharingError } from './sharing';
import { BOT, FakeSharing } from './testing';

let transport: FakeTransport;
let sharing: FakeSharing;
let ownWrite: number | undefined;
let sleeps: number[];
let controller: AbortController;
let ready: boolean;
let now: number;

const deps = (over: Partial<SequenceDeps> = {}): SequenceDeps => ({
  transport, sharing,
  ready: () => ready,
  lastOwnWriteAt: () => ownWrite,
  recordOwnWrite: (_id, at) => { ownWrite = at; },
  sleep: async (ms) => { sleeps.push(ms); },
  now: () => now,
  signal: controller.signal,
  ...over,
});

beforeEach(() => {
  transport = new FakeTransport();
  sharing = new FakeSharing();
  ownWrite = undefined;
  sleeps = [];
  controller = new AbortController();
  ready = true;
  now = 1_000_000;
});

describe('sendSequence', () => {
  it('skips the wake tap when the server reports recent activity', async () => {
    sharing.recentActivity = true;
    const r = await sendSequence(deps(), BOT, 'on');
    assert.deepEqual(transport.writes, [ON_HEX]);
    assert.equal(r.wakeSent, false);
    assert.deepEqual(sleeps, []);
  });

  it('sends the wake tap, waits, then the command when idle and configured', async () => {
    const order: string[] = [];
    const base = transport.responder;
    transport.responder = (id, p, c) => { order.push('write:' + c.payload); return base(id, p, c); };
    const r = await sendSequence(deps({ sleep: async (ms) => { order.push('sleep:' + ms); } }), BOT, 'on');
    assert.deepEqual(order, ['write:' + '570102', 'sleep:4000', 'write:' + '570101']);
    assert.equal(r.wakeSent, true);
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[true, 'on']]);
  });

  it('uses a PRESS wake tap when configured', async () => {
    await sendSequence(deps(), { ...BOT, wake: { tap: 'press', delaySec: 2 } }, 'off');
    assert.deepEqual(transport.writes, [PRESS_HEX, OFF_HEX]);
    assert.deepEqual(sleeps, [2000]);
  });

  it('no wake tap when none is configured', async () => {
    await sendSequence(deps(), { ...BOT, wake: { tap: null, delaySec: 4 } }, 'on');
    assert.deepEqual(transport.writes, [ON_HEX]);
  });

  it('skips the wake tap when this bridge wrote within 45 s, sends it after', async () => {
    ownWrite = now - 44_000;
    await sendSequence(deps(), BOT, 'on');
    assert.deepEqual(transport.writes, [ON_HEX]);
    transport.calls = [];
    ownWrite = now - 46_000;
    await sendSequence(deps(), BOT, 'on');
    assert.deepEqual(transport.writes, [OFF_HEX, ON_HEX]);
  });

  it('does not send the command when the wake tap is not acknowledged', async () => {
    transport.responder = () => ({ packet: Uint8Array.from([0x03]), timings: { totalMs: 0 } });
    await assert.rejects(sendSequence(deps(), BOT, 'on'), (e: CommandFailed) => {
      assert.match(e.message, /Wake tap: .*busy/);
      assert.equal(e.possibleWrite, true);
      return true;
    });
    assert.deepEqual(transport.writes, [OFF_HEX]);
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[true, undefined]]);
  });

  it('a wake tap transport fault does not send the command', async () => {
    transport.responder = () => ({ fault: 'Timed out connecting to the Bot.', faultKind: 'timeout', timings: { totalMs: 0 } });
    await assert.rejects(sendSequence(deps(), BOT, 'on'), /Wake tap: Timed out/);
    assert.equal(transport.calls.length, 1);
  });

  it('claim busy -> CommandFailed and no BLE at all', async () => {
    sharing.claimError = new SharingError('busy');
    await assert.rejects(sendSequence(deps(), BOT, 'on'), (e: CommandFailed) => e instanceof CommandFailed && /Another phone/.test(e.message));
    assert.equal(transport.calls.length, 0);
    assert.equal(sharing.finishes.length, 0);
  });

  it('refuses before claiming when not ready or cancelled', async () => {
    ready = false;
    await assert.rejects(sendSequence(deps(), BOT, 'on'), CommandFailed);
    ready = true;
    controller.abort();
    await assert.rejects(sendSequence(deps(), BOT, 'on'), CommandFailed);
    assert.equal(sharing.claims, 0);
  });

  it('finish carries direction only for an acknowledged ON/OFF', async () => {
    sharing.recentActivity = true;
    await sendSequence(deps(), BOT, 'off');
    assert.deepEqual(sharing.finishes.at(-1), { requestId: 'req-1', possibleWrite: true, direction: 'off' });

    // Rejected command: possible write, no direction.
    transport.responder = () => ({ packet: Uint8Array.from([0x06]), timings: { totalMs: 0 } });
    await assert.rejects(sendSequence(deps(), BOT, 'on'), /low battery/);
    assert.deepEqual(sharing.finishes.at(-1), { requestId: 'req-2', possibleWrite: true, direction: undefined });

    // Fault after the write (no reply): possible write, no direction.
    transport.responder = () => ({ fault: 'Timed out waiting for the Bot’s acknowledgment.', faultKind: 'timeout', timings: { totalMs: 0 } });
    await assert.rejects(sendSequence(deps(), BOT, 'on'), /Timed out/);
    assert.deepEqual(sharing.finishes.at(-1), { requestId: 'req-3', possibleWrite: true, direction: undefined });
  });

  it('a failure before the write finishes with possibleWrite=false', async () => {
    sharing.recentActivity = true;
    transport.responder = () => ({ fault: 'x', timings: { totalMs: 0 } });
    // Make beforeWrite fail by dropping readiness once the transport is reached.
    ready = true;
    const d = deps({ ready: () => transport.calls.length === 0 });
    await assert.rejects(sendSequence(d, BOT, 'on'), CommandFailed);
    assert.equal(transport.writes.length, 0);
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[false, undefined]]);
  });

  it('a lease that expires before the write is not written', async () => {
    sharing.recentActivity = true;
    // Lease is current at claim, expired by the time the transport reaches the write.
    const base = transport.run.bind(transport);
    transport.run = async (...args) => { sharing.clock += 29_500; return base(...args); };
    await assert.rejects(sendSequence(deps(), BOT, 'on'), (e: CommandFailed) => /expired/i.test(e.message));
    assert.equal(transport.writes.length, 0);
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[false, undefined]]);
  });

  it('a lease that expires during the wake delay blocks the command write', async () => {
    const d = deps({ sleep: async () => { sharing.clock += 29_500; } });
    await assert.rejects(sendSequence(d, BOT, 'on'), /expired/i);
    assert.deepEqual(transport.writes, [OFF_HEX]);
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[true, undefined]]);
  });

  it('reports a finish failure as a notice, not an error', async () => {
    sharing.recentActivity = true;
    sharing.finish = async () => { throw new SharingError('unavailable'); };
    const r = await sendSequence(deps(), BOT, 'on');
    assert.match(r.finishNotice ?? '', /did not confirm release/);
  });

  it('never retries a failed command', async () => {
    sharing.recentActivity = true;
    transport.responder = () => ({ fault: 'Bluetooth error', faultKind: 'bluetooth', timings: { totalMs: 0 } });
    await assert.rejects(sendSequence(deps(), BOT, 'on'), CommandFailed);
    assert.equal(transport.calls.length, 1);
  });
});
