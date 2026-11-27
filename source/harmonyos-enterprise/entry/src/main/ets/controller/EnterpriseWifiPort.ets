import { abilityAccessCtrl, bundleManager, Permissions, Want } from '@kit.AbilityKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { wifiManager as mdmWifi } from '@kit.MDMKit';
import { EnterpriseLink, EnterpriseWifiPort as WifiPortContract } from './EnterpriseReconnectProbe';
import { ProbeError, TargetNetwork } from './ReconnectProbe';
import { normalizeDeviceMac } from './NetworkStore';

export class EnterpriseWifiPort implements WifiPortContract {
  private getConfiguredMac: () => string;

  constructor(getConfiguredMac: () => string) {
    this.getConfiguredMac = getConfiguredMac;
  }

  async deniedPermissions(): Promise<string[]> {
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const manager = abilityAccessCtrl.createAtManager();
    const required: Permissions[] = ['ohos.permission.GET_WIFI_INFO', 'ohos.permission.SET_WIFI_INFO',
      'ohos.permission.ENTERPRISE_MANAGE_WIFI', 'ohos.permission.MANAGE_ENTERPRISE_WIFI_CONNECTION'];
    const denied: string[] = [];
    for (const permission of required) {
      if (await manager.checkAccessToken(info.appInfo.accessTokenId, permission) !==
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        denied.push(permission);
      }
    }
    return denied;
  }

  isWifiActive(): boolean { return wifiManager.isWifiActive(); }

  async linkedInfo(): Promise<EnterpriseLink> {
    if (!wifiManager.isConnected()) {
      return { ssid: '', connected: false, macType: -1 };
    }
    const info = await wifiManager.getLinkedInfo();
    return {
      ssid: info.ssid,
      connected: info.connState === wifiManager.ConnState.CONNECTED && wifiManager.isConnected(),
      macType: info.macType
    };
  }

  async disconnectTarget(ssid: string, stillCurrent: () => boolean): Promise<boolean> {
    const link = await this.linkedInfo();
    if (!stillCurrent() || !link.connected || link.ssid !== ssid) {
      return false;
    }
    wifiManager.disconnect();
    return true;
  }

  prepareProfile(target: TargetNetwork): () => void {
    if (target.securityType !== mdmWifi.WifiSecurityType.WIFI_SEC_TYPE_PSK &&
      target.securityType !== mdmWifi.WifiSecurityType.WIFI_SEC_TYPE_SAE) {
      throw new ProbeError('profile-input', '企业 STA 连接支持 WPA/WPA2-PSK 和 WPA3-SAE');
    }
    const bundle = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    const admin: Want = { bundleName: bundle.name, abilityName: 'EnterpriseAdminAbility' };
    let deviceMac: string;
    try { deviceMac = normalizeDeviceMac(this.getConfiguredMac()); } catch (error) {
      throw new ProbeError('profile-input', (error as Error).message);
    }
    const profile: mdmWifi.WifiProfile = {
      ssid: target.ssid,
      preSharedKey: target.password,
      securityType: target.securityType,
      randomMacType: 1,
      randomMacAddr: deviceMac
    };
    // This read uses the same administrator and MDM permission as profile submission.
    if (!mdmWifi.isWifiActiveSync(admin)) {
      throw new ProbeError('wifi', 'Wi-Fi 未开启');
    }
    return (): void => mdmWifi.setWifiProfileSync(admin, profile);
  }
}
