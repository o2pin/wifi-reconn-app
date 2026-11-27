#!/usr/bin/env python3
"""Run Wi-Fi reconnection or P2P discovery on HarmonyOS 5.0 / API 12 and above.

The App owns fixed round deadlines and candidate removal. This foreground
process confirms the exact WPA/WPA2 PSK or WPA3 SAE target until stopped.
With --p2p-interval, it prepares and starts periodic P2P discovery instead.
This file runs independently with Python 3.9+ and HDC; no other scripts are needed.
An explicit --device ID is required; every HDC operation uses -t ID.
"""
import argparse
import json
import pathlib
import re
import shlex
import subprocess
import sys
import tempfile
import time
import uuid


class RunError(Exception):
    pass


class SafeParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse's default error can repeat credentials in unknown arguments.
        if '--device' in message:
            super().error('explicit --device ID is required; select one ID from hdc list targets')
        super().error('invalid arguments; use --help for the expected syntax')


def parse_device(value):
    if not isinstance(value, str) or not value or any(char.isspace() or char == '\0' for char in value):
        raise argparse.ArgumentTypeError('one nonempty device ID is required')
    return value


class ReceiptPattern:
    LINE = re.compile(r'^\S+\s+\S+\s+(\d+)\s+\d+\s+[A-Z]\s+'
                      r'\S*WifiReconnCmd:\s*(?:\[[^\]]*\])?'
                      r'requestId=("(?:[^"\\]|\\.)*") phase=([a-z]+)(.*)$')


def _attributes(node):
    if not isinstance(node, dict) or not isinstance(node.get("attributes"), dict):
        raise ValueError("Invalid UI node")
    return node["attributes"]


def _nodes(node, window_id, stop_at_dialog=False):
    attributes = _attributes(node)
    children = node.get("children")
    if not isinstance(children, list):
        raise ValueError("Invalid UI children")
    if (attributes.get("hostWindowId") != window_id
            or attributes.get("visible") != "true"
            or attributes.get("enabled") != "true"):
        return
    yield node
    for child in children:
        if stop_at_dialog and _attributes(child).get("type") == "AlertDialog":
            continue
        yield from _nodes(child, window_id, stop_at_dialog)


def _bounds(value):
    if not isinstance(value, str):
        raise ValueError("Missing bounds")
    match = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", value)
    if match is None:
        raise ValueError("Invalid bounds")
    left, top, right, bottom = map(int, match.groups())
    if left >= right or top >= bottom:
        raise ValueError("Empty bounds")
    return [left, top, right, bottom]


