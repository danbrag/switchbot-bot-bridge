// Shared fakes for tests. Not used by production code.
import type { BotConfig } from './config';
import type { Direction } from './protocol';
import { Lease, SharedStatus, SharingApi, SharingError } from './sharing';

export interface FinishCall { requestId: string; possibleWrite: boolean; direction?: Direction }

export class FakeSharing implements SharingApi {
  claims = 0;
  finishes: FinishCall[] = [];
  presences = 0;
  recentActivity = false;
  /** Set to make claim() throw. */
  claimError?: SharingError;
  /** Monotonic clock and lease length for requireCurrent(). */
  clock = 0;
  leaseMs = 30_000;
  statusValue: SharedStatus = { manual: null, lastConfirmed: null, bridgeSeenMs: null };
  statusError?: Error;
  statusCalls = 0;
  private n = 0;

  async verify() {}

  async claim(): Promise<Lease> {
    this.claims++;
    if (this.claimError) throw this.claimError;
    const requestId = `req-${++this.n}`;
    const deadline = this.clock + this.leaseMs;
    const self = this;
    return {
      requestId,
      recentActivity: this.recentActivity,
      deadline,
      requireCurrent() { if (!(self.clock < deadline - 1000)) throw new SharingError('expired'); },
    };
  }

  async finish(lease: Lease, possibleWrite: boolean, direction?: Direction) {
    this.finishes.push({ requestId: lease.requestId, possibleWrite, direction });
  }

  async status(): Promise<SharedStatus> {
    this.statusCalls++;
    if (this.statusError) throw this.statusError;
    return this.statusValue;
  }

  async presence() { this.presences++; }
}

export const BOT: BotConfig = {
  id: '6f1d6b0e-3a58-4c0a-9a55-1b2f3c4d5e6f',
  name: 'Thermostat',
  sharingCode: 'unused-in-tests',
  bleAddress: 'AA:BB:CC:DD:EE:FF',
  wake: { tap: 'off', delaySec: 4 },
};

/** A sleep() whose completion the test controls. */
export class ManualSleep {
  pending: { ms: number; resolve: () => void }[] = [];
  readonly sleep = (ms: number, signal: AbortSignal): Promise<void> =>
    new Promise((resolve, reject) => {
      if (signal.aborted) { reject(new Error('Cancelled')); return; }
      this.pending.push({ ms, resolve });
      signal.addEventListener('abort', () => reject(new Error('Cancelled')), { once: true });
    });
  async until(count = 1) { while (this.pending.length < count) await new Promise((r) => setImmediate(r)); }
  releaseAll() { for (const p of this.pending.splice(0)) p.resolve(); }
}
