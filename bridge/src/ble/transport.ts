export interface ScanResult {
  id: string;
  name: string;
  rssi: number;
  /** Advertised service data keyed by lowercase service UUID, hex-encoded. */
  serviceData: Record<string, string>;
}

export interface RunTimings {
  connectMs?: number;
  discoverMs?: number;
  subscribeMs?: number;
  writeMs?: number;
  replyMs?: number;
  disconnectMs?: number;
  totalMs: number;
}

export interface RunResult {
  packet?: Uint8Array;
  fault?: string;
  timings: RunTimings;
}

export interface BleTransport {
  scan(seconds: number): Promise<ScanResult[]>;
  run(id: string, payload: Uint8Array): Promise<RunResult>;
}

export const SERVICE = 'cba20d00-224d-11e6-9fb8-0002a5d5c51b';
export const WRITE_CHAR = 'cba20002-224d-11e6-9fb8-0002a5d5c51b';
export const NOTIFY_CHAR = 'cba20003-224d-11e6-9fb8-0002a5d5c51b';

/** Bot advertisement: service data under FD3D (or 000D) with (first byte & 0x7F) === 0x48. */
export function isBotAdvert(serviceData: Record<string, string>): boolean {
  for (const [uuid, hex] of Object.entries(serviceData)) {
    const u = uuid.toLowerCase();
    if (!(u.includes('fd3d') || u.startsWith('0000000d') || u === '000d')) continue;
    if (hex.length >= 2 && (parseInt(hex.slice(0, 2), 16) & 0x7f) === 0x48) return true;
  }
  return false;
}

export function decodeInfo(p: Uint8Array) {
  if (p.length < 10 || p[0] !== 0x01) return undefined;
  return { battery: p[1], firmware: p[2] / 10, motorStrength: p[3], rawMode: p[9] };
}
