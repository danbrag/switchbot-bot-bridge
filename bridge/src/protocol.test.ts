import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import { INFO_FIXTURE } from './ble/fake';
import {
  MalformedReply, PAYLOADS, actionOf, decode, firmwareText, isBotAdvert, parseAdvertisement, rejectionMessage,
} from './protocol';

const b = (hex: string) => Uint8Array.from(Buffer.from(hex.replace(/ /g, ''), 'hex'));

describe('payloads', () => {
  it('match the Swift app', () => {
    assert.deepEqual([...PAYLOADS.on], [0x57, 0x01, 0x01]);
    assert.deepEqual([...PAYLOADS.off], [0x57, 0x01, 0x02]);
    assert.deepEqual([...PAYLOADS.press], [0x57, 0x01, 0x00]);
    assert.deepEqual([...PAYLOADS.info], [0x57, 0x02]);
    assert.equal(actionOf(b('570101')), 'on');
    assert.equal(actionOf(b('5799')), undefined);
  });
});

describe('decode', () => {
  it('decodes the real captured INFO reply', () => {
    const r = decode(INFO_FIXTURE, 'info');
    assert.equal(r.kind, 'acknowledged');
    if (r.kind !== 'acknowledged' || !r.info) throw new Error('no info');
    assert.equal(r.info.battery, 100);
    assert.equal(firmwareText(r.info), '6.6');
    assert.equal(r.info.motorStrength, 100);
    assert.equal(r.info.rawMode, 0x20);
  });

  it('rejects non-1 status with up to 3 bytes', () => {
    assert.deepEqual(decode(b('03'), 'on'), { kind: 'rejected', status: 3 });
    assert.deepEqual(decode(b('0600'), 'info'), { kind: 'rejected', status: 6 });
    assert.deepEqual(decode(b('070000'), 'off'), { kind: 'rejected', status: 7 });
  });

  it('treats a non-1 status longer than 3 bytes as malformed', () => {
    assert.throws(() => decode(b('03000000'), 'on'), MalformedReply);
  });

  it('rejects empty and over-20-byte packets', () => {
    assert.throws(() => decode(b(''), 'on'), MalformedReply);
    assert.throws(() => decode(new Uint8Array(21).fill(1), 'info'), MalformedReply);
  });

  it('info needs at least 10 bytes and battery/motor <= 100', () => {
    assert.throws(() => decode(b('016442640000006300'), 'info'), MalformedReply); // 9 bytes
    assert.throws(() => decode(b('01654264000000630020'), 'info'), MalformedReply); // battery 101
    assert.throws(() => decode(b('01644265000000630020'), 'info'), MalformedReply); // motor 101
    assert.equal(decode(b('01644264000000630020'), 'info').kind, 'acknowledged'); // exactly 10
  });

  it('ON, OFF and PRESS replies are 2 or 3 bytes', () => {
    for (const a of ['on', 'off', 'press'] as const) {
      assert.throws(() => decode(b('01'), a), MalformedReply);
      assert.deepEqual(decode(b('01ff'), a), { kind: 'acknowledged' });
      assert.deepEqual(decode(b('01ff00'), a), { kind: 'acknowledged' });
      assert.throws(() => decode(b('01ff0000'), a), MalformedReply);
    }
  });
});

describe('rejectionMessage', () => {
  it('maps known statuses', () => {
    assert.equal(rejectionMessage(3), 'The Bot reported it was busy.');
    assert.equal(rejectionMessage(5), 'The Bot reported that this command is unsupported.');
    assert.equal(rejectionMessage(6), 'The Bot reported low battery.');
    for (const s of [7, 9, 10]) assert.match(rejectionMessage(s), /requires authentication/);
    assert.equal(rejectionMessage(0x0b), 'The Bot rejected the command (status 0x0B).');
  });
});

describe('advertisement', () => {
  it('detects the current FD3D service data', () => {
    const a = parseAdvertisement({ '0000fd3d-0000-1000-8000-00805f9b34fb': '480064' });
    assert.deepEqual(a, { requiresAuthentication: false, serviceDataUUID: 'FD3D' });
    assert.ok(isBotAdvert({ fd3d: 'c80064' }));
  });
  it('detects the legacy 000D service data', () => {
    assert.equal(parseAdvertisement({ '0000000d-0000-1000-8000-00805f9b34fb': '480064' })?.serviceDataUUID, '000D');
    assert.equal(parseAdvertisement({ '000d': '480064' })?.serviceDataUUID, '000D');
  });
  it('flags password-protected Bots', () => {
    assert.equal(parseAdvertisement({ fd3d: 'c80064' })?.requiresAuthentication, true);
    assert.equal(parseAdvertisement({ fd3d: '482064' })?.requiresAuthentication, true);
  });
  it('ignores other devices and bad lengths', () => {
    assert.equal(parseAdvertisement({ fd3d: '630064' }), undefined);
    assert.equal(parseAdvertisement({ fd3d: '4800' }), undefined);
    assert.equal(parseAdvertisement({ fd3d: '480000000000000000' }), undefined);
    assert.equal(parseAdvertisement({ '180f': '480064' }), undefined);
  });
});
