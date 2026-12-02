import assert from 'node:assert/strict';
import { beforeEach, describe, it } from 'node:test';
import { FakeTransport, OFF_HEX, ON_HEX } from './ble/fake';
import { Bridge } from './bridge';
import { CommandFailed } from './sequence';
import { BOT, FakeSharing, ManualSleep } from './testing';

let transport: FakeTransport;
let sharing: FakeSharing;
let manual: ManualSleep;
let bridge: Bridge;
let clock: number;

beforeEach(() => {
  transport = new FakeTransport();
  sharing = new FakeSharing();
  manual = new ManualSleep();
  clock = 1_000_000;
  bridge = new Bridge({
    transport, makeSharing: () => sharing, sleep: manual.sleep, now: () => clock,
    startTimers: false, bluetoothPollMs: 5,
  });
  bridge.addBot(BOT);
});

const rejects = (p: Promise<unknown>) => assert.rejects(p, CommandFailed);

describe('bridge state machine', () => {
  it('coalesces duplicate live requests into one operation without additional writes or reservations', async () => {
    await bridge.start();
    const completion = bridge.startCommand(BOT.id, 'on');
    assert.equal(bridge.startCommand(BOT.id, 'on'), completion);
    await manual.until(1);
    assert.equal(bridge.startCommand(BOT.id, 'on'), completion);
    assert.throws(() => bridge.startCommand(BOT.id, 'off'), /still running/);
    manual.releaseAll();
    await completion;
    assert.equal(sharing.claims, 1);
    assert.deepEqual(transport.writes, [OFF_HEX, ON_HEX]);
    assert.equal(bridge.snapshot().bots[0].onOff, true);
  });

  it('does not accept duplicates while suspended and shares a late failure with every caller', async () => {
    await bridge.start();
    const completion = bridge.startCommand(BOT.id, 'on');
    const duplicate = bridge.startCommand(BOT.id, 'on');
    const outcomes = Promise.allSettled([completion, duplicate]);
    await manual.until(1);
    bridge.suspend();
    assert.throws(() => bridge.startCommand(BOT.id, 'on'), /asleep/);
    assert.deepEqual((await outcomes).map((r) => r.status), ['rejected', 'rejected']);
    assert.deepEqual(transport.writes, [OFF_HEX]);
    assert.equal(bridge.snapshot().busy, false);
    assert.equal(bridge.snapshot().bots[0].lastResult?.ok, false);
  });

  it('admission reserves the command immediately and keeps state unconfirmed until completion', async () => {
    assert.throws(() => bridge.startCommand(BOT.id, 'on'), /not ready|waking up/);
    await bridge.start();
    const completion = bridge.startCommand(BOT.id, 'on');
    assert.equal(bridge.snapshot().busy, true);
    assert.equal(bridge.snapshot().bots[0].pendingDirection, 'on');
    assert.equal(bridge.snapshot().bots[0].onOff, null);
    assert.throws(() => bridge.startCommand(BOT.id, 'off'), /still running/);
    assert.throws(() => bridge.beginRemove(BOT.id), /current Bot command/);
    await manual.until(1);
    assert.equal(bridge.snapshot().bots[0].onOff, null); // wake acknowledgment is not ON
    manual.releaseAll();
    await completion;
    assert.equal(bridge.snapshot().busy, false);
    assert.equal(bridge.snapshot().bots[0].pendingDirection, undefined);
    assert.equal(bridge.snapshot().bots[0].onOff, true);
    assert.equal(bridge.snapshot().bots[0].lastResult?.ok, true);
  });

  it('a failure after admission clears pending, retains previous state and records the failure', async () => {
    sharing.recentActivity = true;
    sharing.statusValue = { manual: null, lastConfirmed: { direction: 'off', recordedMs: 1, requestId: 'old' }, bridgeSeenMs: null };
    await bridge.start();
    transport.responder = () => ({ fault: 'No acknowledgment', faultKind: 'timeout', timings: { totalMs: 0 } });
    const completion = bridge.startCommand(BOT.id, 'on');
    assert.equal(bridge.snapshot().bots[0].pendingDirection, 'on');
    await assert.rejects(completion, /No acknowledgment/);
    assert.equal(bridge.snapshot().busy, false);
    assert.equal(bridge.snapshot().bots[0].pendingDirection, undefined);
    assert.equal(bridge.snapshot().bots[0].onOff, false);
    assert.equal(bridge.snapshot().bots[0].lastResult?.ok, false);
    assert.deepEqual(transport.writes, [ON_HEX]);
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[true, undefined]]);
  });

  it('removes a Bot without Bluetooth and rejects stale device commands', async () => {
    await bridge.start();
    bridge.beginRemove(BOT.id);
    await assert.rejects(bridge.command(BOT.id, 'on'), /being removed/);
    bridge.finishRemove(BOT.id);
    assert.deepEqual(bridge.snapshot().bots, []);
    await assert.rejects(bridge.command(BOT.id, 'on'), /not set up/);
    assert.equal(transport.calls.length, 0);
    assert.equal(sharing.claims, 0);
  });

  it('refuses removal while a physical command is active, without cancelling it', async () => {
    await bridge.start();
    const pending = bridge.command(BOT.id, 'on');
    await manual.until(1);
    assert.equal(bridge.snapshot().busy, true);
    assert.throws(() => bridge.beginRemove(BOT.id), /current Bot command/);
    manual.releaseAll();
    await pending;
    assert.equal(bridge.snapshot().busy, false);
    assert.deepEqual(transport.writes, [OFF_HEX, ON_HEX]);
  });

  it('restores command admission when removal fails', async () => {
    sharing.recentActivity = true;
    await bridge.start();
    bridge.beginRemove(BOT.id);
    bridge.cancelRemove(BOT.id);
    await bridge.command(BOT.id, 'on');
    assert.deepEqual(transport.writes, [ON_HEX]);
  });

  it('starts as starting and rejects commands until ready', async () => {
    assert.equal(bridge.state, 'starting');
    await rejects(bridge.command(BOT.id, 'on'));
    await bridge.start();
    assert.equal(bridge.state, 'ready');
    assert.equal(bridge.snapshot().reachable, true);
    sharing.recentActivity = true;
    await bridge.command(BOT.id, 'on');
    assert.ok(transport.writes.includes(ON_HEX));
  });

  it('rejects commands while suspended and resyncing, running no BLE or claims', async () => {
    await bridge.start();
    bridge.suspend();
    assert.equal(bridge.state, 'suspended');
    assert.equal(bridge.snapshot().reachable, false);
    await rejects(bridge.command(BOT.id, 'on'));

    transport.powered = false; // resume() will wait for Bluetooth
    const resuming = bridge.resume();
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(bridge.state, 'bluetoothOff');
    await assert.rejects(bridge.command(BOT.id, 'on'), /Bluetooth/);
    assert.equal(sharing.claims, 0);
    assert.equal(transport.calls.length, 0);

    transport.powered = true;
    await resuming;
    assert.equal(bridge.state, 'ready');
  });

  it('is resyncing (commands rejected) while status refresh is pending', async () => {
    await bridge.start();
    bridge.suspend();
    let release!: () => void;
    sharing.status = () => new Promise((res) => { release = () => res({ manual: null, lastConfirmed: null, bridgeSeenMs: null }); });
    const resuming = bridge.resume();
    await new Promise((r) => setImmediate(r));
    assert.equal(bridge.state, 'resyncing');
    await rejects(bridge.command(BOT.id, 'off'));
    release();
    await resuming;
    assert.equal(bridge.state, 'ready');
  });

  it('suspend during the wake delay cancels before the command write and finishes with possibleWrite=true', async () => {
    await bridge.start();
    const pending = bridge.command(BOT.id, 'on');
    pending.catch(() => undefined);
    await manual.until(1); // wake tap written, now in the wake delay
    assert.deepEqual(transport.writes, [OFF_HEX]);
    bridge.suspend();
    await assert.rejects(pending, (e: CommandFailed) => /Cancelled after the wake tap/.test(e.message) && e.possibleWrite);
    assert.deepEqual(transport.writes, [OFF_HEX]); // the ON was never written
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[true, undefined]]);
  });

  it('suspend before the wake tap write cancels everything with possibleWrite=false', async () => {
    await bridge.start();
    let enter!: () => void;
    const reached = new Promise<void>((r) => { enter = r; });
    let proceed!: () => void;
    const hold = new Promise<void>((r) => { proceed = r; });
    const base = transport.run.bind(transport);
    transport.run = async (...a) => { enter(); await hold; return base(...a); };
    const pending = bridge.command(BOT.id, 'on');
    pending.catch(() => undefined);
    await reached;
    bridge.suspend();
    proceed();
    await rejects(pending);
    assert.equal(transport.writes.length, 0);
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[false, undefined]]);
  });

  it('a command already written runs to completion and is finished across a suspend', async () => {
    sharing.recentActivity = true;
    await bridge.start();
    let release!: () => void;
    transport.gate = () => new Promise<void>((r) => { release = r; });
    const pending = bridge.command(BOT.id, 'on');
    while (!transport.writes.includes(ON_HEX)) await new Promise((r) => setImmediate(r));
    bridge.suspend();
    release();
    await pending; // acknowledged, not cancelled
    assert.deepEqual(sharing.finishes.map((f) => [f.possibleWrite, f.direction]), [[true, 'on']]);
    assert.equal(bridge.snapshot().bots[0].onOff, true);
  });

  it('after resume no previously requested command runs', async () => {
    await bridge.start();
    const pending = bridge.command(BOT.id, 'on');
    pending.catch(() => undefined);
    await manual.until(1);
    bridge.suspend();
    await bridge.resume();
    manual.releaseAll();
    await assert.rejects(pending);
    assert.deepEqual(transport.writes, [OFF_HEX]); // only the wake tap that had already been written
    assert.equal(bridge.state, 'ready');
    // And nothing else is queued: a later idle period sends nothing.
    await new Promise((r) => setTimeout(r, 20));
    assert.deepEqual(transport.writes, [OFF_HEX]);
  });

  it('resume cancels an unwritten command even if no suspend event was seen', async () => {
    await bridge.start();
    const pending = bridge.command(BOT.id, 'on');
    pending.catch(() => undefined);
    await manual.until(1);
    await bridge.resume();
    await rejects(pending);
    assert.deepEqual(transport.writes, [OFF_HEX]);
  });

  it('rejects a second command while one is running (never queued)', async () => {
    await bridge.start();
    const first = bridge.command(BOT.id, 'on');
    first.catch(() => undefined);
    await manual.until(1);
    await assert.rejects(bridge.command(BOT.id, 'off'), /still running/);
    manual.releaseAll();
    await first;
    assert.deepEqual(transport.writes, [OFF_HEX, ON_HEX]);
  });
});

