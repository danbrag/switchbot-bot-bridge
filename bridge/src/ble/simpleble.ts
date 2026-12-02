import { Adapter, Peripheral } from 'simplejsble';
import { BleTransport, NOTIFY_CHAR, RunResult, RunTimings, SERVICE, ScanResult, WRITE_CHAR } from './transport';

const hex = (b: Uint8Array) => Buffer.from(b).toString('hex');
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

/** Spike safety: this spike may only ever send the INFO query. */
const INFO = Buffer.from([0x57, 0x02]);

export class SimpleBleTransport implements BleTransport {
  private adapter?: Adapter;
  private seen = new Map<string, Peripheral>();

  private async getAdapter(): Promise<Adapter> {
    if (this.adapter) return this.adapter;
    if (!(await Adapter.bluetoothEnabled())) throw new Error('Bluetooth is not enabled');
    const list = await Adapter.getAdapters();
    if (!list.length) throw new Error('No Bluetooth adapter');
    this.adapter = list[0];
    return this.adapter;
  }

  async scan(seconds: number): Promise<ScanResult[]> {
    const a = await this.getAdapter();
    this.seen.clear();
    await a.scanFor(seconds * 1000);
    const out: ScanResult[] = [];
    for (const p of a.scanGetResults()) {
      const serviceData: Record<string, string> = {};
      for (const s of p.services()) if (s.data.length) serviceData[s.uuid.toLowerCase()] = hex(s.data);
      this.seen.set(p.address() || p.identifier(), p);
      out.push({ id: p.address() || p.identifier(), name: p.identifier(), rssi: p.rssi() ?? -127, serviceData });
    }
    return out;
  }

  async run(id: string, payload: Uint8Array): Promise<RunResult> {
    const t0 = Date.now();
    const timings: RunTimings = { totalMs: 0 };
    if (!INFO.equals(Buffer.from(payload))) {
      return { fault: 'refused: spike only permits INFO (57 02)', timings };
    }
    const p = this.seen.get(id);
    if (!p) return { fault: 'unknown peripheral (scan first)', timings };
    let fault: string | undefined;
    let packet: Uint8Array | undefined;
    try {
      let t = Date.now();
      await p.connect();
      timings.connectMs = Date.now() - t;

      t = Date.now();
      const svc = p.services().find((s) => s.uuid.toLowerCase() === SERVICE);
      const wc = svc?.characteristics.find((c) => c.uuid.toLowerCase() === WRITE_CHAR);
      const nc = svc?.characteristics.find((c) => c.uuid.toLowerCase() === NOTIFY_CHAR);
      timings.discoverMs = Date.now() - t;
      if (!svc || !wc || !nc) throw new Error('Bot service/characteristics not found');

      const reply = new Promise<Uint8Array>((res, rej) => {
        const to = setTimeout(() => rej(new Error('timeout waiting for notification (4s)')), 4000);
        t = Date.now();
        p.notify(SERVICE, NOTIFY_CHAR, (v) => { clearTimeout(to); res(new Uint8Array(v)); })
          .then(() => { timings.subscribeMs = Date.now() - t; }, (e) => { clearTimeout(to); rej(e); });
      });
      reply.catch(() => {});
      await sleep(300); // let subscription settle
      const tw = Date.now();
      if (wc.capabilities.includes('writeRequest')) await p.writeRequest(SERVICE, WRITE_CHAR, INFO);
      else await p.writeCommand(SERVICE, WRITE_CHAR, INFO);
      timings.writeMs = Date.now() - tw;
      const tr = Date.now();
      packet = await reply;
      timings.replyMs = Date.now() - tr;
      try { await p.unsubscribe(SERVICE, NOTIFY_CHAR); } catch {}
    } catch (e) {
      fault = e instanceof Error ? e.message : String(e);
    } finally {
      const td = Date.now();
      try { if (p.isConnected()) await p.disconnect(); } catch (e) { fault ??= 'disconnect: ' + String(e); }
      timings.disconnectMs = Date.now() - td;
    }
    timings.totalMs = Date.now() - t0;
    return { packet, fault, timings };
  }

  async close() { try { await this.adapter?.close(); } catch {} }
}
