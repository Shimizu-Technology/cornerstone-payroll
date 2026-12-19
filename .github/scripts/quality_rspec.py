#!/usr/bin/env python3
"""Partition the default RSpec inventory and fail closed on lost/duplicate examples."""
import argparse
from collections import Counter, defaultdict
import json
import math
import os
from pathlib import Path
import subprocess
from urllib.parse import urlparse


def partition(files, count, timings):
    groups = [[] for _ in range(count)]
    loads = [0.0] * count
    # First cold run uses file size. Subsequent runs use measured example seconds.
    known = [value for value in timings.values() if value > 0]
    fallback = sum(known) / len(known) if known else None
    weights = {file: timings.get(file, fallback or Path(file).stat().st_size) for file in files}
    for file in sorted(files, key=lambda file: (-weights[file], file)):
        target = min(range(count), key=lambda index: (loads[index], index))
        groups[target].append(file)
        loads[target] += weights[file]
    return groups


def ids(report):
    return [example['id'] for example in report['examples']]


def require_disposable_db(expected_database):
    if not expected_database.startswith('cornerstone_payroll_ci_'):
        raise ValueError(f'Database must be a disposable cornerstone_payroll_ci_* database, got {expected_database}')
    # Never allow Rails' implicit DATABASE_URL to override the disposable test DB.
    for name in ('DATABASE_URL', 'TEST_DATABASE_URL'):
        url = urlparse(os.environ.get(name, ''))
        if url.hostname != '127.0.0.1' or url.path != f'/{expected_database}':
            raise ValueError(f'{name} must name the disposable loopback database /{expected_database}')
    if os.environ.get('RAILS_ENV') != 'test':
        raise ValueError('RAILS_ENV must be test')


def validate_inventory(collected):
    expected = Counter(ids(collected))
    if not expected or any(value != 1 for value in expected.values()):
        raise ValueError('Empty or duplicate full-suite inventory')
    return expected


def collect_inventory(output_path, database='cornerstone_payroll_ci_template'):
    require_disposable_db(database)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ['bundle', 'exec', 'rspec', '--dry-run', '--format', 'json', '--out', str(output_path)],
        check=True,
    )
    collected = json.loads(output_path.read_text())
    validate_inventory(collected)
    return collected


def verify(directory, count, groups=None):
    reports = [json.loads((directory / f'shard-{n}.json').read_text()) for n in range(1, count + 1)]
    if groups is not None:
        if groups < 1:
            raise ValueError('Invalid groups count')
        inventories = [json.loads((directory / f'inventory-group-{g}.json').read_text()) for g in range(1, groups + 1)]
    else:
        inventories = [json.loads((directory / f'inventory-{n}.json').read_text()) for n in range(1, count + 1)]
    expected = validate_inventory(inventories[0])
    if any(Counter(ids(report)) != expected for report in inventories):
        raise ValueError('Shards did not collect identical full-suite inventories')
    actual = Counter(example for report in reports for example in ids(report))
    if actual != expected:
        raise ValueError(f'Coverage differs: missing={expected - actual}, extra={actual - expected}')
    if any(report['summary']['failure_count'] or report['summary'].get('errors_outside_of_examples_count', 0) for report in reports):
        raise ValueError('RSpec reported failures')
    timings = defaultdict(float)
    for report in reports:
        for example in report['examples']:
            timings[example['file_path'].removeprefix('./')] += example['run_time']
    (directory / 'timings.json').write_text(json.dumps(timings, indent=2) + '\n')
    pending = sum(report['summary']['pending_count'] for report in reports)
    print(f'Coverage verified: {len(expected)} unique examples, each assigned exactly once; {pending} pending (including existing pooler-only examples).')


def check_timings(path):
    """Refuse to publish a timings file that could unbalance or break every later partition."""
    timings = json.loads(path.read_text())
    if not isinstance(timings, dict) or not timings:
        raise ValueError('Timings must be a non-empty object of spec file to seconds')
    for file, seconds in timings.items():
        if not file.endswith('.rb'):
            raise ValueError(f'Timing key is not a Ruby spec file: {file!r}')
        if type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds < 0:
            raise ValueError(f'Timing for {file} is not a finite, non-negative number: {seconds!r}')
    print(f'Timings valid: {len(timings)} spec files, {sum(timings.values()):.0f}s of measured example time.')


def run(shard, count, directory, timing_path, inventory_path=None):
    require_disposable_db(f'cornerstone_payroll_ci_{shard}_test')
    directory.mkdir(parents=True, exist_ok=True)
    if inventory_path is None:
        inventory_path = directory / f'inventory-{shard}.json'
        collected = collect_inventory(inventory_path, database=f'cornerstone_payroll_ci_{shard}_test')
    else:
        if not inventory_path.exists():
            raise FileNotFoundError(f'Inventory file not found: {inventory_path}')
        collected = json.loads(inventory_path.read_text())
        validate_inventory(collected)
    files = sorted({example['file_path'].removeprefix('./') for example in collected['examples']})
    timings = json.loads(timing_path.read_text()) if timing_path.exists() else {}
    groups = partition(files, count, timings)
    if not groups[shard - 1]:
        raise ValueError('Empty shard; lower shard count')
    (directory / f'files-{shard}.json').write_text(json.dumps(groups[shard - 1], indent=2) + '\n')
    subprocess.run(
        ['bundle', 'exec', 'rspec', *groups[shard - 1], '--format', 'progress', '--format', 'json', '--out', str(directory / f'shard-{shard}.json')],
        check=True,
        # Names this shard's future-clock report so the nightly reporter can tie it to the shard.
        env={**os.environ, 'SPEC_FUTURE_CLOCK_SHARD': str(shard)},
    )


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['inventory', 'run', 'verify', 'check-timings'])
    parser.add_argument('--shard', type=int)
    parser.add_argument('--count', type=int, default=3)
    parser.add_argument('--groups', type=int)
    parser.add_argument('--directory', type=Path)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--path', type=Path)
    parser.add_argument('--inventory', type=Path)
    parser.add_argument('--database', default='cornerstone_payroll_ci_template')
    parser.add_argument('--timings', type=Path, default=Path('../tmp/quality-timings/timings.json'))
    args = parser.parse_args()
    if args.mode == 'check-timings':
        if args.path is None:
            parser.error('check-timings mode requires --path')
        check_timings(args.path)
    elif args.mode == 'inventory':
        if args.output is None:
            parser.error('inventory mode requires --output')
        collect_inventory(args.output, database=args.database)
    else:
        if args.directory is None:
            parser.error(f'{args.mode} mode requires --directory')
        if args.count < 1 or (args.mode == 'run' and (args.shard is None or not 1 <= args.shard <= args.count)):
            parser.error('Invalid shard/count')
        if args.mode == 'verify' and args.groups is not None and args.groups < 1:
            parser.error('Invalid groups count')
        if args.mode == 'run':
            run(args.shard, args.count, args.directory, args.timings, inventory_path=args.inventory)
        else:
            verify(args.directory, args.count, groups=args.groups)
