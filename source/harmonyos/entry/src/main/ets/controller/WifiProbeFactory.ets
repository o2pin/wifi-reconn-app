import { HarmonyWifiPort } from './HarmonyWifiPort';
import { ReconnectProbe, StaReconnect } from './ReconnectProbe';

export const USE_DEVICE_MAC: boolean = false;

export function createWifiProbe(report: (line: string) => void, now: () => number,
  _getConfiguredMac: () => string): StaReconnect {
  return new ReconnectProbe(new HarmonyWifiPort(), report, now);
}
