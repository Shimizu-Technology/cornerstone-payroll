#!/usr/bin/env python3
"""Prove the sharded Browser E2E lanes ran every listed test exactly once.

Each lane lists its tests (`playwright test --list`) and then runs them with the JSON
reporter. This verifier fails closed unless every expected lane reported exactly once, in
exactly one shard, and its executed tests match its listed tests one-for-one by Playwright's
test ID, each with exactly one execution result. Every lane must also have at least one test
that ran and passed; conditional skips are allowed and reported.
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
    """Return one dict per Playwright test in a JSON report, keyed by Playwright's own test ID.

    Titles are display-only: `group > case` and a `case` inside describe('group') print the
    same, but Playwright gives them different IDs.
    """
    tests = []

    def walk(suite, titles):
        for spec in suite.get('specs', []):
            if not spec.get('id'):
                raise ValueError(f"Playwright reported no test ID for {' > '.join([*titles, spec['title']])}")
            for test in spec.get('tests', []):
                tests.append({
                    'id': f"{test['projectName']}|{spec['id']}",
                    'title': ' > '.join([*titles, spec['title']]),
                    'status': test.get('status'),
                    'project': test['projectName'],
                    'runs': len(test.get('results', [])),
                    # `expected` also covers a test.fail() that failed as expected; only a
                    # result that really passed proves the lane exercised the app.
                    'result': (test.get('results') or [{}])[-1].get('status'),
                })
        for child in suite.get('suites', []):
            walk(child, [*titles, child['title']])

    for suite in report.get('suites', []):
        walk(suite, [])
    if report.get('errors'):
        raise ValueError(f"Playwright reported {len(report['errors'])} error(s) outside of tests")
    return tests


def duplicate_ids(tests):
    return sorted(test_id for test_id, count in Counter(test['id'] for test in tests).items() if count > 1)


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
        projects = {test['project'] for test in listed + executed}
        if projects != {LANE_PROJECTS[lane]}:
            raise ValueError(f'Browser lane {lane} must only cover project {LANE_PROJECTS[lane]}, got {sorted(projects)}')
        for name, tests in (('listed', listed), ('executed', executed)):
            repeated = duplicate_ids(tests)
            if repeated:
                raise ValueError(f'Browser lane {lane} {name} test IDs more than once: {repeated[:5]}')
        listed_ids = {test['id'] for test in listed}
        executed_ids = {test['id'] for test in executed}
        if listed_ids != executed_ids:
            raise ValueError(f'Browser lane {lane} coverage differs: missing={sorted(listed_ids - executed_ids)[:5]}, extra={sorted(executed_ids - listed_ids)[:5]}')
        bad = [(test['title'], test['status']) for test in executed if test['status'] not in PASSING_STATUSES]
        if bad:
            raise ValueError(f'Browser lane {lane} has non-passing tests: {bad[:5]}')
        # A skipped test still reports one result; a missing result means it never ran at all.
        not_once = [test['title'] for test in executed if test['runs'] != 1]
        if not_once:
            raise ValueError(f'Browser lane {lane} tests did not report exactly one execution result: {not_once[:5]}')
        passed = sum(1 for test in executed if test['status'] == 'expected' and test['result'] == 'passed')
        skipped = [test['title'] for test in executed if test['status'] == 'skipped']
        if passed == 0:
            raise ValueError(f'Browser lane {lane} ran no tests to a pass: none of {len(executed)} actually passed')
        if skipped:
            print(f"::notice::Browser lane {lane} skipped {len(skipped)} of {len(executed)} test(s): {'; '.join(skipped[:10])}")
        summary.append(f'{lane}={len(executed)} ({passed} passed, {len(skipped)} skipped)')
    print(f"Browser coverage verified: {', '.join(summary)}; each lane ran in exactly one shard and each test ran once.")


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['verify'])
    parser.add_argument('--directory', type=Path, required=True)
    parser.add_argument('--lanes', nargs='+', required=True)
    args = parser.parse_args()
    verify(args.directory, args.lanes)
