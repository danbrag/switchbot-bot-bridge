// Add Bot logic used by the Electron window. No Electron imports, so it is testable.
import { randomUUID } from 'node:crypto';
import type { BleTransport } from './ble/transport';
import { BotConfig, WakeTap, clampDelay } from './config';
import { MalformedReply, PAYLOADS, decode, firmwareText, parseAdvertisement, rejectionMessage } from './protocol';
import { SharingClient, SharingError, decodeEnrollment } from './sharing';

export interface ScannedBot { address: string; name: string; rssi: number; protected: boolean }

export async function verifyCode(code: string): Promise<{ ok: boolean; message: string }> {
  try {
    const enrollment = decodeEnrollment(code);
    await new SharingClient(enrollment).verify();
    return { ok: true, message: `Code accepted by ${new URL(enrollment.server).host}.` };
  } catch (e) {
    return { ok: false, message: e instanceof SharingError ? e.message : 'The code could not be checked.' };
  }
}

export async function scanBots(transport: BleTransport, seconds = 6): Promise<{ ok: true; bots: ScannedBot[] } | { ok: false; message: string }> {
  try {
    if (!(await transport.isPoweredOn())) return { ok: false, message: 'Bluetooth is turned off, or Bot Bridge has no Bluetooth permission.' };
    const results = await transport.scan(seconds);
    const bots: ScannedBot[] = [];
    for (const r of results) {
      const ad = parseAdvertisement(r.serviceData);
      if (ad) bots.push({ address: r.id, name: r.name || 'Bot', rssi: r.rssi, protected: ad.requiresAuthentication });
    }
    bots.sort((a, b) => b.rssi - a.rssi);
    return { ok: true, bots };
  } catch (e) {
    return { ok: false, message: e instanceof Error ? e.message : 'The Bluetooth scan failed.' };
  }
}

/** Sends the INFO query only. Never moves the Bot. */
export async function testConnection(transport: BleTransport, address: string): Promise<{ ok: boolean; message: string }> {
  const r = await transport.run(address, PAYLOADS.info, { beforeWrite() {} });
  if (r.fault) return { ok: false, message: r.fault };
  if (!r.packet) return { ok: false, message: 'The Bot did not answer.' };
  try {
    const reply = decode(r.packet, 'info');
    if (reply.kind === 'rejected') return { ok: false, message: rejectionMessage(reply.status) };
    const i = reply.info!;
    return { ok: true, message: `Connected. Battery ${i.battery}%, firmware ${firmwareText(i)}. Nothing was pressed.` };
  } catch (e) {
    return { ok: false, message: e instanceof MalformedReply ? e.message : 'Unexpected reply from the Bot.' };
  }
}

export interface SaveInput { code: string; address: string; name: string; wakeTap: WakeTap | string | null; wakeDelay: number }

export function buildBot(input: SaveInput, existing: BotConfig[]): { ok: true; bot: BotConfig } | { ok: false; message: string } {
  let enrollment;
  try { enrollment = decodeEnrollment(input.code); } catch (e) { return { ok: false, message: (e as Error).message }; }
  const name = String(input.name ?? '').trim().slice(0, 40);
  if (!name) return { ok: false, message: 'Enter a name for this Bot.' };
  if (typeof input.address !== 'string' || !input.address) return { ok: false, message: 'Choose a Bot from the scan list.' };
  const dup = existing.some((b) => {
    try { return decodeEnrollment(b.sharingCode).id === enrollment.id; } catch { return false; }
  });
  if (dup) return { ok: false, message: 'This sharing code is already set up in Bot Bridge.' };
  if (existing.some((b) => b.bleAddress === input.address)) return { ok: false, message: 'This Bot is already set up in Bot Bridge.' };
  const tap: WakeTap = input.wakeTap === 'off' || input.wakeTap === 'press' ? input.wakeTap : null;
  return {
    ok: true,
    bot: { id: randomUUID(), name, sharingCode: input.code.trim(), bleAddress: input.address, wake: { tap, delaySec: clampDelay(input.wakeDelay) } },
  };
}
