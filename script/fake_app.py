#!/usr/bin/env python3
"""Plays CrossBar for crossbar-server, with invented accounts and 28 days of invented readings.

Prints the address of the phone page on this Mac and a pairing code; a new code follows when one has ended.
Refreshing raises the numbers after 3 seconds. Changing Codex works after 2 seconds, the Claude app asks first
because of 2 sessions, and Claude Code fails. Uses a temporary folder and touches no real account. Stop it with
Control-C; no process and no folder are left.

With --second-mac a Mac mini is connected to it as well, which changes Codex after 2 seconds. Press Return to turn
it off and on.

Run as: python3 -I script/fake_app.py [--view-only] [--second-mac] [--server PATH]
Without --server it takes CROSSBAR_SERVER or the last build in .build (swift build --product crossbar-server).
"""
import argparse
import datetime
import json
import os
import random
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MAC = '5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10'
WORK, PERSONAL = 'claude:0123456789abcdef', 'claude:fedcba9876543210'
CHATGPT, OTHER_CHATGPT = 'codex:00112233445566aa', 'codex:99aabbccddeeff00'
ANTIGRAVITY = 'antigravity:8899aabbccddeeff'
STEP, HOUR, WEEK = 600, 3600, 604800
# Claude's limits last twice as long from here on, as in the server's list of promotions.
PROMOTION = 1797879600


class Limits:
    """The limits of one account, which fill while its user is awake and start over in time."""

    def __init__(self, key, provider_name, name, plan, names, points_per_hour, dollars_per_point, start):
        self.key, self.provider_name, self.name, self.plan = key, provider_name, name, plan
        self.provider = key.split(':')[0]
        self.session_name, self.weekly_name = names
        self.points_per_hour, self.dollars_per_point = points_per_hour, dollars_per_point
        self.random = random.Random(key)
        self.session = self.weekly = 0.0
        self.session_reset = start
        self.weekly_reset = start + self.random.randrange(1, 7 * 24) * HOUR

    def advance(self, now, seconds):
        """Uses the limits for some time up to `now` and returns what that cost."""
        if now >= self.session_reset:
            self.session, self.session_reset = 0.0, now + 5 * HOUR
        if now >= self.weekly_reset:
            self.weekly, self.weekly_reset = 0.0, self.weekly_reset + WEEK
        hour = time.localtime(now).tm_hour
        if not 9 <= hour < 24 or self.random.random() < 0.3:
            return 0.0
        points = self.points_per_hour * seconds / HOUR * self.random.uniform(0.4, 2)
        if self.provider == 'claude' and now >= PROMOTION:
            points /= 2
            dollars = 2 * points * self.dollars_per_point
        else:
            dollars = points * self.dollars_per_point
        if self.session + points > 100 or self.weekly + points / 9 > 100:
            return 0.0
        self.session += points
        self.weekly += points / 9
        return dollars * self.random.uniform(0.85, 1.15)

    def account(self, now):
        return account(self.key, self.provider_name, self.name, now, plan=self.plan, resources={
            self.session_name: consumption(self.session, self.session_reset, 5 * HOUR),
            self.weekly_name: consumption(self.weekly, self.weekly_reset, WEEK)})


def account(key, provider_name, name, now=None, **more):
    entry = {'key': key, 'provider': key.split(':')[0], 'provider_name': provider_name, 'name': name,
             'resources': {}, **more}
    if now is not None:
        entry.update(fetched_at=now, expires_at=now + 600)
    return entry


def consumption(used, resets_at, window):
    used = round(used)
    resets = datetime.datetime.fromtimestamp(resets_at, datetime.timezone.utc)
    return {'kind': 'consumption', 'unit': 'percent', 'used': used, 'limit': 100, 'remaining': 100 - used,
            'utilization': used / 100, 'resetsAt': resets.strftime('%Y-%m-%dT%H:%M:%S.000Z'),
            'windowSeconds': window}


