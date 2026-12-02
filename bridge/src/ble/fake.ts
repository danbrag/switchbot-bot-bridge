import { PAYLOADS, actionOf } from '../protocol';
import { BleTransport, RunHooks, RunResult, ScanResult } from './transport';

/** Real INFO reply captured from a Bot: battery 100, firmware 6.6, motor 100, mode 0x20. */
export const INFO_FIXTURE = Uint8Array.from(Buffer.from('01644264000000630020000000', 'hex'));

export interface FakeCall {
  id: string;
  payload: string; // hex
  /** True if beforeWrite returned, i.e. a write would have reached the Bot. */
  wrote: boolean;
}

export type FakeResponder = (id: string, payload: Uint8Array, call: FakeCall) => RunResult | Promise<RunResult>;

/**
 * Scriptable fake transport. It never touches Bluetooth. By default every action is
 * acknowledged and INFO returns the real captured fixture.
 */
export class FakeTransport implements BleTransport {
  powered = true;
  scanResults: ScanResult[] = [];
  calls: FakeCall[] = [];
  /** Optional hook awaited after beforeWrite, e.g. to hold a command mid-flight in a test. */
  gate?: () => Promise<void>;
  responder: FakeResponder = (_id, payload) => {
    const a = actionOf(payload);
    return { packet: a === 'info' ? INFO_FIXTURE : Uint8Array.from([0x01, 0x00]), timings: { totalMs: 0 } };
  };

  async isPoweredOn() { return this.powered; }
  async scan(_seconds: number) { return this.scanResults; }

  get writes(): string[] { return this.calls.filter((c) => c.wrote).map((c) => c.payload); }

  async run(id: string, payload: Uint8Array, hooks: RunHooks): Promise<RunResult> {
    const call: FakeCall = { id, payload: Buffer.from(payload).toString('hex'), wrote: false };
    this.calls.push(call);
    try {
      await hooks.beforeWrite();
    } catch (e) {
      return { fault: e instanceof Error ? e.message : String(e), faultKind: 'cancelled', timings: { totalMs: 0 } };
    }
    call.wrote = true;
    if (this.gate) await this.gate();
    return this.responder(id, payload, call);
  }
}

export const ON_HEX = Buffer.from(PAYLOADS.on).toString('hex');
export const OFF_HEX = Buffer.from(PAYLOADS.off).toString('hex');
export const PRESS_HEX = Buffer.from(PAYLOADS.press).toString('hex');
export const INFO_HEX = Buffer.from(PAYLOADS.info).toString('hex');
