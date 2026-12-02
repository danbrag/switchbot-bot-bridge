import { app } from 'electron';
import { appendFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { SimpleBleTransport } from './ble/simpleble';
import { decode, isBotAdvert } from './protocol';

const logPath = process.env.BRIDGE_LOG || join(app.getPath('temp'), 'bot-bridge-spike.log');
writeFileSync(logPath, '');
function log(...a: unknown[]) {
  const line = a.map((x) => (typeof x === 'string' ? x : JSON.stringify(x))).join(' ');
  console.log(line);
  appendFileSync(logPath, line + '\n');
}
const hex = (b: Uint8Array) => Buffer.from(b).toString('hex');

async function main() {
  log('electron', process.versions.electron, 'node', process.versions.node, process.arch, 'log', logPath);
  const t = new SimpleBleTransport();
  log('scanning 6s...');
  const all = await t.scan(6);
  log(`seen ${all.length} peripherals`);
  const bots = all.filter((r) => isBotAdvert(r.serviceData)).sort((a, b) => b.rssi - a.rssi);
  for (const b of bots) log('BOT', { id: b.id, name: b.name, rssi: b.rssi, serviceData: b.serviceData });
  if (!bots.length) { log('RESULT no bots found'); await t.close(); return 2; }
  const best = bots[0];
  log('connecting to strongest', best.id, best.rssi);
  const r = await t.run(best.id, Uint8Array.from([0x57, 0x02]), { beforeWrite() {} });
  log('timings', r.timings);
  if (r.fault) log('FAULT', r.fault);
  if (r.packet) {
    log('RAW', hex(r.packet));
    try { log('DECODED', decode(r.packet, 'info')); } catch { log('DECODED unparsed'); }
  }
  await t.close();
  log(r.packet && !r.fault ? 'RESULT PASS' : 'RESULT FAIL');
  return r.packet && !r.fault ? 0 : 1;
}

app.whenReady().then(async () => {
  let code = 1;
  const guard = setTimeout(() => { log('RESULT FAIL global timeout 90s (permission prompt pending?)'); app.exit(3); }, 90000);
  try { code = await main(); } catch (e) { log('ERROR', e instanceof Error ? e.stack : String(e)); }
  clearTimeout(guard);
  app.exit(code);
});
