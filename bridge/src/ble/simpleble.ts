import type { Adapter, Peripheral } from 'simplejsble';
import { MalformedReply, NOTIFY_CHAR, PAYLOADS, SERVICE, WRITE_CHAR, actionOf, decode } from '../protocol';
import {
  BleTransport, FaultKind, RunHooks, RunResult, RunTimings, STAGE_TIMEOUTS_MS, ScanResult, StageTimeout,
  withTimeout,
} from './transport';

const hex = (b: Uint8Array) => Buffer.from(b).toString('hex');
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

/**
 * SAFETY GUARD. Unless BOT_BRIDGE_ALLOW_ACTUATION=1, only the INFO query (57 02) may ever be sent.
 * ON, OFF and PRESS are refused before any Bluetooth traffic happens.
 */
export function actuationGuardOn(env: Record<string, string | undefined> = process.env): boolean {
  return env.BOT_BRIDGE_ALLOW_ACTUATION !== '1';
}

const INFO = PAYLOADS.info;
const isInfoPayload = (p: Uint8Array) => p.length === INFO.length && p.every((b, i) => b === INFO[i]);

class Abort extends Error {
  constructor(readonly kind: FaultKind, message: string) { super(message); }
}

export interface SimpleBleOptions {
  /** Defaults to the environment guard: ON unless BOT_BRIDGE_ALLOW_ACTUATION=1. */
  infoOnly?: boolean;
}

export class SimpleBleTransport implements BleTransport {
  infoOnly: boolean;
  private adapter?: Adapter;
  private seen = new Map<string, Peripheral>();

  constructor(options: SimpleBleOptions = {}) {
    this.infoOnly = options.infoOnly ?? actuationGuardOn();
  }

  // Loaded lazily so tests and tooling that never touch Bluetooth do not load the native module.
  private lib(): typeof import('simplejsble') {
    return require('simplejsble') as typeof import('simplejsble');
  }

  async isPoweredOn(): Promise<boolean> {
    try { return await this.lib().Adapter.bluetoothEnabled(); } catch { return false; }
  }

  private async getAdapter(): Promise<Adapter> {
    if (this.adapter) return this.adapter;
    const { Adapter } = this.lib();
    if (!(await Adapter.bluetoothEnabled())) throw new Abort('radio', 'Bluetooth is turned off.');
    const list = await Adapter.getAdapters();
    if (!list.length) throw new Abort('radio', 'No Bluetooth adapter was found.');
    this.adapter = list[0];
    return this.adapter;
  }

  private remember(p: Peripheral): ScanResult {
    const serviceData: Record<string, string> = {};
    for (const s of p.services()) if (s.data.length) serviceData[s.uuid.toLowerCase()] = hex(s.data);
    const id = p.address() || p.identifier();
    this.seen.set(id, p);
    return { id, name: p.identifier(), rssi: p.rssi() ?? -127, serviceData };
  }

  async scan(seconds: number): Promise<ScanResult[]> {
    const a = await this.getAdapter();
    this.seen.clear();
    await a.scanFor(seconds * 1000);
    return a.scanGetResults().map((p) => this.remember(p));
  }

  /** Finds the saved Bot, scanning for up to the locate limit if it has not been seen yet. */
  private async locate(id: string): Promise<Peripheral> {
    const known = this.seen.get(id);
    if (known) return known;
    const a = await this.getAdapter();
    const deadline = Date.now() + STAGE_TIMEOUTS_MS.locate;
    while (Date.now() < deadline) {
      await a.scanFor(1000);
      for (const p of a.scanGetResults()) this.remember(p);
      const found = this.seen.get(id);
      if (found) return found;
    }
    throw new Abort('unreachable', 'The saved Bot was not found nearby.');
  }

