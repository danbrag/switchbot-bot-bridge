import assert from 'node:assert/strict';
import { after, before, describe, it } from 'node:test';
import { Environment, Network, NetworkSimulator, StorageService } from '@matter/main';
import { OnOffServer } from '@matter/main/behaviors/on-off';
import { StatusResponseError } from '@matter/main/types';
import type { Direction } from './protocol';
import { CommandFailed } from './sequence';
import { BotControl, MatterBridge } from './matter';

const BOT = '6f1d6b0e-3a58-4c0a-9a55-1b2f3c4d5e6f';
// Matter initializes mDNS even before start(); keep every test off the real network.
Environment.default.set(Network, new NetworkSimulator().addHost(1));

class FakeControl implements BotControl {
  calls: [string, Direction][] = [];
  fail?: Error;
  async command(id: string, d: Direction) {
    this.calls.push([id, d]);
    if (this.fail) throw this.fail;
  }
}

describe('matter bridge', () => {
  const control = new FakeControl();
  let bridge: MatterBridge;

  before(async () => {
    // Memory storage: nothing touches disk, and the node is never brought online (no network).
    Environment.default.get(StorageService).configuredDriver = 'memory';
    bridge = new MatterBridge({ control, passcode: 20202021, discriminator: 3840, uniqueId: 'botbridge-0123456789abcdef', requireRemoteCommand: false });
    await bridge.build([{ id: BOT, name: 'Thermostat' }]);
  });
  after(async () => { await bridge.stop(); });

  it('exposes a QR payload and a manual pairing code', () => {
    const p = bridge.pairing();
    assert.match(p.qrPairingCode, /^MT:/);
    assert.match(p.manualPairingCode, /^\d{11}$/);
  });

  it('labels the bridged endpoint with the Bot name and starts unreachable', () => {
    const ep = bridge.endpoint(BOT)!;
    assert.equal(ep.state.bridgedDeviceBasicInformation.nodeLabel, 'Thermostat');
    assert.equal(ep.state.bridgedDeviceBasicInformation.reachable, false);
  });

  it('toggles reachable', async () => {
    await bridge.setReachable(true);
    assert.equal(bridge.endpoint(BOT)!.state.bridgedDeviceBasicInformation.reachable, true);
    await bridge.setReachable(false);
    assert.equal(bridge.endpoint(BOT)!.state.bridgedDeviceBasicInformation.reachable, false);
  });

  it('on() calls the bridge, then updates OnOff', async () => {
    const ep = bridge.endpoint(BOT)!;
    await ep.act((agent) => agent.get(OnOffServer).on());
    assert.deepEqual(control.calls.at(-1), [BOT, 'on']);
    assert.equal(ep.state.onOff.onOff, true);
    await ep.act((agent) => agent.get(OnOffServer).off());
    assert.deepEqual(control.calls.at(-1), [BOT, 'off']);
    assert.equal(ep.state.onOff.onOff, false);
  });

  it('toggle() goes through the bridge too', async () => {
    const ep = bridge.endpoint(BOT)!;
    const before = control.calls.length;
    await ep.act((agent) => agent.get(OnOffServer).toggle());
    assert.equal(control.calls.length, before + 1);
    assert.equal(ep.state.onOff.onOff, true);
  });

  it('a failed command throws a Matter Failure status and leaves OnOff alone', async () => {
    const ep = bridge.endpoint(BOT)!;
    await bridge.setOnOff(BOT, false);
    control.fail = new CommandFailed('Bot Bridge is not ready.');
    await assert.rejects(async () => { await ep.act((agent) => agent.get(OnOffServer).on()); }, (e: unknown) => {
      assert.ok(StatusResponseError.is(e, 0x01));
      assert.match((e as Error).message, /not ready/);
      return true;
    });
    assert.equal(ep.state.onOff.onOff, false);
    control.fail = undefined;
  });

  it('setOnOff publishes state and ignores unknown', async () => {
    await bridge.setOnOff(BOT, true);
    assert.equal(bridge.endpoint(BOT)!.state.onOff.onOff, true);
    await bridge.setOnOff(BOT, null);
    assert.equal(bridge.endpoint(BOT)!.state.onOff.onOff, true);
  });

  it('removes an endpoint from the aggregator and can add it again without resetting the bridge', async () => {
    const ep = bridge.endpoint(BOT)!;
    const owner = ep.owner!;
    const before = control.calls.length;
    await bridge.removeBot(BOT);
    assert.equal(bridge.endpoint(BOT), undefined);
    assert.equal([...owner.parts].some((part) => part.id === BOT), false);
    assert.equal(control.calls.length, before);
    assert.match(bridge.pairing().qrPairingCode, /^MT:/);
    await bridge.addBot({ id: BOT, name: 'Thermostat' });
    assert.ok(bridge.endpoint(BOT));
  });
});

describe('matter bridge refuses commands nobody sent live', () => {
  const control = new FakeControl();
  let bridge: MatterBridge;
  const BOT2 = '7a2e7c1f-4b69-4d1b-8b66-2c3d4e5f6a7b';

  before(async () => {
    Environment.default.get(StorageService).configuredDriver = 'memory';
    bridge = new MatterBridge({ control, passcode: 20202021, discriminator: 3841, uniqueId: 'botbridge-fedcba9876543210' });
    await bridge.build([{ id: BOT2, name: 'Thermostat' }]);
  });
  after(async () => { await bridge.stop(); });

  it('on()/off() from a non-controller context (timers, delayed scenes) never reach the Bot', async () => {
    const ep = bridge.endpoint(BOT2)!;
    for (const call of [(a: any) => a.get(OnOffServer).on(), (a: any) => a.get(OnOffServer).off()]) {
      await assert.rejects(async () => { await ep.act(call); }, (e: unknown) => {
        assert.ok(StatusResponseError.is(e, 0x81)); // UnsupportedCommand
        return true;
      });
    }
    assert.equal(control.calls.length, 0);
  });

  it('timed ON is refused, so no auto-off timer can start', async () => {
    const ep = bridge.endpoint(BOT2)!;
    await assert.rejects(async () => {
      await ep.act((a: any) => a.get(OnOffServer).onWithTimedOff({ onOffControl: { acceptOnlyWhenOn: false }, onTime: 50, offWaitTime: 0 }));
    }, (e: unknown) => StatusResponseError.is(e, 0x81));
    assert.equal(control.calls.length, 0);
  });
});