class SecondMac:
    """Another Mac's CrossBar, which connects to the server as the app does over Tailscale."""

    TEAM = 'codex:aabbccddeeff0011'

    def __init__(self, port, code):
        self.base = f'http://127.0.0.1:{port}/api/v1/mac'
        self.is_on, self.current = True, CHATGPT
        self.token = None
        mac = {'id': '9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11', 'name': 'Mac mini'}
        self.token = self.ask('POST', '/pair', {'protocol': 1, 'code': code, 'mac': mac})['token']

    def ask(self, method, path, body=None):
        request = urllib.request.Request(self.base + path, method=method,
                                         data=None if body is None else json.dumps(body).encode())
        if self.token:
            request.add_header('Authorization', f'Bearer {self.token}')
        with urllib.request.urlopen(request, timeout=40) as answer:
            return json.loads(answer.read() or 'null')

    def report(self, busy=None):
        now = int(time.time())
        apps = [{'app': 'codex', 'presence': 'inUse', 'current': [self.current], 'ready': [CHATGPT, self.TEAM],
                 'effect': 'restartsApp'},
                {'app': 'claudeCode', 'presence': 'inUse', 'current': [PERSONAL], 'ready': [PERSONAL],
                 'effect': 'immediate'}]
        accounts = [account(CHATGPT, 'ChatGPT', 'ChatGPT'), account(PERSONAL, 'Claude', 'Personal'),
                    account(self.TEAM, 'ChatGPT', 'Team', now, plan='Business', resources={
                        'session': consumption(12, now + 2 * HOUR, 5 * HOUR),
                        'weekly': consumption(64, now + 50 * HOUR, WEEK)})]
        self.ask('PUT', '/state', {'protocol': 1, 'now': now, 'name': 'Mac mini', 'is_all': True, 'accounts': accounts,
                                   'seats': {'apps': apps, **({'busy': busy} if busy else {})}})

    def carry_out(self, request):
        path = f"/requests/{request['id']}"
        self.ask('POST', path, {'status': 'started'})
        if request['kind'] == 'change':
            if request.get('confirmed_sessions') is None:
                self.ask('POST', path, {'status': 'needs_confirmation', 'sessions': 0, 'title': 'Change Codex to Team?',
                                        'message': 'Codex will quit and reopen. Tasks running in it will stop.',
                                        'confirm': 'Quit and Reopen'})
                return
            self.report(busy={'app': 'codex', 'account': request['account']})
            time.sleep(2)
            self.current = request['account']
        self.report()
        self.ask('POST', path, {'status': 'done'})

    def run(self):
        version = ''
        while True:
            if not self.is_on:
                time.sleep(0.2)
                continue
            try:
                news = self.ask('GET', f'/updates?after={version}')
            except (urllib.error.URLError, OSError):
                return
            if not news:
                continue
            version = news['version']
            if news['wants_state']:
                self.report()
            for request in news['requests']:
                print(f"Request to Mac mini: {request['kind']}", flush=True)
                threading.Thread(target=self.carry_out, args=(request,), daemon=True).start()

    def listen_for_return(self):
        for _ in sys.stdin:
            self.is_on = not self.is_on
            print(f"Mac mini is {'on' if self.is_on else 'off, which shows after 40 seconds'}", flush=True)


