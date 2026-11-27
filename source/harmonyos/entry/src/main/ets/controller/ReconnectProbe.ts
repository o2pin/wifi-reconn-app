export interface TargetNetwork {
  ssid: string;
  password: string;
  securityType: number;
}

export interface PoolTarget extends TargetNetwork {
  timeoutMs: number;
}

export interface LinkSnapshot {
  ssid: string;
  connected: boolean;
}

export type PoolPhase = 'removing' | 'disconnecting' | 'disconnected' | 'adding' |
  'connecting' | 'success' | 'timeout' | 'error';

export interface PoolProgress {
  index: number;
  cycle: number;
  phase: PoolPhase;
}

export interface StaReconnect {
  isRunning(): boolean;
  isWifiActive(): boolean;
  checkPermissions(): Promise<boolean>;
  repeatPool(targets: PoolTarget[], onProgress?: (progress: PoolProgress) => void): Promise<void>;
  repeatRebuild(target: PoolTarget, onProgress?: (progress: PoolProgress) => void, startedAt?: number): Promise<void>;
  rebuildOnce(target: PoolTarget, onProgress?: (progress: PoolProgress) => void, startedAt?: number): Promise<void>;
  connectOnce(target: TargetNetwork, timeoutMs?: number, onProgress?: (progress: PoolProgress) => void): Promise<void>;
  stop(): void;
  stopAndWait(): Promise<void>;
  settleCandidateWrite(): Promise<void>;
}

export interface WifiPort {
  deniedPermissions(): Promise<string[]>;
  linkedInfo(): Promise<LinkSnapshot>;
  isWifiActive(): boolean;
  isConnected(): boolean;
  subscribe(callback: (state: number) => void): void;
  unsubscribe(callback: (state: number) => void): void;
  addCandidate(target: TargetNetwork): Promise<number>;
  connectCandidate(networkId: number): void;
  removeCandidate(networkId: number): Promise<void>;
  ownsCandidate(target: TargetNetwork, networkId: number): boolean | undefined;
}

interface CandidateRecord {
  retiring?: boolean;
  id: number;
  password: string;
}

interface CodedError extends Error {
  code?: number;
}

interface ConnectionObservation {
  targetConnected: boolean;
}

export class ProbeError extends Error {
  constructor(public stage: string, public reason: string, public code?: number) {
    super(stage + ': ' + reason);
  }
}

// Single-AP rebuild and retained multi-AP traversal share ownership of candidate IDs.
export class ReconnectProbe implements StaReconnect {
  private busy: boolean = false;
  private generation: number = 0;
  private cancelPending: (() => void) | undefined = undefined;
  private activeTask: Promise<void> | undefined = undefined;
  private pendingMutation: string | undefined = undefined;
  private pendingWrite: Promise<void> | undefined = undefined;
  private pendingWriteError: ProbeError | undefined = undefined;
  private listenerToRemove: ((state: number) => void) | undefined = undefined;
  private singleCleanupError: ProbeError | undefined = undefined;
  private candidates: Map<string, CandidateRecord> = new Map<string, CandidateRecord>();

  constructor(private port: WifiPort, private report: (line: string) => void,
    private now: () => number) {}

  isRunning(): boolean { return this.busy; }
  isWifiActive(): boolean { return this.port.isWifiActive(); }

  async checkPermissions(): Promise<boolean> {
    const denied = await this.port.deniedPermissions();
    this.report(denied.length === 0 ? '权限检查：通过' : '缺少权限：' + denied.join(', '));
    return denied.length === 0;
  }

  repeatPool(targets: PoolTarget[],
    onProgress?: (progress: PoolProgress) => void): Promise<void> {
    if (targets.length === 0) {
      return Promise.reject(new ProbeError('start', '请至少添加一个切换目标'));
    }
    return this.start(targets, onProgress);
  }

  repeatRebuild(target: PoolTarget,
    onProgress?: (progress: PoolProgress) => void, startedAt?: number): Promise<void> {
    const origin = startedAt === undefined ? this.now() : startedAt;
    return this.start([target], onProgress, true, true, origin);
  }

