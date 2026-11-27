export type P2pRadioState = 'unknown' | 'idle' | 'starting' | 'on' | 'stopping' | 'off';

export interface P2pEvent {
  kind: 'wifi' | 'p2p' | 'discovery';
  state: P2pRadioState;
  raw: number;
}

export interface P2pPort {
  supported(): boolean;
  deniedPermissions(): Promise<string[]>;
  isWifiActive(): boolean;
  subscribe(listener: (event: P2pEvent) => void): void;
  unsubscribe(): void;
  discover(): Promise<void>;
  stopDiscovery(): Promise<void>;
}

export interface P2pScanState {
  running: boolean;
  starting: boolean;
  stopping: boolean;
  supported: boolean | undefined;
  permission: 'unknown' | 'granted' | 'denied';
  wifi: P2pRadioState;
  p2p: P2pRadioState;
  message: string;
  lastResult: string;
  requestCount: number;
  nextAt: number;
}

interface CodedError extends Error { code?: number; }

export class P2pScanController {
  private state: P2pScanState = {
    running: false, starting: false, stopping: false, supported: undefined,
    permission: 'unknown', wifi: 'unknown', p2p: 'unknown', message: '尚未启动',
    lastResult: '', requestCount: 0, nextAt: 0
  };
  private generation: number = 0;
  private intervalMs: number = 0;
  private timer: number | undefined = undefined;
  private subscribed: boolean = false;
  private disposed: boolean = false;
  private acceptedRequest: boolean = false;
  private ownsDiscovery: boolean = false;
  private pendingRequest: Promise<void> | undefined = undefined;
  private stoppingTask: Promise<void> | undefined = undefined;
  private disposalTask: Promise<void> | undefined = undefined;
  private refreshTask: Promise<void> | undefined = undefined;
  private stoppedReason: string | undefined = undefined;

  constructor(private port: P2pPort, private onChange: (state: P2pScanState) => void,
    private report: (line: string) => void, private now: () => number) {}

  snapshot(): P2pScanState {
    return {
      running: this.state.running, starting: this.state.starting, stopping: this.state.stopping,
      supported: this.state.supported, permission: this.state.permission,
      wifi: this.state.wifi, p2p: this.state.p2p, message: this.state.message,
      lastResult: this.state.lastResult, requestCount: this.state.requestCount, nextAt: this.state.nextAt
    };
  }

  refresh(): Promise<void> {
    if (this.disposed || this.state.running || this.state.starting || this.state.stopping) {
      return Promise.resolve();
    }
    if (this.refreshTask) { return this.refreshTask; }
    const run = this.generation;
    const task = this.inspect(run).then((ready: boolean) => {
      if (!this.active(run)) { return; }
      if (ready) {
        try {
          const wifi = this.port.isWifiActive();
          this.updateWifi(wifi);
          this.updateIdleMessage();
        } catch (error) {
          this.state.wifi = 'unknown';
          this.failure(error as Error, 'Wi-Fi 状态查询失败');
        }
      }
      this.emit();
    }).finally(() => {
      if (this.refreshTask === task) { this.refreshTask = undefined; }
    });
    this.refreshTask = task;
    return task;
  }

  start(intervalSeconds: number): Promise<void> {
    if (!Number.isInteger(intervalSeconds) || intervalSeconds < 1 || intervalSeconds > 3600) {
      return Promise.reject(new Error('间隔须为 1–3600 秒整数'));
    }
    if (this.disposed) { return Promise.reject(new Error('页面已关闭')); }
    if (this.state.running || this.state.starting || this.state.stopping) {
      return Promise.reject(new Error('已有 P2P 任务，请等待停止完成'));
    }
    const run = ++this.generation;
    this.intervalMs = intervalSeconds * 1000;
    this.acceptedRequest = false;
    this.stoppedReason = undefined;
    this.state.starting = true;
    this.state.requestCount = 0;
    this.state.lastResult = '';
    this.state.message = '检查 P2P 条件';
    this.emit();
    return this.begin(run);
  }

