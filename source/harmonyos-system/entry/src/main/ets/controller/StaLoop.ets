import { wifiManager } from '@kit.ConnectivityKit';
import { BusinessError, systemDateTime } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

function now(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
}

class LoopError extends Error {}

async function readLink(deadline: number): Promise<wifiManager.WifiLinkedInfo> {
  return new Promise<wifiManager.WifiLinkedInfo>((resolve, reject) => {
    const timer = setTimeout(() => reject(new LoopError('读取连接信息超时')), Math.max(0, deadline - now()));
    wifiManager.getLinkedInfo().then((link: wifiManager.WifiLinkedInfo) => {
      clearTimeout(timer);
      resolve(link);
    }, (error: BusinessError) => { clearTimeout(timer); reject(error); });
  });
}

class StaLoop {
  private generation: number = 0;
  private active: boolean = false;
  private foreground: boolean = false;
  private round: number = 0;
  private stage: string = 'idle';
  private wake: (() => void) | undefined = undefined;

  setForeground(value: boolean): void {
    this.foreground = value;
    if (!value) { this.stop('切入后台'); }
  }

  start(interval: number): void {
    if (this.active || !this.foreground) { return; }
    if (!Number.isInteger(interval) || interval < 1 || interval > 300) {
      this.round = 0;
      this.stage = 'start';
      this.report('error', '间隔须为 1 至 300 秒');
      return;
    }
    this.active = true;
    this.round = 0;
    AppStorage.setOrCreate('systemTarget', '');
    AppStorage.setOrCreate('systemInterval', interval.toString());
    AppStorage.setOrCreate('systemRunning', true);
    this.execute(++this.generation, interval);
  }

  stop(reason: string): void {
    if (!this.active) { return; }
    ++this.generation;
    this.wake?.();
    this.active = false;
    AppStorage.setOrCreate('systemRunning', false);
    this.report('stopped', reason);
  }

  private pause(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      const finish = (): void => {
        clearTimeout(timer);
        this.wake = undefined;
        resolve();
      };
      const timer = setTimeout(finish, ms);
      this.wake = finish;
    });
  }

  private check(run: number): void {
    if (run !== this.generation) { throw new LoopError('已停止'); }
  }

  private report(result: string, note: string, code: string = '-'): void {
    AppStorage.setOrCreate('systemStatus', '第 ' + this.round + ' 轮 · ' + note);
    hilog.info(0x0001, 'WifiSystemSta', 'round=%{public}d stage=%{public}s result=%{public}s code=%{public}s %{public}s',
      this.round, this.stage, result, code, note);
  }

  private async linkedSsid(run: number, deadline: number): Promise<string> {
    this.check(run);
    if (!wifiManager.isConnected()) { return ''; }
    const info = await readLink(deadline);
    this.check(run);
    if (!wifiManager.isConnected() || info.connState !== wifiManager.ConnState.CONNECTED) { return ''; }
    if (!info.ssid || info.ssid === '<unknown ssid>') { throw new LoopError('无法读取当前 SSID'); }
    return info.ssid;
  }

  private async waitLink(run: number, target: string, wantConnected: boolean, timeoutMs: number): Promise<void> {
    const deadline = now() + timeoutMs;
    while (now() < deadline) {
      this.check(run);
      if (!wantConnected && !wifiManager.isConnected()) { return; }
      const ssid = await this.linkedSsid(run, deadline);
      this.check(run);
      if (ssid && ssid !== target) { throw new LoopError('已连接其他网络：' + ssid); }
      if (wantConnected && ssid === target) { return; }
      await this.pause(Math.min(200, Math.max(0, deadline - now())));
    }
    throw new LoopError(wantConnected ? '等待目标 SSID 连接超时' : '等待断开超时');
  }

  private async execute(run: number, interval: number): Promise<void> {
    try {
      this.stage = 'start';
      const target = await this.linkedSsid(run, now() + 5000);
      this.check(run);
      if (!target) { throw new LoopError('请先连接目标 Wi-Fi'); }
      AppStorage.setOrCreate('systemTarget', target);
      this.report('started', '已选当前网络 ' + target);
      while (true) {
        this.stage = 'wait';
        await this.pause(interval * 1000);
        this.check(run);
        ++this.round;
        this.stage = 'check_target';
        const ssid = await this.linkedSsid(run, now() + 5000);
        this.check(run);
        if (ssid !== target) { throw new LoopError(ssid ? '已连接其他网络：' + ssid : '目标 Wi-Fi 已断开'); }
        this.stage = 'disconnect';
        wifiManager.disconnect();
        this.report('submitted', '已请求断开');
        this.stage = 'observe_disconnect';
        await this.waitLink(run, target, false, 5000);
        this.check(run);
        if (wifiManager.isConnected()) { throw new LoopError('已再次连接，停止当前轮'); }
        this.report('disconnected', '已观察到断开');
        this.stage = 'reconnect';
        wifiManager.reconnect();
        this.report('submitted', '已请求重连');
        this.stage = 'observe_reconnect';
        await this.waitLink(run, target, true, 30000);
        this.check(run);
        this.report('success', '已连回 ' + target);
      }
    } catch (error) {
      if (run !== this.generation) { return; }
      const code = (error as BusinessError).code;
      this.report('error', error instanceof LoopError ? error.message : '系统 Wi-Fi 接口调用失败',
        typeof code === 'number' ? code.toString() : '-');
    } finally {
      if (run === this.generation) {
        this.active = false;
        AppStorage.setOrCreate('systemRunning', false);
      }
    }
  }
}

export const staLoop = new StaLoop();
