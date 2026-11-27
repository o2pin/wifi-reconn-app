import { wifiManager } from '@kit.ConnectivityKit';
import { abilityAccessCtrl, bundleManager, Permissions } from '@kit.AbilityKit';
import { P2pPort, P2pEvent, P2pRadioState } from './P2pScanController';

// Platform numbers stay here; the controller uses shared operation/state semantics.
export class HarmonyP2pPort implements P2pPort {
  private listener: ((event: P2pEvent) => void) | undefined = undefined;
  private wifiSubscribed: boolean = false;
  private p2pSubscribed: boolean = false;
  private discoverySubscribed: boolean = false;

  private wifiCallback = (raw: number): void => {
    let state: P2pRadioState = 'unknown';
    if (raw === 0) { state = 'off'; }
    else if (raw === 1) { state = 'on'; }
    else if (raw === 2) { state = 'starting'; }
    else if (raw === 3) { state = 'stopping'; }
    this.listener?.({ kind: 'wifi', state, raw });
  };
  private p2pCallback = (raw: number): void => {
    let state: P2pRadioState = 'unknown';
    if (raw === 1) { state = 'idle'; }
    else if (raw === 2) { state = 'starting'; }
    else if (raw === 3) { state = 'on'; }
    else if (raw === 4) { state = 'stopping'; }
    else if (raw === 5) { state = 'off'; }
    this.listener?.({ kind: 'p2p', state, raw });
  };
  private discoveryCallback = (raw: number): void => {
    // Discovery events are not a snapshot of the P2P service switch.
    this.listener?.({ kind: 'discovery', state: 'unknown', raw });
  };

  supported(): boolean {
    return canIUse('SystemCapability.Communication.WiFi.P2P');
  }

  async deniedPermissions(): Promise<string[]> {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const manager = abilityAccessCtrl.createAtManager();
    const permission: Permissions = 'ohos.permission.GET_WIFI_INFO';
    const granted = await manager.checkAccessToken(info.appInfo.accessTokenId, permission);
    return granted === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED ? [] : [permission];
  }

  isWifiActive(): boolean { return wifiManager.isWifiActive(); }

  subscribe(listener: (event: P2pEvent) => void): void {
    this.listener = listener;
    try {
      if (!this.wifiSubscribed) {
        wifiManager.on('wifiStateChange', this.wifiCallback);
        this.wifiSubscribed = true;
      }
      if (!this.p2pSubscribed) {
        wifiManager.on('p2pStateChange', this.p2pCallback);
        this.p2pSubscribed = true;
      }
      if (!this.discoverySubscribed) {
        wifiManager.on('p2pDiscoveryChange', this.discoveryCallback);
        this.discoverySubscribed = true;
      }
    } catch (error) {
      this.unsubscribe();
      throw error as Error;
    }
  }

  unsubscribe(): void {
    this.listener = undefined;
    let failure: Error | undefined = undefined;
    if (this.wifiSubscribed) {
      try {
        wifiManager.off('wifiStateChange', this.wifiCallback);
        this.wifiSubscribed = false;
      } catch (error) { failure = error as Error; }
    }
    if (this.p2pSubscribed) {
      try {
        wifiManager.off('p2pStateChange', this.p2pCallback);
        this.p2pSubscribed = false;
      } catch (error) { failure = error as Error; }
    }
    if (this.discoverySubscribed) {
      try {
        wifiManager.off('p2pDiscoveryChange', this.discoveryCallback);
        this.discoverySubscribed = false;
      } catch (error) { failure = error as Error; }
    }
    if (failure) { throw failure; }
  }

  async discover(): Promise<void> { wifiManager.startDiscoverDevices(); }
  async stopDiscovery(): Promise<void> { wifiManager.stopDiscoverDevices(); }
}
