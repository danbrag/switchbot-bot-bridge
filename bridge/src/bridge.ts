// Orchestrator and state machine. No Electron.
//
//   starting --(bluetooth on, status synced)--> ready
//   ready --suspend()--> suspended --resume()--> resyncing --(bluetooth on, status synced)--> ready
//   any waiting state --(bluetooth off)--> bluetoothOff --(bluetooth on)--> resyncing
//
// Commands run only in `ready`. Anything requested before sleep or while resyncing is rejected,
// never queued, so a late Matter retransmission can never run after wake.
import type { BleTransport } from './ble/transport';
import type { BotConfig } from './config';
import { Logger, nullLogger } from './log';
import type { Direction } from './protocol';
import { CommandFailed, SequenceDeps, abortableSleep, sendSequence } from './sequence';
import { SharedStatus, SharingApi } from './sharing';
import { watchStatus } from './watch';

export type BridgeState = 'starting' | 'ready' | 'suspended' | 'resyncing' | 'bluetoothOff';

export interface LastResult {
  ok: boolean;
  message: string;
  direction?: Direction;
  at: number;
}

/** Where the newest known ON/OFF came from. `bridge` is this bridge's own acknowledged command. */
export interface StateSource {
  kind: 'bridge' | 'otherDevice' | 'manual';
  direction: Direction;
  at: number;
}

export interface BotSnapshot {
  id: string;
  name: string;
  /** null = unknown. */
  onOff: boolean | null;
  stateSource?: StateSource;
  lastResult?: LastResult;
  pendingDirection?: Direction;
  /** Server clock (ms) of the last time the bridge heard from the server for this Bot. */
  serverReachable: boolean;
}

export interface BridgeSnapshot {
  state: BridgeState;
  reachable: boolean;
  busy: boolean;
  bots: BotSnapshot[];
}

export interface BridgeOptions {
  transport: BleTransport;
  makeSharing(bot: BotConfig): SharingApi;
  now?: () => number;
  log?: Logger;
  sleep?: (ms: number, signal: AbortSignal) => Promise<void>;
  refreshMs?: number;
  presenceMs?: number;
  bluetoothPollMs?: number;
  /** false in tests: they drive refresh and presence by hand. */
  startTimers?: boolean;
  startWatching?: boolean;
}

interface Runtime {
  config: BotConfig;
  sharing: SharingApi;
  status?: SharedStatus;
  ownAck?: { direction: Direction; at: number; requestId: string };
  lastOwnWriteAt?: number;
  /** request id of this bridge's own last finish, to recognise its own confirmation. */
  lastFinishRequestId?: string;
  lastResult?: LastResult;
  pendingDirection?: Direction;
  serverReachable: boolean;
  watchController?: AbortController;
}

interface InFlight {
  controller: AbortController;
  commandWritten: boolean;
  botId: string;
  direction: Direction;
  completion: Promise<void>;
}

export class Bridge {
  private _state: BridgeState = 'starting';
  private readonly runtimes = new Map<string, Runtime>();
  private readonly inflight = new Set<InFlight>();
  private readonly listeners = new Set<() => void>();
  private readonly removing = new Set<string>();
  private generation = 0;
  private timers: ReturnType<typeof setInterval>[] = [];
  private readonly now: () => number;
  private readonly log: Logger;
  private readonly sleep: (ms: number, signal: AbortSignal) => Promise<void>;

  constructor(private readonly opts: BridgeOptions) {
    this.now = opts.now ?? Date.now;
    this.log = opts.log ?? nullLogger;
    this.sleep = opts.sleep ?? abortableSleep;
  }

  get state(): BridgeState { return this._state; }