class App:
    def __init__(self, server, folder, can_change, has_second_mac=False):
        self.can_change = can_change
        self.has_second_mac = has_second_mac
        self.port = None
        self.lock = threading.Lock()
        self.process = subprocess.Popen(
            [server, 'run', '--data-dir', os.path.join(folder, 'Server')],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, env={})
        self.seats = {
            'claudeApp': {'presence': 'inUse', 'current': [WORK], 'ready': [WORK, PERSONAL],
                          'effect': 'restartsApp'},
            'claudeCode': {'presence': 'inUse', 'current': [WORK], 'ready': [WORK, PERSONAL],
                           'effect': 'immediate'},
            'codex': {'presence': 'inUse', 'current': [CHATGPT], 'ready': [CHATGPT, OTHER_CHATGPT],
                      'effect': 'immediate'},
            'antigravity': {'presence': 'unused', 'current': [], 'ready': [], 'ended': [ANTIGRAVITY],
                            'effect': 'immediate'}}
        start = int(time.time()) // STEP * STEP - 28 * 24 * HOUR
        self.limits = [
            Limits(WORK, 'Claude', 'Work', 'Max', ('session', 'weekly'), 9, 0.9, start),
            Limits(PERSONAL, 'Claude', 'Personal', 'Pro', ('session', 'weekly'), 5, 0.18, start),
            Limits(CHATGPT, 'ChatGPT', 'ChatGPT', 'Plus', ('session', 'weekly'), 7, 0.25, start),
            Limits(ANTIGRAVITY, 'Antigravity', 'Antigravity', 'Pro', ('geminiSession', 'geminiWeekly'), 4, 0,
                   start)]
        self.start = start
        self.costs = {'claude': {}, 'codex': {}, 'antigravity': {}}

    def tell(self, kind, **fields):
        with self.lock:
            self.process.stdin.write(json.dumps({'type': kind, **fields}).encode() + b'\n')
            self.process.stdin.flush()

    def later(self, seconds, action, *arguments):
        timer = threading.Timer(seconds, action, arguments)
        timer.daemon = True
        timer.start()

    def send_limits(self, now):
        accounts = [limits.account(now) for limits in self.limits]
        accounts.append(account('cursor:0a1b2c3d4e5f6071', 'Cursor', 'Cursor', problem='Sign in again to read usage.'))
        accounts.append(account(f'openrouter:local-{MAC}-7d3c9a10-0000-4000-8000-000000000001', 'OpenRouter',
                                'OpenRouter', now, resources={
                                    'balance': {'kind': 'balance', 'unit': 'usd', 'available': 12.5}}))
        self.tell('limits', accounts=accounts)

    def send_seats(self, busy=None):
        apps = [{'app': app, **state} for app, state in self.seats.items()]
        self.tell('seats', apps=apps, **({'busy': busy} if busy else {}))

    def send_costs(self):
        self.tell('costs', costs={provider: [[at, round(dollars, 6)] for at, dollars in sorted(steps.items())
                                             if dollars > 0] for provider, steps in self.costs.items()})

    def send_history(self):
        now = int(time.time())
        for at in range(self.start + STEP, now + 1, STEP):
            for limits in self.limits:
                steps = self.costs[limits.provider]
                steps[at - STEP] = steps.get(at - STEP, 0) + limits.advance(at, STEP)
            self.send_limits(at)
        self.send_limits(now)
        self.send_seats()
        self.send_costs()

    def refresh(self, request):
        now = int(time.time())
        for limits in self.limits:
            limits.session = min(100, limits.session + limits.random.randint(1, 4))
            limits.weekly = min(100, limits.weekly + 1)
            if limits.provider != 'antigravity':
                steps = self.costs[limits.provider]
                steps[now // STEP * STEP] = steps.get(now // STEP * STEP, 0) + 1
        self.send_limits(now)
        self.send_costs()
        self.tell('result', id=request['id'], status='done')

    def change(self, request):
        app, name = request['app'], 'Work' if request['account'] == WORK else 'Personal'
        if app == 'claudeCode':
            self.send_seats()
            self.tell('result', id=request['id'], status='failed',
                      message='Claude Code is running in a terminal. Quit it, then try again.')
        elif app == 'claudeApp' and request.get('confirmed_sessions', 0) < 2:
            self.send_seats()
            self.tell('result', id=request['id'], status='needs_confirmation', sessions=2,
                      title=f'Change Claude to {name}?', confirm='Quit and Reopen',
                      message='Claude will quit and reopen. 2 Code sessions in it will stop.')
        else:
            self.seats[app]['current'] = [request['account']]
            self.send_seats()
            self.tell('result', id=request['id'], status='done')

    def handle(self, message):
        kind = message['type']
        if kind == 'ready':
            print('Making 28 days of readings…', flush=True)
            self.send_history()
            self.port = message['port']
            print(f"\nOpen http://127.0.0.1:{self.port}", flush=True)
            if self.has_second_mac:
                self.tell('pair_start', mac=True)
            else:
                self.tell('pair_start', can_change=self.can_change)
        elif kind == 'pairing' and message.get('mac'):
            threading.Thread(target=self.connect_second_mac, args=(message['code'],), daemon=True).start()
        elif kind == 'pairing' and 'code' in message:
            print(f"Code: {message['code']}", flush=True)
        elif kind == 'pairing':
            print(f"The code ended: {message['ended']}. A new one:", flush=True)
            self.tell('pair_start', can_change=self.can_change)
        elif kind == 'devices':
            print(f"Devices: {', '.join(device['name'] for device in message['devices']) or 'none'}", flush=True)
        elif kind == 'request':
            print(f"Request: {message['kind']} {message.get('app', '')}", flush=True)
            self.tell('started', id=message['id'])
            if message['kind'] == 'refresh':
                self.later(3, self.refresh, message)
            else:
                self.send_seats(busy={'app': message['app'], 'account': message['account']})
                self.later(2, self.change, message)

    def connect_second_mac(self, code):
        mac = SecondMac(self.port, code)
        threading.Thread(target=mac.listen_for_return, daemon=True).start()
        mac.run()

    def run(self):
        self.tell('hello', protocol=1, app_version='0.0.0', mac={'id': MAC, 'name': 'Test Mac'}, phone=True,
                  macs=self.has_second_mac)
        for line in self.process.stdout:
            self.handle(json.loads(line))
        return self.process.wait()

    def stop(self):
        self.process.stdin.close()
        try:
            self.process.wait(3)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


def find_server():
    if os.environ.get('CROSSBAR_SERVER'):
        return os.environ['CROSSBAR_SERVER']
    builds = [os.path.join(ROOT, '.build', profile, 'crossbar-server') for profile in ('release', 'debug')]
    builds = [build for build in builds if os.path.exists(build)]
    if not builds:
        sys.exit('fake_app: build the server first (swift build --product crossbar-server)')
    return max(builds, key=os.path.getmtime)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--server', help='the crossbar-server to start')
    parser.add_argument('--view-only', action='store_true', help='pair phones that can only view')
    parser.add_argument('--second-mac', action='store_true', help='connect an invented Mac mini')
    options = parser.parse_args()
    # Ends like Control-C, so that the folder is deleted.
    signal.signal(signal.SIGTERM, signal.default_int_handler)
    with tempfile.TemporaryDirectory(prefix='crossbar-fake-') as folder:
        app = App(options.server or find_server(), folder, not options.view_only,
                  options.second_mac)
        try:
            return app.run()
        except KeyboardInterrupt:
            return 0
        finally:
            app.stop()


if __name__ == '__main__':
    sys.exit(main())
