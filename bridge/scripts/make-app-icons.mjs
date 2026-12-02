// Run on macOS: exports the shared master to iOS PNG, macOS ICNS and Windows ICO.
import { spawnSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const scripts = dirname(fileURLToPath(import.meta.url));
const root = resolve(scripts, '../..');
const assets = join(root, 'bridge/assets');
const temp = mkdtempSync(join(tmpdir(), 'bot-app-icons-'));
function run(command, args) {
  const result = spawnSync(command, args, { stdio: 'inherit' });
  if (result.error) throw result.error;
  if (result.status !== 0) throw new Error(`${command} failed (${result.status})`);
}

try {
  mkdirSync(assets, { recursive: true });
  run('swift', ['-module-cache-path', join(temp, 'swift-cache'), join(scripts, 'render-app-icons.swift'),
    join(root, 'artwork/app-icon-master.png'),
    join(root, 'ios/BotController/Assets.xcassets/AppIcon.appiconset/BotIcon.png'),
    join(assets, 'icon.png'), temp]);

  // Modern ICNS embeds PNG representations in typed, big-endian chunks.
  const representations = [['icp4', 16], ['icp5', 32], ['icp6', 64], ['ic07', 128],
    ['ic08', 256], ['ic09', 512], ['ic10', 1024], ['ic11', 32], ['ic12', 64],
    ['ic13', 256], ['ic14', 512]];
  const chunks = representations.map(([type, size]) => {
    const png = readFileSync(join(temp, `mac-${size}.png`));
    const header = Buffer.alloc(8);
    header.write(type, 0, 4, 'ascii');
    header.writeUInt32BE(png.length + 8, 4);
    return Buffer.concat([header, png]);
  });
  const icnsHeader = Buffer.alloc(8);
  icnsHeader.write('icns');
  icnsHeader.writeUInt32BE(8 + chunks.reduce((sum, chunk) => sum + chunk.length, 0), 4);
  writeFileSync(join(assets, 'icon.icns'), Buffer.concat([icnsHeader, ...chunks]));

  const sizes = [16, 24, 32, 48, 64, 128, 256];
  const images = sizes.map(size => readFileSync(join(temp, `win-${size}.png`)));
  const header = Buffer.alloc(6 + sizes.length * 16);
  header.writeUInt16LE(1, 2);
  header.writeUInt16LE(sizes.length, 4);
  let offset = header.length;
  images.forEach((png, i) => {
    const entry = 6 + i * 16;
    header[entry] = header[entry + 1] = sizes[i] === 256 ? 0 : sizes[i];
    header.writeUInt16LE(1, entry + 4);
    header.writeUInt16LE(32, entry + 6);
    header.writeUInt32LE(png.length, entry + 8);
    header.writeUInt32LE(offset, entry + 12);
    offset += png.length;
  });
  writeFileSync(join(assets, 'icon.ico'), Buffer.concat([header, ...images]));
  console.log('Exported iPhone PNG, desktop PNG, macOS ICNS and Windows ICO.');
} finally {
  rmSync(temp, { recursive: true, force: true });
}
