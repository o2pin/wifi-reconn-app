import { UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { staLoop, Target } from '../controller/StaLoop';

interface StartRequest {
  id: string;
  target: Target;
  owned: boolean;
}

function receipt(id: string, result: string): void {
  hilog.info(0x0001, 'WifiSystemCmd', 'request=%{public}s result=%{public}s', id, result);
}

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | undefined = undefined;
  private pending: StartRequest | undefined = undefined;
  private foreground: boolean = false;

  onCreate(want: Want): void { this.command(want); }
  onNewWant(want: Want): void { this.command(want); }

  private command(want: Want): void {
    const id = want.parameters?.requestId;
    if (typeof id !== 'string' || !/^[a-f0-9]{32}$/.test(id)) { return; }
    const action = want.parameters?.action;
    if (action === 'stop') {
      this.clearPending();
      staLoop.stop('电脑已停止');
      receipt(id, 'stopped');
      return;
    }
    if (action === 'stopForeground') {
      const owner = want.parameters?.ownerRequestId;
      if (typeof owner !== 'string' || !/^[a-f0-9]{32}$/.test(owner)) {
        receipt(id, 'invalid');
      } else if (this.pending?.owned && this.pending.id === owner) {
        this.clearPending();
        receipt(id, 'stopped');
      } else {
        receipt(id, staLoop.stop('电脑已停止', owner) ? 'stopped' : 'not_owner');
      }
      return;
    }
    const config = want.parameters?.config;
    if ((action !== 'start' && action !== 'startForeground') || typeof config !== 'string') {
      receipt(id, 'invalid');
      return;
    }
    if (this.pending) { receipt(id, 'busy'); return; }
    try {
      const target = JSON.parse(config) as Target;
      if (!target || typeof target !== 'object') { receipt(id, 'invalid'); return; }
      this.pending = { id: id, target: target, owned: action === 'startForeground' };
    } catch (_) { receipt(id, 'invalid'); return; }
    this.runPending();
  }

  private runPending(): void {
    if (!this.foreground || !this.pending) { return; }
    const request = this.pending;
    this.pending = undefined;
    receipt(request.id, staLoop.start(request.target, request.owned ? request.id : undefined));
  }

  private clearPending(): void {
    if (this.pending) {
      receipt(this.pending.id, 'stopped');
      this.pending = undefined;
    }
  }

  onWindowStageCreate(stage: window.WindowStage): void {
    this.mainWindow = stage.getMainWindowSync();
    stage.loadContent('pages/Index');
  }

  onForeground(): void {
    this.foreground = true;
    staLoop.setForeground(true);
    this.mainWindow?.setWindowKeepScreenOn(true).catch(() => {});
    this.runPending();
  }

  onBackground(): void {
    this.foreground = false;
    this.clearPending();
    staLoop.setForeground(false);
    this.mainWindow?.setWindowKeepScreenOn(false).catch(() => {});
  }

  onDestroy(): void {
    this.clearPending();
    staLoop.setForeground(false);
  }
}
