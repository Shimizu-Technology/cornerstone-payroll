#!/usr/bin/env node
// npm audit gate for the frontend.
// Fails on any advisory at moderate or above, except the reviewed exceptions
// below. Each exception names one advisory, says why it is safe to accept for
// now, and expires so it is looked at again.

import { spawnSync } from 'node:child_process'
import { mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

export const EXCEPTIONS = []

const LEVELS = ['info', 'low', 'moderate', 'high', 'critical']
const FAIL_AT = LEVELS.indexOf('moderate')
// eslint-disable-next-line no-control-regex
const CONTROL_AND_WHITESPACE_RE = /[\r\n\t\x00-\x1f\x7f]+/g

export function sanitizeLogText(value, maxLength = 200) {
  const collapsed = String(value ?? '')
    .replace(CONTROL_AND_WHITESPACE_RE, ' ')
    .replace(/ {2,}/g, ' ')
    .trim()
  if (collapsed.length <= maxLength) return collapsed
  return `${collapsed.slice(0, Math.max(1, maxLength - 1))}…`
}

export function sanitizeAdvisoryUrl(raw) {
  const trimmed = String(raw ?? '').trim()
  // eslint-disable-next-line no-control-regex
  if (!trimmed || /[\s\x00-\x1f\x7f]/.test(trimmed)) return ''
  try {
    const parsed = new URL(trimmed)
    if (parsed.protocol !== 'https:' || !parsed.hostname || parsed.username || parsed.password) {
      return ''
    }
    return parsed.href
  } catch {
    return ''
  }
}

export function runAudit(options = {}) {
  const command = options.command ?? 'npm'
  const args = options.args ?? ['audit', '--json']
  const spawn = options.spawn ?? spawnSync
  const result = spawn(command, args, {
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  })
  if (result.error) {
    throw new Error(`npm audit failed to execute: ${sanitizeLogText(result.error.message)}`)
  }
  if (result.signal) {
    throw new Error(`npm audit terminated by signal ${sanitizeLogText(result.signal)}`)
  }
  if (result.status !== 0 && result.status !== 1) {
    throw new Error(`npm audit exited with unexpected status ${result.status}`)
  }
  if (typeof result.stdout !== 'string' || !result.stdout.trim()) {
    throw new Error(`npm audit exited with status ${result.status} without JSON output`)
  }
  return { stdout: result.stdout, status: result.status }
}

export function formatFixedVersion(advisory, vulnerability) {
  const pkgName = advisory?.name || vulnerability?.name || ''
  const fix = vulnerability?.fixAvailable
  const range = advisory?.range || vulnerability?.range || ''
  if (fix && typeof fix === 'object' && fix.name && fix.version) {
    const majorSuffix = fix.isSemVerMajor ? ' (semver major)' : ''
    if (fix.name === pkgName) {
      return `${fix.version}${majorSuffix}`
    }
    const rangeSuffix = range ? ` (vulnerable ${pkgName} ${range})` : ''
    return `${fix.name}@${fix.version}${majorSuffix}${rangeSuffix}`
  }
  if (fix === true) {
    const ltMatch = /^<([^,\s|]+)$/.exec(range)
    if (ltMatch) {
      return `>= ${ltMatch[1]} (npm audit fix)`
    }
    return range ? `Available via npm audit fix (vulnerable ${range})` : 'Available via npm audit fix'
  }
  return range ? `None available (vulnerable ${range})` : 'None available'
}

export function evaluateAuditReport(report, options = {}) {
  const exceptions = options.exceptions ?? EXCEPTIONS
  const today = options.today ?? new Date().toISOString().slice(0, 10)
  const exitStatus = options.exitStatus ?? null
  const logs = []
  const errors = []

  if (exitStatus !== null && exitStatus !== 0 && exitStatus !== 1) {
    return {
      ok: false,
      fatal: true,
      blocking: [],
      accepted: [],
      logs,
      errors: [`npm audit exited with unexpected status ${exitStatus}; refusing to pass.`],
    }
  }
  if (!report || typeof report !== 'object') {
    return { ok: false, fatal: true, blocking: [], accepted: [], logs, errors: ['npm audit returned a non-object report; refusing to pass.'] }
  }
  if (report.error) {
    return {
      ok: false,
      fatal: true,
      blocking: [],
      accepted: [],
      logs,
      errors: [`npm audit failed: ${sanitizeLogText(report.error.summary || report.error.code || 'see npm output above')}`],
    }
  }
  // Fail closed on any report shape this script doesn't understand.
  if (report.auditReportVersion !== 2 || typeof report.vulnerabilities !== 'object' || report.vulnerabilities === null) {
    return {
      ok: false,
      fatal: true,
      blocking: [],
      accepted: [],
      logs,
      errors: ['npm audit returned an unexpected report format; refusing to pass.'],
    }
  }
  if (exitStatus === 1 && Object.keys(report.vulnerabilities).length === 0) {
    return {
      ok: false,
      fatal: true,
      blocking: [],
      accepted: [],
      logs,
      errors: ['npm audit exited with status 1 despite reporting no vulnerabilities; refusing to pass.'],
    }
  }
  // Every flagged package must be a well-formed entry, or a partial report could pass as clean.
  for (const [vulnName, vulnerability] of Object.entries(report.vulnerabilities)) {
    if (
      !vulnerability ||
      typeof vulnerability !== 'object' ||
      !LEVELS.includes(vulnerability.severity) ||
      !Array.isArray(vulnerability.via) ||
      vulnerability.via.length === 0
    ) {
      return {
        ok: false,
        fatal: true,
        blocking: [],
        accepted: [],
        logs,
        errors: [`npm audit returned a malformed entry for ${sanitizeLogText(vulnName)}; refusing to pass.`],
      }
    }
  }
  for (const exception of exceptions) {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(exception.expires)) {
      return {
        ok: false,
        fatal: true,
        blocking: [],
        accepted: [],
        logs,
        errors: [`Exception ${exception.id} has an invalid expiry date: ${exception.expires}`],
      }
    }
  }

  // Every flagged package traces back to one or more advisory objects in a `via` list.
  // An advisory object missing its url or a known severity blocks rather than being skipped.
  const advisories = new Map()
  const malformed = []
  for (const [vulnName, vulnerability] of Object.entries(report.vulnerabilities)) {
    for (const via of vulnerability?.via || []) {
      if (typeof via !== 'object' || via === null) continue
      if (!via.url || !LEVELS.includes(via.severity)) {
        malformed.push({ advisory: via, vulnerability, vulnName })
      } else {
        const pkgVuln = report.vulnerabilities[via.name] || vulnerability
        advisories.set(via.url, { advisory: via, vulnerability: pkgVuln, vulnName: via.name || vulnName })
      }
    }
  }

  if (Object.keys(report.vulnerabilities).length > 0 && advisories.size === 0 && malformed.length === 0) {
    return {
      ok: false,
      fatal: true,
      blocking: [],
      accepted: [],
      logs,
      errors: ['npm audit flagged packages but listed no advisories; refusing to pass.'],
    }
  }

  const seenExceptions = new Set()
  const blocking = malformed.map(({ advisory, vulnerability, vulnName }) => ({
    package: advisory.name || vulnName || 'unknown',
    severity: advisory.severity || 'unknown',
    id: advisory.url ? advisory.url.split('/').pop() : 'malformed-advisory',
    title: advisory.title || 'Malformed advisory object',
    url: advisory.url || '',
    range: advisory.range || vulnerability?.range || '',
    fixed_version: formatFixedVersion(advisory, vulnerability),
  }))
  const accepted = []

  for (const { advisory, vulnerability, vulnName } of advisories.values()) {
    if (LEVELS.indexOf(advisory.severity) < FAIL_AT) continue

    const advisoryId = advisory.url.split('/').pop()
    const exception = exceptions.find((entry) => entry.id === advisoryId && entry.name === advisory.name)
    if (exception) {
      seenExceptions.add(exception.id)
      if (today <= exception.expires) {
        logs.push(`Accepted until ${exception.expires}: ${advisory.name} ${advisory.severity} ${exception.id}`)
        logs.push(`  ${exception.reason}`)
        accepted.push({
          package: advisory.name || vulnName,
          severity: advisory.severity,
          id: advisoryId,
          expires: exception.expires,
          reason: exception.reason,
        })
        continue
      }
      errors.push(`Exception for ${exception.id} expired on ${exception.expires}; review it again.`)
    }
    blocking.push({
      package: advisory.name || vulnName,
      severity: advisory.severity,
      id: advisoryId,
      title: advisory.title || advisoryId,
      url: advisory.url,
      range: advisory.range || vulnerability?.range || '',
      fixed_version: formatFixedVersion(advisory, vulnerability),
    })
  }

  for (const exception of exceptions) {
    if (!seenExceptions.has(exception.id)) {
      logs.push(`Note: ${exception.id} is no longer reported; remove its exception from scripts/audit-gate.mjs.`)
    }
  }

  return {
    ok: blocking.length === 0,
    fatal: false,
    blocking,
    accepted,
    logs,
    errors,
  }
}

