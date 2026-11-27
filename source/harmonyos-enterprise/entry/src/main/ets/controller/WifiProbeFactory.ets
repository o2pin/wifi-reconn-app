import { EnterpriseWifiPort } from './EnterpriseWifiPort';
import { EnterpriseReconnectProbe } from './EnterpriseReconnectProbe';
import { StaReconnect } from './ReconnectProbe';

export const USE_DEVICE_MAC: boolean = true;

export function createWifiProbe(report: (line: string) => void, now: () => number,
  getConfiguredMac: () => string): StaReconnect {
  return new EnterpriseReconnectProbe(new EnterpriseWifiPort(getConfiguredMac), report, now);
}
