// Electron main process: tray app. The core (runtime, bridge, matter) never imports Electron.
import { BrowserWindow, IpcMainInvokeEvent, Menu, MenuItemConstructorOptions, Tray, app, ipcMain, nativeImage, powerMonitor, powerSaveBlocker, shell, dialog } from 'electron';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { applyLinuxAutostart } from './autostart';
import QRCode from 'qrcode';
import { buildBot, scanBots, testConnection, verifyCode } from './addbot';
import { SimpleBleTransport } from './ble/simpleble';
import type { BridgeState } from './bridge';
import { createFileLogger } from './log';
import { Runtime } from './runtime';

const selftest = process.argv.includes('--selftest') || process.env.BOT_BRIDGE_SELFTEST === '1';
const dataOverride = process.env.BOT_BRIDGE_DATA_DIR;
if (selftest && !dataOverride) throw new Error('Selftest requires an isolated BOT_BRIDGE_DATA_DIR.');
if (dataOverride) {
  app.setPath('userData', dataOverride);
  app.setPath('logs', join(dataOverride, 'logs'));
}
if (!dataOverride && app.isPackaged) {
  // Pin the packaged data dir to the product name on every platform (macOS already resolves here),
  // so it matches headless.ts. Dev runs keep Electron's default dir.
  const userData = join(app.getPath('appData'), 'Bot Bridge');
  app.setPath('userData', userData);
  if (process.platform !== 'darwin') app.setPath('logs', join(userData, 'logs'));
}
app.setName('Bot Bridge');

const uiDir = join(__dirname, '..', 'ui');
const log = createFileLogger(join(app.getPath('logs'), 'bridge.log'), undefined, selftest);
process.on('uncaughtException', (e) => log.error('uncaughtException', e));
process.on('unhandledRejection', (e) => log.error('unhandledRejection', e));

let runtime: Runtime | undefined;
let tray: Tray | undefined;
let blockerId: number | undefined;
let quitting = false;
let startupError: string | undefined;
const windows = new Map<string, BrowserWindow>();
let lastDockHide = 0;
let dockHideTimer: NodeJS.Timeout | undefined;

function hideDockWhenIdle() {
  clearTimeout(dockHideTimer);
  // macOS ignores a second hide within one second, including a quick close after launch.
  const delay = Math.max(0, 1100 - (Date.now() - lastDockHide));
  const hide = () => {
    if (windows.size) return;
    if (process.platform === 'darwin') app.setActivationPolicy('accessory');
    app.dock?.hide();
    lastDockHide = Date.now();
  };
  if (delay) dockHideTimer = setTimeout(hide, delay);
  else hide();
}

const STATUS_TEXT: Record<BridgeState, string> = {
  ready: 'Ready',
  starting: 'Waking up',
  resyncing: 'Waking up',
  bluetoothOff: 'Bluetooth off',
  suspended: 'Asleep',
};

// ---- windows ---------------------------------------------------------

function openWindow(name: 'dashboard' | 'add-bot' | 'pairing', title: string, width: number, height: number): BrowserWindow {
  const existing = windows.get(name);
  if (existing && !existing.isDestroyed()) { existing.show(); existing.focus(); return existing; }
  const win = new BrowserWindow({
    icon: join(__dirname, '..', 'assets', 'icon.png'),
    width, height, title, minWidth: name === 'dashboard' ? 700 : width, minHeight: name === 'dashboard' ? 600 : height,
    resizable: name === 'dashboard', minimizable: true, maximizable: name === 'dashboard', fullscreenable: false,
    webPreferences: { preload: join(__dirname, 'preload.js'), contextIsolation: true, sandbox: true, nodeIntegration: false },
  });
  win.setMenuBarVisibility(false);
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', (e) => e.preventDefault());
  win.on('closed', () => {
    windows.delete(name);
    if (!windows.size) hideDockWhenIdle();
  });
  windows.set(name, win);
  clearTimeout(dockHideTimer);
  if (process.platform === 'darwin') app.setActivationPolicy('regular');
  void app.dock?.show();
  void win.loadFile(join(uiDir, `${name}.html`));
  app.focus({ steal: true });
  return win;
}

