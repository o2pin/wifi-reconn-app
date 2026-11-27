import { PoolTarget } from './ReconnectProbe';

export interface LaunchWifiConfig {
  targets: PoolTarget[];
}

export interface LaunchP2pConfig {
  intervalSeconds: number;
}

export interface LaunchRunConfig {
  wifi?: LaunchWifiConfig;
  p2p?: LaunchP2pConfig;
}

export interface LaunchCommand {
  action: 'prepare' | 'run' | 'runOnce' | 'start' | 'stop';
  requestId: string;
  ownerRequestId?: string;
  resumeOnForeground?: boolean;
  config?: LaunchRunConfig;
  // Internal monotonic receipt time, supplied by EntryAbility rather than Want parameters.
  receivedAt?: number;
}

function objectValue(value: Object | undefined, message: string): Record<string, Object> {
  if (value === undefined || value === null || typeof value !== 'object' || Array.isArray(value)) {
    throw new Error(message);
  }
  return value as Record<string, Object>;
}

function seconds(value: Object | undefined, maximum: number, message: string): number {
  if (typeof value !== 'number' || !Number.isInteger(value) || value < 1 || value > maximum) {
    throw new Error(message);
  }
  return value;
}

function parseWifi(value: Object, single: boolean = false): LaunchWifiConfig {
  const wifi = objectValue(value, 'wifi 必须为对象');
  if (!Array.isArray(wifi['targets']) || (wifi['targets'] as Object[]).length === 0) {
    throw new Error('wifi.targets 必须为非空数组');
  }
  if (wifi['repeat'] !== undefined) { throw new Error('wifi 不支持 repeat 字段'); }
  const targets: PoolTarget[] = [];
  for (const value of wifi['targets'] as Object[]) {
    const target = objectValue(value, 'Wi-Fi 目标必须为对象');
    const ssid = target['ssid'];
    const password = target['psk'];
    const security = target['security'];
    if (typeof ssid !== 'string' || ssid.length === 0) {
      throw new Error('ssid 必须为非空字符串');
    }
    if (typeof password !== 'string' || password.length === 0) {
      throw new Error('psk 必须为非空字符串');
    }
    if (security !== 'psk' && security !== 'sae') {
      throw new Error('security 必须为 psk 或 sae');
    }
    const timeoutMs = single ? seconds(target['timeoutMs'], 300000, 'timeoutMs 必须为 1–300000 的整数') :
      seconds(target['timeoutSeconds'], 300, 'timeoutSeconds 必须为 1–300 的整数') * 1000;
    // WifiSecurityType values in the HarmonyOS SDK: PSK = 3, SAE = 4.
    const securityType = security === 'psk' ? 3 : 4;
    if (targets.some((item: PoolTarget): boolean => item.ssid === ssid && item.securityType === securityType)) {
      throw new Error('Wi-Fi 目标重复');
    }
    targets.push({ ssid: ssid, password: password, securityType: securityType, timeoutMs: timeoutMs });
  }
  return { targets: targets };
}

export function parseLaunchCommand(parameters: Record<string, Object> | undefined): LaunchCommand | undefined {
  if (parameters === undefined || parameters['action'] === undefined) { return undefined; }
  const action = parameters['action'];
  if (typeof action !== 'string' ||
    (action !== 'prepare' && action !== 'run' && action !== 'runOnce' && action !== 'start' && action !== 'stop')) {
    throw new Error('action 必须为 prepare、run、runOnce、start 或 stop');
  }
  let requestId: string = '';
  const suppliedRequestId = parameters['requestId'];
  if (suppliedRequestId !== undefined) {
    if (typeof suppliedRequestId !== 'string' || suppliedRequestId.trim().length === 0) {
      throw new Error('requestId 必须为非空字符串');
    }
    requestId = suppliedRequestId;
  }
  if (action === 'runOnce' && requestId.length === 0) { throw new Error('runOnce 必须提供 requestId'); }
  const owner = parameters['ownerRequestId'];
  const resume = parameters['resumeOnForeground'];
  if (resume !== undefined && (typeof resume !== 'boolean' ||
    (action !== 'run' && action !== 'prepare') || !requestId)) {
    throw new Error('前台恢复仅用于有 requestId 的持续任务');
  }
  if (owner !== undefined && ((action !== 'start' && action !== 'stop') ||
    typeof owner !== 'string' || owner.trim().length === 0)) {
    throw new Error('ownerRequestId 仅用于 start 或 stop，必须为非空字符串');
  }
  if (action !== 'prepare' && action !== 'run' && action !== 'runOnce') {
    if (parameters['config'] !== undefined) { throw new Error('start 和 stop 不接受 config'); }
    if (typeof owner === 'string') { return { action: action, requestId: requestId, ownerRequestId: owner }; }
    return { action: action, requestId: requestId };
  }
  const raw = parameters['config'];
  if (typeof raw !== 'string') { throw new Error('config 必须为 JSON 字符串'); }
  let parsed: Object;
  try { parsed = JSON.parse(raw) as Object; } catch (_error) {
    throw new Error('config 不是有效 JSON');
  }
  const input = objectValue(parsed, 'config 必须为对象');
  if (input['wifi'] === undefined && input['p2p'] === undefined) {
    throw new Error('config 至少包含 wifi 或 p2p');
  }
  const config: LaunchRunConfig = {};
  if (input['wifi'] !== undefined) { config.wifi = parseWifi(input['wifi'], action === 'runOnce'); }
  if (input['p2p'] !== undefined) {
    const p2p = objectValue(input['p2p'], 'p2p 必须为对象');
    config.p2p = { intervalSeconds: seconds(p2p['intervalSeconds'], 3600,
      'intervalSeconds 必须为 1–3600 的整数') };
  }
  if ((action === 'run' || action === 'runOnce') &&
    (config.wifi === undefined || config.wifi.targets.length !== 1 || config.p2p !== undefined)) {
    throw new Error(action + ' 仅接受一个 Wi-Fi 目标，不支持 p2p');
  }
  if (resume === true) {
    if (action === 'prepare' && (config.p2p === undefined || config.wifi !== undefined)) {
      throw new Error('分段前台恢复仅用于 P2P 任务');
    }
    return { action: action, requestId: requestId, config: config, resumeOnForeground: true };
  }
  return { action: action, requestId: requestId, config: config };
}

export interface ForegroundResume {
  ownerRequestId: string;
  requestId: string;
}

// This broadcast can acknowledge only the single outstanding challenge. It cannot supply a config.
export function parseForegroundResume(data: string): ForegroundResume | undefined {
  try {
    const body = objectValue(JSON.parse(data) as Object, '无效恢复回执');
    const owner = body['ownerRequestId'];
    const id = body['requestId'];
    if (body['action'] === 'resume' && typeof owner === 'string' && owner.length > 0 &&
      typeof id === 'string' && /^[a-f0-9-]{36}$/.test(id) && body['resumeToken'] === id && owner !== id) {
      return { ownerRequestId: owner, requestId: id };
    }
  } catch (_) {}
  return undefined;
}
