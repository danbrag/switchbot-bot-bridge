// Port of BotController/Core/BotProtocol.swift. Pure: no I/O, no Electron.

export type BotAction = 'on' | 'off' | 'press' | 'info';
export type Direction = 'on' | 'off';

export const PAYLOADS: Record<BotAction, Uint8Array> = {
  on: Uint8Array.from([0x57, 0x01, 0x01]),
  off: Uint8Array.from([0x57, 0x01, 0x02]),
  press: Uint8Array.from([0x57, 0x01, 0x00]),
  info: Uint8Array.from([0x57, 0x02]),
};

export const SERVICE = 'cba20d00-224d-11e6-9fb8-0002a5d5c51b';
export const WRITE_CHAR = 'cba20002-224d-11e6-9fb8-0002a5d5c51b';
export const NOTIFY_CHAR = 'cba20003-224d-11e6-9fb8-0002a5d5c51b';

export function directionOf(action: BotAction): Direction | undefined {
  return action === 'on' || action === 'off' ? action : undefined;
}

/** The action a raw payload encodes, or undefined if it is not one of the four known payloads. */
export function actionOf(payload: Uint8Array): BotAction | undefined {
  for (const a of Object.keys(PAYLOADS) as BotAction[]) {
    const p = PAYLOADS[a];
    if (p.length === payload.length && p.every((b, i) => b === payload[i])) return a;
  }
  return undefined;
}

export interface BotInfo {
  battery: number;
  firmwareTenths: number;
  motorStrength: number;
  rawMode: number;
}

export const firmwareText = (i: BotInfo) => `${Math.floor(i.firmwareTenths / 10)}.${i.firmwareTenths % 10}`;

export type BotReply =
  | { kind: 'acknowledged'; info?: BotInfo }
  | { kind: 'rejected'; status: number };

export class MalformedReply extends Error {
  constructor() {
    super('The Bot sent a reply this app does not understand.');
    this.name = 'MalformedReply';
  }
}

export function decode(packet: Uint8Array, action: BotAction): BotReply {
  if (packet.length === 0 || packet.length > 20) throw new MalformedReply();
  const status = packet[0];
  if (status !== 0x01) {
    // Errors may be status-only or carry the action reply's short payload.
    if (packet.length > 3) throw new MalformedReply();
    return { kind: 'rejected', status };
  }
  if (action === 'info') {
    if (packet.length < 10 || packet[1] > 100 || packet[3] > 100) throw new MalformedReply();
    return {
      kind: 'acknowledged',
      info: { battery: packet[1], firmwareTenths: packet[2], motorStrength: packet[3], rawMode: packet[9] },
    };
  }
  // The vendor documents one running-information byte. Newer examples include two.
  if (packet.length < 2 || packet.length > 3) throw new MalformedReply();
  return { kind: 'acknowledged' };
}

const hexByte = (n: number) => '0x' + n.toString(16).toUpperCase().padStart(2, '0');

export function rejectionMessage(status: number): string {
  switch (status) {
    case 0x03: return 'The Bot reported it was busy.';
    case 0x05: return 'The Bot reported that this command is unsupported.';
    case 0x06: return 'The Bot reported low battery.';
    case 0x07:
    case 0x09:
    case 0x0a: return 'This Bot requires authentication. Password-protected Bots are unsupported.';
    default: return `The Bot rejected the command (status ${hexByte(status)}).`;
  }
}

export interface BotAdvertisement {
  requiresAuthentication: boolean;
  serviceDataUUID: 'FD3D' | '000D';
}

/** Normalises a 16-bit, 32-bit or 128-bit (Bluetooth base) UUID to its 4-hex-digit short form, if it has one. */
function shortUUID(uuid: string): string | undefined {
  const u = uuid.toLowerCase();
  if (/^[0-9a-f]{4}$/.test(u)) return u;
  const m = /^0000([0-9a-f]{4})-0000-1000-8000-00805f9b34fb$/.exec(u);
  if (m) return m[1];
  const m32 = /^0000([0-9a-f]{4})$/.exec(u);
  return m32?.[1];
}

/**
 * Bot advertisement: service data under FD3D (current) or 000D (legacy), 3...8 bytes,
 * with (first byte & 0x7F) === 0x48. `serviceData` maps UUID to hex.
 */
export function parseAdvertisement(serviceData: Record<string, string>): BotAdvertisement | undefined {
  for (const [uuid, hex] of Object.entries(serviceData)) {
    const short = shortUUID(uuid);
    const kind = short === 'fd3d' ? 'FD3D' : short === '000d' ? '000D' : undefined;
    // 000D also appears as the 0000000d 128-bit form handled above; accept "0000000d" too.
    const resolved = kind ?? (uuid.toLowerCase().startsWith('0000000d') ? '000D' : undefined);
    if (!resolved) continue;
    if (!/^([0-9a-f]{2})+$/i.test(hex)) continue;
    const bytes = Buffer.from(hex, 'hex');
    if (bytes.length < 3 || bytes.length > 8 || (bytes[0] & 0x7f) !== 0x48) continue;
    return {
      requiresAuthentication: (bytes[0] & 0x80) !== 0 || (bytes[1] & 0x20) !== 0,
      serviceDataUUID: resolved,
    };
  }
  return undefined;
}

export const isBotAdvert = (serviceData: Record<string, string>) => parseAdvertisement(serviceData) !== undefined;
