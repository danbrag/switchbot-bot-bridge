// Client for the sharing (coordination) server. Port of SharedBotAPI in
// BotController/Core/SharedBotCoordination.swift. No Electron, fetch is injectable.
import type { Direction } from './protocol';

export interface Enrollment {
  server: string;
  id: string;
  token: string;
}

export type SharingErrorKind = 'invalid' | 'rejected' | 'busy' | 'expired' | 'unavailable';

const MESSAGES: Record<SharingErrorKind, string> = {
  invalid: 'Enter a complete sharing code. It starts with bot-controller-v1.',
  rejected: 'The coordination server rejected the access token for this shared Bot.',
  busy: 'Another phone may be using this Bot. Wait for its request to finish.',
  expired: 'The shared command reservation expired before the Bluetooth write.',
  unavailable: 'The shared timing server is unavailable.',
};

export class SharingError extends Error {
  constructor(readonly kind: SharingErrorKind, message?: string) {
    super(message ?? MESSAGES[kind]);
    this.name = 'SharingError';
  }
}

const PREFIX = 'bot-controller-v1:';
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** HTTPS only. A bare host means HTTPS. Returns the normalised origin plus path, no trailing slash. */
export function normalizeServer(value: string): string {
  const trimmed = value.trim();
  const raw = trimmed.includes('://') ? trimmed : `https://${trimmed}`;
  let url: URL;
  try { url = new URL(raw); } catch { throw new SharingError('invalid'); }
  if (url.protocol !== 'https:' || !url.hostname || url.username || url.password || url.search || url.hash) {
    throw new SharingError('invalid', 'Enter an HTTPS address for the sharing server.');
  }
  return (url.origin + url.pathname).replace(/\/+$/, '');
}

export function decodeEnrollment(code: string): Enrollment {
  const input = code.trim();
  if (!input.startsWith(PREFIX) || input.length > 4096) throw new SharingError('invalid');
  const body = input.slice(PREFIX.length);
  if (!/^[A-Za-z0-9_-]+$/.test(body)) throw new SharingError('invalid');
  let parsed: unknown;
  try { parsed = JSON.parse(Buffer.from(body, 'base64url').toString('utf8')); } catch { throw new SharingError('invalid'); }
  if (typeof parsed !== 'object' || parsed === null) throw new SharingError('invalid');
  const { server, id, token } = parsed as Record<string, unknown>;
  if (typeof server !== 'string' || typeof id !== 'string' || typeof token !== 'string') throw new SharingError('invalid');
  const normalized = normalizeServer(server);
  const cleanToken = token.trim().toLowerCase();
  if (!UUID_RE.test(id) || !/^[0-9a-f]{64}$/.test(cleanToken)) throw new SharingError('invalid');
  return { server: normalized, id: id.toLowerCase(), token: cleanToken };
}

export interface Lease {
  readonly requestId: string;
  readonly recentActivity: boolean;
  /** Monotonic milliseconds (same clock as the client's `clock`). */
  readonly deadline: number;
  /** Throws SharingError('expired') when less than one second of the lease remains. */
  requireCurrent(): void;
}

export interface Confirmation { direction: Direction; recordedMs: number; requestId: string }
export interface ManualState { id: string; direction: Direction; recordedMs: number }
export interface SharedStatus {
  manual: ManualState | null;
  lastConfirmed: Confirmation | null;
  bridgeSeenMs: number | null;
}
export interface WatchReply { cursor: string; status: SharedStatus }

/** What the sequence and the bridge need from the server. Faked in tests. */
export interface SharingApi {
  verify(): Promise<void>;
  claim(): Promise<Lease>;
  finish(lease: Lease, possibleWrite: boolean, direction?: Direction): Promise<void>;
  status(): Promise<SharedStatus>;
  presence(): Promise<void>;
  /** null means an older server without the watch endpoint. */
  watch?(cursor: string | null, signal: AbortSignal): Promise<WatchReply | null>;
}

export interface FetchResponse { status: number; text(): Promise<string> }
export type FetchLike = (url: string, init: {
  method: string;
  headers: Record<string, string>;
  body: string;
  redirect: 'error';
  signal?: AbortSignal;
}) => Promise<FetchResponse>;

export interface SharingOptions {
  fetch?: FetchLike;
  /** Monotonic clock in ms. */
  clock?: () => number;
  timeoutMs?: number;
}

const isDirection = (v: unknown): v is Direction => v === 'on' || v === 'off';
const isNum = (v: unknown): v is number => typeof v === 'number' && Number.isFinite(v);

