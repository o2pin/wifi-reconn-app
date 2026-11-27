import { wifiManager } from '@kit.ConnectivityKit';
import { BusinessError, systemDateTime } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

function now(): number {
  return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
}

class LoopError extends Error {}

export interface Target {
  ssid: string;
  psk: string;
  security: 'psk' | 'sae';
  interval: number;
}

function beforeDeadline<T>(operation: Promise<T>, deadline: number, message: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => reject(new LoopError(message)), Math.max(0, deadline - now()));
    operation.then((value: T) => {
      clearTimeout(timer);
      resolve(value);
    }, (error: BusinessError) => { clearTimeout(timer); reject(error); });
  });
}

class StaLoop {
  private generation: number = 0;
  private active: boolean = false;
  private owner: string | undefined = undefined;
  private foreground: boolean = false;
  private addPending: boolean = false;
  private round: number = 0;
  private stage: string = 'idle';
  private wake: (() => void) | undefined = undefined;

  setForeground(value: boolean): void {
    this.foreground = value;
    if (!value) { this.stop('切入后台'); }
  }

  start(target: Target, owner?: string): string {
    if (this.active || !this.foreground) { return 'busy'; }
    this.owner = owner;
    this.round = 0;
    this.stage = 'start';
    if (this.addPending) {
      this.report('error', '上一次网络配置写入尚未返回，请稍后重试');
      return 'busy';
    }
    if (typeof target.ssid !== 'string' || !target.ssid.length ||
        typeof target.psk !== 'string' || !target.psk.length ||
        (target.security !== 'psk' && target.security !== 'sae')) {
      this.report('error', '需要热点名称、密码和 psk 或 sae 安全类型');
      return 'invalid';
    }
    if (!Number.isInteger(target.interval) || target.interval < 1 || target.interval > 300) {
      this.report('error', '间隔须为 1 至 300 秒');
      return 'invalid';
    }
    const config: wifiManager.WifiDeviceConfig = {
      ssid: target.ssid, preSharedKey: target.psk, securityType: target.security === 'sae' ?
        wifiManager.WifiSecurityType.WIFI_SEC_TYPE_SAE : wifiManager.WifiSecurityType.WIFI_SEC_TYPE_PSK
    };
    this.active = true;
    AppStorage.setOrCreate('systemTarget', target.ssid);
    AppStorage.setOrCreate('systemInterval', target.interval.toString());
    AppStorage.setOrCreate('systemRunning', true);
    this.execute(++this.generation, config, target.interval);
    return 'accepted';
  }

  stop(reason: string, owner?: string): boolean {
    if (!this.active || (owner !== undefined && owner !== this.owner)) { return false; }
    ++this.generation;
    this.wake?.();
    this.active = false;
    AppStorage.setOrCreate('systemRunning', false);
    this.report('stopped', reason);
    this.owner = undefined;
    return true;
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
    if (this.owner !== undefined) {
      hilog.info(0x0001, 'WifiSystemSta', 'request=%{public}s round=%{public}d stage=%{public}s result=%{public}s code=%{public}s %{public}s',
        this.owner, this.round, this.stage, result, code, note);
    } else {
      hilog.info(0x0001, 'WifiSystemSta', 'round=%{public}d stage=%{public}s result=%{public}s code=%{public}s %{public}s',
        this.round, this.stage, result, code, note);
    }
  }

  private async linkedSsid(run: number, deadline: number): Promise<string> {
    this.check(run);
    if (!wifiManager.isConnected()) { return ''; }
    const info = await beforeDeadline(wifiManager.getLinkedInfo(), deadline, '读取连接信息超时');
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
      if (!wantConnected && ssid && ssid !== target) { throw new LoopError('已连接其他网络：' + ssid); }
      if (wantConnected && ssid === target) { return; }
      await this.pause(Math.min(200, Math.max(0, deadline - now())));
    }
    throw new LoopError(wantConnected ? '等待目标 SSID 连接超时' : '等待断开超时');
  }

  private async addConfig(config: wifiManager.WifiDeviceConfig): Promise<number> {
    // A JS timeout or stop cannot cancel a write already submitted to the Wi-Fi service.
    this.addPending = true;
    try {
      return await wifiManager.addDeviceConfig(config);
    } finally {
      this.addPending = false;
    }
  }

  private async execute(run: number, config: wifiManager.WifiDeviceConfig, interval: number): Promise<void> {
    try {
      const target = config.ssid;
      while (true) {
        ++this.round;
        this.stage = 'add';
        const id = await beforeDeadline(this.addConfig(config), now() + 5000, '写入系统网络配置超时');
        this.check(run);
        if (!Number.isInteger(id) || id < 0) { throw new LoopError('无效的网络配置 ID'); }
        this.report('added', '网络配置 ID=' + id.toString());
        this.stage = 'connect';
        wifiManager.connectToNetwork(id);
        this.report('submitted', '已请求连接 ' + target);
        this.stage = 'observe_connect';
        await this.waitLink(run, target, true, 30000);
        this.check(run);
        this.report('connected', '已连接 ' + target);
        this.stage = 'wait';
        await this.pause(interval * 1000);
        this.check(run);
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
        this.report('success', '本轮已连接目标并观察到断开');
      }
    } catch (error) {
      if (run !== this.generation) { return; }
      const code = (error as BusinessError).code;
      this.report('error', error instanceof LoopError ? error.message : '系统 Wi-Fi 接口调用失败',
        typeof code === 'number' ? code.toString() : '-');
    } finally {
      if (run === this.generation) {
        this.owner = undefined;
        this.active = false;
        AppStorage.setOrCreate('systemRunning', false);
      }
    }
  }
}

export const staLoop = new StaLoop();