function openDashboard() { return openWindow('dashboard', 'Bot Bridge', 900, 760); }

/** Only our own bundled pages may use the IPC API. */
function trusted(event: IpcMainInvokeEvent): boolean {
  const url = event.senderFrame?.url ?? '';
  return ['dashboard', 'add-bot', 'pairing'].some((name) => url === pathToFileURL(join(uiDir, `${name}.html`)).href);
}

function registerIpc(rt: Runtime) {
  const guard = <A extends unknown[], R>(fn: (...a: A) => Promise<R> | R, denied: R) =>
    async (event: IpcMainInvokeEvent, ...args: A) => (trusted(event) ? fn(...args) : denied);

  ipcMain.handle('dashboard:get', guard(() => ({
    ...rt.bridge.snapshot(), startupError,
    commissioned: rt.matter.commissioned,
    settings: { allowPressing: rt.config.allowPressing, keepAwakeOnPower: rt.config.keepAwakeOnPower, startAtLogin: rt.config.startAtLogin },
    onBattery: powerMonitor.isOnBatteryPower(),
  }), null));
  ipcMain.handle('dashboard:open', guard((name: string) => {
    if (name === 'add-bot') openWindow('add-bot', 'Add Bot', 520, 680);
    else if (name === 'pairing') openWindow('pairing', 'Pair Bot Bridge', 440, 720);
  }, undefined));
  ipcMain.handle('dashboard:test', guard(async (id: string) => {
    const bot = rt.config.bots.find((b) => b.id === id);
    if (!bot) return { ok: false, message: 'That Bot has already been removed.' };
    if (rt.bridge.snapshot().busy) return { ok: false, message: 'Wait for the current operation to finish.' };
    return testConnection(rt.transport, bot.bleAddress);
  }, { ok: false, message: 'Not allowed.' }));
  ipcMain.handle('dashboard:remove', guard(async (id: string) => {
    const bot = rt.config.bots.find((b) => b.id === id);
    if (!bot) return { ok: false, message: 'That Bot has already been removed.' };
    if (rt.bridge.snapshot().busy) return { ok: false, message: 'Wait for the current operation to finish.' };
    const { response } = await dialog.showMessageBox({
      type: 'warning', buttons: ['Remove Bot', 'Cancel'], defaultId: 1, cancelId: 1,
      message: `Remove ${bot.name} from Bot Bridge?`,
      detail: 'This removes its Matter device and saved sharing code from this bridge. Your phone setup and the physical Bot stay intact. Home apps may need you to remove a leftover device tile. You can add the Bot again using its sharing code.',
    });
    if (response !== 0) return { ok: false, message: 'Removal cancelled.' };
    await rt.removeBot(id);
    refreshMenu(rt);
    return { ok: true, message: `${bot.name} removed.` };
  }, { ok: false, message: 'Not allowed.' }));
  ipcMain.handle('dashboard:setting', guard(async (key: string, value: boolean) => {
    if (typeof value !== 'boolean') throw new Error('Invalid setting.');
    if (key === 'allowPressing') await setAllowPressing(rt, value);
    else if (key === 'keepAwakeOnPower') { rt.config.keepAwakeOnPower = value; rt.save(); updateKeepAwake(rt); }
    else if (key === 'startAtLogin') { rt.config.startAtLogin = value; rt.save(); applyLoginItem(rt); }
    else throw new Error('Unknown setting.');
    refreshMenu(rt);
  }, undefined));
  ipcMain.handle('dashboard:logs', guard(() => shell.openPath(app.getPath('logs')), 'Not allowed.'));

  ipcMain.handle('addbot:verify', guard((code: string) => verifyCode(String(code ?? '')), { ok: false, message: 'Not allowed.' }));
  ipcMain.handle('addbot:scan', guard(() => scanBots(rt.transport), { ok: false as const, message: 'Not allowed.' }));
  ipcMain.handle('addbot:test', guard((address: string) => testConnection(rt.transport, String(address ?? '')), { ok: false, message: 'Not allowed.' }));
  ipcMain.handle('addbot:save', guard(async (input: Parameters<typeof buildBot>[0]) => {
    const built = buildBot(input, rt.config.bots);
    if (!built.ok) return built;
    await rt.addBot(built.bot);
    log.info(`Bot added: ${built.bot.name}`);
    return { ok: true, message: `${built.bot.name} was added. Pair Bot Bridge with your home apps if you have not already.` };
  }, { ok: false, message: 'Not allowed.' }));
  ipcMain.handle('pairing:get', guard(async () => {
    const p = rt.matter.pairing();
    const m = p.manualPairingCode;
    return {
      qrDataUrl: await QRCode.toDataURL(p.qrPairingCode, { margin: 1, width: 240, errorCorrectionLevel: 'M' }),
      manualFormatted: m.length === 11 ? `${m.slice(0, 4)}-${m.slice(4, 7)}-${m.slice(7)}` : m,
      commissioned: rt.matter.commissioned,
    };
  }, { qrDataUrl: '', manualFormatted: '', commissioned: false }));
  ipcMain.handle('window:close', (event) => { if (trusted(event)) BrowserWindow.fromWebContents(event.sender)?.close(); });
}

