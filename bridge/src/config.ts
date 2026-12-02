// JSON config in the data folder, owner-only (0600). Contains sharing codes: never log them.
import { randomInt, randomUUID, randomBytes } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

export type WakeTap = 'off' | 'press' | null;

export interface WakeConfig { tap: WakeTap; delaySec: number }

export interface BotConfig {
  id: string;
  name: string;
  sharingCode: string;
  bleAddress: string;
  wake: WakeConfig;
}

export interface BridgeConfig {
  bots: BotConfig[];
  keepAwakeOnPower: boolean;
  startAtLogin: boolean;
  /** Off until the user turns on "Allow pressing Bots". While off, only INFO reaches a Bot. */
  allowPressing: boolean;
  matter: { passcode: number; discriminator: number; uniqueId: string };
}

const INVALID_PASSCODES = new Set([
  0, 11111111, 22222222, 33333333, 44444444, 55555555, 66666666, 77777777, 88888888, 99999999, 12345678, 87654321,
]);

export function generatePasscode(): number {
  for (;;) {
    const n = randomInt(1, 99999999);
    if (!INVALID_PASSCODES.has(n)) return n;
  }
}

export const generateDiscriminator = () => randomInt(0, 4096);

/** Random bridge identity, independent of the pairing secrets. */
export const generateUniqueId = () => `botbridge-${randomBytes(8).toString('hex')}`;

export function defaultConfig(): BridgeConfig {
  return {
    bots: [],
    keepAwakeOnPower: true,
    startAtLogin: true,
    allowPressing: false,
    matter: { passcode: generatePasscode(), discriminator: generateDiscriminator(), uniqueId: generateUniqueId() },
  };
}

export const clampDelay = (n: unknown): number => {
  const v = typeof n === 'number' && Number.isFinite(n) ? Math.round(n) : 4;
  return Math.min(10, Math.max(1, v));
};

function normalizeBot(raw: unknown): BotConfig | undefined {
  if (typeof raw !== 'object' || raw === null) return undefined;
  const b = raw as Record<string, unknown>;
  if (typeof b.name !== 'string' || typeof b.sharingCode !== 'string' || typeof b.bleAddress !== 'string') return undefined;
  const wake = (b.wake ?? {}) as Record<string, unknown>;
  const tap: WakeTap = wake.tap === 'off' || wake.tap === 'press' ? wake.tap : null;
  return {
    id: typeof b.id === 'string' && b.id ? b.id : randomUUID(),
    name: b.name,
    sharingCode: b.sharingCode,
    bleAddress: b.bleAddress,
    wake: { tap, delaySec: clampDelay(wake.delaySec) },
  };
}

export function configPath(dataDir: string): string {
  return join(dataDir, 'config.json');
}

/** Loads the config, creating (and saving) a fresh one on first run or if the file is unusable. */
export function loadConfig(dataDir: string): BridgeConfig {
  const path = configPath(dataDir);
  const fresh = defaultConfig();
  let raw: Record<string, unknown> | undefined;
  if (existsSync(path)) {
    try { raw = JSON.parse(readFileSync(path, 'utf8')) as Record<string, unknown>; } catch { raw = undefined; }
  }
  if (!raw || typeof raw !== 'object') {
    saveConfig(dataDir, fresh);
    return fresh;
  }
  const m = (raw.matter ?? {}) as Record<string, unknown>;
  const passcodeOk = typeof m.passcode === 'number' && m.passcode >= 1 && m.passcode <= 99999998 && !INVALID_PASSCODES.has(m.passcode);
  const discOk = typeof m.discriminator === 'number' && Number.isInteger(m.discriminator) && m.discriminator >= 0 && m.discriminator <= 4095;
  const config: BridgeConfig = {
    bots: (Array.isArray(raw.bots) ? raw.bots : []).map(normalizeBot).filter((b): b is BotConfig => !!b),
    keepAwakeOnPower: typeof raw.keepAwakeOnPower === 'boolean' ? raw.keepAwakeOnPower : true,
    startAtLogin: typeof raw.startAtLogin === 'boolean' ? raw.startAtLogin : true,
    allowPressing: raw.allowPressing === true,
    matter: {
      passcode: passcodeOk ? (m.passcode as number) : fresh.matter.passcode,
      discriminator: discOk ? (m.discriminator as number) : fresh.matter.discriminator,
      uniqueId: typeof m.uniqueId === 'string' && /^botbridge-[0-9a-f]{16}$/.test(m.uniqueId) ? m.uniqueId : fresh.matter.uniqueId,
    },
  };
  // Persist any value that had to be generated or repaired, so the bridge keeps one identity.
  if (passcodeOk === false || discOk === false || config.matter.uniqueId !== m.uniqueId) saveConfig(dataDir, config);
  return config;
}

export function saveConfig(dataDir: string, config: BridgeConfig): void {
  mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const path = configPath(dataDir);
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, JSON.stringify(config, null, 2) + '\n', { mode: 0o600 });
  chmodSync(tmp, 0o600);
  renameSync(tmp, path);
}
