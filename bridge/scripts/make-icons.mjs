// Generates the menu-bar template icons (black + alpha) without dependencies.
import { deflateSync, crc32 } from 'node:zlib';
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

function png(size) {
  const ss = 4; // supersampling for anti-aliasing
  const c = size / 2;
  const scale = size / 18;
  const alphaAt = (x, y) => {
    const dx = (x - c) / scale, dy = (y - c) / scale;
    const r = Math.hypot(dx, dy);
    const ring = r <= 7.6 && r >= 5.9;
    const dot = r <= 2.7;
    return ring || dot ? 1 : 0;
  };
  const raw = Buffer.alloc((size * 4 + 1) * size);
  for (let y = 0; y < size; y++) {
    raw[y * (size * 4 + 1)] = 0;
    for (let x = 0; x < size; x++) {
      let a = 0;
      for (let sy = 0; sy < ss; sy++) for (let sx = 0; sx < ss; sx++) a += alphaAt(x + (sx + 0.5) / ss, y + (sy + 0.5) / ss);
      const o = y * (size * 4 + 1) + 1 + x * 4;
      raw[o] = 0; raw[o + 1] = 0; raw[o + 2] = 0; raw[o + 3] = Math.round((a / (ss * ss)) * 255);
    }
  }
  const chunk = (type, data) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type), data]);
    const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(td) >>> 0);
    return Buffer.concat([len, td, crc]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(size, 0); ihdr.writeUInt32BE(size, 4); ihdr[8] = 8; ihdr[9] = 6;
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr), chunk('IDAT', deflateSync(raw)), chunk('IEND', Buffer.alloc(0))]);
}

const dir = join(dirname(fileURLToPath(import.meta.url)), '..', 'assets');
mkdirSync(dir, { recursive: true });
writeFileSync(join(dir, 'trayTemplate.png'), png(18));
writeFileSync(join(dir, 'trayTemplate@2x.png'), png(36));
console.log('wrote tray icons');