def match_dialog(layout, target, source_bundle):
    """Return JSON-friendly bounds and clickPoint only for one exact match."""
    try:
        if (not isinstance(layout, list)
                or not all(isinstance(value, str) and value
                           for value in (target, source_bundle))):
            return None
        roots = [node for node in layout
                 if _attributes(node).get("bundleName") == source_bundle
                 and _attributes(node).get("type") == "WindowScene"
                 and _attributes(node).get("focused") == "true"]
        if len(roots) != 1:
            return None
        root = roots[0]
        root_attributes = _attributes(root)
        window_id = root_attributes.get("hostWindowId")
        if not isinstance(window_id, str) or not window_id:
            return None
        title = "是否信任“" + target + "”并建立连接？"
        dialogs = [node for node in _nodes(root, window_id)
                   if _attributes(node).get("type") == "AlertDialog"
                   and _attributes(node).get("text") == title]
        if len(dialogs) != 1:
            return None
        buttons = []
        for node in _nodes(dialogs[0], window_id, stop_at_dialog=True):
            attributes = _attributes(node)
            if attributes.get("type") != "Button" or attributes.get("clickable") != "true":
                continue
            descendants = list(_nodes(node, window_id, stop_at_dialog=True))[1:]
            if sum(_attributes(child).get("text") == "连接" for child in descendants) == 1:
                buttons.append(node)
        if len(buttons) != 1:
            return None
        bounds = _bounds(_attributes(buttons[0]).get("bounds"))
        root_bounds = _bounds(root_attributes.get("bounds"))
        left, top, right, bottom = bounds
        if not (root_bounds[0] <= left < right <= root_bounds[2]
                and root_bounds[1] <= top < bottom <= root_bounds[3]):
            return None
        return {"sourceBundle": source_bundle, "windowId": window_id,
                "bounds": bounds, "clickPoint": [(left + right) // 2, (top + bottom) // 2]}
    except (ValueError, TypeError, RecursionError):
        return None


class RuntimeReceipts:
    """Track one run request, current cycle, and only the latest log window."""

    def __init__(self, request_id, baseline, emit, p2p=False):
        self.request_id, self.emit = request_id, emit
        self.pid = None
        self.seen = set(baseline.splitlines()[-2048:])
        self.phase = None
        self.progress = None
        self.stop_id = None
        self.uncertain = False
        self.attempt_started = False
        self.p2p = p2p
        self.start_requested = False

    def update(self, snapshot):
        lines = snapshot.splitlines()[-2048:]
        fresh = [line for line in lines if line not in self.seen]
        self.seen = set(lines)
        for line in fresh:
            found = ReceiptPattern.LINE.fullmatch(line)
            if found is None:
                continue
            pid, encoded_id, phase, details = found.groups()
            request_id = json.loads(encoded_id)
            if request_id != self.request_id:
                if phase in {'accepted', 'preparing', 'ready', 'starting', 'running'}:
                    self.uncertain = True
                    raise RunError('Runtime was superseded by another command')
                if phase not in {'stopping', 'stopped'}:
                    continue
                if pid != self.pid or (phase == 'stopped' and self.stop_id != request_id):
                    self.uncertain = True
                    raise RunError('Unbound runtime stop receipt')
                self.stop_id = request_id
            elif phase == 'accepted':
                starting_prepared = (self.p2p and self.start_requested
                                     and self.phase == 'ready' and pid == self.pid)
                if self.phase is not None and not starting_prepared:
                    self.uncertain = True
                    raise RunError('Runtime was replaced')
                self.pid = pid
            elif self.pid is None or pid != self.pid:
                self.uncertain = True
                raise RunError('Unbound runtime receipt')
            if self.phase in {'stopping', 'stopped'} and phase in {'starting', 'running'}:
                self.uncertain = True
                raise RunError('Runtime progressed after stopping')
            if phase in {'rejected', 'taskfailed'}:
                self.phase = phase
                raise RunError('App runtime failed')
            allowed = {'accepted', 'starting', 'running', 'stopping', 'stopped'}
            if self.p2p:
                allowed |= {'preparing', 'ready'}
                if phase in {'starting', 'running'} and not self.start_requested:
                    self.uncertain = True
                    raise RunError('P2P runtime started before the start command')
            if phase not in allowed:
                self.uncertain = True
                raise RunError('Unexpected runtime phase')
            progress = re.fullmatch(r' wifiIndex=(\d+) wifiCycle=(\d+) wifiPhase=([a-z]+)', details)
            if progress is not None:
                index, cycle, wifi_phase = progress.groups()
                current = (int(index), int(cycle), wifi_phase)
                if (self.p2p or index != '0' or int(cycle) < 1 or phase not in {'starting', 'running'}
                        or wifi_phase not in {'removing', 'disconnecting', 'disconnected', 'adding',
                                              'connecting', 'success', 'timeout', 'error'}
                        or (self.progress is not None and int(cycle) < self.progress[1])):
                    self.uncertain = True
                    raise RunError('Unexpected runtime progress')
                self.progress = current
                if wifi_phase == 'connecting':
                    self.attempt_started = True
                self.emit('cycle ' + cycle + ' ' + wifi_phase)
            elif details and phase not in {'rejected', 'taskfailed'}:
                self.uncertain = True
                raise RunError('Unrecognized runtime receipt')
            if phase != self.phase:
                self.emit('phase ' + phase)
            self.phase = phase

    def confirmable(self):
        return (self.progress if self.phase in {'starting', 'running'}
                and self.stop_id is None and self.progress is not None
                and self.progress[2] in {'connecting', 'success'} else None)


def wait_runtime(ssid, receipts, logs, layout, click,
                 emit=print, now=time.monotonic, pause=time.sleep):
    """Observe App-owned rounds; UI work never schedules candidate removal."""
    clicked_cycle = None
    waiting_since = now()
    while True:
        receipts.update(logs())
        if receipts.phase == 'stopped':
            emit('runtime stopped')
            return 0
        if receipts.phase is None:
            if now() - waiting_since >= 20:
                raise RunError('Runtime receipt deadline expired')
            pause(0.05)
            continue
        current = receipts.confirmable()
        if current is not None and clicked_cycle != current[1]:
            tree = layout()
            if match_dialog(tree, ssid, 'com.ohos.sceneboard') is not None:
                receipts.update(logs())
                if receipts.confirmable() != current:
                    continue
                checked = match_dialog(layout(), ssid, 'com.ohos.sceneboard')
                if checked is not None:
                    receipts.update(logs())
                    if receipts.confirmable() != current:
                        continue
                    clicked_cycle = current[1]
                    click(*checked['clickPoint'])
                    emit('cycle ' + str(current[1]) + ' confirmation clicked')
        pause(0.05)


def stop_owned_runtime(receipts, logs, command, emit=print,
                       now=time.monotonic, pause=time.sleep):
    """Use a bound P2P session for scoped stop; Wi-Fi still needs live receipts."""
    try:
        snapshot = logs()
        receipts.update(snapshot)
        active_phases = ({'accepted', 'preparing', 'ready', 'starting', 'running'}
                         if receipts.p2p else {'running'})
        own_live = any((found := ReceiptPattern.LINE.fullmatch(line)) is not None
                       and found.group(1) == receipts.pid
                       and json.loads(found.group(2)) == receipts.request_id
                       and found.group(3) in active_phases for line in snapshot.splitlines()[-2048:])
        # P2P emits no periodic command receipt; the App's owner guard survives log rotation.
        p2p_owner = receipts.p2p and receipts.pid is not None
        if (not (own_live or p2p_owner) or receipts.uncertain or receipts.phase not in active_phases
                or receipts.stop_id is not None):
            raise RunError('Runtime ownership is not established')
        cleanup_id = str(uuid.uuid4())
        try:
            command('stop', cleanup_id)
        except Exception:
            # Transport failure does not establish whether the stop arrived.
            pass
        deadline = now() + 10
        while now() < deadline:
            receipts.update(logs())
            if receipts.phase == 'stopped' and receipts.stop_id == cleanup_id:
                emit('runtime cleanup stop confirmed')
                return True
            pause(0.2)
    except (Exception, KeyboardInterrupt):
        pass
    emit('Runtime stop could not be verified; use a separate HDC stop command if needed.')
    return False


def wait_p2p(receipts, logs, command, emit=print, now=time.monotonic, pause=time.sleep):
    """Start only after this prepare is ready, then observe until stopped."""
    deadline = now() + 20
    while True:
        receipts.update(logs())
        if receipts.phase == 'stopped':
            emit('runtime stopped')
            return 0
        if receipts.phase == 'ready' and not receipts.start_requested:
            receipts.start_requested = True
            command('start', receipts.request_id)
            emit('P2P start sent; monitoring foreground runtime')
            deadline = now() + 20
        elif receipts.phase == 'running':
            deadline = None
        if deadline is not None and now() >= deadline:
            raise RunError('P2P runtime receipt deadline expired')
        pause(0.2)


def execute(args):
    request_id = str(uuid.uuid4())
    hdc = [args.hdc, '-t', args.device]

    def run(tokens, cleanup=False):
        try:
            result = subprocess.run(hdc + tokens, capture_output=True, text=True,
                                    timeout=2 if cleanup else 5)
        except (subprocess.TimeoutExpired, OSError, ValueError):
            raise RunError('HDC command did not complete') from None
        if result.returncode:
            raise RunError('HDC command failed')
        return result.stdout

    def shell(tokens, cleanup=False):
        return run(['shell', ' '.join(shlex.quote(str(value)) for value in tokens)], cleanup)

    def logs():
        return shell(['hilog', '-x', '-T', 'WifiReconnCmd'])

    def emit(message):
        print(message, flush=True)

    def command(action, command_id, config=None):
        tokens = ['aa', 'start', '-b', 'dev.wifi.reconn', '-a', 'EntryAbility', '-m', 'entry',
                  '--ps', 'action', action, '--ps', 'requestId', command_id]
        if config is not None:
            tokens += ['--ps', 'config', json.dumps(config, ensure_ascii=False, separators=(',', ':'))]
        if action in {'start', 'stop'} and args.p2p_interval is not None:
            tokens += ['--ps', 'ownerRequestId', request_id]
        response = shell(tokens)
        if 'start ability successfully' not in response.lower():
            raise RunError('Ability launch was not acknowledged')

    receipts = RuntimeReceipts(request_id, logs(), emit, p2p=args.p2p_interval is not None)
    if args.p2p_interval is not None:
        try:
            command('prepare', request_id, {'p2p': {'intervalSeconds': args.p2p_interval}})
            emit('P2P prepare sent; requestId=' + request_id + '; waiting for ready')
            return wait_p2p(receipts, logs, command, emit)
        except (Exception, KeyboardInterrupt):
            stop_owned_runtime(receipts, logs, command, emit)
            raise

    ssid, psk, seconds = args.ap
    config = {'wifi': {'targets': [
        {'ssid': ssid, 'psk': psk, 'security': args.security, 'timeoutSeconds': seconds}]}}
    remote = '/data/local/tmp/wifi-run-' + request_id + '.json'
    with tempfile.TemporaryDirectory(prefix='wifi-run-') as folder:
        local = pathlib.Path(folder) / 'layout.json'

        def layout():
            try:
                shell(['uitest', 'dumpLayout', '-i', '-p', remote])
                run(['file', 'recv', remote, str(local)])
                return json.loads(local.read_text())
            finally:
                local.unlink(missing_ok=True)
                shell(['rm', '-f', remote], cleanup=True)

        try:
            command('run', request_id, config)
            emit('run sent; requestId=' + request_id + '; monitoring foreground runtime')
            return wait_runtime(ssid, receipts, logs, layout,
                                lambda x, y: shell(['uitest', 'uiInput', 'click', x, y]), emit)
        except (Exception, KeyboardInterrupt):
            stop_owned_runtime(receipts, logs, command, emit)
            raise
        finally:
            shell(['rm', '-f', remote], cleanup=True)


def parse_args(argv=None):
    parser = SafeParser(description=__doc__)
    parser.add_argument('--hdc', default='hdc')
    parser.add_argument('--device', required=True, type=parse_device,
                        help='required: one device ID from hdc list targets')
    parser.add_argument('--security', choices=('psk', 'sae'), default='psk',
                        help='psk for WPA/WPA2, sae for WPA3 (default: psk)')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--ap', action='append', nargs=3,
                      metavar=('SSID', 'PSK', 'ROUND_SECONDS'))
    mode.add_argument('--p2p-interval', type=int, metavar='SECONDS',
                      help='P2P discovery interval, 1-3600 seconds; Ctrl-C stops this session')
    args = parser.parse_args(argv)
    if not args.hdc:
        parser.error('HDC path is required')
    if args.p2p_interval is not None:
        if not 1 <= args.p2p_interval <= 3600:
            parser.error('invalid P2P interval')
        return args
    if len(args.ap) != 1:
        parser.error('exactly one target is required')
    ssid, psk, seconds = args.ap[0]
    try:
        seconds = int(seconds)
    except ValueError:
        parser.error('invalid round duration')
    if not args.device or not args.hdc or not ssid or not psk or not 1 <= seconds <= 300:
        parser.error('invalid target or round duration')
    args.ap = (ssid, psk, seconds)
    return args


def main(argv=None):
    args = parse_args(argv)
    try:
        return execute(args)
    except (Exception, KeyboardInterrupt) as error:
        print(str(error) if isinstance(error, RunError) else 'Host runtime interrupted or failed',
              file=sys.stderr)
        print('If the App is still active, use a separate HDC stop command.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