  rebuildOnce(target: PoolTarget,
    onProgress?: (progress: PoolProgress) => void, startedAt?: number): Promise<void> {
    const origin = startedAt === undefined ? this.now() : startedAt;
    return this.start([target], onProgress, false, true, origin);
  }

  connectOnce(target: TargetNetwork, timeoutMs: number = 10000,
    onProgress?: (progress: PoolProgress) => void): Promise<void> {
    return this.start([{ ssid: target.ssid, password: target.password,
      securityType: target.securityType, timeoutMs: timeoutMs }], onProgress, false);
  }

  stop(): void {
    const wasRunning = this.busy;
    this.generation++;
    const cancel = this.cancelPending;
    if (cancel) { cancel(); }
    if (wasRunning) { this.report('已停止后续连接'); }
  }

  async stopAndWait(): Promise<void> {
    const task = this.activeTask;
    this.stop();
    if (task) { await task; }
    if (this.singleCleanupError !== undefined) { throw this.singleCleanupError; }
  }

  // The JS task can already be cancelled while its last native candidate write is still pending.
  async settleCandidateWrite(): Promise<void> {
    if (this.pendingWrite !== undefined) { await this.pendingWrite; }
    if (this.singleCleanupError !== undefined) { throw this.singleCleanupError; }
  }

  private async start(targets: PoolTarget[],
    onProgress?: (progress: PoolProgress) => void, repeat: boolean = true,
    rebuild: boolean = false, startedAt: number = 0): Promise<void> {
    if (this.busy) { throw new ProbeError('start', '已有连接任务，请先停止'); }
    if (this.singleCleanupError !== undefined) { throw this.singleCleanupError; }
    if (!repeat && this.pendingMutation !== undefined) {
      throw new ProbeError('start', '上一操作 ' + this.pendingMutation + ' 仍未完成，请稍后再试');
    }
    const keys: Set<string> = new Set<string>();
    const selected: PoolTarget[] = [];
    for (const target of targets) {
      if (!Number.isFinite(target.timeoutMs) || target.timeoutMs <= 0) {
        throw new ProbeError('start', '请设置大于 0 的连接观察超时');
      }
      if (target.ssid.length === 0 || target.password.length === 0) {
        throw new ProbeError('start', '请填写目标 SSID 和密码');
      }
      const key = target.securityType.toString() + ':' + target.ssid;
      if (keys.has(key)) { throw new ProbeError('start', '切换目标重复，请按 SSID 和安全类型保留一项'); }
      keys.add(key);
      // Freeze the ordered pool and every credential while the UI selects or edits another AP.
      selected.push({ ssid: target.ssid, password: target.password,
        securityType: target.securityType, timeoutMs: target.timeoutMs });
    }
    this.busy = true;
    const run = ++this.generation;
    this.activeTask = this.execute(selected, run, onProgress, repeat, rebuild, startedAt);
    return this.activeTask;
  }

  private async execute(targets: PoolTarget[], run: number,
    onProgress?: (progress: PoolProgress) => void, repeat: boolean = true,
    rebuild: boolean = false, startedAt: number = 0): Promise<void> {
    let stage = 'preflight';
    try {
      if (!repeat) {
        const permitted = await this.bounded(this.checkPermissions(), 2000, stage, run);
        this.assertActive(run);
        if (!permitted) { throw new ProbeError(stage, '权限不足'); }
        if (this.listenerToRemove) { this.detach(this.listenerToRemove); }
      }
      stage = 'connection';
      if (rebuild) {
        this.report('单 AP 固定窗口：到期删除本应用候选配置，连接结果不延长窗口');
        await this.rebuildLoop(targets[0], run, startedAt, onProgress, repeat);
      } else {
        this.report('保留配置试验：初始化或复用候选连接，不主动断开');
        await this.switchPool(targets, run, onProgress, repeat);
      }
    } catch (error) {
      const issue = this.failure(stage, error as Error);
      if (issue.stage !== 'stop') { this.report(issue.stage + '：' + issue.reason); }
      if (this.pendingMutation !== undefined) {
        this.report(this.pendingMutation + '：系统写入尚未完成，完成前不能发起新的连接');
      }
      if (rebuild && !repeat && issue.stage === 'removeCandidateConfig') { this.singleCleanupError = issue; }
      if (rebuild && issue.stage !== 'stop') { throw issue; }
    } finally {
      try {
        if (rebuild && !repeat) { await this.cleanupSingle(targets[0]); }
      } finally {
        if (run === this.generation) { this.generation++; }
        this.cancelPending = undefined;
        this.busy = false;
        this.activeTask = undefined;
      }
    }
  }

