import { abortableSleep } from './sequence';
import type { SharedStatus, WatchReply } from './sharing';

/** Reconnectable, read-only subscription. It can never submit a Bot command. */
export async function watchStatus(
  watch: (cursor: string | null, signal: AbortSignal) => Promise<WatchReply | null>,
  signal: AbortSignal,
  receive: (status: SharedStatus) => void,
  sleep = abortableSleep,
): Promise<void> {
  let cursor: string | null = null;
  let retryMs = 1000;
  while (!signal.aborted) {
    let delay = 0;
    try {
      const reply = await watch(cursor, signal);
      if (signal.aborted) return;
      if (reply) {
        cursor = reply.cursor;
        retryMs = 1000;
        receive(reply.status);
      } else {
        // Discover a server upgrade without needing to restart the bridge.
        delay = 60_000;
      }
    } catch {
      if (signal.aborted) return;
      delay = retryMs;
      retryMs = Math.min(retryMs * 2, 30_000);
    }
    if (delay) {
      try { await sleep(delay, signal); } catch { return; }
    }
  }
}
