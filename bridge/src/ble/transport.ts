export interface ScanResult {
  id: string;
  name: string;
  rssi: number;
  /** Advertised service data keyed by lowercase service UUID, hex-encoded. */
  serviceData: Record<string, string>;
}

export interface RunTimings {
  locateMs?: number;
  connectMs?: number;
  discoverMs?: number;
  subscribeMs?: number;
  writeMs?: number;
  replyMs?: number;
  disconnectMs?: number;
  totalMs: number;
}

export type FaultKind =
  | 'refused' | 'cancelled' | 'unreachable' | 'timeout' | 'bluetooth'
  | 'incompatible' | 'disconnected' | 'malformed' | 'radio';

export interface RunResult {
  packet?: Uint8Array;
  fault?: string;
  faultKind?: FaultKind;
  timings: RunTimings;
}

export interface RunHooks {
  /**
   * Called after the link is ready and immediately before the write. Throwing aborts the run
   * without writing. Returning means a write may reach the Bot: this is the possible-write boundary.
   */
  beforeWrite(): void | Promise<void>;
}

export interface BleTransport {
  isPoweredOn(): Promise<boolean>;
  scan(seconds: number): Promise<ScanResult[]>;
  run(id: string, payload: Uint8Array, hooks: RunHooks): Promise<RunResult>;
  close?(): Promise<void>;
}

/** Per-stage limits, copied from BotController/Bluetooth/BLETransport.swift. */
export const STAGE_TIMEOUTS_MS = {
  locate: 6000,
  connect: 8000,
  services: 4000,
  characteristics: 4000,
  subscribe: 4000,
  reply: 4000,
} as const;

export class StageTimeout extends Error {
  constructor(readonly stage: string) {
    super(`Timed out ${stage}.`);
    this.name = 'StageTimeout';
  }
}

export function withTimeout<T>(p: Promise<T>, ms: number, stage: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const t = setTimeout(() => reject(new StageTimeout(stage)), ms);
    p.then((v) => { clearTimeout(t); resolve(v); }, (e) => { clearTimeout(t); reject(e); });
  });
}

/**
 * Wraps a transport so that scans and runs share one global serial queue: only one Bluetooth
 * operation is in flight at a time. A failing operation never blocks the next.
 */
export class QueuedTransport implements BleTransport {
  private tail: Promise<unknown> = Promise.resolve();
  constructor(private readonly inner: BleTransport) {}

  private enqueue<T>(fn: () => Promise<T>): Promise<T> {
    const result = this.tail.then(fn, fn);
    this.tail = result.catch(() => undefined);
    return result;
  }

  isPoweredOn() { return this.inner.isPoweredOn(); }
  scan(seconds: number) { return this.enqueue(() => this.inner.scan(seconds)); }
  run(id: string, payload: Uint8Array, hooks: RunHooks) { return this.enqueue(() => this.inner.run(id, payload, hooks)); }
  close() { return this.inner.close?.() ?? Promise.resolve(); }
}
