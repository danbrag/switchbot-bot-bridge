// Wires config, BLE, sharing, the bridge and Matter together. No Electron: used by main.ts and headless.ts.
import { join } from 'node:path';
import type { BleTransport } from './ble/transport';
import { QueuedTransport } from './ble/transport';
import { Bridge } from './bridge';
import { BotConfig, BridgeConfig, loadConfig, saveConfig } from './config';
import type { Logger } from './log';
import { MatterBridge } from './matter';
import { SharingClient, decodeEnrollment } from './sharing';

export interface RuntimeOptions {
  dataDir: string;
  transport: BleTransport;
  log: Logger;
  /** Skip bringing the Matter node online (build only). */
  matterOnline?: boolean;
}

export class Runtime {
  readonly config: BridgeConfig;
  readonly transport: QueuedTransport;
  readonly bridge: Bridge;
  readonly matter: MatterBridge;
  private unsubscribe?: () => void;
  private syncing = false;
  private resyncAgain = false;
  private changingBots = false;

  constructor(private readonly opts: RuntimeOptions) {
    this.config = loadConfig(opts.dataDir);
    this.transport = new QueuedTransport(opts.transport);
    this.bridge = new Bridge({
      transport: this.transport,
      makeSharing: (bot) => new SharingClient(decodeEnrollment(bot.sharingCode)),
      log: opts.log,
    });
    this.matter = new MatterBridge({
      control: this.bridge,
      passcode: this.config.matter.passcode,
      discriminator: this.config.matter.discriminator,
      uniqueId: this.config.matter.uniqueId,
      storagePath: join(opts.dataDir, 'matter'),
      log: opts.log,
    });
  }

  async start(): Promise<void> {
    for (const bot of this.config.bots) this.bridge.addBot(bot);
    await this.matter.build(this.config.bots.map((b) => ({ id: b.id, name: b.name })));
    this.unsubscribe = this.bridge.onChange(() => void this.syncMatter());
    if (this.opts.matterOnline !== false) await this.matter.start();
    await this.syncMatter();
    // Not awaited by callers that must stay responsive: start() resolves once Matter is up.
    void this.bridge.start().catch((e) => this.opts.log.error('bridge start failed', e));
  }

  /** Mirrors bridge state into Matter (reachable + OnOff). Coalesces overlapping calls. */
  private async syncMatter(): Promise<void> {
    if (this.syncing) { this.resyncAgain = true; return; }
    this.syncing = true;
    try {
      do {
        this.resyncAgain = false;
        const snap = this.bridge.snapshot();
        for (const b of snap.bots) await this.matter.setOnOff(b.id, b.onOff);
        await this.matter.setReachable(snap.reachable);
      } while (this.resyncAgain);
    } catch (e) {
      this.opts.log.warn('Matter sync failed', e);
    } finally {
      this.syncing = false;
    }
  }

  async addBot(bot: BotConfig): Promise<void> {
    if (this.changingBots) throw new Error('Bot list is being updated. Try again in a moment.');
    if (this.config.bots.some((b) => b.id === bot.id || b.bleAddress === bot.bleAddress)) throw new Error('That Bot is already added.');
    this.changingBots = true;
    try {
      await this.matter.addBot({ id: bot.id, name: bot.name });
      try { saveConfig(this.opts.dataDir, { ...this.config, bots: [...this.config.bots, bot] }); }
      catch (e) { await this.matter.removeBot(bot.id); throw e; }
      this.config.bots.push(bot);
      this.bridge.addBot(bot);
      await this.bridge.refreshAll();
    } finally { this.changingBots = false; }
  }

  async removeBot(botId: string): Promise<void> {
    if (this.changingBots) throw new Error('Bot list is being updated. Try again in a moment.');
    const bot = this.config.bots.find((b) => b.id === botId);
    if (!bot) throw new Error('That Bot has already been removed.');
    this.bridge.beginRemove(botId);
    this.changingBots = true;
    try {
      await this.matter.removeBot(botId);
      const bots = this.config.bots.filter((b) => b.id !== botId);
      try { saveConfig(this.opts.dataDir, { ...this.config, bots }); }
      catch (e) { await this.matter.addBot(bot); throw e; }
      this.config.bots = bots;
      this.bridge.finishRemove(botId);
      this.opts.log.info('Bot removed from bridge');
    } catch (e) {
      this.bridge.cancelRemove(botId);
      throw e;
    } finally { this.changingBots = false; }
  }

  save(): void { saveConfig(this.opts.dataDir, this.config); }

  async stop(): Promise<void> {
    this.unsubscribe?.();
    this.bridge.stop();
    await this.matter.stop();
    await this.transport.close();
  }
}
