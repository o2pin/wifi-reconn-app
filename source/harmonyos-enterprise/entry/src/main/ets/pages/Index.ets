import { BusinessError, commonEventManager, deviceInfo, systemDateTime } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { createWifiProbe, USE_DEVICE_MAC } from '../controller/WifiProbeFactory';
import { StaReconnect, TargetNetwork, PoolTarget, PoolPhase, PoolProgress } from '../controller/ReconnectProbe';
import { NetworkStore, SavedNetwork, SwitchTarget } from '../controller/NetworkStore';
import { WifiScanCompat } from '../controller/WifiScanCompat';
import { HarmonyP2pPort } from '../controller/HarmonyP2pPort';
import { P2pScanController, P2pScanState, P2pRadioState } from '../controller/P2pScanController';
import { LaunchSession, LaunchState } from '../controller/LaunchSession';
import { LaunchMessage, receiveLaunch, releaseLaunch } from '../controller/LaunchInbox';
import { parseForegroundResume } from '../controller/LaunchCommand';

class UiColors {
  static readonly canvas: string = '#F4F7FB';
  static readonly surface: string = '#FFFFFF';
  static readonly border: string = '#DCE3EF';
  static readonly text: string = '#172B4D';
  static readonly secondary: string = '#607089';
  static readonly primary: string = '#2563EB';
  static readonly primarySoft: string = '#EAF1FF';
  static readonly success: string = '#16704A';
  static readonly successSoft: string = '#E8F5EE';
  static readonly warning: string = '#9A6700';
  static readonly warningSoft: string = '#FFF9EB';
  static readonly error: string = '#B42318';
  static readonly errorSoft: string = '#FDECEC';
  static readonly disabled: string = '#9AA8BC';
}

interface NetworkOption {
  ssid: string;
  securityType: number;
  rssi: number;
  visible: boolean;
}

interface PoolRowState {
  phase: PoolPhase | 'idle' | 'stopped';
  cycle: number;
}

interface PoolTimeoutDraft {
  ssid: string;
  securityType: number;
  text: string;
}

interface LaunchTargetRow {
  ssid: string;
  securityType: number;
  timeoutMs: number;
}

@Entry
@Component
struct Index {
  @State launchState: LaunchState = {
    source: 'ui', requestId: '', phase: 'idle', message: '', prepared: false,
    wifiTargets: [], wifiIndex: -1, wifiCycle: 0, wifiPhase: 'idle', p2pIntervalSeconds: 0
  };
  @State launchError: string = '';
  @State wifiState: 'unknown' | 'on' | 'off' = 'unknown';
  @State activeTab: number = 0;
  @State p2pIntervalText: string = '30';
  @State p2pSaving: boolean = false;
  @State p2pInputMessage: string = '';
  @State p2pNext: string = '—';
  @State p2pLines: string[] = [];
  @State p2pState: P2pScanState = {
    running: false, starting: false, stopping: false, supported: undefined,
    permission: 'unknown', wifi: 'unknown', p2p: 'unknown',
    message: '正在检查前置条件', lastResult: '—', requestCount: 0, nextAt: 0
  };
  @State ssid: string = '';
  @State password: string = '';
  @State passwordVisible: boolean = false;
  @State deviceMac: string = '';
  @State deviceMacDraft: string = '';
  @State deviceMacSaving: boolean = false;
  @State deviceMacMessage: string = '';
  @State connectionPhase: PoolPhase | 'idle' = 'idle';
  @State connectionMessage: string = '';
  @State security: number = wifiManager.WifiSecurityType.WIFI_SEC_TYPE_PSK;
  @State poolTimeoutDrafts: PoolTimeoutDraft[] = [];
  @State poolMessage: string = '';
  @State busy: boolean = false;
  @State poolRunning: boolean = false;
  @State poolSaving: boolean = false;
  @State ready: boolean = false;
  @State scanning: boolean = false;
  @State scanMessage: string = '点击扫描，选择目标 Wi-Fi';
  @State networks: NetworkOption[] = [];
  @State savedNetworks: SavedNetwork[] = [];
  @State switchPool: SwitchTarget[] = [];
  @State poolStates: PoolRowState[] = [];
  @State activePoolIndex: number = -1;
  @State lines: string[] = [];
  @StorageLink('wifiReconnForeground') @Watch('foregroundChanged') foreground: boolean = true;
  private store: NetworkStore = new NetworkStore();
  private scanner: WifiScanCompat = new WifiScanCompat();
  private poolScroller: Scroller = new Scroller();
  private scanResults: wifiManager.WifiScanInfo[] = [];
  private scanTimer: number = -1;
  private scanVersion: number = 0;
  private intentVersion: number = 0;
  private poolEdits: Promise<void> = Promise.resolve();
  private pageVisible: boolean = false;
  private wifiStateSubscribed: boolean = false;
  private wifiStateCallback = (_state: number): void => {
    if (this.pageVisible) { this.refreshWifiState(); }
  };
  private p2pIntent: number = 0;
  private p2pDisplayTimer: number = -1;
  private scanCallback: ((state: number) => void) | undefined = undefined;
  private pendingLaunch: LaunchMessage | undefined = undefined;
  private resumeSubscriber?: commonEventManager.CommonEventSubscriber = undefined;
  private resumeRequested: boolean = false;
  private resumeRetry: number = -1;
  private launchListener = (message: LaunchMessage): void => {
    if (message.error.length > 0) {
      this.launchError = message.error;
      return;
    }
    this.pendingLaunch = message;
    if (message.command?.resumeOnForeground === true) {
      this.resumeRequested = true;
      this.listenForResume();
    }
    this.runPendingLaunch();
  };
  private runtimeBundleName: string = '';
  private probe: StaReconnect = createWifiProbe(
    (line: string) => this.append(line),
    () => systemDateTime.getUptime(systemDateTime.TimeType.STARTUP), () => this.deviceMac);
  private p2p: P2pScanController = new P2pScanController(new HarmonyP2pPort(),
    (state: P2pScanState): void => {
      this.launch.observeP2p(state);
      if (this.pageVisible) {
        this.p2pState = state;
        this.updateP2pCountdown();
      }
    },
    (line: string): void => this.appendP2p(line),
    () => systemDateTime.getUptime(systemDateTime.TimeType.STARTUP));
  private launch: LaunchSession = new LaunchSession(this.probe, this.p2p,
    (state: LaunchState): void => {
      if (this.resumeRequested && (state.phase === 'stopping' || state.phase === 'stopped' ||
        state.phase === 'rejected')) {
        this.resumeRequested = false;
        this.releaseResumeListener();
      }
      if (this.pageVisible) {
        if (this.launchState.source === 'ui' && state.source === 'hdc') { this.prepareUiForLaunch(); }
        this.launchState = state;
      }
    },
    (line: string): void => {
      const prefix = USE_DEVICE_MAC ? 'bundle=' + this.runtimeBundleName + ' ' : '';
      hilog.info(0x1004, 'WifiReconnCmd', '%{public}s', prefix + line);
    }, (): string => util.generateRandomUUID(), USE_DEVICE_MAC);

  private listenForResume(): void {
    if (this.resumeSubscriber || !this.resumeRequested || !this.pageVisible || !this.foreground) { return; }
    try {
      const resumeEvent = this.runtimeBundleName + '.FOREGROUND_RESUME';
      const subscriber = commonEventManager.createSubscriberSync({ events: [resumeEvent] });
      this.resumeSubscriber = subscriber;
      const receive = (event: commonEventManager.CommonEventData): void => {
        if (this.resumeSubscriber !== subscriber || !this.foreground || !this.pageVisible ||
          !this.ready || !event || event.event !== resumeEvent || !event.data) { return; }
        const message = parseForegroundResume(event.data);
        if (message) { this.launch.resume(message, systemDateTime.getUptime(systemDateTime.TimeType.STARTUP)); }
      };
      if (deviceInfo.sdkApiVersion >= 20) {
        commonEventManager.subscribeToEvent(subscriber, receive).then(() => {
          if (this.resumeSubscriber === subscriber) { this.launch.setResumeTransportReady(true); }
          else { this.unsubscribeResume(subscriber); }
        }).catch((error: BusinessError) => {
          if (this.resumeSubscriber === subscriber) { this.retryResumeListener(error); }
        });
      } else {
        commonEventManager.subscribe(subscriber, (error: BusinessError, event: commonEventManager.CommonEventData) => {
          if (this.resumeSubscriber !== subscriber) { return; }
          if (error && error.code) { this.retryResumeListener(error); } else { receive(event); }
        });
        this.launch.setResumeTransportReady(true);
      }
    } catch (error) { this.retryResumeListener(error as BusinessError); }
  }

