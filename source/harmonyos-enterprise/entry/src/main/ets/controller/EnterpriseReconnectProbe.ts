import { PoolPhase, PoolProgress, PoolTarget, ProbeError, StaReconnect, TargetNetwork } from './ReconnectProbe';

export interface EnterpriseLink {
  connected: boolean;
  ssid: string;
  macType: number;
}

export interface EnterpriseWifiPort {
  deniedPermissions(): Promise<string[]>;
  isWifiActive(): boolean;
  linkedInfo(): Promise<EnterpriseLink>;
  disconnectTarget(ssid: string, stillCurrent: () => boolean): Promise<boolean>;
  prepareProfile(target: TargetNetwork): () => void;
}

type Progress = (event: PoolProgress) => void;
type Mode = 'once' | 'singleWindow' | 'fixed' | 'pool';
interface CodedError extends Error { code?: number; }

export class EnterpriseReconnectProbe implements StaReconnect {
  private generation: number = 0;
  private cleaning: boolean = false;
  private task: Promise<void> | undefined = undefined;
  private cancelRead: (() => void) | undefined = undefined;

  constructor(private port: EnterpriseWifiPort, private report: (line: string) => void,
    private now: () => number) {}

  isRunning(): boolean { return this.task !== undefined; }
  isWifiActive(): boolean { return this.port.isWifiActive(); }

  async checkPermissions(): Promise<boolean> {
    const denied = await this.port.deniedPermissions();
    this.report(denied.length === 0 ? '企业 Wi-Fi 权限检查通过' : '缺少权限：' + denied.join(', '));
    return denied.length === 0;
  }

  connectOnce(target: TargetNetwork, timeoutMs: number = 10000, progress?: Progress): Promise<void> {
    return this.start([{ ssid: target.ssid, password: target.password,
      securityType: target.securityType, timeoutMs: timeoutMs }], 'once', this.now(), progress);
  }

  repeatPool(targets: PoolTarget[], progress?: Progress): Promise<void> {
    return this.start(targets, 'pool', this.now(), progress);
  }

  repeatRebuild(target: PoolTarget, progress?: Progress, startedAt?: number): Promise<void> {
    return this.start([target], 'fixed', startedAt === undefined ? this.now() : startedAt, progress);
  }

  rebuildOnce(target: PoolTarget, progress?: Progress, startedAt?: number): Promise<void> {
    return this.start([target], 'singleWindow', startedAt === undefined ? this.now() : startedAt, progress);
  }

  stop(): void {
    this.generation++;
    if (!this.cleaning && this.cancelRead !== undefined) { this.cancelRead(); }
  }

  async stopAndWait(): Promise<void> {
    const task = this.task;
    this.stop();
    if (task !== undefined) { await task; }
  }

  // Profile writes are synchronous. A pending link read checks its generation before any disconnect.
  settleCandidateWrite(): Promise<void> { return Promise.resolve(); }

  private async start(targets: PoolTarget[], mode: Mode, origin: number, progress?: Progress): Promise<void> {
    if (this.task !== undefined) { throw new ProbeError('start', '已有连接任务，请先停止'); }
    if (targets.length === 0) { throw new ProbeError('start', '请至少选择一个网络'); }
    const selected: PoolTarget[] = targets.map((target: PoolTarget): PoolTarget => {
      if (!target.ssid || !target.password || !Number.isFinite(target.timeoutMs) || target.timeoutMs <= 0) {
        throw new ProbeError('start', '目标网络或超时无效');
      }
      return { ssid: target.ssid, password: target.password, securityType: target.securityType,
        timeoutMs: target.timeoutMs };
    });
    const run = ++this.generation;
    const task = this.runWindows(selected, mode, origin, run, progress);
    this.task = task;
    try { await task; } finally { this.task = undefined; }
  }

  private async runWindows(targets: PoolTarget[], mode: Mode, origin: number,
    run: number, progress?: Progress): Promise<void> {
    try {
      let index = 0;
      let cycle = 1;
      while (run === this.generation) {
        const target = targets[index];
        if (mode === 'fixed') {
          cycle = Math.max(cycle, Math.floor((this.now() - origin) / target.timeoutMs) + 1);
        }
        const fixed = mode === 'singleWindow' || mode === 'fixed';
        let deadline = fixed ? origin + cycle * target.timeoutMs : this.now() + target.timeoutMs;
        const emit = (phase: PoolPhase): void => {
          this.active(run);
          if (progress !== undefined) { progress({ index: index, cycle: cycle, phase: phase }); }
          this.active(run);
        };
        let submitted = false;
        let observed = false;
        try {
          try {
            observed = await this.attempt(target, deadline, run, emit, (submittedAt: number): number => {
              submitted = true;
              if (mode === 'pool') { deadline = submittedAt + target.timeoutMs; }
              return deadline;
            });
            emit(observed ? 'success' : 'timeout');
          } catch (error) {
            this.active(run);
            emit('error');
            const issue = error as CodedError;
            const code = issue.code;
            const detail = issue instanceof ProbeError ? '：' + issue.reason : '';
            this.report('企业 Wi-Fi 请求失败' + detail + (code === undefined ? '' : '，错误码 ' + code.toString()));
            if (mode === 'once' || mode === 'singleWindow' || code === 201 || code === 202 ||
              code === 801 || code === 9200001 || code === 9200002 ||
              (issue instanceof ProbeError && issue.stage === 'profile-input')) { throw error; }
          }
          if (mode === 'once') { return; }
          await this.pauseUntil(deadline, run);
        } finally {
          if (fixed && submitted) {
            await this.releaseTarget(target.ssid, observed, (phase: PoolPhase): void => {
              if (run === this.generation && progress !== undefined) {
                progress({ index: index, cycle: cycle, phase: phase });
              }
            });
          }
        }
        if (mode === 'singleWindow') { return; }
        index++;
        if (index === targets.length) { index = 0; cycle++; }
      }
    } catch (error) {
      if (run === this.generation || (error instanceof ProbeError && error.stage === 'cleanup')) { throw error; }
    }
  }

