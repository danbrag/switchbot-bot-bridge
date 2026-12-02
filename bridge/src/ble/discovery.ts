import type { Adapter, Peripheral } from 'simplejsble';
import { STAGE_TIMEOUTS_MS } from './transport';

type DiscoveryAdapter = Pick<Adapter, 'retrieveCachedPeripherals' | 'scanFor' | 'scanGetResults'>;

/** Resolve only the saved identity. A cached peripheral still needs a real connection/GATT check. */
export async function locateSavedPeripheral(adapter: DiscoveryAdapter, id: string): Promise<Peripheral | undefined> {
  const matches = (p: Peripheral) => (p.address() || p.identifier()).toLowerCase() === id.toLowerCase();
  try {
    // macOS can restore a CoreBluetooth UUID after process restart without rediscovery.
    // Other backends reject this call as unsupported and fall back to the scan below.
    const cached = (await adapter.retrieveCachedPeripherals([id])).find(matches);
    if (cached) return cached;
  } catch { /* Fall back to discovery, without connecting to or writing any other device. */ }

  // Keep one scan open for the whole window. Repeated short scans can miss advertisements
  // while the backend restarts discovery, even when the Bot is within range.
  await adapter.scanFor(STAGE_TIMEOUTS_MS.locate);
  return adapter.scanGetResults().find(matches);
}
