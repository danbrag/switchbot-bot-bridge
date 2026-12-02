import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { it } from 'node:test';
import { Environment, Network, NetworkSimulator, StorageService } from '@matter/main';
import { FakeTransport } from './ble/fake';
import { loadConfig, saveConfig } from './config';
import { nullLogger } from './log';
import { Runtime } from './runtime';
import { BOT } from './testing';

Environment.default.set(Network, new NetworkSimulator().addHost(2));
Environment.default.get(StorageService).configuredDriver = 'memory';

it('removal persists across config reload, keeps the pairing identity and never contacts Bluetooth', async () => {
  const dataDir = mkdtempSync(join(tmpdir(), 'bb-removal-'));
  const config = loadConfig(dataDir);
  const bot = { ...BOT, sharingCode: 'bot-controller-v1:' + Buffer.from(JSON.stringify({
    server: 'https://timing.example.com', id: BOT.id, token: 'ab'.repeat(32),
  })).toString('base64url') };
  config.bots = [bot];
  saveConfig(dataDir, config);
  const transport = new FakeTransport();
  const rt = new Runtime({ dataDir, transport, log: nullLogger, matterOnline: false });
  try {
    rt.bridge.addBot(bot);
    await rt.matter.build([{ id: bot.id, name: bot.name }]);
    const pairing = rt.matter.pairing();
    const realRemove = rt.matter.removeBot.bind(rt.matter);
    rt.matter.removeBot = async () => { throw new Error('simulated removal failure'); };
    await assert.rejects(rt.removeBot(bot.id), /simulated removal failure/);
    assert.equal(rt.config.bots.length, 1);
    assert.equal(rt.bridge.snapshot().busy, false);
    assert.equal(loadConfig(dataDir).bots.length, 1);
    rt.matter.removeBot = realRemove;
    await rt.removeBot(bot.id);
    assert.deepEqual(rt.config.bots, []);
    assert.deepEqual(loadConfig(dataDir).bots, []);
    assert.deepEqual(rt.bridge.snapshot().bots, []);
    assert.equal(rt.matter.endpoint(bot.id), undefined);
    assert.deepEqual(rt.matter.pairing(), pairing);
    assert.deepEqual(loadConfig(dataDir).matter, config.matter);
    assert.equal(transport.calls.length, 0);
    await assert.rejects(rt.removeBot(bot.id), /already been removed/);
  } finally {
    await rt.stop();
    rmSync(dataDir, { recursive: true, force: true });
  }
});
