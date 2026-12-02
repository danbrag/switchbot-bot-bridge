// XDG autostart helpers (Linux). Pure and Electron-free so they can be unit tested.
import { mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

export const AUTOSTART_FILE_NAME = 'bot-bridge.desktop';

/** Quotes a value for the Exec key of a desktop entry: wrap in double quotes, escape " ` $ \. */
export function quoteExecArg(value: string): string {
  return `"${value.replace(/["`$\\]/g, (c) => `\\${c}`)}"`;
}

export function autostartPath(env: Record<string, string | undefined> = process.env, home: string = homedir()): string {
  const base = env.XDG_CONFIG_HOME && env.XDG_CONFIG_HOME.startsWith('/') ? env.XDG_CONFIG_HOME : join(home, '.config');
  return join(base, 'autostart', AUTOSTART_FILE_NAME);
}

export function autostartDesktopEntry(execPath: string, extraArgs: string[] = []): string {
  const exec = [quoteExecArg(execPath), ...extraArgs].join(' ');
  return `[Desktop Entry]\nType=Application\nName=Bot Bridge\nExec=${exec}\nX-GNOME-Autostart-enabled=true\nTerminal=false\n`;
}

/** Writes or removes the autostart file. Returns an error message instead of throwing. */
export function applyLinuxAutostart(enabled: boolean, execPath: string, env: Record<string, string | undefined> = process.env): string | undefined {
  const file = autostartPath(env);
  try {
    if (enabled) {
      mkdirSync(dirname(file), { recursive: true });
      writeFileSync(file, autostartDesktopEntry(execPath, ['--hidden']));
    } else {
      rmSync(file, { force: true });
    }
    return undefined;
  } catch (e) {
    return e instanceof Error ? e.message : String(e);
  }
}
