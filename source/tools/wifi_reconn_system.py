#!/usr/bin/env python3
"""通过 HDC 启动或停止系统签名版 App 的 STA 重连循环。"""

import argparse
import json
import re
import shlex
import subprocess
import sys
import time
import uuid


class SafeParser(argparse.ArgumentParser):
    def error(self, message):
        # argparse 的默认错误可能包含密码或其他命令行实参。
        self.exit(2, '参数有误，请使用 --help 查看用法。\n')


def parse_args():
    parser = SafeParser(description=__doc__, allow_abbrev=False)
    parser.add_argument('--device', required=True, help='hdc list targets 中的设备号')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--ssid', help='启动时使用的热点名称')
    mode.add_argument('--stop', action='store_true', help='停止当前循环')
    parser.add_argument('--psk', help='启动时使用的热点密码')
    parser.add_argument('--security', choices=('psk', 'sae'), help='安全类型，默认 psk')
    parser.add_argument('--interval', type=int, help='每轮间隔秒数，范围 1–300，默认 5')
    args = parser.parse_args()
    if not args.device or any(c.isspace() for c in args.device):
        parser.error('invalid device')
    if args.stop:
        if any(x is not None for x in (args.psk, args.security, args.interval)):
            parser.error('stop does not take network options')
    else:
        if not args.ssid or not args.psk:
            parser.error('start requires credentials')
        args.security = args.security or 'psk'
        args.interval = 5 if args.interval is None else args.interval
        if not 1 <= args.interval <= 300:
            parser.error('invalid interval')
    return args


def shell(device, tokens, timeout):
    try:
        result = subprocess.run(
            ['hdc', '-t', device, 'shell', shlex.join(tokens)], timeout=timeout,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding='utf-8', errors='replace')
    except (OSError, subprocess.TimeoutExpired):
        raise RuntimeError('HDC 调用未完成。') from None
    if result.returncode or re.search(r'^\s*\[Fail\]', result.stdout, re.MULTILINE | re.IGNORECASE):
        raise RuntimeError('HDC 命令执行失败。')
    return result.stdout


def dispatch(args):
    request_id = uuid.uuid4().hex
    action = 'stop' if args.stop else 'start'
    tokens = ['aa', 'start', '-b', 'dev.wifi.reconn.system', '-a', 'EntryAbility',
              '--ps', 'action', action, '--ps', 'requestId', request_id]
    if not args.stop:
        config = dict(ssid=args.ssid, psk=args.psk, security=args.security, interval=args.interval)
        tokens += ['--ps', 'config', json.dumps(config, ensure_ascii=False, separators=(',', ':'))]
    ack = shell(args.device, tokens, 10)
    if not any(line.strip().lower().rstrip('.') == 'start ability successfully' for line in ack.splitlines()):
        raise RuntimeError('aa 未确认启动 EntryAbility。')

    receipt = re.compile(
        r'^\S+\s+\S+\s+\d+\s+\d+\s+[A-Z]\s+\S+/WifiSystemCmd:\s*'
        r'(?:\[[^\]]*\]\s*)?request=' + request_id + r' result=(accepted|stopped|busy|invalid)$')
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        logs = shell(args.device, ['hilog', '-x', '-T', 'WifiSystemCmd'], max(0.1, deadline - time.monotonic()))
        for line in reversed(logs.splitlines()):
            match = receipt.fullmatch(line.strip())
            if match:
                result = match.group(1)
                if result != ('stopped' if args.stop else 'accepted'):
                    raise RuntimeError('App 回执为 ' + result + '。')
                return 'App 已确认停止循环。' if args.stop else 'App 已接收启动请求，连接结果请查看 App 运行记录。'
        time.sleep(0.25)
    raise RuntimeError('未收到本次请求的 App 回执，设备任务状态未知。')


if __name__ == '__main__':
    try:
        print(dispatch(parse_args()))
    except RuntimeError as error:
        sys.exit(str(error))
