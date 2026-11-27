import { LaunchCommand } from './LaunchCommand';

export interface LaunchMessage {
  command?: LaunchCommand;
  error: string;
}

// A cold launch can arrive before the page subscribes. Keep only the unconsumed message.
let pending: LaunchMessage | undefined = undefined;
let receiver: ((message: LaunchMessage) => void) | undefined = undefined;

export function deliverLaunch(message: LaunchMessage): void {
  if (receiver) { receiver(message); }
  else { pending = message; }
}

export function receiveLaunch(listener: (message: LaunchMessage) => void): void {
  receiver = listener;
  const message = pending;
  pending = undefined;
  if (message) { listener(message); }
}

export function releaseLaunch(listener: (message: LaunchMessage) => void): void {
  if (receiver === listener) { receiver = undefined; }
}
