import assert from 'node:assert/strict';
import { describe, it } from 'node:test';
import type { Peripheral } from 'simplejsble';
import { locateSavedPeripheral } from './discovery';
import { STAGE_TIMEOUTS_MS } from './transport';

const SAVED = '12345678-1234-1234-1234-123456789ABC';
const peripheral = (id: string) => ({ address: () => id, identifier: () => 'WoHand' }) as Peripheral;

describe('saved Bot discovery', () => {
  it('restores the exact saved UUID after restart without relying on advertisements', async () => {
    const bot = peripheral(SAVED.toLowerCase());
    const adapter = {
      async retrieveCachedPeripherals(ids: readonly string[]) { assert.deepEqual(ids, [SAVED]); return [bot]; },
      async scanFor() { assert.fail('cached Bot must not need a scan'); },
      scanGetResults() { return []; },
    };
    assert.equal(await locateSavedPeripheral(adapter, SAVED), bot);
  });

  for (const unsupported of [false, true]) {
    it(`uses a continuous scan when cache lookup is ${unsupported ? 'unsupported' : 'empty'}`, async () => {
      const bot = peripheral(SAVED);
      let duration = 0;
      let scans = 0;
      const adapter = {
        async retrieveCachedPeripherals() { if (unsupported) throw new Error('OPERATION_NOT_SUPPORTED'); return []; },
        async scanFor(ms: number) { duration = ms; scans++; },
        // Model an advertisement arriving only after more than one second of uninterrupted scanning.
        scanGetResults() { return duration >= 3000 ? [peripheral('unrelated'), bot] : []; },
      };
      assert.equal(await locateSavedPeripheral(adapter, SAVED), bot);
      assert.equal(scans, 1);
      assert.equal(duration, STAGE_TIMEOUTS_MS.locate);
    });
  }

  it('never substitutes another nearby Bot for the saved identity', async () => {
    const other = peripheral('another-device');
    let scanned = false;
    const adapter = {
      async retrieveCachedPeripherals() { return [other]; },
      async scanFor() { scanned = true; },
      scanGetResults() { return [other]; },
    };
    assert.equal(await locateSavedPeripheral(adapter, SAVED), undefined);
    assert.equal(scanned, true);
  });
});
