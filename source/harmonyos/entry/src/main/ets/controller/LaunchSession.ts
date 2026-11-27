import { LaunchCommand, LaunchRunConfig } from './LaunchCommand';
import { ReconnectProbe, PoolTarget, PoolProgress, PoolPhase } from './ReconnectProbe';
import { P2pScanController, P2pScanState } from './P2pScanController';

export type LaunchPhase = 'idle' | 'accepted' | 'preparing' | 'ready' | 'starting' |
  'running' | 'stopping' | 'stopped' | 'rejected';

export interface LaunchTargetSummary {
  ssid: string;
  securityType: number;
  timeoutMs: number;
}

export interface LaunchState {
  source: 'ui' | 'hdc';
  requestId: string;
  phase: LaunchPhase;
  message: string;
  prepared: boolean;
  wifiTargets: LaunchTargetSummary[];
  wifiIndex: number;
  wifiCycle: number;
  wifiPhase: PoolPhase | 'idle' | 'stopped';
  p2pIntervalSeconds: number;
}

interface CodedError extends Error { code?: number; }
interface PreparationOutcome { phase: PoolPhase | 'idle'; }

export class LaunchSession {
  private state: LaunchState = {
    source: 'ui', requestId: '', phase: 'idle', message: '', prepared: false,
    wifiTargets: [], wifiIndex: -1, wifiCycle: 0, wifiPhase: 'idle', p2pIntervalSeconds: 0
  };
  private config: LaunchRunConfig | undefined = undefined;
  private available: boolean = false;
  private generation: number = 0;
  private queue: Promise<void> = Promise.resolve();

  constructor(private probe: ReconnectProbe, private p2p: P2pScanController,
    private onChange: (state: LaunchState) => void, private report: (line: string) => void) {}

  snapshot(): LaunchState {
    return {
      source: this.state.source, requestId: this.state.requestId, phase: this.state.phase,
      message: this.state.message, prepared: this.state.prepared,
      wifiTargets: this.state.wifiTargets.map((target: LaunchTargetSummary): LaunchTargetSummary => ({
        ssid: target.ssid, securityType: target.securityType, timeoutMs: target.timeoutMs
      })),
      wifiIndex: this.state.wifiIndex, wifiCycle: this.state.wifiCycle,
      wifiPhase: this.state.wifiPhase, p2pIntervalSeconds: this.state.p2pIntervalSeconds
    };
  }

  submit(command: LaunchCommand): void {
    if ((command.action === 'start' || command.action === 'stop') && command.ownerRequestId !== undefined &&
      (this.state.source !== 'hdc' || this.state.requestId !== command.ownerRequestId)) {
      this.receipt(command.requestId, 'rejected', 'NOT_OWNER');
      return;
    }
    if (command.action === 'start' && !this.state.prepared) {
      this.receipt(command.requestId, 'rejected', this.state.phase === 'preparing' ? 'BUSY_PREPARING' : 'NOT_PREPARED');
      return;
    }
    if (command.action !== 'stop' && !this.available) {
      this.receipt(command.requestId, 'rejected', 'UNAVAILABLE');
      return;
    }
    const run = ++this.generation;
    this.state.source = 'hdc';
    this.state.requestId = command.requestId;
    this.clearCurrent();
    const receivedAt = command.receivedAt;
    if (command.action === 'stop') {
      this.transition('stopping', '正在停止两项任务');
      void this.afterStop(run, () => this.transition('stopped', '两项任务已停止'));
      return;
    }
    if (command.action === 'prepare' || command.action === 'run' || command.action === 'runOnce') {
      const directRun = command.action !== 'prepare';
      const single = command.action === 'runOnce';
      const config = this.copyConfig(command.config as LaunchRunConfig);
      this.config = config;
      this.state.prepared = directRun && !single;
      this.state.wifiTargets = config.wifi === undefined ? [] : config.wifi.targets.map(
        (target: PoolTarget): LaunchTargetSummary => ({
          ssid: target.ssid, securityType: target.securityType, timeoutMs: target.timeoutMs
        }));
      this.state.p2pIntervalSeconds = config.p2p === undefined ? 0 : config.p2p.intervalSeconds;
      this.transition('accepted', directRun ? '已接收直接运行配置' : '已接收准备配置');
      void this.afterStop(run, () => {
        if (directRun) {
          this.start(run, config, receivedAt, single);
        } else {
          void this.prepare(run, config).catch((error: Error) => this.fail(run, '准备失败', this.errorCode(error)));
        }
      });
    } else {
      const config = this.config as LaunchRunConfig;
      this.transition('accepted', '已接收运行命令');
      void this.afterStop(run, () => this.start(run, config, receivedAt));
    }
  }

