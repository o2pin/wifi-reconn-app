import { UIAbility, Want, AbilityConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BusinessError, systemDateTime } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { parseLaunchCommand } from '../controller/LaunchCommand';
import { deliverLaunch } from '../controller/LaunchInbox';
import { USE_DEVICE_MAC } from '../controller/WifiProbeFactory';

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | undefined = undefined;

  onCreate(want: Want, _launch: AbilityConstant.LaunchParam): void {
    AppStorage.setOrCreate('wifiReconnForeground', false);
    this.handleWant(want);
  }

  onNewWant(want: Want, _launch: AbilityConstant.LaunchParam): void {
    this.handleWant(want);
  }

  private handleWant(want: Want): void {
    const receivedAt = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
    try {
      const command = parseLaunchCommand(want.parameters);
      if (command) {
        command.receivedAt = receivedAt;
        deliverLaunch({ command: command, error: '' });
      }
    } catch (error) {
      // The parser returns fixed messages; never log Want/config or platform error payloads.
      const message = (error as Error).message;
      const rawId = want.parameters?.requestId;
      const requestId = typeof rawId === 'string' ? JSON.stringify(rawId) : '""';
      const prefix = USE_DEVICE_MAC ? 'bundle=' + this.context.abilityInfo.bundleName + ' ' : '';
      hilog.warn(0x0001, 'WifiReconnCmd',
        '%{public}srequestId=%{public}s phase=rejected code=INVALID_PARAMETERS reason=%{public}s', prefix, requestId, message);
      deliverLaunch({ error: message });
    }
  }

  onForeground(): void {
    this.setKeepScreenOn(true);
    AppStorage.setOrCreate('wifiReconnForeground', true);
  }

  onBackground(): void {
    this.setKeepScreenOn(false);
    AppStorage.setOrCreate('wifiReconnForeground', false);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.mainWindow = windowStage.getMainWindowSync();
    windowStage.loadContent('pages/Index');
  }

  onWindowStageDestroy(): void {
    this.mainWindow = undefined;
  }

  private setKeepScreenOn(enabled: boolean): void {
    if (!this.mainWindow) { return; }
    this.mainWindow.setWindowKeepScreenOn(enabled).then(() => {
      hilog.info(0x0001, 'WifiReconn', '窗口常亮设置成功：%{public}s', enabled.toString());
    }).catch((error: BusinessError) => {
      hilog.error(0x0001, 'WifiReconn', '窗口常亮设置失败：%{public}s，code=%{public}d',
        enabled.toString(), error.code);
    });
  }
}
