import { appendFileSync, mkdirSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';

export interface Logger {
  info(...parts: unknown[]): void;
  warn(...parts: unknown[]): void;
  error(...parts: unknown[]): void;
}

/** Removes anything that looks like a sharing code or access token. */
export function redact(text: string): string {
  return text
    .replace(/bot-controller(?:-server)?-v1:[A-Za-z0-9_-]+/g, '[code]')
    .replace(/\b[0-9a-f]{64}\b/gi, '[token]')
    .replace(/(Bearer\s+)\S+/gi, '$1[token]');
}

const text = (parts: unknown[]) =>
  redact(parts.map((p) => (typeof p === 'string' ? p : p instanceof Error ? (p.stack ?? p.message) : JSON.stringify(p))).join(' '));

export const MAX_LOG_BYTES = 1024 * 1024;

export function createFileLogger(path: string, maxBytes = MAX_LOG_BYTES, echo = false): Logger {
  mkdirSync(dirname(path), { recursive: true });
  const write = (level: string, parts: unknown[]) => {
    const line = `${new Date().toISOString()} ${level} ${text(parts)}\n`;
    try {
      let size = 0;
      try { size = statSync(path).size; } catch { /* new file */ }
      if (size + line.length > maxBytes) {
        try { renameSync(path, `${path}.1`); } catch { /* ignore */ }
        writeFileSync(path, '', { mode: 0o600 });
      }
      appendFileSync(path, line, { mode: 0o600 });
    } catch { /* logging must never throw */ }
    if (echo) process.stdout.write(line);
  };
  return {
    info: (...p) => write('INFO', p),
    warn: (...p) => write('WARN', p),
    error: (...p) => write('ERROR', p),
  };
}

export const nullLogger: Logger = { info() {}, warn() {}, error() {} };
