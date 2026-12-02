#!/usr/bin/env python3
"""Checks that CrossBar and a Chronicles checkout count and price local history the same way.

1. engine/src/{copilot,events,report,rules}.rs are byte-identical and both lock the same tokscale-core commit.
2. With one shared cache, `crossbar usage --json` and `chronicles export` agree on every
   (tool, date, model): requests, tokens and cost.

Run as: python3 -I script/compare_chronicles.py --chronicles DIR --crossbar .build/debug/crossbar-cli
Build both engines first. Today is left out, because live sessions write logs during the run. Prints only
aggregate numbers. Exit 0 and "0 differences" when everything agrees, 1 otherwise. A developer tool:
neither app needs the other.
"""
import argparse
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
import zoneinfo

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHARED = ('copilot.rs', 'events.rs', 'report.rs', 'rules.rs')
METRICS = ('requests', 'input', 'output', 'cacheRead', 'cacheWrite', 'cost')
HARNESSES = ('claude', 'codex', 'antigravity', 'copilot', 'opencode', 'grok')


def read(*path):
    with open(os.path.join(*path), 'rb') as file:
        return file.read()


def source_differences(chronicles):
    found = [f'engine/src/{name} differs' for name in SHARED
             if read(ROOT, 'engine/src', name) != read(chronicles, 'engine/src', name)]
    pins = [re.search(rb'tokscale\?rev=\w+#(\w+)', read(root, 'engine/Cargo.lock')).group(1)
            for root in (ROOT, chronicles)]
    if pins[0] != pins[1]:
        found.append('engine/Cargo.lock: tokscale-core commits differ')
    return found


def run(command, environment):
    done = subprocess.run(command, capture_output=True, text=True, env=environment)
    if done.returncode != 0:
        sys.exit(f'{os.path.basename(command[0])} failed (exit {done.returncode}): {done.stderr.strip()[-300:]}')
    return done.stdout


def add(groups, key, values):
    total = groups.setdefault(key, dict.fromkeys(METRICS, 0))
    for name in METRICS:
        total[name] += values[name] or 0


def crossbar_side(executable, zone, environment):
    groups = {}
    for row in json.loads(run([executable, 'usage', '--json', '--timezone', zone], environment))['rows']:
        add(groups, (row['harness'], row['date'], row['model']),
            dict(row['tokens'], requests=row['requests'], cost=row['cost']))
    return groups


def chronicles_side(checkout, zone, environment):
    binary = os.path.join(checkout, 'engine/target/release/chronicles')
    with tempfile.TemporaryDirectory() as folder:
        page = os.path.join(folder, 'page.html')
        done = subprocess.run([binary, 'export', page, '--offline'], capture_output=True, text=True, cwd=checkout,
                              env=dict(environment, CHRONICLES_TIMEZONE=zone))
        if done.returncode != 0:
            sys.exit(f'chronicles failed (exit {done.returncode}): {done.stderr.strip()[-300:]}')
        text = read(page).decode()
    report = json.loads(text.split('window.CHRONICLES_DATA=', 1)[1].split(';</script>', 1)[0])
    groups = {}
    for row in report['rows']:
        # Rows only the other Mac has are Chronicles' SSH import.
        if row['provider'] in HARNESSES and row['device'] != 'macmini':
            add(groups, (row['provider'], row['date'], row['model']), dict(row, cost=row.get('cost')))
    return groups


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--chronicles', required=True, help='path to the Chronicles checkout')
    parser.add_argument('--crossbar', required=True, help='path to the crossbar-cli executable')
    parser.add_argument('--cache', help='engine cache folder both read (default: the app\'s)')
    parser.add_argument('--timezone', default='Asia/Seoul', help='IANA zone name (default: %(default)s)')
    args = parser.parse_args()
    chronicles = os.path.abspath(args.chronicles)

    problems = source_differences(chronicles)
    for problem in problems:
        print('DIFF', problem)

    cache = args.cache or os.path.expanduser('~/Library/Application Support/CrossBar/engine')
    environment = dict(os.environ, TOKSCALE_CONFIG_DIR=cache)
    today = datetime.datetime.now(zoneinfo.ZoneInfo(args.timezone)).date().isoformat()
    ours = crossbar_side(os.path.abspath(args.crossbar), args.timezone, environment)
    theirs = chronicles_side(chronicles, args.timezone, environment)
    compared = differing = 0
    for key in sorted(set(ours) | set(theirs)):
        if key[1] >= today:
            continue
        compared += 1
        left, right = (side.get(key, dict.fromkeys(METRICS, 0)) for side in (ours, theirs))
        # Chronicles rounds each row's cost to six decimals.
        bad = [name for name in METRICS if abs(left[name] - right[name]) > (1e-5 if name == 'cost' else 0)]
        if bad:
            differing += 1
            print('DIFF', *key, ' '.join(f'{name}: CrossBar {left[name]} Chronicles {right[name]}' for name in bad))
    print(f'{compared} groups compared, {differing + len(problems)} differences')
    return 1 if differing or problems or not compared else 0


if __name__ == '__main__':
    sys.exit(main())