// ---- tray ------------------------------------------------------------

function agoText(ms: number): string {
  return new Date(ms).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
}

function buildMenu(rt: Runtime): Menu {
  const snap = rt.bridge.snapshot();
  const items: MenuItemConstructorOptions[] = [
    { label: 'Open Bot Bridge…', click: () => openDashboard() },
    { label: `Bot Bridge · ${STATUS_TEXT[snap.state]}`, enabled: false },
    { type: 'separator' },
  ];
  if (!snap.bots.length) items.push({ label: 'No Bots yet', enabled: false });
  for (const b of snap.bots) {
    const state = b.onOff === null ? 'state unknown' : b.onOff ? 'On' : 'Off';
    const src = b.stateSource;
    const elsewhere = src && src.kind !== 'bridge' && (!b.lastResult || src.at > b.lastResult.at) ? src : undefined;
    const last = elsewhere
      ? `${elsewhere.kind === 'manual' ? 'set manually' : 'confirmed by another device'} ${agoText(elsewhere.at)}`
      : b.lastResult
      ? (b.lastResult.ok ? `${b.lastResult.direction?.toUpperCase()} OK ${agoText(b.lastResult.at)}` : `failed: ${b.lastResult.message.slice(0, 50)}`)
      : 'no commands yet';
    items.push({ label: `${b.name} · ${state} · ${last}`, enabled: false });
  }
  items.push(
    { type: 'separator' },
    { label: 'Add Bot…', click: () => openWindow('add-bot', 'Add Bot', 520, 680) },
    { label: 'Show pairing code…', click: () => openWindow('pairing', 'Pair Bot Bridge', 440, 720) },
    { type: 'separator' },
    {
      label: 'Allow pressing Bots', type: 'checkbox', checked: rt.config.allowPressing,
      click: (item) => void setAllowPressing(rt, item.checked),
    },
    {
      label: 'Keep awake on power', type: 'checkbox', checked: rt.config.keepAwakeOnPower,
      click: (item) => { rt.config.keepAwakeOnPower = item.checked; rt.save(); updateKeepAwake(rt); },
    },
    {
      label: 'Start at login', type: 'checkbox', checked: rt.config.startAtLogin,
      click: (item) => { rt.config.startAtLogin = item.checked; rt.save(); applyLoginItem(rt); },
    },
    { type: 'separator' },
    { label: 'Open logs', click: () => void shell.openPath(app.getPath('logs')) },
    { label: 'Quit', click: () => app.quit() },
  );
  return Menu.buildFromTemplate(items);
}

let bleTransport: SimpleBleTransport | undefined;

async function setAllowPressing(rt: Runtime, allow: boolean) {
  if (allow) {
    const { response } = await dialog.showMessageBox({
      type: 'warning',
      buttons: ['Allow pressing', 'Cancel'],
      defaultId: 1,
      cancelId: 1,
      message: 'Let Bot Bridge press your Bots?',
      detail: 'Apple Home, Google Home and Alexa will be able to turn your Bots ON and OFF through this Mac. Until then, Bot Bridge only reads battery and firmware.',
    });
    if (response !== 0) { refreshMenu(rt); return; }
  }
  rt.config.allowPressing = allow;
  rt.save();
  if (bleTransport) bleTransport.infoOnly = !allow;
  log.info(`actuation guard: ${allow ? 'OFF (pressing allowed)' : 'ON (info-only)'}`);
  refreshMenu(rt);
}