describe('bridge state publishing', () => {
  it('resync publishes the newest of last_confirmed, manual and own ack', async () => {
    sharing.statusValue = {
      manual: { id: 'm', direction: 'off', recordedMs: 100 },
      lastConfirmed: { direction: 'on', recordedMs: 200, requestId: 'other' },
      bridgeSeenMs: null,
    };
    await bridge.start();
    assert.equal(bridge.snapshot().bots[0].onOff, true);
    assert.equal(bridge.confirmationIsFromElsewhere(BOT.id), true);

    sharing.statusValue = { ...sharing.statusValue, manual: { id: 'm2', direction: 'off', recordedMs: 300 } };
    bridge.suspend();
    await bridge.resume();
    assert.equal(bridge.snapshot().bots[0].onOff, false);
  });

  it('is unknown when nothing is known', async () => {
    await bridge.start();
    assert.equal(bridge.snapshot().bots[0].onOff, null);
  });

  it('own acknowledged command wins when it is the newest and is not "elsewhere"', async () => {
    sharing.recentActivity = true;
    sharing.statusValue = { manual: null, lastConfirmed: { direction: 'off', recordedMs: 1, requestId: 'old' }, bridgeSeenMs: null };
    await bridge.start();
    clock += 10;
    await bridge.command(BOT.id, 'on');
    assert.equal(bridge.snapshot().bots[0].onOff, true);
    // Server now echoes our own confirmation.
    const own = bridge.lastFinishRequestId(BOT.id)!;
    assert.equal(own, 'req-1');
    sharing.statusValue = { manual: null, lastConfirmed: { direction: 'on', recordedMs: clock + 5, requestId: own }, bridgeSeenMs: null };
    await bridge.refreshAll();
    assert.equal(bridge.confirmationIsFromElsewhere(BOT.id), false);
    assert.equal(bridge.snapshot().bots[0].onOff, true);
  });

  it('a phone command later than ours shows up after the next refresh', async () => {
    sharing.recentActivity = true;
    await bridge.start();
    await bridge.command(BOT.id, 'on');
    sharing.statusValue = { manual: null, lastConfirmed: { direction: 'off', recordedMs: clock + 60_000, requestId: 'phone' }, bridgeSeenMs: null };
    await bridge.tick();
    assert.equal(bridge.snapshot().bots[0].onOff, false);
  });

  it('keeps going when the server is unreachable during resync', async () => {
    sharing.statusError = new Error('down');
    await bridge.start();
    assert.equal(bridge.state, 'ready');
    assert.equal(bridge.snapshot().bots[0].serverReachable, false);
  });

  it('presence is sent only when ready', async () => {
    await bridge.sendPresence();
    assert.equal(sharing.presences, 0);
    await bridge.start();
    await bridge.sendPresence();
    assert.ok(sharing.presences >= 1);
  });

  it('notifies listeners on state changes (reachable toggles)', async () => {
    const seen: boolean[] = [];
    bridge.onChange(() => seen.push(bridge.snapshot().reachable));
    await bridge.start();
    bridge.suspend();
    assert.equal(seen.at(-1), false);
    assert.ok(seen.includes(true));
  });

  it('records the last command result', async () => {
    sharing.recentActivity = true;
    await bridge.start();
    transport.responder = () => ({ packet: Uint8Array.from([0x06]), timings: { totalMs: 0 } });
    await rejects(bridge.command(BOT.id, 'on'));
    assert.equal(bridge.snapshot().bots[0].lastResult?.ok, false);
    assert.match(bridge.snapshot().bots[0].lastResult?.message ?? '', /low battery/);
  });

  it('does not need Bluetooth when there are no Bots', async () => {
    const empty = new Bridge({ transport, makeSharing: () => sharing, startTimers: false });
    transport.powered = false;
    await empty.start();
    assert.equal(empty.state, 'ready');
  });
});