  stop(reason: string = '已停止'): Promise<void> {
    if (this.stoppingTask) { return this.stoppingTask; }
    this.generation++;
    if (this.timer !== undefined) { clearTimeout(this.timer); this.timer = undefined; }
    this.state.running = false;
    this.state.starting = false;
    this.state.stopping = true;
    this.state.nextAt = 0;
    this.state.message = reason;
    this.stoppedReason = reason;
    // Leave native event callbacks before waiting for or stopping discovery.
    const task = this.finishStop().finally(() => {
      this.state.stopping = false;
      this.stoppingTask = undefined;
      this.updateIdleMessage();
      this.emit();
    });
    this.stoppingTask = task;
    this.emit();
    return task;
  }

  dispose(): Promise<void> {
    if (this.disposalTask) { return this.disposalTask; }
    this.disposed = true;
    this.disposalTask = this.stop('页面已关闭').then(() => {
      if (!this.subscribed) { return; }
      this.subscribed = false;
      try { this.port.unsubscribe(); } catch (error) {
        this.report('P2P 观察退订失败（code=' + this.codeText(error as Error) + '）');
      }
    });
    return this.disposalTask;
  }

  private async inspect(run: number): Promise<boolean> {
    try {
      if (!this.active(run)) { return false; }
      this.state.supported = this.port.supported();
      if (!this.state.supported) { this.state.message = '当前设备不支持 P2P'; return false; }
      const denied = await this.port.deniedPermissions();
      if (!this.active(run)) { return false; }
      this.state.permission = denied.length === 0 ? 'granted' : 'denied';
      if (denied.length > 0) {
        this.state.message = '缺少 Wi-Fi 信息权限';
        this.report('P2P 缺少权限：' + denied.join(', '));
        return false;
      }
      if (!this.subscribed) {
        this.port.subscribe((event: P2pEvent): void => { this.observe(event); });
        this.subscribed = true;
      }
      return true;
    } catch (error) {
      if (this.active(run)) { this.failure(error as Error, '条件检查失败'); }
      return false;
    }
  }

  private async begin(run: number): Promise<void> {
    if (!await this.inspect(run) || !this.active(run)) {
      if (this.active(run)) { this.state.starting = false; this.emit(); }
      return;
    }
    await this.round(run);
  }

  private async round(run: number): Promise<void> {
    if (!this.active(run)) { return; }
    const roundAt = this.now();
    let wifi: boolean;
    try {
      wifi = this.port.isWifiActive();
      this.updateWifi(wifi);
    } catch (error) {
      this.state.wifi = 'unknown';
      const hard = this.failure(error as Error, 'Wi-Fi 状态查询失败');
      this.completeRound(run, roundAt, hard);
      return;
    }
    if (!this.active(run)) { return; }
    if (!wifi && this.state.wifi !== 'starting') {
      void this.stop('Wi-Fi 已关闭');
      return;
    }
    if (this.transitional(this.state.wifi) || this.transitional(this.state.p2p)) {
      this.state.message = '无线状态正在切换，暂缓请求';
      this.state.running = true;
      this.state.starting = false;
      this.schedule(run, roundAt);
      return;
    }

    const requestedAt = this.now();
    this.state.requestCount++;
    this.ownsDiscovery = true;
    let submitted: Promise<void> | undefined = undefined;
    let hard = false;
    try {
      submitted = this.port.discover();
      this.pendingRequest = submitted;
      this.state.message = '正在提交发现请求';
      this.emit();
      await submitted;
      if (!this.active(run)) { return; }
      this.acceptedRequest = true;
      this.state.lastResult = '请求已提交';
      this.state.message = '前台周期请求中';
      this.report('P2P 发现请求已提交，次数=' + this.state.requestCount.toString());
    } catch (error) {
      if (!this.active(run)) { return; }
      const issue = error as Error;
      hard = this.failure(issue, '发现请求失败');
      if ((issue as CodedError).code === 2801001) {
        // This code alone does not distinguish Wi-Fi off from P2P not ready.
        try {
          const active = this.port.isWifiActive();
          this.updateWifi(active);
          this.state.message = active ? 'P2P 未就绪' : (this.state.wifi === 'starting' ?
            'Wi-Fi 正在开启，暂缓请求' : 'Wi-Fi 已关闭');
          hard = !active && this.state.wifi !== 'starting';
        } catch (queryError) {
          this.state.wifi = 'unknown';
          hard = this.failure(queryError as Error, 'Wi-Fi 状态查询失败');
        }
      }
    } finally {
      if (submitted !== undefined && this.pendingRequest === submitted) { this.pendingRequest = undefined; }
    }
    this.completeRound(run, requestedAt, hard);
  }