  private async attempt(target: PoolTarget, deadline: number, run: number, emit: (phase: PoolPhase) => void,
    onSubmitted: (time: number) => number): Promise<boolean> {
    const current = (): boolean => run === this.generation && this.now() < deadline;
    if (!current()) { return false; }
    const denied = await this.waitFor(this.port.deniedPermissions(), Math.min(this.now() + 2000, deadline), run);
    this.active(run);
    if (denied === undefined) { throw new ProbeError('permissions', '权限查询超时'); }
    if (denied.length > 0) { throw new ProbeError('permissions', '缺少权限：' + denied.join(', '), 201); }
    if (!current()) { return false; }
    if (!this.port.isWifiActive()) { throw new ProbeError('wifi', '请开启 Wi-Fi'); }
    const submit = this.port.prepareProfile(target);
    // Re-read the current SSID in the port immediately before issuing the global disconnect operation.
    const disconnect = await this.waitFor(this.port.disconnectTarget(target.ssid, current), deadline, run);
    this.active(run);
    if (disconnect === undefined || !current()) { return false; }
    if (disconnect) {
      emit('disconnecting');
      if (!await this.observe(target.ssid, false, deadline, run)) { return false; }
      emit('disconnected');
    }
    this.active(run);
    if (this.now() >= deadline) { return false; }
    const submittedAt = this.now();
    submit();
    deadline = onSubmitted(submittedAt);
    emit('connecting');
    return this.observe(target.ssid, true, deadline, run);
  }

  private async releaseTarget(ssid: string, observed: boolean, emit: (phase: PoolPhase) => void): Promise<void> {
    // stop() cancels the connection window but must not cancel cleanup or allow the next run to overlap it.
    const deadline = this.now() + 2000;
    let open = true;
    const current = (): boolean => open && this.now() < deadline;
    this.cleaning = true;
    try {
      const disconnected = await this.waitFor(this.port.disconnectTarget(ssid, current), deadline);
      if (disconnected === undefined) { throw new ProbeError('cleanup', '目标连接清理请求超时'); }
      if (disconnected) { emit('disconnecting'); }
      if (!await this.observe(ssid, false, deadline)) { throw new ProbeError('cleanup', '未观察到已离开目标网络'); }
      if (observed || disconnected) {
        emit('disconnected');
        this.report(disconnected ? '窗口结束，已观察到离开目标网络' : '窗口结束，目标连接已自行断开或切换');
      } else {
        this.report('窗口结束，当前未观察到目标连接；企业配置仍保留，系统可能继续尝试连接');
      }
    } catch (error) {
      const issue = error as CodedError;
      const reason = issue instanceof ProbeError ? issue.reason : '目标网络断开或状态查询失败';
      this.report('窗口结束清理失败：' + reason);
      throw new ProbeError('cleanup', reason, issue.code);
    } finally {
      open = false;
      this.cleaning = false;
    }
  }

  private async observe(ssid: string, wantConnected: boolean, deadline: number, run?: number): Promise<boolean> {
    while (this.now() < deadline) {
      this.active(run);
      const link = await this.waitFor(this.port.linkedInfo(), deadline, run);
      this.active(run);
      if (link === undefined || this.now() >= deadline) { return false; }
      const matches = wantConnected ? link.connected && link.ssid === ssid :
        !link.connected || (link.ssid.length > 0 && link.ssid !== ssid);
      if (matches) {
        if (wantConnected) { this.report('已观察到目标 Wi-Fi 连接，系统报告 macType=' + link.macType.toString()); }
        return true;
      }
      await this.pauseUntil(Math.min(deadline, this.now() + 100), run);
    }
    return false;
  }

  private active(run?: number): void {
    if (run !== undefined && run !== this.generation) { throw new ProbeError('stop', '已停止'); }
  }

  private async pauseUntil(deadline: number, run?: number): Promise<void> {
    if (this.now() < deadline) { await this.waitFor<boolean>(undefined, deadline, run); }
    this.active(run);
  }

  private waitFor<T>(read: Promise<T> | undefined, deadline: number, run?: number): Promise<T | undefined> {
    return new Promise<T | undefined>((resolve, reject) => {
      const timer = setTimeout(() => { this.cancelRead = undefined; resolve(undefined); },
        Math.max(0, deadline - this.now()));
      const cancel = (): void => { clearTimeout(timer); this.cancelRead = undefined; resolve(undefined); };
      this.cancelRead = cancel;
      if (read !== undefined) {
        read.then((value: T): void => {
          if (this.cancelRead === cancel) { clearTimeout(timer); this.cancelRead = undefined; resolve(value); }
        }, (error: Error): void => {
          if (this.cancelRead === cancel) { clearTimeout(timer); this.cancelRead = undefined; reject(error); }
        });
      }
      if (run !== undefined && run !== this.generation) { cancel(); }
    });
  }
}
