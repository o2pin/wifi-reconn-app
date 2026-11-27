#!/usr/bin/env python3
"""Run Wi-Fi reconnection or P2P discovery on HarmonyOS 5.0 / API 12 and above.

The App owns fixed round deadlines and candidate removal. This foreground
process confirms the exact WPA/WPA2 PSK or WPA3 SAE target until stopped.
With --p2p, it prepares and starts periodic P2P discovery.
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

DEFAULT_BUNDLE = 'dev.wifi.reconn'


class RunError(Exception):
    pass


class HdcError(RunError):
    pass


class HdcNotDispatched(HdcError):
    """HDC could not launch or select the target, so no device command was sent."""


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


def parse_bundle(value):
    if not re.fullmatch(r'[A-Za-z][A-Za-z0-9_]*(?:\.[A-Za-z0-9_]+)+', value):
        raise argparse.ArgumentTypeError('invalid application bundle name')
    return value


def add_bundle_option(parser):
    parser.add_argument('--bundle', type=parse_bundle, default=DEFAULT_BUNDLE,
                        help='installed application bundle name (default: %(default)s)')


RECEIPT = re.compile(r'^\S+\s+\S+\s+(\d+)\s+\d+\s+[A-Z]\s+[^/\s]+/([^/\s]+)/WifiReconnCmd:'
                     r'\s*(?:\[[^\]]*\])?(?:bundle=(\S+) )?'
                     r'requestId=("(?:[^"\\]|\\.)*") phase=([a-z]+)(.*)$')


def receipt_fields(line, bundle):
    found = RECEIPT.fullmatch(line)
    if found:
        pid, process, stamped_bundle, request_id, phase, details = found.groups()
        # HiLog can truncate long process names. New enterprise builds emit their full bundle.
        if (stamped_bundle or process) == bundle:
            return pid, json.loads(request_id), phase, details
    return None


def failure_code(details):
    found = re.match(r' code=(\d{1,10}|[A-Z_]+)(?: |$)', details)
    if found:
        code = found.group(1)
        if code.isdigit() or code in {'WIFI_OFF', 'WIFI_STATE_UNKNOWN', 'WIFI_PREPARE_FAILED',
                                     'INVALID_PARAMETERS', 'UNAVAILABLE', 'BUSY_PREPARING',
                                     'NOT_PREPARED', 'NOT_OWNER', 'STALE_RESUME', 'WIFI_ENDED'}:
            return ' (code=' + code + ')'
    return ''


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

    def __init__(self, request_id, baseline, emit, p2p=False, resume=None, bundle=DEFAULT_BUNDLE):
        self.request_id, self.emit = request_id, emit
        self.bundle = bundle
        self.device_mac = False
        self.pid = None
        self.seen = set(baseline.splitlines()[-2048:])
        self.phase = None
        self.progress = None
        self.stop_id = None
        self.uncertain = False
        self.attempt_started = False
        self.p2p = p2p
        self.start_requested = False
        self.resume = resume
        self.resume_token = None
        self.resume_retry_at = None
        self.resumed = False

    def update(self, snapshot):
        lines = snapshot.splitlines()[-2048:]
        fresh = [line for line in lines if line not in self.seen]
        self.seen = set(lines)
        for line in fresh:
            found = receipt_fields(line, self.bundle)
            if found is None:
                continue
            pid, request_id, phase, details = found
            if self.resume_retry_at is not None and request_id == self.resume_token and pid == self.pid:
                if phase == 'accepted' and self.phase == 'resumeready' and self.stop_id is None:
                    # The App consumed its one-use token as the next run ID.
                    self.request_id = request_id
                    self.resumed = True
                    self.resume_token = None
                    self.resume_retry_at = None
                    # Resume authorizes P2P prepare + start in the same App call.
                    self.start_requested = self.p2p
                    self.phase = self.progress = None
                elif phase == 'rejected' and details == ' code=STALE_RESUME':
                    self.resume_token = None
                    self.resume_retry_at = None
                    continue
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
                if details == ' macMode=device':
                    self.device_mac, details = True, ''
            elif phase == 'rejected' and self.pid is None:
                self.phase = phase
                raise RunError('App runtime failed' + failure_code(details))
            elif self.pid is None or pid != self.pid:
                self.uncertain = True
                raise RunError('Unbound runtime receipt')
            if self.phase in {'stopping', 'stopped'} and phase in {'starting', 'running'}:
                self.uncertain = True
                raise RunError('Runtime progressed after stopping')
            if phase in {'rejected', 'taskfailed'}:
                self.phase = phase
                raise RunError('App runtime failed' + failure_code(details))
            allowed = {'accepted', 'starting', 'running', 'stopping', 'stopped'}
            if self.resume is not None and phase in {'pausing', 'paused', 'resumeready'}:
                if self.phase in {'stopping', 'stopped'} or self.stop_id is not None:
                    self.uncertain = True
                    raise RunError('Foreground resume after stop')
                token = None
                if phase == 'resumeready':
                    match = re.fullmatch(r' resumeToken=([A-Za-z0-9_-]{1,80})', details)
                    if match is None:
                        raise RunError('Missing foreground resume token')
                    token = match.group(1)
                    details = ''
                if self.resume_token != token:
                    self.resume_token, self.resume_retry_at = token, None
                self.progress = None
                allowed.add(phase)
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

    def resume_if_ready(self, now=time.monotonic):
        if (not self.uncertain and self.phase == 'resumeready' and self.resume_token and
                (self.resume_retry_at is None or now() >= self.resume_retry_at)):
            # Publishing confirms delivery to the event bus. Only the matching App receipt
            # confirms acceptance. Retrying this same token cannot start a second session.
            self.resume_retry_at = now() + 2
            try:
                self.resume(self.request_id, self.resume_token)
            except HdcError:
                self.emit('Foreground confirmation unacknowledged; checking session before retry')

    def waiting_for_foreground(self):
        return (not self.uncertain and self.phase in {'pausing', 'paused', 'resumeready'}
                and self.resume_retry_at is None)

    def confirmable(self):
        return (self.progress if not self.device_mac and self.phase in {'starting', 'running'}
                and self.stop_id is None and self.progress is not None
                and self.progress[2] in {'connecting', 'success'} else None)


def wait_runtime(ssid, receipts, logs, layout, click,
                 emit=print, now=time.monotonic, pause=time.sleep):
    """Observe App-owned rounds; UI work never schedules candidate removal."""
    handled_cycle = None
    while True:
        snapshot = read_runtime_logs(logs, emit, pause)
        if snapshot.strip():
            receipts.update(snapshot)
        receipts.resume_if_ready(now)
        if receipts.phase == 'stopped':
            emit('runtime stopped')
            return 0
        if receipts.phase is None:
            pause(0.05)
            continue
        current = receipts.confirmable()
        cycle = (receipts.request_id, current[1]) if current is not None else None
        if cycle is not None and handled_cycle != cycle:
            stage = 'layout'
            try:
                checked = match_dialog(layout(), ssid, 'com.ohos.sceneboard')
                if checked is not None:
                    stage = 'ownership check'
                    fresh = logs()
                    if not fresh.strip() or fresh.lstrip().startswith('[Fail]'):
                        raise HdcError('No current runtime receipts')
                    receipts.update(fresh)
                    if receipts.request_id == cycle[0] and receipts.confirmable() == current:
                        stage = 'click'
                        handled_cycle = cycle
                        click(*checked['clickPoint'])
                        emit('cycle ' + str(current[1]) + ' confirmation clicked')
            except HdcError as error:
                # A late or uncertain click must not be repeated in this cycle.
                handled_cycle = cycle
                emit(f'cycle {current[1]} confirmation {stage} failed: {error}; waiting for next cycle')
        pause(0.05)


def stop_owned_runtime(receipts, logs, command, emit=print,
                       now=time.monotonic, pause=time.sleep):
    """Use a bound P2P session for scoped stop; Wi-Fi still needs live receipts."""
    try:
        if receipts.waiting_for_foreground():
            emit('Paused session left inactive; foreground resume cancelled')
            return True
        snapshot = logs()
        receipts.update(snapshot)
        if receipts.phase == 'resumeready' and receipts.resume_retry_at is not None:
            deadline = now() + 2
            while receipts.phase == 'resumeready' and now() < deadline:
                pause(0.1)
                snapshot = logs()
                receipts.update(snapshot)
        if receipts.waiting_for_foreground():
            emit('Paused session left inactive; foreground resume cancelled')
            return True
        active_phases = {'running'}
        if receipts.p2p or receipts.resumed:
            active_phases |= {'accepted', 'starting'}
        if receipts.p2p:
            active_phases |= {'preparing', 'ready'}
        own_live = any((found := receipt_fields(line, receipts.bundle)) is not None
                       and found[:2] == (receipts.pid, receipts.request_id)
                       and found[2] in active_phases for line in snapshot.splitlines()[-2048:])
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


def read_runtime_logs(logs, emit, pause=time.sleep):
    waiting = False
    while True:
        try:
            snapshot = logs()
            if not snapshot.lstrip().startswith('[Fail]'):
                return snapshot
            issue = 'HDC command failed'
        except RunError as error:
            issue = str(error)
        if not waiting:
            emit(f'Waiting for HDC logs: {issue}; retrying every 2s (Ctrl+C to stop)')
            waiting = True
        pause(2)


def wait_p2p(receipts, logs, command, emit=print, pause=time.sleep):
    """Start only after this prepare is ready, then observe until stopped."""
    while True:
        snapshot = read_runtime_logs(logs, emit, pause)
        if snapshot.strip():
            receipts.update(snapshot)
        receipts.resume_if_ready()
        if receipts.phase == 'stopped':
            emit('runtime stopped')
            return 0
        if receipts.phase == 'ready' and not receipts.start_requested:
            receipts.start_requested = True
            command('start', receipts.request_id)
        pause(0.2)


def execute(args):
    request_id = str(uuid.uuid4())
    hdc = [args.hdc, '-t', args.device]
    creationflags = subprocess.CREATE_NO_WINDOW if sys.platform == 'win32' else 0

    def run(tokens, cleanup=False):
        try:
            # These HDC commands never need terminal input or the parent's console.
            result = subprocess.run(hdc + tokens, capture_output=True, text=True,
                                    stdin=subprocess.DEVNULL, creationflags=creationflags,
                                    encoding='utf-8', errors='replace',
                                    timeout=2 if cleanup else 5)
        except FileNotFoundError:
            raise HdcNotDispatched('HDC executable not found') from None
        except (subprocess.TimeoutExpired, OSError, ValueError) as error:
            raise HdcError('HDC command did not complete (' + type(error).__name__ + ')') from None
        for stream in (result.stdout or '', result.stderr or ''):
            status = stream.strip()
            if status.removeprefix('[Fail]').lstrip().startswith(
                    ('Not match target founded', '[E001005] Device not found or connected')):
                raise HdcNotDispatched('HDC target unavailable')
            if status.startswith('[Fail]'):
                raise HdcError('HDC command failed')
        if result.returncode:
            raise HdcError('HDC command failed')
        return result.stdout

    def shell(tokens, cleanup=False):
        return run(['shell', ' '.join(shlex.quote(str(value)) for value in tokens)], cleanup)

    def logs():
        return shell(['hilog', '-x', '-T', 'WifiReconnCmd'])

    def emit(message):
        print(message, flush=True)

    def resume(owner_id, token):
        data = json.dumps(dict(action='resume', requestId=token, ownerRequestId=owner_id,
                               resumeToken=token), separators=(',', ':'))
        response = shell(['cem', 'publish', '-e', args.bundle + '.FOREGROUND_RESUME', '-d', data])
        if response.lstrip().lower().startswith(('[fail]', 'error:')):
            raise HdcError('Foreground confirmation failed')

    def command(action, command_id, config=None):
        tokens = ['aa', 'start', '-b', args.bundle, '-a', 'EntryAbility', '-m', 'entry',
                  '--ps', 'action', action, '--ps', 'requestId', command_id]
        if config is not None:
            tokens += ['--ps', 'config', json.dumps(config, ensure_ascii=False, separators=(',', ':'))]
            tokens += ['--pb', 'resumeOnForeground', 'true']
        if action in {'start', 'stop'}:
            tokens += ['--ps', 'ownerRequestId', receipts.request_id]
        response = shell(tokens)
        if 'start ability successfully' not in response.lower():
            raise HdcError('Ability launch was not acknowledged')

    receipts = RuntimeReceipts(request_id, read_runtime_logs(logs, emit, time.sleep), emit,
                               p2p=args.p2p, resume=resume, bundle=args.bundle)

    def send(action, command_id, config=None):
        label = ('P2P ' if args.p2p else '') + action
        while True:
            try:
                command(action, command_id, config)
            except HdcNotDispatched:
                emit(label + ' not sent; waiting for HDC (Ctrl+C to stop)')
                time.sleep(2)
                snapshot = read_runtime_logs(logs, emit, time.sleep)
                if snapshot.strip():
                    receipts.update(snapshot)
                if receipts.phase in {'stopping', 'stopped', 'pausing', 'paused', 'resumeready'}:
                    return
                continue
            except HdcError:
                # Replaying a command with unknown delivery can replace a live session.
                emit(label + ' unconfirmed; waiting for the App receipt (Ctrl+C to stop)')
                return
            emit(label + ' sent; requestId=' + command_id)
            return

    if args.p2p:
        try:
            send('prepare', request_id, {'p2p': {'intervalSeconds': args.timeout}})
            return wait_p2p(receipts, logs, send, emit)
        except (Exception, KeyboardInterrupt) as error:
            if isinstance(error, KeyboardInterrupt):
                emit('Ctrl+C received; stopping current runtime')
            stop_owned_runtime(receipts, logs, command, emit)
            raise

    config = {'wifi': {'targets': [
        {'ssid': args.ssid, 'psk': args.psk, 'security': args.security, 'timeoutSeconds': args.timeout}]}}
    remote = '/data/local/tmp/wifi-run-' + request_id + '.json'
    with tempfile.TemporaryDirectory(prefix='wifi-run-') as folder:
        local = pathlib.Path(folder) / 'layout.json'
        needs_cleanup = False

        def clear_layout():
            nonlocal needs_cleanup
            try:
                local.unlink(missing_ok=True)
            except OSError as error:
                raise HdcError('UI layout cleanup failed (' + type(error).__name__ + ')') from None
            shell(['rm', '-f', remote], cleanup=True)
            needs_cleanup = False

        def layout():
            nonlocal needs_cleanup
            if needs_cleanup:
                clear_layout()
            needs_cleanup = True
            try:
                shell(['uitest', 'dumpLayout', '-i', '-p', remote])
                run(['file', 'recv', remote, str(local)])
                try:
                    return json.loads(local.read_text(encoding='utf-8'))
                except (OSError, UnicodeError, json.JSONDecodeError) as error:
                    raise HdcError('UI layout load failed (' + type(error).__name__ + ')') from None
            finally:
                clear_layout()

        try:
            send('run', request_id, config)
            return wait_runtime(args.ssid, receipts, logs, layout,
                                lambda x, y: shell(['uitest', 'uiInput', 'click', x, y]), emit)
        except (Exception, KeyboardInterrupt) as error:
            if isinstance(error, KeyboardInterrupt):
                emit('Ctrl+C received; stopping current runtime')
            stop_owned_runtime(receipts, logs, command, emit)
            raise
        finally:
            try:
                shell(['rm', '-f', remote], cleanup=True)
            except HdcError as error:
                emit(f'Remote layout cleanup unconfirmed: {error}')


def parse_args(argv=None):
    parser = SafeParser(description=__doc__, allow_abbrev=False)
    add_bundle_option(parser)
    parser.add_argument('--hdc', default='hdc')
    parser.add_argument('--device', required=True, type=parse_device,
                        help='required: one device ID from hdc list targets')
    parser.add_argument('--security', choices=('psk', 'sae'),
                        help='psk for WPA/WPA2, sae for WPA3 (default: psk)')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--ssid', action='append', help='one STA target Wi-Fi network name; requires --psk')
    mode.add_argument('--p2p', action='store_true', help='start periodic P2P discovery')
    parser.add_argument('--psk', help='STA target Wi-Fi password')
    parser.add_argument('--timeout', type=int, metavar='SECONDS',
                        help='STA round duration (1-300, default 5) or P2P interval (1-3600, default 30)')
    args = parser.parse_args(argv)
    if not args.hdc:
        parser.error('HDC path is required')
    if args.p2p:
        if args.psk is not None or args.security is not None:
            parser.error('P2P does not accept STA credentials or security options')
        if args.timeout is None:
            args.timeout = 30
        if not 1 <= args.timeout <= 3600:
            parser.error('invalid P2P interval')
    else:
        if len(args.ssid) != 1 or not args.ssid[0] or not args.psk:
            parser.error('STA requires one SSID and password')
        args.ssid = args.ssid[0]
        args.security = args.security or 'psk'
        if args.timeout is None:
            args.timeout = 5
        if not 1 <= args.timeout <= 300:
            parser.error('invalid round duration')
    return args


def main(argv=None):
    args = parse_args(argv)
    try:
        return execute(args)
    except (Exception, KeyboardInterrupt) as error:
        if isinstance(error, RunError):
            message = str(error)
        elif isinstance(error, KeyboardInterrupt):
            message = 'Host runtime interrupted'
        else:
            message = 'Host runtime failed (' + type(error).__name__ + ')'
        print(message, file=sys.stderr)
        print('If the App is still active, use a separate HDC stop command.', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
