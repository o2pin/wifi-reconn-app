import { deviceInfo } from '@kit.BasicServicesKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { abilityAccessCtrl, bundleManager, Permissions } from '@kit.AbilityKit';
import { LinkSnapshot, TargetNetwork, WifiPort } from './ReconnectProbe';

export class HarmonyWifiPort implements WifiPort {
  async deniedPermissions(): Promise<string[]> {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const manager = abilityAccessCtrl.createAtManager();
    const required: Permissions[] = ['ohos.permission.GET_WIFI_INFO',
      'ohos.permission.SET_WIFI_INFO'];
    const denied: string[] = [];
    for (const permission of required) {
      if (await manager.checkAccessToken(info.appInfo.accessTokenId, permission) !==
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        denied.push(permission);
      }
    }
    return denied;
  }

  async linkedInfo(): Promise<LinkSnapshot> {
    const info = await wifiManager.getLinkedInfo();
    return { ssid: info.ssid,
      connected: info.connState === wifiManager.ConnState.CONNECTED && wifiManager.isConnected() };
  }

  isWifiActive(): boolean { return wifiManager.isWifiActive(); }
  isConnected(): boolean { return wifiManager.isConnected(); }
  subscribe(callback: (state: number) => void): void {
    wifiManager.on('wifiConnectionChange', callback);
  }
  unsubscribe(callback: (state: number) => void): void {
    wifiManager.off('wifiConnectionChange', callback);
  }
  addCandidate(target: TargetNetwork): Promise<number> {
    const config: wifiManager.WifiDeviceConfig = {
      ssid: target.ssid, preSharedKey: target.password, securityType: target.securityType
    };
    return wifiManager.addCandidateConfig(config);
  }
  connectCandidate(networkId: number): void { wifiManager.connectToCandidateConfig(networkId); }
  ownsCandidate(target: TargetNetwork, networkId: number): boolean | undefined {
    const configs = wifiManager.getCandidateConfigs();
    let unidentified = false;
    for (const config of configs) {
      const same = config.ssid === target.ssid && config.securityType === target.securityType;
      const id = deviceInfo.sdkApiVersion >= 22 ? config.netId : undefined;
      if (id === networkId) { return same; }
      if (same && (id === undefined || id < 0)) { unidentified = true; }
    }
    // Some older APIs omit netId: a matching SSID by itself cannot identify the old candidate.
    return unidentified ? undefined : false;
  }
  removeCandidate(networkId: number): Promise<void> {
    return wifiManager.removeCandidateConfig(networkId);
  }
}