let menuTimer: NodeJS.Timeout | undefined;
function refreshMenu(rt: Runtime) {
  clearTimeout(menuTimer);
  menuTimer = setTimeout(() => {
    if (!tray) return;
    tray.setContextMenu(buildMenu(rt));
    tray.setToolTip(`Bot Bridge · ${STATUS_TEXT[rt.bridge.state]}`);
  }, 150);
}

// ---- power -----------------------------------------------------------

function updateKeepAwake(rt: Runtime) {
  const want = rt.config.keepAwakeOnPower && !powerMonitor.isOnBatteryPower();
  if (want && blockerId === undefined) {
    blockerId = powerSaveBlocker.start('prevent-app-suspension');
    log.info('keep-awake on (on AC power)');
  } else if (!want && blockerId !== undefined) {
    powerSaveBlocker.stop(blockerId);
    blockerId = undefined;
    log.info('keep-awake off');
  }
}

function applyLoginItem(rt: Runtime) {
  if (selftest || !app.isPackaged) return;
  if (process.platform === 'linux') {
    // setLoginItemSettings is a no-op on Linux; use an XDG autostart entry.
    const err = applyLinuxAutostart(rt.config.startAtLogin, process.env.APPIMAGE ?? process.execPath);
    if (err) log.warn(`could not update autostart entry: ${err}`);
    return;
  }
  app.setLoginItemSettings({ openAtLogin: rt.config.startAtLogin });
}

// ---- lifecycle -------------------------------------------------------

if (!app.requestSingleInstanceLock()) {
  app.exit(0);
} else {
  hideDockWhenIdle();
  app.on('activate', () => { if (runtime && !windows.size) openDashboard(); });
  app.on('second-instance', () => { if (runtime) openDashboard(); });
  app.on('window-all-closed', () => { /* tray app: keep running */ });

  app.whenReady().then(async () => {
    log.info(`Bot Bridge starting. electron ${process.versions.electron} node ${process.versions.node} ${process.arch}`);
    const transport = new SimpleBleTransport();
    bleTransport = transport;
    const dataDir = app.getPath('userData');
    mkdirSync(dataDir, { recursive: true });
    if (selftest) {
      const { Environment, Network, NetworkSimulator } = require('@matter/main') as typeof import('@matter/main');
      Environment.default.set(Network, new NetworkSimulator().addHost(3));
    }
    const rt = new Runtime({ dataDir, transport, log, matterOnline: !selftest });
    runtime = rt;
    if (rt.config.allowPressing) transport.infoOnly = false;
    log.info(`actuation guard: ${transport.infoOnly ? 'ON (info-only)' : 'OFF (pressing allowed)'}`);
    log.info(`config loaded: ${rt.config.bots.length} Bot(s)`);

    const assets = join(__dirname, '..', 'assets');
    // nativeImage only loads .ico on Windows; Linux uses the PNG. The context menu is always set,
    // because tray click events are unreliable under AppIndicator.
    const icon = process.platform === 'darwin' ? nativeImage.createFromPath(join(assets, 'trayTemplate.png'))
      : process.platform === 'win32' ? nativeImage.createFromPath(join(assets, 'icon.ico'))
      : nativeImage.createFromPath(join(assets, 'icon.png')).resize({ width: 24, height: 24 });
    if (process.platform === 'darwin') {
      icon.setTemplateImage(true);
      app.dock?.setIcon(join(__dirname, '..', 'assets', 'icon.png'));
    }
    tray = new Tray(icon);
    log.info('tray created');
    rt.bridge.onChange(() => refreshMenu(rt));
    tray.setContextMenu(buildMenu(rt));

    registerIpc(rt);
    if (!selftest && !process.argv.includes('--hidden') && !app.getLoginItemSettings().wasOpenedAtLogin) openDashboard();
    powerMonitor.on('suspend', () => { log.info('system suspend'); rt.bridge.suspend(); });
    powerMonitor.on('resume', () => { log.info('system resume'); void rt.bridge.resume(); });
    powerMonitor.on('on-ac', () => updateKeepAwake(rt));
    powerMonitor.on('on-battery', () => updateKeepAwake(rt));
    updateKeepAwake(rt);
    applyLoginItem(rt);

    try {
      await rt.start();
      log.info('Matter bridge started');
    } catch (e) {
      startupError = e instanceof Error ? e.message : String(e);
      log.error('startup failed', e);
    }
    refreshMenu(rt);
    if (selftest) void runSelftest(rt).catch((e) => { log.error('SELFTEST failed', e); app.exit(1); });
  });

  app.on('before-quit', (e) => {
    if (quitting || !runtime) return;
    e.preventDefault();
    quitting = true;
    log.info('quitting');
    const fallback = setTimeout(() => app.exit(0), 5000);
    void runtime.stop().catch((err) => log.error('stop failed', err)).finally(() => { clearTimeout(fallback); app.exit(0); });
  });
}

