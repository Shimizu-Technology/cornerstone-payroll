#!/usr/bin/env python3
"""Helpers for .github/workflows/time-shift.yml.

date    Print the shifted clock instant for a target (jan-6, mar-1, jan-1-next-year).
matrix  Compute every target's instant once and print the workflow matrix and instants as
        GITHUB_OUTPUT lines, so every group and the reporter share one set of instants.
report  Read the nightly RSpec shard results and open, update, or close the single
        `time-bomb` issue. Report-only: spec failures never make this script fail.
        Incomplete results (a lost shard) do, and leave the issue untouched.
"""
import argparse
from collections import Counter
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from dependency_advisories import _escape_markdown as escape_markdown  # noqa: E402

LABEL = 'time-bomb'
TITLE = 'Time-bomb: specs fail when the clock is shifted forward'
MARKER = 'time-bomb-fingerprint'
# First line of every issue this automation writes. The fingerprint is the last line.
AUTOMATION_MARKER = '<!-- time-bomb-automation:nightly-time-shift -->'
FINGERPRINT_RE = re.compile(rf'\A<!-- {MARKER}:([0-9a-f]+) -->\Z')
# Only issues the scheduled workflow itself opened may be edited or closed.
BOT_AUTHORS = frozenset({'github-actions', 'app/github-actions', 'github-actions[bot]'})
# GitHub rejects issue bodies and comments above 65,536 characters.
BODY_LIMIT = 60_000
TARGETS = ('jan-6', 'mar-1', 'jan-1-next-year')
CLOCK_TIME = dt.time(12, 0)


def next_occurrence(today, month, day):
    candidate = dt.date(today.year, month, day)
    return candidate if candidate > today else dt.date(today.year + 1, month, day)


def target_date(target, today):
    if target == 'jan-6':
        return next_occurrence(today, 1, 6)
    if target == 'mar-1':
        return next_occurrence(today, 3, 1)
    if target == 'jan-1-next-year':
        return dt.date(today.year + 1, 1, 1)
    raise ValueError(f'Unknown time-shift target {target!r}; expected one of {", ".join(TARGETS)}')


