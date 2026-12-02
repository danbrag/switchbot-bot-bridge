import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, it } from 'node:test';
import { applyLinuxAutostart, autostartDesktopEntry, autostartPath, quoteExecArg } from './autostart';

describe('Linux autostart', () => {
  it('quotes and escapes the Exec path', () => {
    assert.equal(quoteExecArg('/opt/Bot Bridge/bot-bridge'), '"/opt/Bot Bridge/bot-bridge"');
    assert.equal(quoteExecArg('/a"b`c$d\\e'), '"/a\\"b\\`c\\$d\\\\e"');
  });
  it('builds the desktop entry', () => {
    assert.equal(
      autostartDesktopEntry('/x/y', ['--hidden']),
      '[Desktop Entry]\nType=Application\nName=Bot Bridge\nExec="/x/y" --hidden\nX-GNOME-Autostart-enabled=true\nTerminal=false\n',
    );
  });
  it('honours XDG_CONFIG_HOME and falls back to ~/.config', () => {
    assert.equal(autostartPath({ XDG_CONFIG_HOME: '/cfg' }, '/home/u'), '/cfg/autostart/bot-bridge.desktop');
    assert.equal(autostartPath({}, '/home/u'), '/home/u/.config/autostart/bot-bridge.desktop');
    assert.equal(autostartPath({ XDG_CONFIG_HOME: 'relative' }, '/home/u'), '/home/u/.config/autostart/bot-bridge.desktop');
  });
  it('writes and removes the file, creating the directory', () => {
    const dir = mkdtempSync(join(tmpdir(), 'bb-autostart-'));
    try {
      const env = { XDG_CONFIG_HOME: dir };
      assert.equal(applyLinuxAutostart(true, '/x/Bot Bridge.AppImage', env), undefined);
      const file = autostartPath(env);
      assert.match(readFileSync(file, 'utf8'), /Exec="\/x\/Bot Bridge\.AppImage" --hidden/);
      assert.equal(applyLinuxAutostart(false, '/x', env), undefined);
      assert.equal(existsSync(file), false);
      assert.equal(applyLinuxAutostart(false, '/x', env), undefined);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });
  it('returns an error message instead of throwing', () => {
    assert.equal(typeof applyLinuxAutostart(true, '/x', { XDG_CONFIG_HOME: '/dev/null/nope' }), 'string');
  });
});