async function runSelftest(rt: Runtime) {
  const dashboard = openDashboard();
  if (dashboard.webContents.isLoading()) await new Promise<void>((resolve) => dashboard.webContents.once('did-finish-load', () => resolve()));
  for (let i = 0; i < 50; i++) {
    if (await dashboard.webContents.executeJavaScript('document.documentElement.dataset.rendered === "1"')) break;
    await new Promise((r) => setTimeout(r, 100));
  }
  const dashboardInfo = await dashboard.webContents.executeJavaScript(`({
    rendered: document.documentElement.dataset.rendered === '1',
    empty: !document.getElementById('empty').hidden,
    state: document.getElementById('status').textContent
  })`);
  if (!dashboardInfo.rendered || !dashboardInfo.empty) throw new Error('Dashboard selftest failed');
  log.info(`SELFTEST dashboard: rendered=${dashboardInfo.rendered} empty=${dashboardInfo.empty} state=${dashboardInfo.state} dock=${app.dock?.isVisible()}`);
  if (process.env.BOT_BRIDGE_SELFTEST_DASHBOARD_SHOT) {
    writeFileSync(process.env.BOT_BRIDGE_SELFTEST_DASHBOARD_SHOT, (await dashboard.webContents.capturePage()).toPNG());
  }
  await new Promise<void>((resolve) => { dashboard.once('closed', () => resolve()); dashboard.close(); });
  for (let i = 0; i < 30 && app.dock?.isVisible(); i++) await new Promise((r) => setTimeout(r, 100));
  if (app.dock?.isVisible()) throw new Error(`Dock remained visible after closing the last window (windows=${windows.size})`);
  log.info('SELFTEST last window closed: dock=false');
  const win = openWindow('pairing', 'Pair Bot Bridge', 440, 720);
  await new Promise<void>((resolve) => win.webContents.once('did-finish-load', () => resolve()));
  for (let i = 0; i < 50; i++) {
    const done = await win.webContents.executeJavaScript('document.documentElement.dataset.rendered === "1"');
    if (done) break;
    await new Promise((r) => setTimeout(r, 100));
  }
  const info = await win.webContents.executeJavaScript(
    `({ rendered: document.documentElement.dataset.rendered === '1', w: document.getElementById('qr').naturalWidth, manual: document.getElementById('manual').textContent.length })`);
  log.info(`SELFTEST pairing window: rendered=${info.rendered} qrImage=${info.w}px manualCodeLength=${info.manual} state=${rt.bridge.state}`);
  const shot = process.env.BOT_BRIDGE_SELFTEST_SHOT;
  if (shot) {
    const img = await win.webContents.capturePage();
    writeFileSync(shot, img.toPNG());
    log.info('SELFTEST screenshot saved');
  }
  const wait = Number(process.env.BOT_BRIDGE_SELFTEST_WAIT_MS ?? 4000);
  setTimeout(() => app.quit(), wait);
}