  private async cleanupSingle(target: PoolTarget): Promise<void> {
    try {
      // Cancellation must not leave a late add behind, nor cancel cleanup itself.
      if (this.pendingWrite !== undefined) { await this.cleanupWait(this.pendingWrite); }
      if (this.pendingWriteError?.stage === 'removeCandidateConfig') { throw this.pendingWriteError; }
      if (this.singleCleanupError !== undefined) { throw this.singleCleanupError; }
      const key = target.securityType.toString() + ':' + target.ssid;
      const owned = this.candidates.get(key);
      if (owned !== undefined) {
        if (!this.removalRequired(target, owned)) { this.candidates.delete(key); return; }
        this.candidates.delete(key);
        await this.cleanupWait(this.mutation(() => this.port.removeCandidate(owned.id),
          'removeCandidateConfig', (): void => {}));
      }
    } catch (error) {
      this.singleCleanupError = this.failure('singleCleanup', error as Error);
      throw this.singleCleanupError;
    }
  }

  private cleanupWait<T>(operation: Promise<T>): Promise<T> {
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => reject(new ProbeError('singleCleanup', 'timeout')), 2000);
      operation.then((value: T) => { clearTimeout(timer); resolve(value); },
        (error: Error) => { clearTimeout(timer); reject(error); });
    });
  }

  private async rebuildLoop(target: PoolTarget, run: number, origin: number,
    onProgress?: (progress: PoolProgress) => void, repeat: boolean = true): Promise<void> {
    let cycle = repeat ? Math.max(1, Math.floor((this.now() - origin) / target.timeoutMs) + 1) : 1;
    const key = target.securityType.toString() + ':' + target.ssid;
    const progress = (phase: PoolPhase): void => {
      this.assertActive(run);
      if (onProgress) { onProgress({ index: 0, cycle: cycle, phase: phase }); }
      this.assertActive(run);
    };
    while (true) {
      this.assertActive(run);
      if (!repeat && this.now() >= origin + target.timeoutMs) { progress('timeout'); return; }
      const current = Math.max(1, Math.floor((this.now() - origin) / target.timeoutMs) + 1);
      if (current > cycle) {
        this.report('固定窗口：跳过已过期窗口，nextCycle=' + current.toString());
        cycle = current;
      }
      const windowStart = origin + (cycle - 1) * target.timeoutMs;
      const deadline = origin + cycle * target.timeoutMs;
      this.report('固定窗口：cycle=' + cycle.toString() + ' startUptimeMs=' + windowStart.toString() +
        ' deadlineUptimeMs=' + deadline.toString() + ' nowUptimeMs=' + this.now().toString());
      try {
        if (repeat) { await this.checkRound(run); }
        const retained = this.candidates.get(key);
        if (retained) { await this.removeOwnedCandidate(target, key, retained, run, progress); }
        this.assertActive(run);
        if (this.now() >= deadline) { throw new ProbeError('adding', 'timeout'); }
        progress('adding');
        const id = await this.bounded(this.mutation(() => this.port.addCandidate({
          ssid: target.ssid, password: target.password, securityType: target.securityType
        }), 'addCandidateConfig', (createdId: number): void => {
          // Preserve a late known ID, but never connect or remove it after cancellation.
          if (Number.isInteger(createdId) && createdId >= 0) {
            this.candidates.set(key, { id: createdId, password: target.password });
          }
        }), 2000, 'addCandidateConfig', run);
        this.assertActive(run);
        if (!Number.isInteger(id) || id < 0) {
          throw new ProbeError('addCandidateConfig', '返回无效 networkId');
        }
        this.report('addCandidateConfig：重建成功，networkId=' + id.toString());
        if (this.now() < deadline) {
          try {
            const connected = await this.connectWindow(target, id, deadline, run, progress);
            progress(connected ? 'success' : 'timeout');
          } catch (error) {
            const issue = this.failure('connection', error as Error);
            this.assertActive(run);
            if (!repeat && (issue.code === 201 || issue.stage === 'unsubscribe')) { throw issue; }
            progress('error');
            this.report(issue.stage + '：' + issue.reason + '；固定窗口到期后删除并继续');
          }
        } else {
          this.report('固定窗口：添加返回时本窗口已过期，仅清理已知 networkId=' + id.toString());
          progress('timeout');
        }
        const remaining = deadline - this.now();
        if (remaining > 0) { await this.delay(remaining, run); }
        const record = this.candidates.get(key);
        if (record) { await this.removeOwnedCandidate(target, key, record, run, progress); }
      } catch (error) {
        const issue = this.failure('rebuild', error as Error);
        this.assertActive(run);
        progress(issue.reason === 'timeout' ? 'timeout' : 'error');
        if (!repeat) { throw issue; }
        this.report(issue.stage + '：' + issue.reason + '；本轮结束后重试');
        const remaining = deadline - this.now();
        if (remaining > 0) { await this.delay(remaining, run); }
      }
      if (!repeat) { return; }
      cycle++;
    }
  }

  private async checkRound(run: number): Promise<void> {
    if (this.pendingMutation !== undefined) {
      throw new ProbeError(this.pendingMutation, '系统写入尚未完成');
    }
    if (this.listenerToRemove) { this.detach(this.listenerToRemove); }
    if (!this.port.isWifiActive()) { throw new ProbeError('preflight', 'Wi-Fi 未开启'); }
    const denied = await this.bounded(this.port.deniedPermissions(), 2000, 'preflight', run);
    this.assertActive(run);
    if (denied.length > 0) { throw new ProbeError('preflight', '权限不足'); }
  }

  private removalRequired(target: TargetNetwork, record: CandidateRecord): boolean {
    if (!record.retiring) { return true; }
    const owned = this.port.ownsCandidate(target, record.id);
    if (owned === undefined) { throw new ProbeError('removeCandidateConfig', '上轮删除结果待确认'); }
    return owned;
  }

  private async removeOwnedCandidate(target: TargetNetwork, key: string, record: CandidateRecord, run: number,
    progress: (phase: PoolPhase) => void): Promise<void> {
    progress('removing');
    const id = record.id;
    if (!this.removalRequired(target, record)) { this.candidates.delete(key); return; }
    // Until deletion is confirmed this record can only be used for cleanup, never to connect.
    record.retiring = true;
    this.report('removeCandidateConfig：请求删除，networkId=' + id.toString() +
      ' uptimeMs=' + this.now().toString());
    await this.bounded(this.mutation(() => this.port.removeCandidate(id),
      'removeCandidateConfig', (): void => { this.candidates.delete(key); }), 2000, 'removeCandidateConfig', run);
    this.assertActive(run);
    this.report('removeCandidateConfig：删除完成，networkId=' + id.toString());
    let connected: boolean;
    try { connected = this.port.isConnected(); } catch (_) {
      this.report('断开诊断：状态查询失败；不阻止新窗口');
      return;
    }
    if (!connected) {
      progress('disconnected');
      this.report('断开诊断：Wi-Fi 当前未连接；不作为新窗口门槛');
    } else {
      this.report('断开诊断：Wi-Fi 仍连接；不阻止新窗口');
    }
  }

  private async connectWindow(target: TargetNetwork, id: number, deadline: number, run: number,
    progress: (phase: PoolPhase) => void): Promise<boolean> {
    const observation: ConnectionObservation = { targetConnected: false };
    const callback = (state: number): void => {
      if (run === this.generation && state === 0) { observation.targetConnected = false; }
    };
    let subscribed = false;
    let stage = 'connectToCandidateConfig';
    try {
      this.assertActive(run);
      this.port.subscribe(callback);
      subscribed = true;
      progress('connecting');
      this.port.connectCandidate(id);
      this.report(stage + '：固定窗口请求已提交，networkId=' + id.toString() +
        ' uptimeMs=' + this.now().toString());
      stage = 'connection';
      const connected = await this.observe(target, run, observation, Math.max(0, deadline - this.now()));
      this.assertActive(run);
      this.report(connected ? '连接结果：观察到目标连接；不代表新的 WPA 握手' : '连接结果：固定窗口连接观察超时');
      return connected;
    } catch (error) {
      throw this.failure(stage, error as Error);
    } finally {
      if (subscribed) {
        this.detach(callback);
      }
    }
  }

  private async switchPool(targets: PoolTarget[], run: number,
    onProgress?: (progress: PoolProgress) => void, repeat: boolean = true): Promise<void> {
    this.report(repeat ? 'AP 列表遍历：已启动，' + targets.length.toString() + ' 个目标，按各项观察超时切换' : '单次连接：已启动，请完成系统连接确认');
    let position = 0;
    let cycle = 1;
    while (true) {
      this.assertActive(run);
      if (repeat) {
        this.report('切换第 ' + cycle.toString() + ' 轮：目标 ' + (position + 1).toString() +
          '/' + targets.length.toString());
      }
      if (onProgress) { onProgress({ index: position, cycle: cycle, phase: 'connecting' }); }
      const timeoutMs = targets[position].timeoutMs;
      let requestedAt = this.now();
      try {
        if (repeat) { await this.checkRound(run); }
        const connected = await this.attempt(targets[position], run, timeoutMs,
          (startedAt: number): void => { requestedAt = startedAt; });
        this.assertActive(run);
        if (onProgress) {
          onProgress({ index: position, cycle: cycle, phase: connected ? 'success' : 'timeout' });
        }
      } catch (error) {
        const issue = this.failure('connection', error as Error);
        this.assertActive(run);
        if (issue.stage === 'stop') { throw issue; }
        if (onProgress) { onProgress({ index: position, cycle: cycle, phase: 'error' }); }
        if (!repeat) { throw issue; }
        this.report(issue.stage + '：' + issue.reason + '；本项计时结束后继续');
      }
      this.assertActive(run);
      if (!repeat) { return; }
      // Every request owns its full timeout slot, even if a result arrives early.
      // Ending the slot does not cancel an already submitted system connection.
      const remaining = requestedAt + timeoutMs - this.now();
      if (remaining > 0) { await this.delay(remaining, run); }
      this.assertActive(run);
      position++;
      if (position === targets.length) { position = 0; cycle++; }
    }
  }

  private async attempt(target: TargetNetwork, run: number, timeoutMs: number,
    onRequested: (requestedAt: number) => void): Promise<boolean> {
    const key = target.securityType.toString() + ':' + target.ssid;
    const observation: ConnectionObservation = { targetConnected: false };
    const callback = (state: number): void => {
      if (run === this.generation && state === 0) { observation.targetConnected = false; }
    };
    let subscribed = false;
    let stage = 'connection';
    try {
      this.assertActive(run);
      this.port.subscribe(callback);
      subscribed = true;
      let retained = this.candidates.get(key);
      if (retained && retained.retiring) {
        await this.removeOwnedCandidate(target, key, retained, run, (): void => { this.assertActive(run); });
        retained = undefined;
      }
      let id: number;
      if (retained && retained.password === target.password) {
        id = retained.id;
        this.report('复用候选配置：networkId=' + id.toString() + '；本轮不 add/remove');
      } else {
        stage = 'addCandidateConfig';
        if (retained) { this.report('配置已修改：重新初始化候选配置，不属于复用对照轮次'); }
        const adding = this.mutation(() => this.port.addCandidate({ ssid: target.ssid, password: target.password,
          securityType: target.securityType }), stage,
          (createdId: number): void => {
            // Remember a late result only for the original AP; never connect after cancellation.
            if (Number.isInteger(createdId) && createdId >= 0) {
              this.candidates.set(key, { id: createdId, password: target.password });
            }
          });
        id = await this.bounded(adding, 2000, stage, run);
        this.assertActive(run);
        if (!Number.isInteger(id) || id < 0) { throw new ProbeError(stage, '返回无效 networkId'); }
        this.report('addCandidateConfig：初始化成功，networkId=' + id.toString());
      }

      stage = 'connectToCandidateConfig';
      this.assertActive(run);
      const requestedAt = this.now();
      onRequested(requestedAt);
      this.port.connectCandidate(id);
      this.report('connectToCandidateConfig：请求已提交，networkId=' + id.toString() + '；记录是否再次弹窗');
      stage = 'connection';
      const connected = await this.observe(target, run, observation, timeoutMs);
      this.assertActive(run);
      if (connected) {
        this.report('连接结果：已请求本应用候选网络并观察到目标连接；不代表新的 WPA 握手');
      } else {
        this.report('连接结果：连接观察超时');
      }
      return connected;
    } catch (error) {
      throw this.failure(stage, error as Error);
    } finally {
      if (subscribed) {
        this.detach(callback);
      }
    }
  }

  private detach(callback: (state: number) => void): void {
    try {
      this.port.unsubscribe(callback);
      this.listenerToRemove = undefined;
    } catch (error) {
      this.listenerToRemove = callback;
      throw this.failure('unsubscribe', error as Error);
    }
  }

  private async observe(target: TargetNetwork, run: number,
    observation: ConnectionObservation, timeoutMs: number): Promise<boolean> {
    const deadline = this.now() + timeoutMs;
    while (this.now() < deadline) {
      this.assertActive(run);
      if (!this.port.isConnected()) {
        observation.targetConnected = false;
      } else {
        let link: LinkSnapshot;
        try {
          link = await this.bounded(this.port.linkedInfo(), Math.max(1, deadline - this.now()),
            'connection', run);
        } catch (error) {
          const issue = error as Error;
          if (issue instanceof ProbeError && issue.stage === 'connection' && issue.reason === 'timeout') {
            return false;
          }
          throw issue;
        }
        this.assertActive(run);
        observation.targetConnected = link.connected && link.ssid === target.ssid;
      }
      if (observation.targetConnected) { return true; }
      await this.delay(Math.min(100, Math.max(0, deadline - this.now())), run);
    }
    return false;
  }

  private mutation<T>(operation: () => Promise<T>, stage: string, settled: (value: T) => void): Promise<T> {
    this.pendingMutation = stage;
    this.pendingWriteError = undefined;
    let submitted: Promise<T>;
    try { submitted = operation(); } catch (error) {
      this.pendingMutation = undefined;
      throw this.failure(stage, error as Error);
    }
    const result = submitted.then((value: T) => {
      settled(value);
      this.pendingMutation = undefined;
      this.pendingWrite = undefined;
      return value;
    }, (error: Error) => {
      this.pendingMutation = undefined;
      this.pendingWrite = undefined;
      this.pendingWriteError = this.failure(stage, error);
      throw this.pendingWriteError;
    });
    this.pendingWrite = result.then((): void => {}, (): void => {});
    return result;
  }

  private failure(stage: string, error: Error): ProbeError {
    if (error instanceof ProbeError) { return error; }
    const code = (error as CodedError).code;
    return new ProbeError(stage, 'API 错误，code=' + (code === undefined ? 'unknown' : code.toString()), code);
  }

  private assertActive(run: number): void {
    if (run !== this.generation) { throw new ProbeError('stop', '已停止'); }
  }

  private delay(ms: number, run: number): Promise<void> {
    this.assertActive(run);
    return new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.cancelPending === cancel) { this.cancelPending = undefined; }
        resolve();
      }, ms);
      const cancel = (): void => {
        clearTimeout(timer);
        this.cancelPending = undefined;
        reject(new ProbeError('stop', '已停止'));
      };
      this.cancelPending = cancel;
    });
  }

  private bounded<T>(operation: Promise<T>, timeoutMs: number, stage: string, run: number): Promise<T> {
    this.assertActive(run);
    let cancel: () => void;
    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => reject(new ProbeError(stage, 'timeout')), timeoutMs);
      cancel = (): void => {
        clearTimeout(timer);
        reject(new ProbeError('stop', '已停止'));
      };
      this.cancelPending = cancel;
      operation.then((value: T) => {
        clearTimeout(timer);
        resolve(value);
      }, (error: Error) => {
        clearTimeout(timer);
        reject(error);
      });
    }).finally(() => {
      if (this.cancelPending === cancel) { this.cancelPending = undefined; }
    });
  }
}