  private completeRound(run: number, requestedAt: number, hard: boolean): void {
    if (!this.active(run)) { return; }
    if (hard || !this.acceptedRequest) {
      void this.stop(this.state.message);
      return;
    }
    this.state.running = true;
    this.state.starting = false;
    this.schedule(run, requestedAt);
  }

  private schedule(run: number, requestedAt: number): void {
    if (!this.active(run)) { return; }
    const finishedAt = this.now();
    const nextAt = finishedAt - requestedAt >= this.intervalMs ?
      finishedAt + this.intervalMs : requestedAt + this.intervalMs;
    this.state.nextAt = nextAt;
    this.timer = setTimeout(() => {
      this.timer = undefined;
      if (!this.active(run)) { return; }
      this.state.nextAt = 0;
      void this.round(run);
    }, nextAt - finishedAt);
    this.emit();
  }

  private async finishStop(): Promise<void> {
    await new Promise<void>((resolve) => { setTimeout(resolve, 0); });
    const pending = this.pendingRequest;
    if (pending) { try { await pending; } catch (_) {} }
    if (!this.ownsDiscovery) { return; }
    this.ownsDiscovery = false;
    try { await this.port.stopDiscovery(); } catch (error) {
      this.failure(error as Error, '停止发现失败');
    }
  }

  private observe(event: P2pEvent): void {
    if (this.disposed) { return; }
    this.report('P2P 状态事件：' + event.kind + '，raw=' + event.raw.toString());
    if (event.kind === 'discovery') { return; }
    if (event.kind === 'wifi') { this.state.wifi = event.state; }
    else { this.state.p2p = event.state; }
    if (event.kind === 'wifi' && event.state === 'off' && (this.state.running || this.state.starting)) {
      void this.stop('Wi-Fi 已关闭');
      return;
    }
    if (this.state.running || this.state.starting) {
      if (this.transitional(event.state)) { this.state.message = '无线状态正在切换，暂缓请求'; }
    } else {
      this.updateIdleMessage();
    }
    this.emit();
  }

  private failure(error: Error, stage: string): boolean {
    const code = (error as CodedError).code;
    this.state.lastResult = stage + '（code=' + this.codeText(error) + '）';
    if (code === 201) {
      this.state.permission = 'denied';
      this.state.message = '缺少 Wi-Fi 信息权限';
    } else if (code === 801) {
      this.state.supported = false;
      this.state.message = '当前设备不支持 P2P';
    } else {
      this.state.message = stage === 'Wi-Fi 状态查询失败' ? 'Wi-Fi 状态未知，暂缓请求' : stage;
    }
    this.report(this.state.lastResult);
    return code === 201 || code === 801;
  }

  private codeText(error: Error): string {
    const code = (error as CodedError).code;
    return code === undefined ? 'unknown' : code.toString();
  }

  private updateWifi(active: boolean): void {
    if (active) {
      this.state.wifi = 'on';
    } else if (this.state.wifi !== 'starting') {
      this.state.wifi = 'off';
    }
  }

  private updateIdleMessage(): void {
    if (this.state.running || this.state.starting || this.state.stopping) { return; }
    if (this.state.supported === false) { this.state.message = '当前设备不支持 P2P'; }
    else if (this.state.permission === 'denied') { this.state.message = '缺少 Wi-Fi 信息权限'; }
    else if (this.state.wifi === 'off') { this.state.message = 'Wi-Fi 已关闭'; }
    else if (this.state.wifi === 'starting') { this.state.message = 'Wi-Fi 正在开启，暂缓请求'; }
    else if (this.transitional(this.state.wifi) || this.transitional(this.state.p2p)) {
      this.state.message = '无线状态正在切换，暂缓请求';
    } else if (this.state.wifi === 'unknown') {
      this.state.message = 'Wi-Fi 状态未知，暂缓请求';
    } else if (this.state.wifi === 'on' && this.state.permission === 'granted' && this.state.supported === true) {
      this.state.message = this.stoppedReason === undefined ? '可以启动前台 P2P' :
        '可以重新开始；上次停止：' + this.stoppedReason;
    }
  }

  private transitional(state: P2pRadioState): boolean { return state === 'starting' || state === 'stopping'; }
  private active(run: number): boolean { return !this.disposed && run === this.generation; }
  private emit(): void { if (!this.disposed) { this.onChange(this.snapshot()); } }
}