  async run(id: string, payload: Uint8Array, hooks: RunHooks): Promise<RunResult> {
    const t0 = Date.now();
    const timings: RunTimings = { totalMs: 0 };
    const guarded = (): RunResult | undefined => this.infoOnly && !isInfoPayload(payload)
      ? { fault: 'Refused: this Bot Bridge build is in info-only mode (BOT_BRIDGE_ALLOW_ACTUATION is not 1).',
          faultKind: 'refused', timings }
      : undefined;
    const refused = guarded();
    if (refused) return refused;
    const action = actionOf(payload);
    if (!action) return { fault: 'Refused: unknown payload.', faultKind: 'refused', timings };

    let p: Peripheral | undefined;
    let fault: string | undefined;
    let faultKind: FaultKind | undefined;
    let packet: Uint8Array | undefined;
    let malformed: Uint8Array | undefined;
    try {
      let t = Date.now();
      p = await this.locate(id);
      timings.locateMs = Date.now() - t;

      t = Date.now();
      await withTimeout(p.connect(), STAGE_TIMEOUTS_MS.connect, 'connecting to the Bot');
      timings.connectMs = Date.now() - t;

      t = Date.now();
      const svc = p.services().find((s) => s.uuid.toLowerCase() === SERVICE);
      const wc = svc?.characteristics.find((c) => c.uuid.toLowerCase() === WRITE_CHAR);
      const nc = svc?.characteristics.find((c) => c.uuid.toLowerCase() === NOTIFY_CHAR);
      timings.discoverMs = Date.now() - t;
      if (!svc || !wc || !nc) throw new Abort('incompatible', 'This device does not look like a SwitchBot Bot.');

      let resolveReply!: (v: Uint8Array) => void;
      const reply = new Promise<Uint8Array>((res) => { resolveReply = res; });
      t = Date.now();
      const peripheral = p;
      await withTimeout(peripheral.notify(SERVICE, NOTIFY_CHAR, (v) => {
        const bytes = new Uint8Array(v);
        try { decode(bytes, action); resolveReply(bytes); } catch { malformed = bytes.slice(0, 20); }
      }), STAGE_TIMEOUTS_MS.subscribe, 'subscribing to Bot notifications');
      timings.subscribeMs = Date.now() - t;

      // The possible-write boundary. Anything thrown here means nothing was written.
      try { await hooks.beforeWrite(); } catch (e) {
        throw new Abort('cancelled', e instanceof Error ? e.message : 'Cancelled before the write.');
      }
      // Re-check the guard after the hook, immediately before the write.
      const again = guarded();
      if (again) throw new Abort('refused', again.fault ?? 'Refused.');

      const tw = Date.now();
      if (wc.capabilities.includes('writeRequest')) await withTimeout(peripheral.writeRequest(SERVICE, WRITE_CHAR, payload), STAGE_TIMEOUTS_MS.reply, 'waiting for the Bot to accept the write');
      else await withTimeout(peripheral.writeCommand(SERVICE, WRITE_CHAR, payload), STAGE_TIMEOUTS_MS.reply, 'waiting for the Bot to accept the write');
      timings.writeMs = Date.now() - tw;
      const tr = Date.now();
      const remaining = Math.max(500, STAGE_TIMEOUTS_MS.reply - (Date.now() - tw));
      packet = await withTimeout(reply, remaining, 'waiting for the Bot’s acknowledgment');
      timings.replyMs = Date.now() - tr;
      try { await peripheral.unsubscribe(SERVICE, NOTIFY_CHAR); } catch { /* disconnecting anyway */ }
    } catch (e) {
      if (e instanceof Abort) { fault = e.message; faultKind = e.kind; }
      else if (e instanceof StageTimeout) {
        const m = malformed as Uint8Array | undefined;
        if (m && e.stage.includes('acknowledgment')) { fault = new MalformedReply().message; faultKind = 'malformed'; packet = m; }
        else { fault = e.message; faultKind = 'timeout'; }
      } else { fault = e instanceof Error ? e.message : String(e); faultKind = 'bluetooth'; }
    } finally {
      const td = Date.now();
      try { if (p?.isConnected()) await withTimeout(p.disconnect(), 3000, 'disconnecting'); } catch { /* best effort */ }
      timings.disconnectMs = Date.now() - td;
    }
    timings.totalMs = Date.now() - t0;
    return { packet, fault, faultKind, timings };
  }

  async close(): Promise<void> {
    try { await this.adapter?.close(); } catch { /* ignore */ }
    this.adapter = undefined;
    await sleep(0);
  }
}
