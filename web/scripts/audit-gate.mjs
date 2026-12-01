#!/usr/bin/env node
// npm audit gate for the frontend.
// Fails on any advisory at moderate or above, except the reviewed exceptions
// below. Each exception names one advisory, says why it is safe to accept for
// now, and expires so it is looked at again.

import { execFileSync } from 'node:child_process'

const EXCEPTIONS = [
  {
    id: 'GHSA-ghv9-86vm-4v8m',
    name: 'cross-spawn',
    expires: '2027-01-31',
    reason:
      'cross-spawn command injection when spawning batch files on Windows. The only fixed release is ' +
      'the 8.0.0 major (published 2026-11-29), and eslint still requires ^7. Dev-only here (eslint), ' +
      'never ships to the browser, and our development and CI machines are macOS and Linux. ' +
      'Remove once eslint accepts a fixed cross-spawn.',
  },
]

const LEVELS = ['info', 'low', 'moderate', 'high', 'critical']
const FAIL_AT = LEVELS.indexOf('moderate')

function runAudit() {
  try {
    return execFileSync('npm', ['audit', '--json'], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 })
  } catch (error) {
    // npm audit exits non-zero whenever it finds anything; the JSON is still on stdout.
    if (error.stdout) return error.stdout
    throw error
  }
}

const report = JSON.parse(runAudit())
if (report.error) {
  console.error('npm audit failed:', report.error.summary || report.error.code || 'see npm output above')
  process.exit(1)
}
// Fail closed on any report shape this script doesn't understand.
if (report.auditReportVersion !== 2 || typeof report.vulnerabilities !== 'object' || report.vulnerabilities === null) {
  console.error('npm audit returned an unexpected report format; refusing to pass.')
  process.exit(1)
}
for (const exception of EXCEPTIONS) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(exception.expires)) {
    console.error(`Exception ${exception.id} has an invalid expiry date: ${exception.expires}`)
    process.exit(1)
  }
}

// Every flagged package traces back to one or more advisory objects in a `via` list.
// An advisory object missing its url or a known severity blocks rather than being skipped.
const advisories = new Map()
const malformed = []
for (const vulnerability of Object.values(report.vulnerabilities)) {
  for (const via of vulnerability.via || []) {
    if (typeof via !== 'object' || via === null) continue
    if (!via.url || !LEVELS.includes(via.severity)) malformed.push(via)
    else advisories.set(via.url, via)
  }
}

const today = new Date().toISOString().slice(0, 10)
const seenExceptions = new Set()
const blocking = [...malformed]

for (const advisory of advisories.values()) {
  if (LEVELS.indexOf(advisory.severity) < FAIL_AT) continue

  const advisoryId = advisory.url.split('/').pop()
  const exception = EXCEPTIONS.find((entry) => entry.id === advisoryId && entry.name === advisory.name)
  if (exception) {
    seenExceptions.add(exception.id)
    if (today <= exception.expires) {
      console.log(`Accepted until ${exception.expires}: ${advisory.name} ${advisory.severity} ${exception.id}`)
      console.log(`  ${exception.reason}`)
      continue
    }
    console.error(`Exception for ${exception.id} expired on ${exception.expires}; review it again.`)
  }
  blocking.push(advisory)
}

for (const exception of EXCEPTIONS) {
  if (!seenExceptions.has(exception.id)) {
    console.log(`Note: ${exception.id} is no longer reported; remove its exception from scripts/audit-gate.mjs.`)
  }
}

if (blocking.length > 0) {
  console.error(`\n${blocking.length} advisory(ies) at moderate or above:`)
  for (const advisory of blocking) {
    console.error(`- ${advisory.name} (${advisory.severity}): ${advisory.title} ${advisory.url || '(no advisory url)'}`)
  }
  process.exit(1)
}

console.log('npm audit gate: OK')