function parseArgs(argv) {
  let jsonOut = null
  let inputPath = null
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]
    if (arg === '--json-out') {
      jsonOut = argv[i + 1]
      if (!jsonOut) throw new Error('--json-out requires a file path')
      i += 1
    } else if (arg === '--input') {
      inputPath = argv[i + 1]
      if (!inputPath) throw new Error('--input requires a file path')
      i += 1
    } else {
      throw new Error(`Unknown argument: ${arg}`)
    }
  }
  return { jsonOut, inputPath }
}

function main() {
  let args
  try {
    args = parseArgs(process.argv.slice(2))
  } catch (error) {
    console.error(error.message)
    process.exit(1)
  }

  let raw
  let exitStatus = null
  try {
    if (args.inputPath) {
      raw = readFileSync(args.inputPath, 'utf8')
    } else {
      const auditRun = runAudit()
      raw = auditRun.stdout
      exitStatus = auditRun.status
    }
  } catch (error) {
    console.error(sanitizeLogText(error instanceof Error ? error.message : String(error)))
    process.exit(1)
  }

  let report
  try {
    report = JSON.parse(raw)
  } catch (error) {
    console.error(`npm audit returned invalid JSON: ${sanitizeLogText(error instanceof Error ? error.message : String(error))}`)
    process.exit(1)
  }

  const result = evaluateAuditReport(report, { exitStatus })

  for (const line of result.logs) console.log(sanitizeLogText(line, 400))
  for (const line of result.errors) console.error(sanitizeLogText(line, 400))

  if (result.fatal) {
    process.exit(1)
  }

  if (args.jsonOut) {
    mkdirSync(dirname(resolve(args.jsonOut)), { recursive: true })
    writeFileSync(
      args.jsonOut,
      JSON.stringify(
        {
          ecosystem: 'npm',
          blocking: result.blocking,
          accepted: result.accepted,
        },
        null,
        2,
      ) + '\n',
      'utf8',
    )
  }

  if (result.blocking.length > 0) {
    console.error(`\n${result.blocking.length} advisory(ies) at moderate or above:`)
    for (const advisory of result.blocking) {
      const pkg = sanitizeLogText(advisory.package, 120) || 'unknown'
      const sev = sanitizeLogText(advisory.severity, 32) || 'unknown'
      const title = sanitizeLogText(advisory.title, 200) || sanitizeLogText(advisory.id, 120) || 'advisory'
      const safeUrl = sanitizeAdvisoryUrl(advisory.url) || '(no valid https advisory url)'
      console.error(`- ${pkg} (${sev}): ${title} ${safeUrl}`)
    }
    process.exit(1)
  }

  console.log('npm audit gate: OK')
}

const isEntrypoint = process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url))
if (isEntrypoint) {
  main()
}