  setAvailable(available: boolean): void {
    if (available === this.available) { return; }
    this.available = available;
    if (available) { return; }
    const run = ++this.generation;
    this.config = undefined;
    this.state.prepared = false;
    this.clearCurrent();
    if (this.state.source === 'hdc') { this.transition('stopping', '已离开前台，正在停止'); }
    void this.afterStop(run, () => {
      if (this.state.source === 'hdc') { this.transition('stopped', '已停止，返回后须重新准备'); }
    });
  }

  observeP2p(state: P2pScanState): void {
    if (this.state.source !== 'hdc' || this.state.phase !== 'running' || this.config?.p2p === undefined) {
      return;
    }
    if (state.running === false && state.starting === false && state.stopping === false) {
      this.fail(this.generation, 'P2P 任务已结束，请重新准备', 'P2P_ENDED');
    }
  }

  returnToUi(): Promise<void> {
    const run = ++this.generation;
    this.config = undefined;
    this.state.prepared = false;
    this.clearCurrent();
    this.transition('stopping', '正在返回界面控制');
    return this.afterStop(run, () => {
      this.transition('stopped', '命令任务已停止，正在返回界面控制');
      this.state = {
        source: 'ui', requestId: '', phase: 'idle', message: '', prepared: false,
        wifiTargets: [], wifiIndex: -1, wifiCycle: 0, wifiPhase: 'idle', p2pIntervalSeconds: 0
      };
      this.emit();
    });
  }

  private async prepare(run: number, config: LaunchRunConfig): Promise<void> {
    if (!this.active(run)) { return; }
    this.transition('preparing', '正在逐项准备，请完成系统确认');
    if (config.wifi !== undefined && !this.checkWifiActive(run)) { return; }
    if (config.p2p !== undefined) {
      await this.p2p.refresh();
      if (!this.active(run)) { return; }
      const state = this.p2p.snapshot();
      if (state.supported !== true || state.permission !== 'granted' || state.wifi !== 'on') {
        this.fail(run, 'P2P 前置条件未满足', 'P2P_NOT_READY');
        return;
      }
    }
    if (config.wifi !== undefined) {
      for (let index = 0; index < config.wifi.targets.length; index++) {
        const target = config.wifi.targets[index];
        const outcome: PreparationOutcome = { phase: 'idle' };
        await this.probe.connectOnce(target, 60000, (progress: PoolProgress): void => {
          if (!this.active(run)) { return; }
          outcome.phase = progress.phase;
          this.progress(index, progress);
        });
        if (!this.active(run)) { return; }
        if (outcome.phase !== 'success') {
          this.fail(run, '第 ' + (index + 1).toString() + ' 项准备未成功，请重新准备', 'WIFI_PREPARE_FAILED');
          return;
        }
      }
    }
    if (!this.active(run)) { return; }
    this.state.prepared = true;
    this.transition('ready', '准备完成，等待运行命令');
  }

  private start(run: number, config: LaunchRunConfig, receivedAt?: number, single: boolean = false): void {
    if (!this.active(run)) { return; }
    if (config.wifi !== undefined && !this.checkWifiActive(run)) { return; }
    this.transition('starting', '正在启动所选任务');
    let wifiReady = config.wifi === undefined;
    let p2pReady = config.p2p === undefined;
    const running = (): void => {
      if (this.active(run) && wifiReady && p2pReady && this.state.phase === 'starting') {
        this.transition('running', '所选任务正在运行');
      }
    };
    try {
      if (config.wifi !== undefined) {
        const onProgress = (progress: PoolProgress): void => {
          if (!this.active(run)) { return; }
          this.progress(progress.index, progress);
          wifiReady = true;
          running();
        };
        const task = single ? this.probe.rebuildOnce(config.wifi.targets[0], onProgress, receivedAt) :
          config.wifi.targets.length === 1 ?
          this.probe.repeatRebuild(config.wifi.targets[0], onProgress, receivedAt) :
          this.probe.repeatPool(config.wifi.targets, onProgress);
        void task.then(() => {
          if (!this.active(run)) { return; }
          if (single) { this.transition('stopped', '单轮连接已结束并完成候选清理'); }
          else { this.fail(run, '连接任务已结束，请重新准备', 'WIFI_ENDED'); }
        },
          (error: Error) => this.fail(run, '连接任务启动失败', this.errorCode(error)));
      }
      if (config.p2p !== undefined) {
        void this.p2p.start(config.p2p.intervalSeconds).then(() => {
          if (!this.active(run)) { return; }
          if (!this.p2p.snapshot().running) {
            this.fail(run, 'P2P 任务未能启动', 'P2P_START_FAILED');
            return;
          }
          p2pReady = true;
          running();
        }, (error: Error) => this.fail(run, 'P2P 任务启动失败', this.errorCode(error)));
      }
      running();
    } catch (error) {
      this.fail(run, '任务启动失败', this.errorCode(error as Error));
    }
  }