  private retryResumeListener(error: BusinessError): void {
    this.releaseResumeListener();
    hilog.warn(0x1004, 'WifiReconn', '恢复事件订阅失败，code=%{public}d', error.code);
    if (this.pageVisible && this.foreground && this.resumeRequested) {
      this.resumeRetry = setTimeout(() => { this.resumeRetry = -1; this.listenForResume(); }, 2000);
    }
  }

  private releaseResumeListener(): void {
    if (this.resumeRetry >= 0) { clearTimeout(this.resumeRetry); this.resumeRetry = -1; }
    const subscriber = this.resumeSubscriber;
    this.resumeSubscriber = undefined;
    this.launch.setResumeTransportReady(false);
    if (subscriber) { this.unsubscribeResume(subscriber); }
  }

  private unsubscribeResume(subscriber: commonEventManager.CommonEventSubscriber): void {
    try { commonEventManager.unsubscribe(subscriber); } catch (_) {}
  }

  aboutToAppear(): void {
    this.runtimeBundleName = (this.getUIContext().getHostContext() as common.UIAbilityContext).abilityInfo.bundleName;
    this.pageVisible = true;
    this.refreshWifiState();
    try {
      wifiManager.on('wifiStateChange', this.wifiStateCallback);
      this.wifiStateSubscribed = true;
    } catch (_) { this.append('Wi-Fi 状态监听失败，操作前将重新检查'); }
    receiveLaunch(this.launchListener);
    this.loadSettings();
    this.probe.checkPermissions().catch(() => this.append('权限查询失败'));
    this.checkP2p();
  }

  aboutToDisappear(): void {
    this.pageVisible = false;
    if (this.wifiStateSubscribed) {
      try { wifiManager.off('wifiStateChange', this.wifiStateCallback); }
      catch (_) { this.append('Wi-Fi 状态监听清理失败'); }
      this.wifiStateSubscribed = false;
    }
    releaseLaunch(this.launchListener);
    this.pendingLaunch = undefined;
    this.resumeRequested = false;
    this.releaseResumeListener();
    this.launch.setAvailable(false, true);
    this.clearScan();
    this.stopForEdit();
    this.p2pIntent++;
    this.clearP2pCountdown();
    this.p2p.dispose().catch((error: Error) => this.appendP2p('清理失败：' + error.message));
    this.password = '';
    this.passwordVisible = false;
  }

  private foregroundChanged(): void {
    if (!this.foreground) {
      this.pendingLaunch = undefined;
      this.launch.setAvailable(false);
      this.passwordVisible = false;
      this.clearScan();
      this.stopForEdit();
      this.stopP2p('已切入后台，定时扫描已停止');
    } else if (this.pageVisible) {
      this.refreshWifiState();
      this.listenForResume();
      this.launch.setAvailable(this.ready);
      this.runPendingLaunch();
      this.checkP2p();
    }
  }

