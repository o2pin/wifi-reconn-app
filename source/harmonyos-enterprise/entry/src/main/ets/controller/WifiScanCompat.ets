import { deviceInfo } from '@kit.BasicServicesKit';
import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { wifiManager } from '@kit.ConnectivityKit';

export class WifiScanCompat {
  async ensurePermissions(context: common.UIAbilityContext): Promise<boolean> {
    if (deviceInfo.sdkApiVersion >= 21) { return true; }
    const manager = abilityAccessCtrl.createAtManager();
    const info = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
    const permissions: Permissions[] = ['ohos.permission.LOCATION',
      'ohos.permission.APPROXIMATELY_LOCATION'];
    let granted = true;
    for (const permission of permissions) {
      if (await manager.checkAccessToken(info.appInfo.accessTokenId, permission) !==
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) { granted = false; }
    }
    if (granted) { return true; }
    const result = await manager.requestPermissionsFromUser(context, permissions);
    return result.authResults.length === permissions.length &&
      result.authResults.every((status: number) => status === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED);
  }

  startScan(): void {
    if (deviceInfo.sdkApiVersion >= 21) {
      wifiManager.startScan();
    } else {
      // Deprecated, but this is the public active-scan API on HarmonyOS 5/API 12–20.
      wifiManager.scan();
    }
  }
}