export class SharingClient implements SharingApi {
  private readonly doFetch: FetchLike;
  private readonly clock: () => number;
  private readonly timeoutMs: number;

  constructor(readonly enrollment: Enrollment, options: SharingOptions = {}) {
    this.doFetch = options.fetch ?? ((url, init) => fetch(url, init));
    this.clock = options.clock ?? (() => performance.now());
    this.timeoutMs = options.timeoutMs ?? 4000;
  }

  private async post(op: string, body: unknown, expected: number, signal?: AbortSignal): Promise<string> {
    const url = `${this.enrollment.server}/v1/bots/${this.enrollment.id}/${op}`;
    let res: FetchResponse;
    let text: string;
    try {
      res = await this.doFetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${this.enrollment.token}` },
        body: JSON.stringify(body),
        redirect: 'error',
        signal: signal ? AbortSignal.any([signal, AbortSignal.timeout(25_000)]) : AbortSignal.timeout(this.timeoutMs),
      });
      text = await res.text();
    } catch {
      throw new SharingError('unavailable');
    }
    if (text.length > 4096) throw new SharingError('unavailable');
    if (res.status === expected) return text;
    if (op === 'watch' && res.status === 404) return '';
    if (res.status === 401 || res.status === 403) throw new SharingError('rejected');
    if (res.status === 409) throw new SharingError(op === 'claim' ? 'busy' : 'expired');
    throw new SharingError('unavailable');
  }

  async verify(): Promise<void> {
    await this.post('verify', {}, 204);
  }

  async claim(): Promise<Lease> {
    const requestId = crypto.randomUUID();
    const started = this.clock();
    const text = await this.post('claim', { request_id: requestId }, 200);
    let parsed: { lease_ms?: unknown; recent_activity?: unknown };
    try { parsed = JSON.parse(text); } catch { throw new SharingError('unavailable'); }
    const leaseMs = parsed.lease_ms;
    if (!isNum(leaseMs) || leaseMs < 1 || leaseMs > 90_000 || typeof parsed.recent_activity !== 'boolean') {
      throw new SharingError('unavailable');
    }
    // Local monotonic time from before the request: time in transit can only shorten the lease.
    const deadline = started + leaseMs;
    const clock = this.clock;
    return {
      requestId,
      recentActivity: parsed.recent_activity,
      deadline,
      requireCurrent() {
        if (!(clock() < deadline - 1000)) throw new SharingError('expired');
      },
    };
  }

  async finish(lease: Lease, possibleWrite: boolean, direction?: Direction): Promise<void> {
    const body: Record<string, unknown> = { request_id: lease.requestId, possible_write: possibleWrite };
    if (possibleWrite && direction) body.direction = direction;
    await this.post('finish', body, 204);
  }

  async status(): Promise<SharedStatus> {
    const text = await this.post('status', {}, 200);
    return this.parseStatus(text);
  }

  async watch(cursor: string | null, signal: AbortSignal): Promise<WatchReply | null> {
    const text = await this.post('watch', { cursor }, 200, signal);
    if (!text) return null;
    let parsed: { cursor?: unknown };
    try { parsed = JSON.parse(text); } catch { throw new SharingError('unavailable'); }
    if (!parsed || typeof parsed.cursor !== 'string' || !/^[0-9a-f]{64}$/.test(parsed.cursor)) {
      throw new SharingError('unavailable');
    }
    return { cursor: parsed.cursor, status: this.parseStatus(text) };
  }

  private parseStatus(text: string): SharedStatus {
    let p: Record<string, unknown>;
    try {
      const v = JSON.parse(text);
      if (typeof v !== 'object' || v === null) throw new Error();
      p = v as Record<string, unknown>;
    } catch { throw new SharingError('unavailable'); }
    // Servers older than 0.5.0 omit the confirmation and presence fields.
    const m = p.manual_state as Record<string, unknown> | null | undefined;
    const manual: ManualState | null = m && typeof m.id === 'string' && isDirection(m.direction) && isNum(m.recorded_ms)
      ? { id: m.id, direction: m.direction, recordedMs: m.recorded_ms } : null;
    const c = p.last_confirmed as Record<string, unknown> | null | undefined;
    const lastConfirmed: Confirmation | null = c && isDirection(c.direction) && isNum(c.recorded_ms) && typeof c.request_id === 'string'
      ? { direction: c.direction, recordedMs: c.recorded_ms, requestId: c.request_id } : null;
    return { manual, lastConfirmed, bridgeSeenMs: isNum(p.bridge_seen_ms) ? p.bridge_seen_ms : null };
  }

  async presence(): Promise<void> {
    await this.post('presence', {}, 204);
  }
}