  onChange(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private emit() {
    for (const l of this.listeners) {
      try { l(); } catch (e) { this.log.error('listener failed', e); }
    }
  }

  private setState(next: BridgeState) {
    if (this._state === next) return;
    this.log.info(`state ${this._state} -> ${next}`);
    this._state = next;
    this.emit();
  }

  addBot(config: BotConfig): void {
    if (this.runtimes.has(config.id)) return;
    const rt: Runtime = { config, sharing: this.opts.makeSharing(config), serverReachable: false };
    this.runtimes.set(config.id, rt);
    if (this._state === 'ready') this.startWatch(rt);
    this.emit();
  }

  /** Block admission before asynchronous endpoint deletion. Never interrupt a physical command. */
  beginRemove(botId: string): void {
    if (!this.runtimes.has(botId)) throw new Error('That Bot has already been removed.');
    if (this.inflight.size) throw new Error('Wait for the current Bot command to finish before removing a Bot.');
    this.removing.add(botId);
    this.emit();
  }

  finishRemove(botId: string): void {
    this.runtimes.get(botId)?.watchController?.abort();
    this.runtimes.delete(botId);
    this.removing.delete(botId);
    this.emit();
  }

  cancelRemove(botId: string): void { this.removing.delete(botId); this.emit(); }

  /** Newest of server last_confirmed, server manual state and this bridge's own acknowledged command. */
  private newestState(rt: Runtime): StateSource | undefined {
    const candidates: StateSource[] = [];
    const s = rt.status;
    if (s?.lastConfirmed) {
      const own = s.lastConfirmed.requestId === rt.lastFinishRequestId;
      candidates.push({ kind: own ? 'bridge' : 'otherDevice', at: s.lastConfirmed.recordedMs, direction: s.lastConfirmed.direction });
    }
    if (s?.manual) candidates.push({ kind: 'manual', at: s.manual.recordedMs, direction: s.manual.direction });
    if (rt.ownAck) candidates.push({ kind: 'bridge', at: rt.ownAck.at, direction: rt.ownAck.direction });
    if (!candidates.length) return undefined;
    candidates.sort((a, b) => b.at - a.at);
    return candidates[0];
  }

  snapshot(): BridgeSnapshot {
    return {
      state: this._state,
      reachable: this._state === 'ready',
      busy: this.inflight.size > 0 || this.removing.size > 0,
      bots: [...this.runtimes.values()].map((rt) => ({
        id: rt.config.id,
        name: rt.config.name,
        onOff: (() => { const n = this.newestState(rt); return n ? n.direction === 'on' : null; })(),
        stateSource: this.newestState(rt),
        lastResult: rt.lastResult,
        pendingDirection: rt.pendingDirection,
        serverReachable: rt.serverReachable,
      })),
    };
  }

  /** The request id of this bridge's last finish for a Bot (for ignoring its own confirmation). */
  lastFinishRequestId(botId: string): string | undefined {
    return this.runtimes.get(botId)?.lastFinishRequestId;
  }

  /** True if the server's last confirmation for the Bot is another device's, not this bridge's. */
  confirmationIsFromElsewhere(botId: string): boolean {
    const rt = this.runtimes.get(botId);
    const c = rt?.status?.lastConfirmed;
    return !!c && c.requestId !== rt?.lastFinishRequestId;
  }

  // ---- lifecycle -------------------------------------------------------

  async start(): Promise<void> {
    await this.resync('starting');
  }

  /** The machine is going to sleep (or locked down). Stop accepting work immediately. */
  suspend(): void {
    this.generation++;
    this.stopTimers();
    this.cancelUnwritten();
    this.setState('suspended');
  }

  /** The machine woke up. Stay not-ready until Bluetooth is on and status is re-synced. */
  async resume(): Promise<void> {
    // Also cancel here: a missed suspend event must not let a stale command run.
    this.cancelUnwritten();
    await this.resync('resyncing');
  }

  stop(): void {
    this.generation++;
    this.stopTimers();
    this.cancelUnwritten();
  }

  /** Cancels every in-flight command whose ON/OFF write has not happened yet. A written command finishes. */
  private cancelUnwritten() {
    for (const c of this.inflight) if (!c.commandWritten) c.controller.abort();
  }

  private async resync(initial: 'starting' | 'resyncing'): Promise<void> {
    const gen = ++this.generation;
    this.stopTimers();
    this.setState(initial);
    // Bluetooth is only needed once there is a Bot to talk to.
    while (this.runtimes.size > 0 && !(await this.opts.transport.isPoweredOn())) {
      if (gen !== this.generation) return;
      this.setState('bluetoothOff');
      await new Promise<void>((r) => setTimeout(r, this.opts.bluetoothPollMs ?? 2000));
      if (gen !== this.generation) return;
    }
    if (gen !== this.generation) return;
    this.setState('resyncing');
    await this.refreshAll();
    if (gen !== this.generation) return;
    this.setState('ready');
    this.startTimers();
    for (const rt of this.runtimes.values()) this.startWatch(rt);
    void this.sendPresence();
  }

  // ---- timers: status every 30 s, presence every 60 s -------------------

  private startTimers() {
    this.stopTimers();
    if (this.opts.startTimers === false) return;
    const t1 = setInterval(() => void this.tick(), this.opts.refreshMs ?? 30_000);
    const t2 = setInterval(() => void this.sendPresence(), this.opts.presenceMs ?? 60_000);
    t1.unref?.();
    t2.unref?.();
    this.timers = [t1, t2];
  }

  private stopTimers() {
    for (const rt of this.runtimes.values()) {
      rt.watchController?.abort();
      rt.watchController = undefined;
    }
    for (const t of this.timers) clearInterval(t);
    this.timers = [];
  }

  /** Periodic work: notice Bluetooth going off, refresh status. */
  async tick(): Promise<void> {
    if (this._state !== 'ready') return;
    if (this.runtimes.size > 0 && !(await this.opts.transport.isPoweredOn())) {
      this.log.warn('Bluetooth turned off');
      void this.resync('resyncing');
      return;
    }
    await this.refreshAll();
  }

  async refreshAll(): Promise<void> {
    await Promise.all([...this.runtimes.values()].map((rt) => this.refresh(rt)));
    this.emit();
  }

  private async refresh(rt: Runtime): Promise<void> {
    try {
      const status = await rt.sharing.status();
      if (this.runtimes.get(rt.config.id) !== rt) return;
      this.applyStatus(rt, status);
      rt.serverReachable = true;
    } catch (e) {
      rt.serverReachable = false;
      this.log.warn(`status refresh failed for ${rt.config.name}:`, e instanceof Error ? e.message : String(e));
    }
  }

  private applyStatus(rt: Runtime, incoming: SharedStatus): void {
    const old = rt.status;
    // Poll and watch responses may cross in transit. Never regress known state.
    const manual = !old?.manual || (incoming.manual && incoming.manual.recordedMs >= old.manual.recordedMs)
      ? incoming.manual : old.manual;
    const lastConfirmed = !old?.lastConfirmed || (incoming.lastConfirmed && incoming.lastConfirmed.recordedMs >= old.lastConfirmed.recordedMs)
      ? incoming.lastConfirmed : old.lastConfirmed;
    rt.status = { manual, lastConfirmed, bridgeSeenMs: Math.max(old?.bridgeSeenMs ?? 0, incoming.bridgeSeenMs ?? 0) || null };
  }

  private startWatch(rt: Runtime): void {
    if (!(this.opts.startWatching ?? this.opts.startTimers !== false) || !rt.sharing.watch || rt.watchController) return;
    const controller = new AbortController();
    rt.watchController = controller;
    void watchStatus(rt.sharing.watch.bind(rt.sharing), controller.signal, (status) => {
      if (this._state !== 'ready' || this.runtimes.get(rt.config.id) !== rt) return;
      this.applyStatus(rt, status);
      rt.serverReachable = true;
      this.emit();
    }).catch(() => this.log.warn('State subscription stopped; periodic refresh remains active.'));
  }

  async sendPresence(): Promise<void> {
    if (this._state !== 'ready') return;
    await Promise.all([...this.runtimes.values()].map((rt) => rt.sharing.presence().catch(() => undefined)));
  }

  // ---- commands --------------------------------------------------------

  async command(botId: string, direction: Direction): Promise<void> {
    return this.startCommand(botId, direction);
  }

  /** Synchronously admits and starts a command; the promise tracks actual completion, not acceptance. */
  startCommand(botId: string, direction: Direction): Promise<void> {
    const rt = this.runtimes.get(botId);
    if (!rt) throw new CommandFailed('That Bot is not set up in Bot Bridge.');
    if (this.removing.size) throw new CommandFailed('A Bot is being removed. Try again in a moment.');
    if (this._state !== 'ready') throw new CommandFailed(this.notReadyMessage());
    if (this.inflight.size > 0) {
      const same = [...this.inflight].find((c) => c.botId === botId && c.direction === direction);
      if (same) {
        this.log.info(`${rt.config.name}: ${direction.toUpperCase()} already running; duplicate accepted without another write`);
        return same.completion;
      }
      throw new CommandFailed('Another Bot command is still running. Try again in a moment.');
    }

    // Schedule the work on the next microtask so its completion is available before listeners
    // run. This reserves one active operation; no second command is queued behind it.
    const ctx: InFlight = { controller: new AbortController(), commandWritten: false, botId, direction,
      completion: Promise.resolve().then(() => this.runCommand(rt, direction, ctx)) };
    this.inflight.add(ctx);
    rt.pendingDirection = direction;
    this.emit();
    return ctx.completion;
  }

  private async runCommand(rt: Runtime, direction: Direction, ctx: InFlight): Promise<void> {
    const deps: SequenceDeps = {
      transport: this.opts.transport,
      sharing: rt.sharing,
      ready: () => this._state === 'ready',
      lastOwnWriteAt: () => rt.lastOwnWriteAt,
      recordOwnWrite: (_id, at) => { rt.lastOwnWriteAt = at; },
      onCommandWrite: () => { ctx.commandWritten = true; },
      sleep: this.sleep,
      now: this.now,
      signal: ctx.controller.signal,
      log: this.log,
    };
    try {
      const result = await sendSequence(deps, rt.config, direction);
      rt.lastFinishRequestId = result.requestId;
      rt.ownAck = { direction, at: this.now(), requestId: result.requestId };
      rt.lastResult = { ok: true, message: `${direction.toUpperCase()} acknowledged`, direction, at: this.now() };
      this.log.info(`${rt.config.name}: ${direction.toUpperCase()} acknowledged`);
      this.emit();
      void this.refresh(rt).then(() => this.emit());
    } catch (e) {
      const failed = e instanceof CommandFailed ? e : new CommandFailed(e instanceof Error ? e.message : String(e));
      if (failed.requestId) rt.lastFinishRequestId = failed.requestId;
      rt.lastResult = { ok: false, message: failed.message, direction, at: this.now() };
      this.emit();
      throw failed;
    } finally {
      rt.pendingDirection = undefined;
      this.inflight.delete(ctx);
      this.emit();
    }
  }

  private notReadyMessage(): string {
    switch (this._state) {
      case 'bluetoothOff': return 'Bluetooth is turned off on the Bot Bridge computer.';
      case 'suspended': return 'The Bot Bridge computer is asleep.';
      case 'starting':
      case 'resyncing': return 'Bot Bridge is waking up. Try again in a moment.';
      default: return 'Bot Bridge is not ready.';
    }
  }
}