  private checkWifiActive(run: number): boolean {
    try {
      if (this.probe.isWifiActive()) { return true; }
    } catch (_) {
      this.fail(run, 'Wi-Fi 状态查询失败，请重试', 'WIFI_STATE_UNKNOWN');
      return false;
    }
    this.fail(run, 'Wi-Fi 未开启，请先在系统设置中开启', 'WIFI_OFF');
    return false;
  }

  private async stopBoth(): Promise<void> {
    await Promise.all([this.probe.stopAndWait(), this.p2p.stop('会话停止')]);
  }

  private afterStop(run: number, next: () => void): Promise<void> {
    // Stop immediately; the queue waits only for cleanup, never for the running loop.
    const stopped = this.stopBoth().then(() => true, (error: Error): boolean => {
      if (run === this.generation) {
        this.state.prepared = false;
        this.config = undefined;
        this.transition('rejected', '停止任务失败', this.errorCode(error));
      }
      return false;
    });
    const task = this.queue.then(async (): Promise<void> => {
      const clean = await stopped;
      if (clean && run === this.generation) { next(); }
    });
    this.queue = task;
    return task;
  }

  private fail(run: number, message: string, code: string): void {
    if (!this.active(run)) { return; }
    const stoppedRun = ++this.generation;
    this.state.prepared = false;
    this.config = undefined;
    this.clearCurrent();
    this.transition('rejected', message, code);
    void this.afterStop(stoppedRun, () => {});
  }

  private progress(index: number, progress: PoolProgress): void {
    this.state.wifiIndex = index;
    this.state.wifiCycle = progress.cycle;
    this.state.wifiPhase = progress.phase;
    this.emit();
    this.report('requestId=' + JSON.stringify(this.state.requestId) + ' phase=' + this.state.phase +
      ' wifiIndex=' + index.toString() + ' wifiCycle=' + progress.cycle.toString() +
      ' wifiPhase=' + progress.phase);
  }

  private clearCurrent(): void {
    this.state.wifiIndex = -1;
    if (this.state.wifiPhase === 'connecting' || this.state.wifiPhase === 'removing' ||
      this.state.wifiPhase === 'disconnecting' || this.state.wifiPhase === 'disconnected' ||
      this.state.wifiPhase === 'adding') { this.state.wifiPhase = 'stopped'; }
  }

  private active(run: number): boolean { return run === this.generation && this.available; }

  private transition(phase: LaunchPhase, message: string, code?: string): void {
    this.state.phase = phase;
    this.state.message = message;
    this.emit();
    if (this.state.source === 'hdc') { this.receipt(this.state.requestId, phase, code); }
  }

  private emit(): void { this.onChange(this.snapshot()); }

  private receipt(requestId: string, phase: LaunchPhase, code?: string): void {
    this.report('requestId=' + JSON.stringify(requestId) + ' phase=' + phase +
      (code === undefined ? '' : ' code=' + code));
  }

  private errorCode(error: Error): string {
    const code = (error as CodedError).code;
    return typeof code === 'number' && Number.isFinite(code) ? code.toString() : 'unknown';
  }

  private copyConfig(config: LaunchRunConfig): LaunchRunConfig {
    const result: LaunchRunConfig = {};
    if (config.wifi !== undefined) {
      result.wifi = { targets: config.wifi.targets.map((target: PoolTarget): PoolTarget => ({
        ssid: target.ssid, password: target.password,
        securityType: target.securityType, timeoutMs: target.timeoutMs
      })) };
    }
    if (config.p2p !== undefined) { result.p2p = { intervalSeconds: config.p2p.intervalSeconds }; }
    return result;
  }
}