def clock_instant(target, today):
    return dt.datetime.combine(target_date(target, today), CLOCK_TIME, tzinfo=dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def matrix(today, groups):
    """The instant per target, computed once, and the include-matrix that hands it to each group."""
    instants = {target: clock_instant(target, today) for target in TARGETS}
    include = [{'target': target, 'group': group, 'at': instants[target]} for target in TARGETS for group in range(1, groups + 1)]
    return instants, {'include': include}


def example_ids(report):
    return [example['id'] for example in report['examples']]


def load_target(directory, shards):
    """Return (failures, example_count) for one target; raise unless every shard reported."""
    inventories = sorted(directory.glob('inventory-group-*.json'))
    if not inventories:
        raise ValueError(f'{directory.name}: no inventory reports')
    expected = Counter(example_ids(json.loads(inventories[0].read_text())))
    if not expected:
        raise ValueError(f'{directory.name}: empty inventory')
    for inventory in inventories[1:]:
        if Counter(example_ids(json.loads(inventory.read_text()))) != expected:
            raise ValueError(f'{directory.name}: runner groups collected different inventories')
    actual = Counter()
    failures = {}
    for shard in range(1, shards + 1):
        path = directory / f'shard-{shard}.json'
        if not path.exists():
            raise ValueError(f'{directory.name}: shard {shard} produced no results')
        report = json.loads(path.read_text())
        actual.update(example_ids(report))
        for example in report['examples']:
            if example['status'] == 'failed':
                key = example['id']
                failures[key] = {
                    'location': f"{example['file_path'].removeprefix('./')}:{example['line_number']}",
                    'description': ' '.join(example['full_description'].split()),
                    'message': ' '.join(((example.get('exception') or {}).get('message') or '').split())[:200],
                }
        outside = report['summary'].get('errors_outside_of_examples_count', 0)
        if outside:
            failures[f'{path.name}:load-error'] = {
                'location': f'shard-{shard}',
                'description': f'{outside} error(s) outside of examples (load or hook error)',
                'message': '',
            }
    if actual != expected:
        raise ValueError(f'{directory.name}: coverage differs: missing={sum((expected - actual).values())}, extra={sum((actual - expected).values())}')
    return failures, sum(expected.values())


def verify_clock(directory, expected):
    """Every clock report in a group's artifact must show the instant that group was assigned."""
    reports = sorted(directory.glob('future-clock-*.json'))
    if not reports:
        raise ValueError(f'{directory.name}: no clock report, so the shifted instant is unproven')
    # Each shard's own rspec process must prove its clock; the inventory process's report doesn't.
    for shard in sorted(directory.glob('shard-*.json')):
        if not (directory / f'future-clock-{shard.stem}.json').exists():
            raise ValueError(f'{directory.name}: {shard.stem} has no clock report, so its shifted instant is unproven')
    for path in reports:
        actual = json.loads(path.read_text()).get('at')
        if actual != expected:
            raise ValueError(f'{directory.name}: ran with clock {actual!r} but was assigned {expected!r}')


def collect(results_dir, targets, shards, instants, groups=2):
    """Map target -> (failures, example_count) from <results_dir>/time-shift-<target>-group-<n>/."""
    collected = {}
    for target in targets:
        if target not in instants:
            raise ValueError(f'{target}: no assigned clock instant')
        merged = results_dir / f'merged-{target}'
        merged.mkdir(parents=True, exist_ok=True)
        directories = [results_dir / f'time-shift-{target}-group-{group}' for group in range(1, groups + 1)]
        if not any(directory.is_dir() for directory in directories):
            raise ValueError(f'{target}: no result artifacts')
        for number, group in enumerate(directories, start=1):
            if not group.is_dir():
                raise ValueError(f'{target}: group {number} produced no result artifact')
            verify_clock(group, instants[target])
            for source in group.glob('*.json'):
                (merged / source.name).write_bytes(source.read_bytes())
        collected[target] = load_target(merged, shards)
    return collected


def fingerprint(collected):
    lines = sorted(f'{target}\t{key}' for target, (failures, _) in collected.items() for key in failures)
    return hashlib.sha256('\n'.join(lines).encode()).hexdigest()[:16]


def failure_keys(collected):
    return {(target, key) for target, (failures, _) in collected.items() for key in failures}


def code_text(text):
    """Text for a code span: one line, with no backtick that could end the span early."""
    return ' '.join(str(text).split()).replace('`', "'")


def render_body(collected, instants, run_url):
    total = sum(len(failures) for failures, _ in collected.values())
    lines = [
        AUTOMATION_MARKER,
        '',
        f'The nightly time-shift run moves the Ruby and PostgreSQL clocks forward and re-runs the backend suite. '
        f'{total} example failure(s) across {sum(1 for f, _ in collected.values() if f)} of {len(collected)} shifted date(s).',
        '',
        'A failure here may come from a spec or app code that depends on today\'s date. '
        'Compare with a normal run first. A spec that overrides the Ruby clock can still disagree with PostgreSQL. '
        'This issue is report-only and never blocks a pull request.',
        '',
    ]
    for target, (failures, count) in collected.items():
        lines.append(f'### {target} (clock {instants[target]}): {len(failures)} failing of {count}')
        lines.append('')
        for item in sorted(failures.values(), key=lambda value: value['location']):
            detail = f' — {escape_markdown(item["message"])}' if item['message'] else ''
            lines.append(f'- `{code_text(item["location"])}` {escape_markdown(item["description"])}{detail}')
        if not failures:
            lines.append('- clean')
        lines.append('')
    body = '\n'.join(lines)
    if len(body) > BODY_LIMIT:
        body = body[:BODY_LIMIT].rsplit('\n', 1)[0] + '\n\n…list truncated; see the run for the full set.'
    return f'{body}\n\nLatest run: {run_url}\n<!-- {MARKER}:{fingerprint(collected)} -->\n'


def previous_fingerprint(body):
    """The fingerprint from the body's last line only, never from text in the middle."""
    lines = (body or '').rstrip().splitlines()
    match = FINGERPRINT_RE.match(lines[-1]) if lines else None
    return match.group(1) if match else None


def gh(*args, input_text=None):
    result = subprocess.run(['gh', *args], input=input_text, capture_output=True, text=True)
    if result.returncode != 0:
        sys.stderr.write(result.stderr)
        raise RuntimeError(f'gh {args[0]} {args[1]} failed')
    return result.stdout


def is_automation_issue(issue):
    """True only for an issue this workflow opened: bot author, the label, and the marker first line."""
    labels = {label.get('name') for label in issue.get('labels') or []}
    lines = (issue.get('body') or '').lstrip().splitlines()
    return (
        (issue.get('author') or {}).get('login') in BOT_AUTHORS
        and LABEL in labels
        and bool(lines)
        and lines[0].strip() == AUTOMATION_MARKER
    )


def find_open_issue():
    issues = json.loads(gh('issue', 'list', '--label', LABEL, '--state', 'open', '--limit', '100', '--json', 'number,body,author,labels'))
    return next((issue for issue in issues if is_automation_issue(issue)), None)


def report(collected, instants, run_url):
    issue = find_open_issue()
    total = sum(len(failures) for failures, _ in collected.values())
    if total == 0:
        if issue:
            gh('issue', 'close', str(issue['number']), '--comment', f'Clean on every shifted date in the latest run: {run_url}')
            print(f'No failures; closed #{issue["number"]}.')
        else:
            print('No failures and no open time-bomb issue.')
        return
    body = render_body(collected, instants, run_url)
    if issue is None:
        gh('label', 'create', LABEL, '--color', 'B60205', '--description', 'Spec fails when the clock is shifted forward', '--force')
        url = gh('issue', 'create', '--title', TITLE, '--label', LABEL, '--body-file', '-', input_text=body).strip()
        print(f'Opened {url} with {total} failing example(s).')
        return
    if previous_fingerprint(issue['body']) == fingerprint(collected):
        print(f'Failure set unchanged ({total} failing example(s)); leaving #{issue["number"]} untouched.')
        return
    gh('issue', 'edit', str(issue['number']), '--body-file', '-', input_text=body)
    gh('issue', 'comment', str(issue['number']), '--body', f'Failure set changed: {total} failing example(s) now. The description lists the current set. Run: {run_url}')
    print(f'Failure set changed; updated #{issue["number"]}.')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    date = commands.add_parser('date')
    date.add_argument('--target', required=True, choices=TARGETS)
    date.add_argument('--today', type=dt.date.fromisoformat, default=None)
    shifted = commands.add_parser('matrix')
    shifted.add_argument('--groups', type=int, default=2)
    shifted.add_argument('--today', type=dt.date.fromisoformat, default=None)
    summary = commands.add_parser('report')
    summary.add_argument('--results', type=Path, required=True)
    summary.add_argument('--instants', default=os.environ.get('CLOCK_INSTANTS', ''),
                         help='JSON of target -> instant assigned by the matrix job (env CLOCK_INSTANTS)')
    summary.add_argument('--groups', type=int, default=2)
    summary.add_argument('--targets', nargs='+', default=list(TARGETS), choices=TARGETS)
    summary.add_argument('--shards', type=int, default=6)
    summary.add_argument('--run-url', default=os.environ.get('RUN_URL', ''))
    args = parser.parse_args(argv)
    today = getattr(args, 'today', None) or dt.datetime.now(dt.timezone.utc).date()
    if args.command == 'date':
        print(clock_instant(args.target, today))
        return 0
    if args.command == 'matrix':
        instants, include = matrix(today, args.groups)
        print(f'instants={json.dumps(instants, separators=(",", ":"))}')
        print(f'matrix={json.dumps(include, separators=(",", ":"))}')
        return 0
    try:
        instants = json.loads(args.instants or '{}')
        collected = collect(args.results, args.targets, args.shards, instants, args.groups)
    except ValueError as error:
        print(f'::error::Incomplete time-shift results, leaving the issue untouched: {error}', file=sys.stderr)
        return 1
    report(collected, instants, args.run_url)
    return 0


if __name__ == '__main__':
    sys.exit(main())
