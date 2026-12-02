// Matter bridge: one ServerNode with an Aggregator and one bridged On/Off Plug-in Unit per Bot.
import { Endpoint, Environment, ServerNode, VendorId } from '@matter/main';
import { BridgedDeviceBasicInformationServer } from '@matter/main/behaviors/bridged-device-basic-information';
import { OnOffServer } from '@matter/main/behaviors/on-off';
import { OnOffPlugInUnitDevice } from '@matter/main/devices/on-off-plug-in-unit';
import { AggregatorEndpoint } from '@matter/main/endpoints/aggregator';
import { hasRemoteActor } from '@matter/main/protocol';
import { Status, StatusResponseError } from '@matter/main/types';
import type { Logger } from './log';
import { nullLogger } from './log';
import type { Direction } from './protocol';

/** What the Matter layer needs from the bridge. */
export interface BotControl {
  /** Throws synchronously if refused. Returns immediately with the actual completion promise. */
  startCommand(botId: string, direction: Direction): Promise<void>;
}

export const TEST_VENDOR_ID = 0xfff1;
export const TEST_PRODUCT_ID = 0x8000;

function failure(e: unknown): StatusResponseError {
  const message = e instanceof Error ? e.message : String(e);
  return new StatusResponseError(message, Status.Failure);
}

/**
 * All Matter controllers receive success on acceptance, without waiting for BLE or the server.
 * Runtime mirrors confirmed bridge state into OnOff separately; acceptance never changes it.
 * Admission failures are returned to the controller. Later failures stay in bridge results/logs.
 */
export function createBotOnOffServer(control: BotControl, log: Logger = nullLogger,
                                     options: { requireRemoteCommand?: boolean } = {}) {
  const requireRemote = options.requireRemoteCommand ?? true;
  // OnOffPlugInUnit requires the Lighting feature of OnOff.
  return class BotOnOffServer extends OnOffServer.with('Lighting') {
    // Only a controller's live command may press the Bot. matter.js also calls on()/off() from its own
    // timers (timed-on expiry, delayed scene transitions); those would press the Bot with nobody asking,
    // possibly long after the request, so they are refused.
    #assertLiveCommand(direction: string) {
      if (requireRemote && !hasRemoteActor(this.context)) {
        log.warn(`Ignored a scheduled ${direction}: only direct controller commands press the Bot.`);
        throw new StatusResponseError('Scheduled ON/OFF is not supported by Bot Bridge', Status.UnsupportedCommand);
      }
    }

    #accept(direction: Direction) {
      this.#assertLiveCommand(direction.toUpperCase());
      const started = Date.now();
      let completion: Promise<void>;
      try { completion = control.startCommand(this.endpoint.id, direction); }
      catch (e) { log.warn(`Matter ${direction.toUpperCase()} refused:`, e); throw failure(e); }
      // Do not retain this Matter transaction/agent across the Bluetooth operation. Runtime's
      // normal state publisher reports the eventual Bot acknowledgment after this transaction ends.
      void completion.catch((e) => log.warn(`Matter ${direction.toUpperCase()} failed after acceptance:`, e));
      log.info(`Matter ${direction.toUpperCase()} accepted; returning success after ${Date.now() - started} ms; Bot confirmation pending`);
    }

    override async on() { this.#accept('on'); }

    override async off() { this.#accept('off'); }

    // Timed ON starts a timer that later turns the Bot off by itself, so it isn't offered.
    override onWithTimedOff(): never {
      throw new StatusResponseError('Timed ON is not supported by Bot Bridge', Status.UnsupportedCommand);
    }
  };
}

export interface MatterBot { id: string; name: string }

export interface MatterBridgeOptions {
  control: BotControl;
  passcode: number;
  discriminator: number;
  /** Stable random identity, never derived from the passcode. */
  uniqueId: string;
  /** Folder for Matter storage. Ignored when `environment` is given. */
  storagePath?: string;
  /** Tests pass an in-memory environment. */
  environment?: Environment;
  port?: number;
  log?: Logger;
  /** Tests that drive on()/off() locally turn this off. Production always requires a live controller command. */
  requireRemoteCommand?: boolean;
}

type BotEndpoint = Endpoint<ReturnType<typeof OnOffPlugInUnitDevice.with<[ReturnType<typeof createBotOnOffServer>, typeof BridgedDeviceBasicInformationServer]>>>;

export interface PairingInfo { qrPairingCode: string; manualPairingCode: string }

