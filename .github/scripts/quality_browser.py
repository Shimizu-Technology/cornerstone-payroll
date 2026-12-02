#!/usr/bin/env python3
"""Prove the sharded Browser E2E lanes ran every listed test exactly once.

Each lane lists its tests (`playwright test --list`) and then runs them with the JSON
reporter. This verifier fails closed unless every expected lane reported exactly once, in
exactly one shard, and its executed tests match its listed tests one-for-one.
"""
import argparse
from collections import Counter
import json
from pathlib import Path

# lane name -> Playwright project. Mirrors web/package.json and web/playwright.config.ts.
LANE_PROJECTS = {
    'release': 'gate0-release',
    'refresh': 'payroll-refresh',
    'pay-items': 'pay-items',
}
PASSING_STATUSES = {'expected', 'skipped'}


def flatten(report):
    """Return one (id, status) pair per Playwright test in a JSON report."""
    tests = []

    def walk(suite, titles):
        for spec in suite.get('specs', []):
            for test in spec.get('tests', []):
                test_id = '|'.join([test['projectName'], spec['file'], ' > '.join([*titles, spec['title']])])
                tests.append((test_id, test.get('status'), test['projectName'], len(test.get('results', []))))
        for child in suite.get('suites', []):
            walk(child, [*titles, child['title']])

    for suite in report.get('suites', []):
        walk(suite, [])
    if report.get('errors'):
        raise ValueError(f"Playwright reported {len(report['errors'])} error(s) outside of tests")
    return tests


def find_lane_files(directory):
    """Map lane -> list of (inventory, results) paths found anywhere under directory."""
    lanes = {}
    for inventory in sorted(directory.rglob('inventory-*.json')):
        lane = inventory.name.removeprefix('inventory-').removesuffix('.json')
        lanes.setdefault(lane, []).append((inventory, inventory.with_name(f'results-{lane}.json')))
    return lanes


def verify(directory, lanes):
    found = find_lane_files(directory)
    expected = set(lanes)
    if set(found) != expected:
        raise ValueError(f'Browser lanes differ: missing={sorted(expected - set(found))}, unexpected={sorted(set(found) - expected)}')
    summary = []
    for lane in lanes:
        if lane not in LANE_PROJECTS:
            raise ValueError(f'Unknown browser lane {lane}')
        if len(found[lane]) != 1:
            raise ValueError(f'Browser lane {lane} ran in {len(found[lane])} shards; expected exactly one')
        inventory_path, results_path = found[lane][0]
        if not results_path.exists():
            raise ValueError(f'Browser lane {lane} produced no results report')
        listed = flatten(json.loads(inventory_path.read_text()))
        executed = flatten(json.loads(results_path.read_text()))
        if not listed:
            raise ValueError(f'Browser lane {lane} listed no tests')
        projects = {project for _, _, project, _ in listed} | {project for _, _, project, _ in executed}
        if projects != {LANE_PROJECTS[lane]}:
            raise ValueError(f'Browser lane {lane} must only cover project {LANE_PROJECTS[lane]}, got {sorted(projects)}')
        listed_ids = Counter(test_id for test_id, _, _, _ in listed)
        executed_ids = Counter(test_id for test_id, _, _, _ in executed)
        if listed_ids != executed_ids:
            raise ValueError(f'Browser lane {lane} coverage differs: missing={listed_ids - executed_ids}, extra={executed_ids - listed_ids}')
        bad = [(test_id, status) for test_id, status, _, _ in executed if status not in PASSING_STATUSES]
        if bad:
            raise ValueError(f'Browser lane {lane} has non-passing tests: {bad[:5]}')
        never_ran = [test_id for test_id, status, _, runs in executed if status != 'skipped' and runs != 1]
        if never_ran:
            raise ValueError(f'Browser lane {lane} tests did not run exactly once: {never_ran[:5]}')
        skipped = sum(1 for _, status, _, _ in executed if status == 'skipped')
        summary.append(f'{lane}={len(executed)} ({skipped} skipped)')
    print(f"Browser coverage verified: {', '.join(summary)}; each lane ran in exactly one shard and each test ran once.")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['verify'])
    parser.add_argument('--directory', type=Path, required=True)
    parser.add_argument('--lanes', nargs='+', required=True)
    args = parser.parse_args()
    verify(args.directory, args.lanes)
