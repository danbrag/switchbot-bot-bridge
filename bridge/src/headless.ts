// Runs the bridge and Matter without Electron (Linux/Windows service or headless box). Uses the same
// data directory as the packaged Electron app (<appData>/Bot Bridge).
import { homedir } from 'node:os';
import { join } from 'node:path';
import { SimpleBleTransport } from './ble/simpleble';
import { createFileLogger } from './log';
import { Runtime } from './runtime';

function defaultDataDir(): string {
  if (process.env.BOT_BRIDGE_DATA_DIR) return process.env.BOT_BRIDGE_DATA_DIR;
  if (process.platform === 'win32') return join(process.env.APPDATA ?? join(homedir(), 'AppData', 'Roaming'), 'Bot Bridge');
  if (process.platform === 'darwin') return join(homedir(), 'Library', 'Application Support', 'Bot Bridge');
  return join(process.env.XDG_CONFIG_HOME ?? join(homedir(), '.config'), 'Bot Bridge');
}

async function main() {
  const dataDir = defaultDataDir();
  const log = createFileLogger(join(dataDir, 'logs', 'bridge.log'), undefined, true);
  const transport = new SimpleBleTransport();
  log.info(`headless Bot Bridge. data=${dataDir} actuation guard ${transport.infoOnly ? 'ON (info-only)' : 'OFF'}`);
  const runtime = new Runtime({ dataDir, transport, log });
  await runtime.start();

  let stopping = false;
  const stop = async (signal: string) => {
    if (stopping) return;
    stopping = true;
    log.info(`${signal}: stopping`);
    try { await runtime.stop(); } finally { process.exit(0); }
  };
  process.on('SIGTERM', () => void stop('SIGTERM'));
  process.on('SIGINT', () => void stop('SIGINT'));
}

main().catch((e) => { console.error(e instanceof Error ? e.message : String(e)); process.exit(1); });
