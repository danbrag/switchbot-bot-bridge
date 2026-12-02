import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, it } from 'node:test';
import { FakeTransport } from './ble/fake';
import { SimpleBleTransport, actuationGuardOn } from './ble/simpleble';
import { QueuedTransport } from './ble/transport';
import { configPath, loadConfig, saveConfig } from './config';
import { createFileLogger, redact } from './log';
import { PAYLOADS } from './protocol';

describe('SimpleBLE infoOnly guard', () => {
  const hooks = { beforeWrite() { throw new Error('must not be reached'); } };
  it('is on unless BOT_BRIDGE_ALLOW_ACTUATION is exactly 1', () => {
    assert.equal(actuationGuardOn({}), true);
    assert.equal(actuationGuardOn({ BOT_BRIDGE_ALLOW_ACTUATION: '0' }), true);
    assert.equal(actuationGuardOn({ BOT_BRIDGE_ALLOW_ACTUATION: 'true' }), true);
    assert.equal(actuationGuardOn({ BOT_BRIDGE_ALLOW_ACTUATION: '1' }), false);
  });
  it('refuses ON, OFF, PRESS and unknown payloads before any Bluetooth or hook call', async () => {
    const t = new SimpleBleTransport({ infoOnly: true });
    for (const p of [PAYLOADS.on, PAYLOADS.off, PAYLOADS.press, Uint8Array.from([0x57, 0x01, 0x03])]) {
      const r = await t.run('AA:BB', p, hooks);
      assert.equal(r.faultKind, 'refused');
      assert.equal(r.packet, undefined);
    }
  });
  it('defaults to on when the env var is not 1', () => {
    const saved = process.env.BOT_BRIDGE_ALLOW_ACTUATION;
    delete process.env.BOT_BRIDGE_ALLOW_ACTUATION;
    try { assert.equal(new SimpleBleTransport().infoOnly, true); } finally {
      if (saved !== undefined) process.env.BOT_BRIDGE_ALLOW_ACTUATION = saved;
    }
  });
});

describe('QueuedTransport', () => {
  it('runs operations one at a time, in order, even after a failure', async () => {
    const inner = new FakeTransport();
    let active = 0; let maxActive = 0;
    const order: string[] = [];
    inner.responder = async (_id, p) => {
      active++; maxActive = Math.max(maxActive, active);
      await new Promise((r) => setTimeout(r, 5));
      order.push(Buffer.from(p).toString('hex'));
      active--;
      if (p.length === 3 && p[2] === 0) throw new Error('boom');
      return { packet: Uint8Array.from([1, 0]), timings: { totalMs: 0 } };
    };
    const q = new QueuedTransport(inner);
    const h = { beforeWrite() {} };
    const results = await Promise.allSettled([
      q.run('a', PAYLOADS.on, h), q.run('a', PAYLOADS.press, h), q.run('a', PAYLOADS.off, h),
    ]);
    assert.equal(maxActive, 1);
    assert.deepEqual(order, ['570101', '570100', '570102']);
    assert.deepEqual(results.map((r) => r.status), ['fulfilled', 'rejected', 'fulfilled']);
  });
});

describe('config', () => {
  it('creates a 0600 config with a stored passcode and discriminator, stable across loads', () => {
    const dir = mkdtempSync(join(tmpdir(), 'bb-cfg-'));
    try {
      const a = loadConfig(dir);
      assert.equal(statSync(configPath(dir)).mode & 0o777, 0o600);
      assert.ok(a.matter.passcode >= 1 && a.matter.discriminator >= 0 && a.matter.discriminator <= 4095);
      assert.equal(a.keepAwakeOnPower, true);
      assert.deepEqual(a.bots, []);
      assert.deepEqual(loadConfig(dir).matter, a.matter);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });
  it('normalises bots and keeps the file private on save', () => {
    const dir = mkdtempSync(join(tmpdir(), 'bb-cfg-'));
    try {
      const c = loadConfig(dir);
      writeFileSync(configPath(dir), JSON.stringify({ ...c, bots: [{ name: 'B', sharingCode: 'x', bleAddress: 'A', wake: { tap: 'press', delaySec: 99 } }, { junk: 1 }] }), { mode: 0o644 });
      const l = loadConfig(dir);
      assert.equal(l.bots.length, 1);
      assert.equal(l.bots[0].wake.delaySec, 10);
      assert.equal(l.bots[0].wake.tap, 'press');
      assert.match(l.bots[0].id, /^[0-9a-f-]{36}$/);
      saveConfig(dir, l);
      assert.equal(statSync(configPath(dir)).mode & 0o777, 0o600);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });
});

describe('logging', () => {
  it('redacts sharing codes and tokens', () => {
    const t = 'ab'.repeat(32);
    const out = redact(`code bot-controller-v1:eyJhIjoxfQ token ${t} Authorization: Bearer ${t}`);
    assert.ok(!out.includes('eyJ') && !out.includes(t));
  });
  it('rotates at the size limit', () => {
    const dir = mkdtempSync(join(tmpdir(), 'bb-log-'));
    try {
      const path = join(dir, 'bridge.log');
      const log = createFileLogger(path, 300);
      for (let i = 0; i < 20; i++) log.info('line', i);
      assert.ok(statSync(path).size <= 300);
      assert.ok(readFileSync(`${path}.1`, 'utf8').length > 0);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });
});