export class MatterBridge {
  private node?: ServerNode;
  private aggregator?: Endpoint;
  private readonly endpoints = new Map<string, BotEndpoint>();
  private reachable = false;
  private readonly log: Logger;
  private readonly OnOff;
  private readonly device;

  constructor(private readonly opts: MatterBridgeOptions) {
    this.log = opts.log ?? nullLogger;
    this.OnOff = createBotOnOffServer(opts.control, this.log, { requireRemoteCommand: opts.requireRemoteCommand });
    this.device = OnOffPlugInUnitDevice.with(this.OnOff, BridgedDeviceBasicInformationServer);
  }

  /** Builds the node and its endpoints. Call `start()` to bring it online. */
  async build(bots: MatterBot[]): Promise<void> {
    const environment = this.opts.environment ?? Environment.default;
    if (!this.opts.environment && this.opts.storagePath) {
      environment.vars.set('path.root', this.opts.storagePath);
      environment.vars.set('storage.path', this.opts.storagePath);
    }
    this.node = await ServerNode.create({
      environment,
      id: 'bot-bridge',
      network: this.opts.port ? { port: this.opts.port } : undefined,
      commissioning: { passcode: this.opts.passcode, discriminator: this.opts.discriminator },
      productDescription: { name: 'Bot Bridge', deviceType: AggregatorEndpoint.deviceType },
      basicInformation: {
        vendorName: 'Bot Bridge',
        hardwareVersion: 1,
        hardwareVersionString: '1',
        softwareVersion: 1,
        softwareVersionString: '0.1.0',
        vendorId: VendorId(TEST_VENDOR_ID),
        nodeLabel: 'Bot Bridge',
        productName: 'Matter Bridge',
        productLabel: 'Matter Bridge',
        productId: TEST_PRODUCT_ID,
        serialNumber: `botbridge-${this.opts.discriminator}`,
        uniqueId: this.opts.uniqueId,
      },
    });
    this.aggregator = new Endpoint(AggregatorEndpoint, { id: 'aggregator' });
    await this.node.add(this.aggregator);
    for (const bot of bots) await this.addBot(bot);
  }

  async addBot(bot: MatterBot): Promise<void> {
    if (!this.aggregator || this.endpoints.has(bot.id)) return;
    const endpoint = new Endpoint(this.device, {
      id: bot.id,
      bridgedDeviceBasicInformation: {
        nodeLabel: bot.name,
        productName: 'SwitchBot Bot',
        productLabel: bot.name,
        serialNumber: bot.id.replace(/-/g, '').slice(0, 32),
        uniqueId: `bot-${bot.id.replace(/-/g, '').slice(0, 24)}`,
        reachable: this.reachable,
      },
    });
    await this.aggregator.add(endpoint);
    this.endpoints.set(bot.id, endpoint);
  }

  endpoint(botId: string): BotEndpoint | undefined { return this.endpoints.get(botId); }

  async removeBot(botId: string): Promise<void> {
    const endpoint = this.endpoints.get(botId);
    if (!endpoint) return;
    await endpoint.delete();
    this.endpoints.delete(botId);
  }

  async start(): Promise<void> {
    if (!this.node) throw new Error('Matter node was not built');
    await this.node.start();
    this.log.info('Matter bridge online');
  }

  async stop(): Promise<void> {
    try { await this.node?.close(); } catch (e) { this.log.warn('Matter close failed', e); }
    this.node = undefined;
    this.endpoints.clear();
    this.aggregator = undefined;
  }

  pairing(): PairingInfo {
    if (!this.node) throw new Error('Matter node was not built');
    const { qrPairingCode, manualPairingCode } = this.node.state.commissioning.pairingCodes;
    return { qrPairingCode, manualPairingCode };
  }

  get commissioned(): boolean {
    return !!this.node && this.node.state.commissioning.commissioned;
  }

  /** Bridged endpoints show "No response" in home apps while the bridge is not ready. */
  async setReachable(reachable: boolean): Promise<void> {
    this.reachable = reachable;
    for (const ep of this.endpoints.values()) {
      if (ep.state.bridgedDeviceBasicInformation.reachable !== reachable) {
        await ep.set({ bridgedDeviceBasicInformation: { reachable } });
      }
    }
  }

  /** Publishes the last known state. `null` (unknown) leaves the attribute as it is. */
  async setOnOff(botId: string, onOff: boolean | null): Promise<void> {
    const ep = this.endpoints.get(botId);
    if (!ep || onOff === null) return;
    if (ep.state.onOff.onOff !== onOff) await ep.set({ onOff: { onOff } });
  }
}
