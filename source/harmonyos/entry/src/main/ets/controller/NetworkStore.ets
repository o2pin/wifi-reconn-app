import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { TargetNetwork } from './ReconnectProbe';

export interface SavedNetwork {
  ssid: string;
  password: string;
  securityType: number;
}

export interface SwitchTarget {
  ssid: string;
  securityType: number;
  timeoutSeconds: number;
}

export function normalizeDeviceMac(input: string): string {
  const mac = input.trim().replace(/-/g, ':').toLowerCase();
  if (!/^([0-9a-f]{2}:){5}[0-9a-f]{2}$/.test(mac) ||
    (parseInt(mac.slice(0, 2), 16) & 1) !== 0 ||
    mac === '00:00:00:00:00:00' || mac === '02:00:00:00:00:00') {
    throw new Error('请输入本机「关于手机 → 状态信息」中的 WLAN MAC 地址');
  }
  return mac;
}

export class NetworkStore {
  private store: preferences.Preferences | undefined = undefined;

  async initialize(context: common.Context): Promise<SavedNetwork[]> {
    this.store = await preferences.getPreferences(context, { name: 'wifi_reconn' });
    return this.readNetworks();
  }

  async save(target: TargetNetwork): Promise<SavedNetwork[]> {
    const store = this.requireStore();
    const saved: SavedNetwork = {
      ssid: target.ssid, password: target.password, securityType: target.securityType
    };
    await store.put('network:' + saved.securityType + ':' + saved.ssid, JSON.stringify(saved));
    await store.flush();
    return this.readNetworks();
  }

  async loadDeviceMac(): Promise<string> {
    return await this.requireStore().get('wlan_device_mac', '') as string;
  }

  async saveDeviceMac(input: string): Promise<string> {
    const mac = normalizeDeviceMac(input);
    const store = this.requireStore();
    await store.put('wlan_device_mac', mac);
    await store.flush();
    return mac;
  }

  async loadP2pInterval(): Promise<number> {
    return await this.requireStore().get('p2p_scan_interval_seconds', 30) as number;
  }

  async saveP2pInterval(seconds: number): Promise<void> {
    const store = this.requireStore();
    await store.put('p2p_scan_interval_seconds', seconds);
    await store.flush();
  }

  async loadSwitchPool(): Promise<SwitchTarget[]> {
    const store = this.requireStore();
    const value = await store.get('switch_pool', '[]') as string;
    const targets = JSON.parse(value) as SwitchTarget[];
    if (targets.some((target: SwitchTarget) => target.timeoutSeconds === undefined)) {
      const legacyTimeout = await store.get('connection_timeout_seconds', 10) as number;
      for (const target of targets) {
        if (target.timeoutSeconds === undefined) {
          target.timeoutSeconds = legacyTimeout;
        }
      }
      await store.put('switch_pool', JSON.stringify(targets));
      await store.flush();
    }
    return targets;
  }

  async saveSwitchPool(targets: SwitchTarget[]): Promise<SwitchTarget[]> {
    for (const target of targets) {
      if (!Number.isInteger(target.timeoutSeconds) ||
        target.timeoutSeconds < 1 || target.timeoutSeconds > 300) {
        throw new Error('连接超时必须是 1–300 秒的整数');
      }
    }
    const ordered: SwitchTarget[] = [];
    for (const target of targets) {
      if (!ordered.some((item: SwitchTarget) =>
        item.ssid === target.ssid && item.securityType === target.securityType)) {
        ordered.push({
          ssid: target.ssid, securityType: target.securityType,
          timeoutSeconds: target.timeoutSeconds
        });
      }
    }
    const store = this.requireStore();
    await store.put('switch_pool', JSON.stringify(ordered));
    await store.flush();
    return ordered;
  }

  private async readNetworks(): Promise<SavedNetwork[]> {
    const values = await this.requireStore().getAll() as Record<string, preferences.ValueType>;
    const networks: SavedNetwork[] = [];
    for (const key of Object.keys(values)) {
      if (key.startsWith('network:')) {
        networks.push(JSON.parse(values[key] as string) as SavedNetwork);
      }
    }
    return networks;
  }

  private requireStore(): preferences.Preferences {
    if (!this.store) { throw new Error('网络配置存储尚未初始化'); }
    return this.store;
  }
}
