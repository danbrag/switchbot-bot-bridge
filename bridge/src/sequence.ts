// Port of CommandCoordinator.sendWithSharedTiming + sendSequence.
// Never retries, never queues. Claim, optional wake tap, ON/OFF, finish.
import type { WakeConfig } from './config';
import { Logger, nullLogger } from './log';
import {
  BotAction, Direction, MalformedReply, PAYLOADS, decode, rejectionMessage,
} from './protocol';
import { SharingApi, SharingError, Lease } from './sharing';
import type { BleTransport, RunResult } from './ble/transport';

export const WAKE_IDLE_MS = 45_000;

export class CommandFailed extends Error {
  constructor(message: string, readonly possibleWrite = false, readonly requestId?: string) {
    super(message);
    this.name = 'CommandFailed';
  }
}

export interface SequenceTarget {
  id: string;
  bleAddress: string;
  wake: WakeConfig;
}

export interface SequenceDeps {
  transport: BleTransport;
  sharing: SharingApi;
  /** True only while the bridge state is `ready`. */
  ready(): boolean;
  /** Wall-clock ms of this bridge's last actuation write to the Bot, if any. */
  lastOwnWriteAt(botId: string): number | undefined;
  recordOwnWrite(botId: string, at: number): void;
  /** Called when the requested ON/OFF (not the wake tap) passes the possible-write boundary. */
  onCommandWrite?(): void;
  /** Cancellable delay: must reject when the signal aborts. */
  sleep(ms: number, signal: AbortSignal): Promise<void>;
  now(): number;
  signal: AbortSignal;
  log?: Logger;
}

export interface SequenceResult {
  direction: Direction;
  requestId: string;
  possibleWrite: boolean;
  wakeSent: boolean;
  finishNotice?: string;
}

export function abortableSleep(ms: number, signal: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal.aborted) { reject(new Error('Cancelled')); return; }
    const t = setTimeout(() => { signal.removeEventListener('abort', onAbort); resolve(); }, ms);
    const onAbort = () => { clearTimeout(t); reject(new Error('Cancelled')); };
    signal.addEventListener('abort', onAbort, { once: true });
  });
}

const CANCELLED = 'Cancelled before the command was sent.';

function describe(e: unknown): string {
  if (e instanceof CommandFailed || e instanceof SharingError || e instanceof MalformedReply) return e.message;
  return e instanceof Error ? e.message : String(e);
}

export async function sendSequence(deps: SequenceDeps, bot: SequenceTarget, action: Direction): Promise<SequenceResult> {
  const log = deps.log ?? nullLogger;
  const started = deps.now();
  const notReady = () => new CommandFailed('Bot Bridge is not ready. The command was not sent.');
  if (deps.signal.aborted) throw new CommandFailed(CANCELLED);
  if (!deps.ready()) throw notReady();

  // 1. Claim the shared reservation. Failure means no Bluetooth at all.
  let lease: Lease;
  try {
    lease = await deps.sharing.claim();
    log.info(`command timing: claim ${deps.now() - started} ms`);
  } catch (e) {
    throw new CommandFailed(describe(e));
  }

  const st = { possibleWrite: false, wakeSent: false, acknowledged: undefined as Direction | undefined };
  let failure: CommandFailed | undefined;

  // One write: every check happens in beforeWrite, right at the Bluetooth write boundary.
  const sendOne = async (act: BotAction, purpose: 'wake' | 'command'): Promise<void> => {
    const result: RunResult = await deps.transport.run(bot.bleAddress, PAYLOADS[act], {
      beforeWrite: () => {
        if (deps.signal.aborted) throw new Error(CANCELLED);
        if (!deps.ready()) throw new Error('Bot Bridge is not ready. The command was not sent.');
        lease.requireCurrent();
        st.possibleWrite = true;
        deps.recordOwnWrite(bot.id, deps.now());
        if (purpose === 'command') deps.onCommandWrite?.();
      },
    });
    const label = purpose === 'wake' ? 'Wake tap: ' : '';
    log.info(`command timing: ${purpose} BLE ${result.timings.totalMs} ms; elapsed ${deps.now() - started} ms`);
    if (result.fault) throw new CommandFailed(label + result.fault, st.possibleWrite, lease.requestId);
    if (!result.packet) throw new CommandFailed(label + 'The Bot did not answer.', st.possibleWrite, lease.requestId);
    let reply;
    try { reply = decode(result.packet, act); } catch (e) { throw new CommandFailed(label + describe(e), st.possibleWrite, lease.requestId); }
    if (reply.kind === 'rejected') throw new CommandFailed(label + rejectionMessage(reply.status), st.possibleWrite, lease.requestId);
    if (purpose === 'command') st.acknowledged = action;
  };

  try {
    // 2. Wake tap, when idle. The server's recent-activity flag covers phones; our own writes are tracked locally.
    const ownLast = deps.lastOwnWriteAt(bot.id);
    const idle = ownLast === undefined || deps.now() - ownLast > WAKE_IDLE_MS;
    if (!lease.recentActivity && bot.wake.tap && idle) {
      await sendOne(bot.wake.tap, 'wake');
      st.wakeSent = true;
      try {
        await deps.sleep(bot.wake.delaySec * 1000, deps.signal);
      } catch {
        throw new CommandFailed('Cancelled after the wake tap.', st.possibleWrite, lease.requestId);
      }
      if (deps.signal.aborted) throw new CommandFailed('Cancelled after the wake tap.', st.possibleWrite, lease.requestId);
    }
    // 3. The requested ON/OFF.
    await sendOne(action, 'command');
  } catch (e) {
    failure = e instanceof CommandFailed ? e : new CommandFailed(describe(e), st.possibleWrite, lease.requestId);
    log.warn('command failed:', failure.message, st.possibleWrite ? '(possible write)' : '(not written)');
  }

  // 4. Finish. Direction only when the requested ON/OFF was acknowledged. A wake tap or failure carries none.
  let finishNotice: string | undefined;
  try {
    await deps.sharing.finish(lease, st.possibleWrite, st.possibleWrite && !failure ? st.acknowledged : undefined);
  } catch {
    finishNotice = 'The server did not confirm release of the shared timing reservation. It will expire.';
    log.warn(finishNotice);
  }

  if (failure) throw new CommandFailed(failure.message, st.possibleWrite, lease.requestId);
  log.info(`command timing: completed ${deps.now() - started} ms; wake=${st.wakeSent}; finish=${finishNotice ? 'unconfirmed' : 'confirmed'}`);
  return { direction: action, requestId: lease.requestId, possibleWrite: st.possibleWrite, wakeSent: st.wakeSent, finishNotice };
}