  private async loadSettings(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const saved = await this.store.initialize(context);
      const pool = await this.store.loadSwitchPool();
      const p2pInterval = await this.store.loadP2pInterval();
      const deviceMac = USE_DEVICE_MAC ? await this.store.loadDeviceMac() : '';
      if (!this.pageVisible) { return; }
      this.deviceMac = deviceMac;
      this.deviceMacDraft = deviceMac;
      this.savedNetworks = saved;
      this.switchPool = pool;
      this.p2pIntervalText = p2pInterval.toString();
      this.restorePassword();
      this.rebuildNetworks();
      this.ready = true;
      this.launch.setAvailable(this.foreground && this.pageVisible);
      this.runPendingLaunch();
    } catch (error) {
      this.append('读取已保存配置失败，code=' + this.errorCode(error as Error));
    }
  }

  private runPendingLaunch(): void {
    if (!this.ready || !this.foreground || !this.pageVisible || !this.pendingLaunch) { return; }
    const message = this.pendingLaunch;
    this.pendingLaunch = undefined;
    const command = message.command;
    if (!command) { return; }
    this.launchError = '';
    this.refreshWifiState();
    this.launch.submit(command);
  }

  private async saveDeviceMac(): Promise<void> {
    if (!this.ready || this.busy || this.deviceMacSaving) { return; }
    this.deviceMacSaving = true;
    try {
      this.deviceMac = await this.store.saveDeviceMac(this.deviceMacDraft);
      this.deviceMacDraft = this.deviceMac;
      this.deviceMacMessage = '已保存，手机及电脑发起的 STA 连接将使用此地址。';
    } catch (error) {
      this.deviceMacMessage = (error as Error).message;
    } finally {
      this.deviceMacSaving = false;
    }
  }

  private refreshWifiState(): void {
    try { this.wifiState = this.probe.isWifiActive() ? 'on' : 'off'; }
    catch (_) { this.wifiState = 'unknown'; }
  }

  private wifiStateLabel(): string {
    if (this.wifiState === 'on') { return 'Wi-Fi 已开启'; }
    if (this.wifiState === 'off') { return 'Wi-Fi 未开启，请先在系统设置中开启'; }
    return 'Wi-Fi 状态查询失败，请重试';
  }

  private requireWifiOn(): void {
    this.refreshWifiState();
    if (this.wifiState !== 'on') { throw new Error(this.wifiStateLabel()); }
  }

  private prepareUiForLaunch(): void {
    this.clearScan();
    this.intentVersion++;
    this.busy = false;
    this.poolRunning = false;
    this.connectionPhase = 'idle';
    this.connectionMessage = '';
    this.finishPoolDisplay();
    this.p2pIntent++;
    this.clearP2pCountdown();
  }

  private async returnToUi(): Promise<void> {
    this.pendingLaunch = undefined;
    await this.launch.returnToUi();
    this.launchError = '';
  }

  private launchPhaseLabel(): string {
    if (this.launchState.phase === 'accepted') { return '命令已接收'; }
    if (this.launchState.phase === 'preparing') { return USE_DEVICE_MAC ? '正在用设备 MAC 试连接' : '正在试连接，请完成系统确认'; }
    if (this.launchState.phase === 'ready') { return '准备完成，等待 HDC 开始'; }
    if (this.launchState.phase === 'starting') { return '正在开始'; }
    if (this.launchState.phase === 'running') { return '正在运行'; }
    if (this.launchState.phase === 'pausing') { return '正在暂停'; }
    if (this.launchState.phase === 'paused') { return '任务已暂停'; }
    if (this.launchState.phase === 'resumeready') { return '等待电脑恢复任务'; }
    if (this.launchState.phase === 'stopping') { return '正在停止'; }
    if (this.launchState.phase === 'stopped') { return '已停止'; }
    if (this.launchState.phase === 'rejected') { return '命令未完成'; }
    return '等待命令';
  }

  private launchWifiLabel(): string {
    if (this.launchState.wifiPhase === 'adding') { return '正在添加本轮候选'; }
    if (this.launchState.wifiPhase === 'removing') { return '本轮到期，正在删除候选'; }
    if (this.launchState.wifiPhase === 'disconnecting') { return '正在断开目标热点'; }
    if (this.launchState.wifiPhase === 'disconnected') { return USE_DEVICE_MAC ? '已离开目标热点' : '本轮已删除，当前未连接'; }
    if (this.launchState.wifiPhase === 'connecting') { return '正在连接'; }
    if (this.launchState.wifiPhase === 'success') { return '本次尝试成功'; }
    if (this.launchState.wifiPhase === 'timeout') { return '本次尝试超时'; }
    if (this.launchState.wifiPhase === 'error') { return '本次尝试失败'; }
    return '已停止';
  }

  private errorCode(error: Error): string {
    const code = (error as BusinessError).code;
    return code === undefined ? 'unknown' : code.toString();
  }

  private appendP2p(line: string): void {
    const text = new Date().toISOString() + ' ' + line;
    if (this.pageVisible) { this.p2pLines = this.p2pLines.concat([text]).slice(-16); }
    hilog.info(0x1002, 'P2pScan', '%{public}s', text);
  }

  private checkP2p(): void {
    this.p2p.refresh().catch((error: Error) => this.appendP2p('状态检查失败：' + error.message));
  }

  private clearP2pCountdown(): void {
    if (this.p2pDisplayTimer !== -1) {
      clearTimeout(this.p2pDisplayTimer);
      this.p2pDisplayTimer = -1;
    }
  }

  private updateP2pCountdown(): void {
    this.clearP2pCountdown();
    const now = systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
    this.p2pNext = this.p2pState.nextAt > 0
      ? Math.max(0, Math.ceil((this.p2pState.nextAt - now) / 1000)).toString() + ' 秒后' : '—';
    if (this.pageVisible && this.foreground && this.p2pState.running) {
      this.p2pDisplayTimer = setTimeout(() => this.updateP2pCountdown(), 1000);
    }
  }

  private p2pBusy(): boolean {
    return this.p2pSaving || this.p2pState.running || this.p2pState.starting || this.p2pState.stopping;
  }

  private async startP2p(): Promise<void> {
    if (!this.ready || !this.foreground || !this.pageVisible || this.p2pBusy()) { return; }
    const seconds = Number(this.p2pIntervalText);
    if (!Number.isInteger(seconds) || seconds < 1 || seconds > 3600) {
      this.p2pInputMessage = '扫描间隔请输入 1～3600 秒的整数';
      return;
    }
    const intent = ++this.p2pIntent;
    this.p2pInputMessage = '';
    this.p2pSaving = true;
    try {
      await this.store.saveP2pInterval(seconds);
      if (intent !== this.p2pIntent || !this.pageVisible || !this.foreground) { return; }
      await this.p2p.start(seconds);
    } catch (error) {
      this.p2pInputMessage = '无法开始：' + (error as Error).message;
    } finally {
      if (this.pageVisible) { this.p2pSaving = false; }
    }
  }

  private stopP2p(reason: string = '用户已停止定时扫描'): void {
    this.p2pIntent++;
    this.clearP2pCountdown();
    this.p2p.stop(reason).catch((error: Error) => this.appendP2p('停止失败：' + error.message));
  }

  private radioLabel(state: P2pRadioState): string {
    if (state === 'on') { return '已开启'; }
    if (state === 'off') { return '已关闭'; }
    if (state === 'starting') { return '正在开启'; }
    if (state === 'stopping') { return '正在关闭'; }
    if (state === 'idle') { return '空闲'; }
    return '待确认';
  }

  private append(line: string): void {
    const text = new Date().toISOString() + ' ' + line;
    this.lines = this.lines.concat([text]).slice(-24);
    hilog.info(0x1001, 'WifiReconn', '%{public}s', text);
  }

  private savedFor(ssid: string, security: number): SavedNetwork | undefined {
    return this.savedNetworks.find((item: SavedNetwork) => item.ssid === ssid && item.securityType === security);
  }

  private restorePassword(): void {
    this.passwordVisible = false;
    const saved = this.savedFor(this.ssid, this.security);
    this.password = saved ? saved.password : '';
  }

  private savedStatus(): string {
    const saved = this.savedFor(this.ssid, this.security);
    if (!saved) { return '未保存配置，加入切换池时保存密码'; }
    return saved.password === this.password ? '已保存密码，可加入切换池' : '密码已修改，再次加入切换池以保存';
  }

  private stopForEdit(): void {
    this.intentVersion++;
    if (this.probe.isRunning()) { this.probe.stop(); }
    this.busy = false;
    this.poolRunning = false;
    this.connectionPhase = 'idle';
    this.connectionMessage = '';
    this.finishPoolDisplay();
  }

  private finishPoolDisplay(): void {
    this.activePoolIndex = -1;
    this.poolStates = this.poolStates.map((state: PoolRowState): PoolRowState =>
      state.phase === 'connecting' ? { phase: 'stopped', cycle: state.cycle } : state);
  }

  private updatePoolProgress(progress: PoolProgress): void {
    const states = this.poolStates.slice();
    states[progress.index] = { phase: progress.phase, cycle: progress.cycle };
    this.poolStates = states;
    this.activePoolIndex = progress.index;
    if (progress.phase === 'connecting') {
      this.poolScroller.scrollToIndex(progress.index, true, ScrollAlign.CENTER);
    }
  }

  private poolRowColor(index: number): string {
    const phase = this.poolStates[index]?.phase;
    if (phase === 'connecting') { return UiColors.primary; }
    if (phase === 'success') { return UiColors.success; }
    if (phase === 'timeout' || phase === 'error') { return UiColors.error; }
    return UiColors.secondary;
  }

  private poolRowBackground(index: number): string {
    if (this.activePoolIndex !== index) { return '#00000000'; }
    const phase = this.poolStates[index]?.phase;
    if (phase === 'connecting') { return UiColors.primarySoft; }
    if (phase === 'success') { return UiColors.successSoft; }
    if (phase === 'timeout' || phase === 'error') { return UiColors.errorSoft; }
    return UiColors.canvas;
  }

  private poolRowStatus(index: number): string {
    const state = this.poolStates[index];
    if (!state || state.phase === 'idle') { return '等待轮询'; }
    let label = '已停止';
    if (state.phase === 'connecting') { label = '正在连接…'; }
    else if (state.phase === 'disconnecting') { label = '正在断开目标热点'; }
    else if (state.phase === 'disconnected') { label = '已离开目标热点'; }
    else if (state.phase === 'success') { label = '本次尝试成功'; }
    else if (state.phase === 'timeout') { label = '本次尝试超时'; }
    else if (state.phase === 'error') { label = '本次尝试失败'; }
    return (this.activePoolIndex === index ? '当前项 · ' : '') +
      '第 ' + state.cycle.toString() + ' 轮 · ' + label;
  }

  private poolTimeoutText(target: SwitchTarget): string {
    const draft = this.poolTimeoutDrafts.find((item: PoolTimeoutDraft) =>
      item.ssid === target.ssid && item.securityType === target.securityType);
    return draft ? draft.text : target.timeoutSeconds.toString();
  }

  private hasPoolTimeoutDraft(target: SwitchTarget): boolean {
    return this.poolTimeoutDrafts.some((item: PoolTimeoutDraft) =>
      item.ssid === target.ssid && item.securityType === target.securityType);
  }

  private validPoolTimeout(target: SwitchTarget): boolean {
    const seconds = Number(this.poolTimeoutText(target));
    return Number.isInteger(seconds) && seconds >= 1 && seconds <= 300;
  }

  private editPoolTimeout(target: SwitchTarget, text: string): void {
    if (this.poolRunning) { this.stopForEdit(); }
    const drafts = this.poolTimeoutDrafts.filter((item: PoolTimeoutDraft) =>
      item.ssid !== target.ssid || item.securityType !== target.securityType);
    if (text !== target.timeoutSeconds.toString()) {
      drafts.push({ ssid: target.ssid, securityType: target.securityType, text: text });
    }
    this.poolTimeoutDrafts = drafts;
    this.poolMessage = '';
  }

  private savePoolTimeout(target: SwitchTarget): void {
    if (this.poolSaving || !this.hasPoolTimeoutDraft(target)) { return; }
    if (!this.validPoolTimeout(target)) {
      this.poolMessage = '时长请输入 1～300 秒的整数';
      return;
    }
    const text = this.poolTimeoutText(target);
    const seconds = Number(text);
    this.enqueuePoolEdit(async (): Promise<void> => {
      const current = await this.store.loadSwitchPool();
      const next = await this.store.saveSwitchPool(current.map((item: SwitchTarget): SwitchTarget =>
        item.ssid === target.ssid && item.securityType === target.securityType
          ? { ssid: item.ssid, securityType: item.securityType, timeoutSeconds: seconds } : item));
      if (this.pageVisible) {
        this.switchPool = next;
        this.poolTimeoutDrafts = this.poolTimeoutDrafts.filter((item: PoolTimeoutDraft) =>
          item.ssid !== target.ssid || item.securityType !== target.securityType || item.text !== text);
      }
    }, false);
  }

  private enqueuePoolEdit(edit: () => Promise<void>, stopConnection: boolean = true): void {
    if (stopConnection) { this.stopForEdit(); }
    this.poolSaving = true;
    this.poolMessage = '';
    const update = this.poolEdits.then(edit).catch((error: Error) => {
      this.poolMessage = '保存切换池失败，请重试';
      this.append('保存切换池失败，code=' + this.errorCode(error));
    });
    this.poolEdits = update;
    update.then(() => {
      if (this.poolEdits === update) { this.poolSaving = false; }
    });
  }

  private addSwitchTarget(): void {
    if (!this.ready) { return; }
    if (this.ssid.length === 0 || this.password.length === 0) {
      this.append('请先选择 AP 并填写密码，再加入切换池');
      return;
    }
    const target: TargetNetwork = { ssid: this.ssid, password: this.password, securityType: this.security };
    this.enqueuePoolEdit(async (): Promise<void> => {
      const saved = await this.store.save(target);
      const current = await this.store.loadSwitchPool();
      const existed = current.some((item: SwitchTarget) =>
        item.ssid === target.ssid && item.securityType === target.securityType);
      const next = await this.store.saveSwitchPool(current.concat([
        { ssid: target.ssid, securityType: target.securityType, timeoutSeconds: 10 }
      ]));
      if (this.pageVisible) {
        this.savedNetworks = saved;
        this.switchPool = next;
        this.poolStates = [];
        this.rebuildNetworks();
        this.append(existed ? '已更新切换目标配置，顺序保持不变' : '已加入切换池，当前 ' + next.length.toString() + ' 个目标');
      }
    });
  }

  private removeSwitchTarget(target: SwitchTarget): void {
    this.enqueuePoolEdit(async (): Promise<void> => {
      const current = await this.store.loadSwitchPool();
      const next = await this.store.saveSwitchPool(current.filter((item: SwitchTarget) =>
        item.ssid !== target.ssid || item.securityType !== target.securityType));
      if (this.pageVisible) {
        this.switchPool = next;
        this.poolStates = [];
        this.poolTimeoutDrafts = this.poolTimeoutDrafts.filter((item: PoolTimeoutDraft) =>
          item.ssid !== target.ssid || item.securityType !== target.securityType);
        this.append('已从切换池移出，保存的密码与候选配置保留');
      }
    });
  }

  private async connectSelected(): Promise<void> {
    if (!this.ready || this.poolSaving || this.busy) { return; }
    if (this.ssid.length === 0 || this.password.length === 0) {
      this.connectionPhase = 'error';
      this.connectionMessage = '请先选择 Wi-Fi 并填写密码';
      return;
    }
    const target: TargetNetwork = { ssid: this.ssid, password: this.password, securityType: this.security };
    const intent = ++this.intentVersion;
    this.busy = true;
    this.connectionPhase = 'connecting';
    this.connectionMessage = '正在准备连接…';
    try {
      await this.probe.stopAndWait();
      await this.poolEdits;
      if (intent !== this.intentVersion || !this.foreground || !this.pageVisible) { return; }
      this.requireWifiOn();
      await this.probe.connectOnce(target, 60000, (progress: PoolProgress): void => {
        if (intent !== this.intentVersion || !this.foreground || !this.pageVisible) { return; }
        this.connectionPhase = progress.phase;
        if (progress.phase === 'disconnecting' || progress.phase === 'disconnected') {
          this.connectionMessage = progress.phase === 'disconnecting' ? '正在断开目标热点' : '已离开目标热点';
        } else {
          this.connectionMessage = progress.phase === 'connecting' ?
            (USE_DEVICE_MAC ? '已提交设备 MAC 配置，正在等待目标连接…' : '正在连接，请完成系统确认…') :
            progress.phase === 'success' ? '本次连接成功，可加入切换池' :
            progress.phase === 'timeout' ? '本次连接超时，可再次尝试' : '本次连接失败，请查看运行记录';
        }
      });
    } catch (error) {
      if (intent === this.intentVersion) {
        this.connectionPhase = 'error';
        this.connectionMessage = (error as Error).message;
      }
    } finally {
      if (intent === this.intentVersion) {
        this.busy = false;
        if (this.connectionPhase === 'connecting') {
          this.connectionPhase = 'error';
          this.connectionMessage = '连接未完成，请查看运行记录';
        }
      }
    }
  }

  private async startPool(): Promise<void> {
    if (!this.ready || this.poolSaving || this.busy) { return; }
    if (this.switchPool.length !== 2) {
      this.poolMessage = '手机模式需要两个真实 AP；单 AP 请使用电脑端脚本';
      return;
    }
    if (this.poolTimeoutDrafts.length > 0) {
      this.poolMessage = '请先保存各 AP 的时长';
      return;
    }
    const targets: PoolTarget[] = [];
    for (const item of this.switchPool) {
      const saved = this.savedFor(item.ssid, item.securityType);
      if (!saved || saved.password.length === 0) {
        this.append('切换目标缺少密码，请重新选择并加入切换池');
        return;
      }
      targets.push({ ssid: saved.ssid, password: saved.password, securityType: saved.securityType,
        timeoutMs: item.timeoutSeconds * 1000 });
    }
    const intent = ++this.intentVersion;
    this.busy = true;
    this.poolRunning = true;
    this.connectionPhase = 'idle';
    this.connectionMessage = '';
    this.poolMessage = '';
    this.activePoolIndex = -1;
    this.poolStates = targets.map((): PoolRowState => ({ phase: 'idle', cycle: 0 }));
    try {
      await this.probe.stopAndWait();
      await this.poolEdits;
      if (intent !== this.intentVersion || !this.foreground) { return; }
      await this.probe.repeatPool(targets,
        (progress: PoolProgress): void => {
          if (intent === this.intentVersion && this.foreground && this.pageVisible) {
            this.updatePoolProgress(progress);
          }
        });
    } catch (error) {
      if (intent === this.intentVersion) {
        this.poolMessage = (error as Error).message;
        this.append(this.poolMessage);
      }
    }
    finally {
      if (intent === this.intentVersion) {
        this.busy = false;
        this.poolRunning = false;
        this.finishPoolDisplay();
      }
    }
  }

  private clearScan(): void {
    this.scanVersion++;
    if (this.scanTimer !== -1) {
      clearTimeout(this.scanTimer);
      this.scanTimer = -1;
    }
    const callback = this.scanCallback;
    this.scanCallback = undefined;
    this.scanning = false;
    if (callback) {
      try { wifiManager.off('wifiScanStateChange', callback); }
      catch (error) { this.append('扫描监听取消失败，code=' + this.errorCode(error as Error)); }
    }
  }

  private rebuildNetworks(): void {
    const strongest = new Map<string, NetworkOption>();
    for (const info of this.scanResults) {
      if (info.ssid.length === 0) { continue; }
      const key = info.ssid + ':' + info.securityType.toString();
      const previous = strongest.get(key);
      if (!previous || info.rssi > previous.rssi) {
        strongest.set(key, { ssid: info.ssid, securityType: info.securityType, rssi: info.rssi, visible: true });
      }
    }
    for (const saved of this.savedNetworks) {
      const key = saved.ssid + ':' + saved.securityType.toString();
      if (!strongest.has(key)) {
        strongest.set(key, { ssid: saved.ssid, securityType: saved.securityType, rssi: -999, visible: false });
      }
    }
    const found: NetworkOption[] = [];
    for (const info of strongest.values()) { found.push(info); }
    this.networks = found.sort((a: NetworkOption, b: NetworkOption) => b.rssi - a.rssi);
  }

  private updateNetworks(): void {
    this.scanResults = wifiManager.getScanInfoList();
    this.rebuildNetworks();
  }

  private finishScan(message: string): void {
    this.clearScan();
    this.scanMessage = message;
    this.append(message);
  }

  private async scanNetworks(): Promise<void> {
    // Every click replaces the previous scan listener/wait; it never stops a connection task.
    this.clearScan();
    const version = ++this.scanVersion;
    try {
      if (!wifiManager.isWifiActive()) {
        this.scanMessage = '请先打开手机 Wi-Fi';
        return;
      }
      this.updateNetworks();
      this.scanning = true;
      this.scanMessage = '准备扫描；旧版系统可能需要定位授权';
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const allowed = await this.scanner.ensurePermissions(context);
      if (version !== this.scanVersion || !this.pageVisible || !this.foreground) { return; }
      if (!allowed) {
        this.finishScan('未获定位权限，当前为缓存结果；仍可手输 SSID 或使用已保存配置');
        return;
      }
      if (!wifiManager.isWifiActive()) {
        this.finishScan('Wi-Fi 未开启，请先打开手机 Wi-Fi');
        return;
      }
      this.scanMessage = '正在扫描，点击可重新刷新';
      this.scanCallback = (state: number): void => {
        if (version !== this.scanVersion) { return; }
        try {
          if (state === 1) {
            this.updateNetworks();
            this.finishScan('扫描完成，点击列表配置网络');
          } else if (state === 0) {
            this.finishScan('扫描失败，保留已有结果');
          }
        } catch (error) { this.finishScan('读取扫描结果失败，code=' + this.errorCode(error as Error)); }
      };
      wifiManager.on('wifiScanStateChange', this.scanCallback);
      this.scanTimer = setTimeout(() => {
        if (version === this.scanVersion) { this.finishScan('扫描超时，保留已有结果'); }
      }, 8000);
      this.scanner.startScan();
      this.append('Wi-Fi 扫描请求已提交');
    } catch (error) {
      if (version === this.scanVersion) {
        this.finishScan('扫描失败，保留缓存结果，code=' + this.errorCode(error as Error));
      }
    }
  }

  private supported(info: NetworkOption): boolean {
    return info.securityType === wifiManager.WifiSecurityType.WIFI_SEC_TYPE_PSK ||
      info.securityType === wifiManager.WifiSecurityType.WIFI_SEC_TYPE_SAE;
  }

  private securityLabel(info: NetworkOption): string {
    if (info.securityType === wifiManager.WifiSecurityType.WIFI_SEC_TYPE_PSK) { return 'WPA / WPA2 PSK'; }
    if (info.securityType === wifiManager.WifiSecurityType.WIFI_SEC_TYPE_SAE) { return 'WPA3 SAE'; }
    return '安全类型 ' + info.securityType.toString() + '（暂不支持）';
  }

  private selectNetwork(info: NetworkOption): void {
    if (!this.ready || !this.supported(info)) { return; }
    this.stopForEdit();
    this.ssid = info.ssid;
    this.security = info.securityType;
    this.restorePassword();
  }

  @Builder
  private wifiStatus() {
    Text(this.wifiStateLabel()).id('wifi-preflight-state')
      .fontSize(13).fontColor(this.wifiState === 'on' ? UiColors.success : UiColors.error)
      .width('100%').padding(10).borderRadius(8)
      .backgroundColor(this.wifiState === 'on' ? UiColors.successSoft : UiColors.errorSoft)
  }

  @Builder
  private wifiContent() {
    Scroll() {
    Column({ space: 12 }) {
      Column({ space: 10 }) {
      Text('Wi-Fi 重连').fontSize(20).fontWeight(FontWeight.Bold).fontColor(UiColors.text).width('100%')
      this.wifiStatus()
      if (USE_DEVICE_MAC) {
        Column({ space: 8 }) {
          Text('企业版 · 本机 WLAN MAC').fontSize(16).fontWeight(FontWeight.Medium)
          Text('首次使用请填写「设置 → 关于手机 → 状态信息」中的 WLAN MAC 地址。')
            .fontSize(12).fontColor(UiColors.secondary)
          TextInput({ text: this.deviceMacDraft, placeholder: '例如 00:11:22:33:44:55' })
            .id('enterprise-device-mac').enabled(this.ready && !this.busy && !this.deviceMacSaving)
            .onChange((value: string) => { this.deviceMacDraft = value; this.deviceMacMessage = ''; })
          Button('保存设备 MAC').id('enterprise-save-device-mac')
            .enabled(this.ready && !this.busy && !this.deviceMacSaving &&
              this.deviceMacDraft.length > 0 && this.deviceMacDraft !== this.deviceMac)
            .onClick(() => { this.saveDeviceMac(); })
          if (this.deviceMacMessage.length > 0) { Text(this.deviceMacMessage).fontSize(12) }
        }.width('100%').alignItems(HorizontalAlign.Start).padding(16)
          .backgroundColor(UiColors.surface).borderRadius(16)
      }
      Text(this.poolRunning ? '双真实 AP 切换运行中' :
        (USE_DEVICE_MAC ? '手机可在两个测试热点间切换' : '手机模式：配置两个真实 AP，完成首次确认后切换'))
        .fontSize(13).fontColor(UiColors.secondary).width('100%')
      Row({ space: 10 }) {
        Button(this.scanning ? '刷新扫描' : '扫描 Wi-Fi', { type: ButtonType.Normal })
          .height(44).fontSize(13).fontWeight(FontWeight.Medium).borderRadius(12)
          .backgroundColor(UiColors.primarySoft).fontColor(UiColors.primary).onClick(() => { this.scanNetworks(); })
        Text(this.scanMessage).fontSize(12).fontColor(UiColors.secondary).layoutWeight(1)
      }.width('100%')
      if (this.networks.length > 0) {
        List({ space: 4 }) {
          ForEach(this.networks, (info: NetworkOption) => {
            ListItem() {
              Row({ space: 8 }) {
                Column({ space: 2 }) {
                  Text(info.ssid).fontSize(15).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(this.securityLabel(info)).fontSize(11).fontColor(UiColors.secondary)
                  if (this.savedFor(info.ssid, info.securityType)) {
                    Text('已保存密码').fontSize(11).fontColor(UiColors.success)
                  }
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                Text(info.visible ? info.rssi.toString() + ' dBm' : '已保存 · 未扫描到').fontSize(11)
                if (this.ssid === info.ssid && this.security === info.securityType) { Text('✓').fontColor(UiColors.primary) }
              }.padding(8).width('100%')
                .backgroundColor(this.ssid === info.ssid && this.security === info.securityType ? UiColors.primarySoft : UiColors.canvas)
                .borderRadius(10).opacity(this.supported(info) ? 1 : 0.5)
            }.enabled(this.ready && this.supported(info)).onClick(() => { this.selectNetwork(info); })
          }, (info: NetworkOption) => info.ssid + ':' + info.securityType.toString() + ':' + info.rssi.toString() + ':' +
            (this.savedFor(info.ssid, info.securityType) ? 'saved' : 'new'))
        }.height(148).width('100%')
      }
      }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
        .border({ width: 1, color: UiColors.border })
      Column({ space: 10 }) {
      Text('连接配置').fontSize(14).fontWeight(FontWeight.Medium).fontColor(UiColors.text).width('100%')
      TextInput({ text: this.ssid, placeholder: '扫描选择，或手动输入 SSID' }).enabled(this.ready)
        .height(44).fontSize(14).backgroundColor(UiColors.canvas).borderRadius(12)
        .onChange((value: string) => { this.stopForEdit(); this.ssid = value; this.restorePassword(); })
      Text(this.savedStatus()).fontSize(12).fontColor(UiColors.success).width('100%')
      TextInput({ text: this.password, placeholder: 'Wi-Fi 密码' }).type(InputType.Password).enabled(this.ready)
        .showPasswordIcon(true).showPassword(this.passwordVisible).enableAutoFill(false)
        .onSecurityStateChange((visible: boolean) => { this.passwordVisible = visible; })
        .height(44).fontSize(14).backgroundColor(UiColors.canvas).borderRadius(12)
        .onChange((value: string) => { this.stopForEdit(); this.password = value; })
      Select([{ value: 'WPA / WPA2 PSK' }, { value: 'WPA3 SAE' }])
        .selected(this.security === wifiManager.WifiSecurityType.WIFI_SEC_TYPE_PSK ? 0 : 1)
        .value(this.security === wifiManager.WifiSecurityType.WIFI_SEC_TYPE_PSK ? 'WPA / WPA2 PSK' : 'WPA3 SAE')
        .onSelect((index: number) => {
          this.stopForEdit();
          this.security = index === 0 ? wifiManager.WifiSecurityType.WIFI_SEC_TYPE_PSK : wifiManager.WifiSecurityType.WIFI_SEC_TYPE_SAE;
          this.restorePassword();
        }).enabled(this.ready).height(44).width('100%').font({ size: 14 })
          .backgroundColor(UiColors.canvas).borderRadius(12)
      Text(this.connectionMessage.length > 0 ? this.connectionMessage :
        (USE_DEVICE_MAC ? '保存本机 MAC 后可连接测试热点。' : '先连接完成系统确认，再加入切换池。'))
        .id('wifi-connection-status').fontSize(12).width('100%').height(48).maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis }).padding({ left: 12, right: 12 }).borderRadius(10)
        .fontColor(this.connectionPhase === 'success' ? UiColors.success :
          this.connectionPhase === 'error' || this.connectionPhase === 'timeout' ? UiColors.error :
          this.connectionPhase === 'connecting' ? UiColors.primary : UiColors.secondary)
        .backgroundColor(this.connectionPhase === 'success' ? UiColors.successSoft :
          this.connectionPhase === 'error' || this.connectionPhase === 'timeout' ? UiColors.errorSoft :
          this.connectionPhase === 'connecting' ? UiColors.primarySoft : UiColors.canvas)
      Row({ space: 8 }) {
        Button(this.busy && !this.poolRunning ? '停止等待' : '连接选中 Wi-Fi', { type: ButtonType.Normal })
          .id('wifi-connect-selected').layoutWeight(1.2).height(44).fontSize(12).fontWeight(FontWeight.Medium).borderRadius(12)
          .backgroundColor(UiColors.primary).fontColor(UiColors.surface)
          .enabled(this.ready && !this.poolSaving && !this.poolRunning)
          .onClick(() => { if (this.busy) { this.stopForEdit(); } else { this.connectSelected(); } })
        Button(this.poolSaving ? '保存切换池…' : '加入切换池', { type: ButtonType.Normal })
          .layoutWeight(1).height(44).fontSize(12).borderRadius(12)
          .backgroundColor(UiColors.primarySoft).fontColor(UiColors.primary)
          .enabled(this.ready && !this.poolSaving && !(this.busy && !this.poolRunning))
          .onClick(() => { this.addSwitchTarget(); })
      }
      }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
        .border({ width: 1, color: UiColors.border })
      Column({ space: 10 }) {
      Text('切换池（按加入顺序）：' + this.switchPool.length.toString() + ' 个 AP')
        .fontSize(14).fontWeight(FontWeight.Medium).fontColor(UiColors.text).width('100%')
      Text(this.poolMessage.length > 0 ? this.poolMessage : this.switchPool.length !== 2 ?
        (USE_DEVICE_MAC ? '单 AP 循环请使用电脑脚本。' : '请保留两个真实 AP；单 AP 需要电脑端逐轮确认。') :
        '每个 AP 使用自己的时长，修改后请保存。')
        .fontSize(12).fontColor(this.poolMessage.length > 0 ? UiColors.error : UiColors.secondary).width('100%')
      Row({ space: 8 }) {
        Button(this.poolRunning ? '正在遍历…' : '遍历 AP 列表', { type: ButtonType.Normal })
          .id('wifi-pool-start').layoutWeight(1.2).height(44).fontSize(13).fontWeight(FontWeight.Medium).borderRadius(12)
          .backgroundColor(UiColors.primary).fontColor(UiColors.surface)
          .enabled(this.ready && !this.busy && !this.poolSaving && this.poolTimeoutDrafts.length === 0 && this.switchPool.length === 2)
          .onClick(() => { this.startPool(); })
        Button('停止遍历', { type: ButtonType.Normal }).id('wifi-pool-stop').layoutWeight(0.8).height(44).fontSize(13).borderRadius(12)
          .backgroundColor(UiColors.surface).fontColor(this.poolRunning ? UiColors.error : UiColors.disabled)
          .border({ width: 1, color: UiColors.border, radius: 12 }).enabled(this.poolRunning)
          .onClick(() => { this.stopForEdit(); })
      }.width('100%')
      if (this.switchPool.length === 0) {
        Text('选择两个真实 AP 并加入切换池；单 AP 请使用电脑脚本。').fontSize(12).fontColor(UiColors.secondary)
      } else {
        List({ space: 4, scroller: this.poolScroller }) {
          ForEach(this.switchPool, (target: SwitchTarget, index: number) => {
            ListItem() {
              Column({ space: 6 }) {
              Row({ space: 8 }) {
                Column({ space: 3 }) {
                  Text((index + 1).toString() + '. ' + target.ssid +
                    (target.securityType === wifiManager.WifiSecurityType.WIFI_SEC_TYPE_SAE ? ' · SAE' : ' · PSK'))
                    .fontSize(13).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(this.poolRowStatus(index)).fontSize(11).fontColor(this.poolRowColor(index))
                }.alignItems(HorizontalAlign.Start).layoutWeight(1)
                Button('移出', { type: ButtonType.Normal }).fontSize(12).height(44).borderRadius(10)
                  .backgroundColor(UiColors.canvas).fontColor(UiColors.secondary).enabled(!this.poolSaving)
                  .onClick(() => { this.removeSwitchTarget(target); })
              }.width('100%')
              Row({ space: 8 }) {
                Text('时长（秒）').fontSize(12).fontColor(UiColors.secondary).layoutWeight(1)
                TextInput({ text: this.poolTimeoutText(this.switchPool[index]), placeholder: '10' })
                  .id('wifi-pool-timeout-' + index.toString()).type(InputType.Number)
                  .width(76).height(40).fontSize(14).backgroundColor(UiColors.canvas).borderRadius(10)
                  .border({ width: 1, color: this.validPoolTimeout(this.switchPool[index]) ? UiColors.border : UiColors.error })
                  .enabled(this.ready && !this.poolSaving)
                  .onChange((value: string) => { this.editPoolTimeout(this.switchPool[index], value); })
                Button(this.hasPoolTimeoutDraft(target) ? '保存' : '已保存', { type: ButtonType.Normal })
                  .id('wifi-pool-timeout-save-' + index.toString()).width(72).height(40).fontSize(12).borderRadius(10)
                  .backgroundColor(UiColors.primarySoft).fontColor(UiColors.primary)
                  .enabled(!this.poolSaving && this.hasPoolTimeoutDraft(target))
                  .onClick(() => { this.savePoolTimeout(this.switchPool[index]); })
              }.width('100%')
              }.width('100%').padding(8).backgroundColor(this.poolRowBackground(index)).borderRadius(10)
                .border({ width: 2, color: this.activePoolIndex === index ? this.poolRowColor(index) : Color.Transparent })
            }
          }, (target: SwitchTarget, index: number) =>
            index.toString() + ':' + target.ssid + ':' + target.securityType.toString())
        }.height(Math.min(272, this.switchPool.length * 116)).width('100%')
        Text('仅当前项有底色；文字记录本次尝试结果。').fontSize(11)
      }
      }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
        .border({ width: 1, color: UiColors.border })
      Text('各 AP 等满自己的时长后切换，成功或失败都不提前。').fontSize(11)
      Text(USE_DEVICE_MAC ? '每个目标均使用已保存的设备 MAC 发起连接。' :
        '循环不删除或重建配置、不主动断开；是否从头握手需抓包确认。').fontSize(11)
      Column({ space: 10 }) {
        Text('运行记录').fontSize(13).fontWeight(FontWeight.Medium).fontColor(UiColors.text).width('100%')
        Scroll() { Text(this.lines.join('\n')).fontSize(11).fontColor(UiColors.secondary).width('100%') }
          .height(120).width('100%')
      }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
        .border({ width: 1, color: UiColors.border })
    }.width('100%').padding(16)
    }.width('100%').height('100%')
  }

  private p2pStatusLabel(): string {
    if (this.p2pState.stopping) { return '停止中'; }
    if (this.p2pSaving || this.p2pState.starting) { return '检查中'; }
    if (this.p2pState.running) { return '运行中'; }
    if (this.p2pState.supported === false || this.p2pState.permission === 'denied' ||
      this.p2pState.wifi === 'off') { return '未就绪'; }
    return '待机';
  }

  private chipBackground(color: string): string {
    if (color === UiColors.success) { return UiColors.successSoft; }
    if (color === UiColors.error) { return UiColors.errorSoft; }
    if (color === UiColors.warning) { return UiColors.warningSoft; }
    if (color === UiColors.primary) { return UiColors.primarySoft; }
    return UiColors.canvas;
  }

  @Builder
  private statusChip(label: string, color: string) {
    Text(label).fontSize(11).fontWeight(FontWeight.Medium).fontColor(color)
      .padding({ left: 9, right: 9, top: 4, bottom: 4 })
      .backgroundColor(this.chipBackground(color)).borderRadius(8)
  }

  @Builder
  private p2pContent() {
    Scroll() {
      Column({ space: 12 }) {
        Column({ space: 10 }) {
        Text('定时 P2P 扫描').fontSize(20).fontWeight(FontWeight.Bold).fontColor(UiColors.text).width('100%')
        Text('按设定间隔发起 Wi-Fi 直连设备发现。').fontSize(12).fontColor(UiColors.secondary).width('100%')
        Row({ space: 12 }) {
          Text('扫描间隔（秒）').fontSize(14).fontColor(UiColors.text).layoutWeight(1)
          TextInput({ text: this.p2pIntervalText, placeholder: '30' }).type(InputType.Number)
            .id('p2p-interval').width(116).height(48).fontSize(20).fontColor(UiColors.text)
            .backgroundColor(UiColors.canvas).borderRadius(12)
            .border({ width: 1, color: UiColors.border }).enabled(this.ready && !this.p2pBusy())
            .onChange((value: string) => { this.p2pIntervalText = value; this.p2pInputMessage = ''; })
        }.width('100%')
        Text('默认 30 秒；开始时立即请求一次，间隔在开始时保存。')
          .fontSize(11).fontColor(UiColors.secondary).width('100%')
        if (this.p2pInputMessage.length > 0) {
          Text(this.p2pInputMessage).fontSize(13).fontColor(UiColors.error).width('100%')
        }
        Row({ space: 12 }) {
          Button(this.p2pSaving || this.p2pState.starting ? '正在检查…' : '开始扫描', { type: ButtonType.Normal })
            .id('p2p-start').layoutWeight(1.5).height(46).fontSize(15).fontWeight(FontWeight.Medium)
            .backgroundColor(UiColors.primary).fontColor(UiColors.surface).borderRadius(12)
            .enabled(this.ready && this.foreground && !this.p2pBusy())
            .onClick(() => { this.startP2p(); })
          Button(this.p2pState.stopping ? '正在停止…' : '停止', { type: ButtonType.Normal })
            .id('p2p-stop').layoutWeight(1).height(46).fontSize(15).borderRadius(12)
            .backgroundColor(UiColors.surface).fontColor(this.p2pBusy() ? UiColors.error : UiColors.disabled)
            .border({ width: 1, color: UiColors.border, radius: 12 })
            .enabled(this.p2pBusy() && !this.p2pState.stopping)
            .onClick(() => { this.stopP2p(); })
        }.width('100%')
        }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
          .border({ width: 1, color: UiColors.border })
        Column({ space: 10 }) {
        Row() {
          Text('运行状态').fontSize(14).fontWeight(FontWeight.Medium).fontColor(UiColors.text).layoutWeight(1)
          Text(this.p2pStatusLabel()).fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor(this.p2pState.running ? UiColors.success : UiColors.secondary)
            .padding({ left: 9, right: 9, top: 4, bottom: 4 })
            .backgroundColor(this.p2pState.running ? UiColors.successSoft : UiColors.canvas).borderRadius(8)
        }.width('100%')
        Text(this.p2pState.message).id('p2p-status').fontSize(14).fontColor(UiColors.text).width('100%')
        Row({ space: 10 }) {
          Column({ space: 4 }) {
            Text('下次请求').fontSize(12).fontColor(UiColors.secondary).width('100%')
            Text(this.p2pNext).fontSize(22).fontWeight(FontWeight.Medium).fontColor(UiColors.primary)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
          }.layoutWeight(1).padding(12).backgroundColor(UiColors.canvas).borderRadius(12)
          Column({ space: 4 }) {
            Text('已发起请求').fontSize(12).fontColor(UiColors.secondary).width('100%')
            Text(this.p2pState.requestCount.toString() + ' 次').fontSize(22)
              .fontWeight(FontWeight.Medium).fontColor(UiColors.primary)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
          }.layoutWeight(1).padding(12).backgroundColor(UiColors.canvas).borderRadius(12)
        }.width('100%')
        Row({ space: 12 }) {
          Text('最近请求').fontSize(12).fontColor(UiColors.secondary)
          Text(this.p2pState.lastResult || '—').fontSize(12).fontColor(UiColors.text)
            .layoutWeight(1).textAlign(TextAlign.End)
        }.width('100%').alignItems(VerticalAlign.Top)
        }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
          .border({ width: 1, color: UiColors.border })
        Column({ space: 12 }) {
        Row() {
          Text('运行条件').fontSize(14).fontWeight(FontWeight.Medium).fontColor(UiColors.text).layoutWeight(1)
          Button('重新检测', { type: ButtonType.Normal }).id('p2p-refresh').enabled(!this.p2pBusy())
            .height(44).fontSize(12).fontColor(UiColors.primary).backgroundColor(UiColors.primarySoft).borderRadius(10)
            .onClick(() => { this.checkP2p(); })
        }.width('100%')
        Row({ space: 12 }) {
          Text('设备支持').fontSize(13).fontColor(UiColors.secondary).layoutWeight(1)
          Text(this.p2pState.supported === undefined ? '待检查' :
              (this.p2pState.supported ? '支持 Wi-Fi 直连' : '不支持 Wi-Fi 直连')).fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor(this.p2pState.supported === undefined ? UiColors.warning :
                (this.p2pState.supported ? UiColors.success : UiColors.error))
            .padding({ left: 9, right: 9, top: 4, bottom: 4 })
            .backgroundColor(this.chipBackground(this.p2pState.supported === undefined ? UiColors.warning :
                (this.p2pState.supported ? UiColors.success : UiColors.error))).borderRadius(8)
        }.width('100%')
        Row({ space: 12 }) {
          Text('Wi-Fi').fontSize(13).fontColor(UiColors.secondary).layoutWeight(1)
          Text(this.radioLabel(this.p2pState.wifi)).fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor(this.p2pState.wifi === 'on' ? UiColors.success :
                (this.p2pState.wifi === 'off' ? UiColors.error : UiColors.warning))
            .padding({ left: 9, right: 9, top: 4, bottom: 4 })
            .backgroundColor(this.chipBackground(this.p2pState.wifi === 'on' ? UiColors.success :
                (this.p2pState.wifi === 'off' ? UiColors.error : UiColors.warning))).borderRadius(8)
        }.width('100%')
        Row({ space: 12 }) {
          Text('Wi-Fi 信息权限').fontSize(13).fontColor(UiColors.secondary).layoutWeight(1)
          Text(this.p2pState.permission === 'granted' ? '已授予' :
              (this.p2pState.permission === 'denied' ? '缺少权限' : '待检查')).fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor(this.p2pState.permission === 'granted' ? UiColors.success :
                (this.p2pState.permission === 'denied' ? UiColors.error : UiColors.warning))
            .padding({ left: 9, right: 9, top: 4, bottom: 4 })
            .backgroundColor(this.chipBackground(this.p2pState.permission === 'granted' ? UiColors.success :
                (this.p2pState.permission === 'denied' ? UiColors.error : UiColors.warning))).borderRadius(8)
        }.width('100%')
        Row({ space: 12 }) {
          Text('P2P 服务（最近观测）').fontSize(13).fontColor(UiColors.secondary).layoutWeight(1)
          Text(this.radioLabel(this.p2pState.p2p)).fontSize(11).fontWeight(FontWeight.Medium)
            .fontColor(this.p2pState.p2p === 'on' ? UiColors.success : UiColors.warning)
            .padding({ left: 9, right: 9, top: 4, bottom: 4 })
            .backgroundColor(this.chipBackground(this.p2pState.p2p === 'on' ? UiColors.success : UiColors.warning)).borderRadius(8)
        }.width('100%')
        Text('P2P 状态待确认或已关闭时，可在 Wi-Fi 开启后尝试启动。')
          .fontSize(11).fontColor(UiColors.secondary).width('100%')
        }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
          .border({ width: 1, color: UiColors.border })
        Text('前台申请保持亮屏：切 Tab 继续，切后台或锁屏停止；返回后手动开始。')
          .fontSize(12).fontColor(UiColors.secondary).width('100%')
        Text('请求返回不等于扫描完成；间隔过长可能出现发现空档。')
          .fontSize(11).fontColor(UiColors.secondary).width('100%')
        if (this.p2pLines.length > 0) {
          Column({ space: 10 }) {
            Text('运行记录').fontSize(13).fontWeight(FontWeight.Medium).fontColor(UiColors.text).width('100%')
            Scroll() { Text(this.p2pLines.join('\n')).fontSize(11).fontColor(UiColors.secondary).width('100%') }
              .height(120).width('100%')
          }.width('100%').padding(16).backgroundColor(UiColors.surface).borderRadius(16)
            .border({ width: 1, color: UiColors.border })
        }
      }.width('100%').padding(16)
    }.width('100%').height('100%')
  }

  @Builder
  private commandContent() {
    Scroll() {
      Column({ space: 14 }) {
        Text('HDC 参数会话').fontSize(20).fontWeight(FontWeight.Bold).width('100%')
        this.wifiStatus()
        Text(this.launchPhaseLabel()).id('command-phase').fontSize(16).fontColor(UiColors.primary).width('100%')
        if (this.launchState.requestId.length > 0) {
          Text('请求：' + this.launchState.requestId).id('command-request-id').fontSize(12).width('100%')
        }
        Text(this.launchState.message).id('command-message').fontSize(13).width('100%')
        if (this.launchState.wifiTargets.length === 1) {
          Text(USE_DEVICE_MAC ? '企业版按固定轮次使用设备 MAC 连接，轮末断开目标热点。' :
            '命令行单 AP：按固定轮次计时，到期删除候选并开始下一轮，不等待连接成功。')
            .fontSize(13).fontColor(UiColors.secondary).width('100%')
        }
        Text('命令配置仅用于本次会话；手机保存的 AP 池保持独立。').fontSize(12).fontColor(UiColors.secondary).width('100%')
        ForEach(this.launchState.wifiTargets, (target: LaunchTargetRow, index: number) => {
          Column({ space: 5 }) {
            Text((index + 1).toString() + '. ' + target.ssid).fontSize(15).width('100%')
            Text((target.securityType === 4 ? 'SAE' : 'PSK') +
              (this.launchState.wifiTargets.length === 1 ? ' · 每轮总时长 ' : ' · 轮询时长 ') +
              (this.launchState.wifiTargets[index].timeoutMs / 1000).toString() + ' 秒')
              .fontSize(12).fontColor(UiColors.secondary).width('100%')
            if (this.launchState.wifiIndex === index) {
              Text((this.launchState.phase === 'ready' ? '最近准备项 · ' : '当前项 · ') + this.launchWifiLabel() +
                (this.launchState.phase === 'preparing' || this.launchState.phase === 'ready' ? ' · 准备阶段' :
                  ' · 第 ' + this.launchState.wifiCycle.toString() + ' 轮'))
                .fontSize(12).fontColor(UiColors.primary).width('100%')
            }
          }.width('100%').padding(14).backgroundColor(UiColors.surface).borderRadius(12)
        }, (target: LaunchTargetRow, index: number) => index.toString() + ':' + target.securityType.toString() + ':' + target.ssid)
        if (this.launchState.p2pIntervalSeconds > 0) {
          Text('P2P 间隔：' + this.launchState.p2pIntervalSeconds.toString() + ' 秒；' + this.p2pState.message)
            .fontSize(13).width('100%')
          Text('P2P 请求次数：' + this.p2pState.requestCount.toString()).fontSize(12).width('100%')
        }
        Text('run 直接从启动参数接收时开始计时；prepare/start 保留分段控制。')
          .fontSize(12).fontColor(UiColors.secondary).width('100%')
        Text('连接记录').fontSize(14).fontWeight(FontWeight.Medium).width('100%')
        Text(this.lines.join('\n')).fontSize(11).width('100%')
        Button('停止命令任务并返回手机配置', { type: ButtonType.Normal }).id('command-return-ui')
          .height(46).fontSize(13).width('100%').backgroundColor(UiColors.primary)
          .onClick(() => { this.returnToUi(); })
      }.width('100%').padding(20)
    }.width('100%').height('100%')
  }

  @Builder
  private tabLabel(label: string, index: number) {
    Column() {
      Row({ space: 6 }) {
        Text(label).fontSize(14).fontWeight(FontWeight.Medium)
          .fontColor(this.activeTab === index ? UiColors.primary : UiColors.secondary)
        if (index === 0 ? this.busy : this.p2pState.running) {
          Text('运行中').fontSize(10).fontColor(UiColors.success)
        }
      }.justifyContent(FlexAlign.Center).width('100%').height(44)
        .backgroundColor(this.activeTab === index ? UiColors.surface : Color.Transparent).borderRadius(12)
        .border({ width: 1, color: this.activeTab === index ? UiColors.border : Color.Transparent })
    }.width('100%').padding({ left: 5, right: 5, top: 4, bottom: 4 })
  }

  build() {
    Column({ space: 0 }) {
      Row() {
        Text('Wi-Fi Reconn').fontSize(22).fontWeight(FontWeight.Bold).fontColor(UiColors.text).layoutWeight(1)
        this.statusChip('前台工具', UiColors.primary)
      }.width('100%').padding({ left: 20, right: 20, top: 12, bottom: 8 })
      if (this.launchError.length > 0) {
        Text('参数未接受：' + this.launchError).id('command-error').fontSize(12)
          .fontColor(UiColors.error).width('100%').padding({ left: 20, right: 20, bottom: 8 })
      }
      if (this.launchState.source === 'hdc') {
        Column() { this.commandContent() }.layoutWeight(1).width('100%')
      } else {
        Tabs({ barPosition: BarPosition.Start, index: this.activeTab }) {
          TabContent() { this.wifiContent() }
            .tabBar(this.tabLabel('Wi-Fi 重连', 0))
          TabContent() { this.p2pContent() }
            .tabBar(this.tabLabel('P2P 扫描', 1))
        }.barMode(BarMode.Fixed).barHeight(56).animationDuration(0).layoutWeight(1)
          .onChange((index: number) => { this.activeTab = index; })
      }
    }.width('100%').height('100%').backgroundColor(UiColors.canvas)
  }
}
