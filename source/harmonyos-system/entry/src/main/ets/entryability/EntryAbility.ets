import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { staLoop } from '../controller/StaLoop';

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | undefined = undefined;

  onWindowStageCreate(stage: window.WindowStage): void {
    this.mainWindow = stage.getMainWindowSync();
    stage.loadContent('pages/Index');
  }

  onForeground(): void {
    staLoop.setForeground(true);
    this.mainWindow?.setWindowKeepScreenOn(true).catch(() => {});
  }

  onBackground(): void {
    staLoop.setForeground(false);
    this.mainWindow?.setWindowKeepScreenOn(false).catch(() => {});
  }

  onDestroy(): void { staLoop.setForeground(false); }
}
