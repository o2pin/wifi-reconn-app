#!/usr/bin/env python3
"""在前台运行鸿蒙 STA 测试，按 Ctrl+C 停止本次循环。"""
import argparse
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import threading
import time
import uuid


class TaskFailed(RuntimeError):
    """App 已报告本次循环结束。"""


class SafeParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse 的默认错误可能回显密码。
        self.exit(2, '参数有误，请使用 --help 查看用法。\n')


def parse_args():
    parser = SafeParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--device', required=True, help='手表的 USB HDC 设备号')
    parser.add_argument('--ssid', required=True, help='目标热点名称')
    parser.add_argument('--psk', required=True, help='热点密码')
    parser.add_argument('--security', choices=('psk', 'sae'), default='psk')
    parser.add_argument('--interval', type=int, default=5, help='连上后保持的秒数，默认 5')
    args = parser.parse_args()
    if not args.device or any(c.isspace() for c in args.device) or not args.ssid or not args.psk:
        parser.error('missing parameter')
    if not 1 <= args.interval <= 300:
        parser.error('invalid interval')
    return args


def shell(device, tokens, timeout=8):
    # 终端中断交给 Python 处理，正在发送的 HDC 命令仍可返回回执。
    try:
        result = subprocess.run(
            ['hdc', '-t', device, 'shell', shlex.join(tokens)], timeout=timeout,
            start_new_session=os.name == 'posix',
            creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if os.name == 'nt' else 0,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding='utf-8', errors='replace')
    except (OSError, subprocess.TimeoutExpired):
        raise RuntimeError('HDC 调用未完成。') from None
    if result.returncode or re.search(r'^\s*\[Fail\]', result.stdout, re.MULTILINE | re.IGNORECASE):
        raise RuntimeError('HDC 命令执行失败。')
    return result.stdout


def send(device, action, request_id, extra):
    ack = shell(device, ['aa', 'start', '-b', 'dev.wifi.reconn.system', '-a', 'EntryAbility',
                         '--ps', 'action', action, '--ps', 'requestId', request_id, *extra])
    if not any(line.strip().lower().rstrip('.') == 'start ability successfully' for line in ack.splitlines()):
        raise RuntimeError('aa 未确认启动 EntryAbility。')


def wait_receipt(device, request_id, interrupt=None):
    pattern = re.compile(r'/WifiSystemCmd:\s*(?:\[[^\]]*\]\s*)?request=' + request_id +
                         r' result=(accepted|stopped|busy|invalid|not_owner)$')
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if interrupt is not None and interrupt.is_set():
            return None
        output = shell(device, ['hilog', '-x', '-T', 'WifiSystemCmd'], max(0.1, deadline - time.monotonic()))
        for line in reversed(output.splitlines()):
            match = pattern.search(line.rstrip())
            if match:
                return match.group(1)
        time.sleep(0.2)
    raise RuntimeError('未收到本次命令的 App 回执。')


def monitor(device, owner, interrupt):
    pattern = re.compile(r'/WifiSystemSta:\s*(?:\[[^\]]*\]\s*)?request=' + owner +
                         r' round=(\d+) stage=(\w+) result=(\w+) code=(\S+) (.*)$')
    seen = set()
    while not interrupt.is_set():
        lines = shell(device, ['hilog', '-x', '-T', 'WifiSystemSta']).splitlines()
        for line in lines:
            if line in seen:
                continue
            match = pattern.search(line)
            if not match:
                continue
            cycle, stage, result, code, note = match.groups()
            print(f'第 {cycle} 轮  {stage}  {note}', flush=True)
            if result == 'error':
                raise TaskFailed(f'App 已停止，stage={stage} code={code}。')
            if result == 'stopped':
                return True
        seen = set(lines)
        interrupt.wait(0.75)
    return False


def stop(device, owner):
    stop_id = uuid.uuid4().hex
    try:
        send(device, 'stopForeground', stop_id, ['--ps', 'ownerRequestId', owner])
        result = wait_receipt(device, stop_id)
    except RuntimeError as error:
        raise RuntimeError('未确认手表已停止本次任务。' + str(error)) from None
    if result == 'not_owner':
        print('本次任务已不在运行。', flush=True)
    elif result == 'stopped':
        print('手表已确认停止本次任务。', flush=True)
    else:
        raise RuntimeError(f'未确认停止，App 回执为 {result}。')


def run(args, interrupt):
    owner = uuid.uuid4().hex
    target = dict(ssid=args.ssid, psk=args.psk, security=args.security, interval=args.interval)
    needs_stop = True
    try:
        send(args.device, 'startForeground', owner,
             ['--ps', 'config', json.dumps(target, ensure_ascii=False, separators=(',', ':'))])
        result = wait_receipt(args.device, owner, interrupt)
        if result == 'accepted':
            print('已启动。按 Ctrl+C 停止。', flush=True)
            if monitor(args.device, owner, interrupt):
                needs_stop = False
        elif result is not None:
            needs_stop = False
            if result == 'busy':
                raise RuntimeError('手表已有任务或配置正在写入。')
            if result == 'invalid':
                raise RuntimeError('App 拒绝启动，请核对参数和配套 HAP 版本。')
            raise RuntimeError(f'本次启动回执为 {result}。')
    except TaskFailed:
        needs_stop = False
        raise
    finally:
        if needs_stop:
            original = sys.exc_info()[1]
            try:
                stop(args.device, owner)
            except RuntimeError as cleanup_error:
                if original is None:
                    raise
                raise RuntimeError(f'{original} {cleanup_error}') from None
    return 130 if interrupt.is_set() else 0


if __name__ == '__main__':
    args = parse_args()
    interrupted = threading.Event()
    signal.signal(signal.SIGINT, lambda *_: interrupted.set())
    try:
        sys.exit(run(args, interrupted))
    except RuntimeError as error:
        sys.exit(str(error))
