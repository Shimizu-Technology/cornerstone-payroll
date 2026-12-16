// Shared Playwright helpers for the mirror's browser checks (smoke_browser.mjs,
// activate_tenants.mjs, journeys/*.mjs). Signs a fixtures.json identity in on
// a real page through Clerk's frontend API, exactly the calls Clerk's own
// sign-in form makes: the +clerk_test email code 424242, then the TOTP code.
// An identity without TOTP enrolls it on first sign-in in its own session
// (user.createTOTP / verifyTOTP), its seed goes straight into Keychain through
// qa_secrets.py (never printed), and it signs in again with the second factor.
//
// Chromium trusts the mirror's certificate here without the keychain step
// (ignoreHTTPSErrors). Everything else is the production path.
import { createRequire } from 'node:module'
import { readFileSync } from 'node:fs'
import { spawnSync } from 'node:child_process'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

export const LP_DIR = path.dirname(fileURLToPath(import.meta.url))
export const CLERK_TEST_CODE = '424242'

export function playwright(webDir) {
  return createRequire(path.join(webDir, 'package.json'))('@playwright/test')
}

export function fixtures() {
  return JSON.parse(readFileSync(path.join(LP_DIR, 'fixtures.json'), 'utf8'))
}

export function identity(key) {
  const found = fixtures().identities.find((entry) => entry.key === key)
  if (!found) throw new Error(`fixtures.json has no identity ${key}`)
  return found
}

// qa_secrets.py with its output captured (never echoed).
export function qaSecret(args, input) {
  const result = spawnSync('python3', ['-I', path.join(LP_DIR, 'qa_secrets.py'), ...args], { input, encoding: 'utf8' })
  if (result.status !== 0) throw new Error(`qa_secrets.py ${args[0]} failed: ${(result.stderr || '').trim()}`)
  return result.stdout.trim()
}

export const totpCode = (key) => qaSecret(['totp-code', key])

// The session token's claims, decoded in the page (the token itself stays there).
export async function sessionClaims(page) {
  return page.evaluate(async () => {
    const token = await window.Clerk.session.getToken({ skipCache: true })
    const body = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')
    return JSON.parse(atob(body + '='.repeat((4 - (body.length % 4)) % 4)))
  })
}

async function firstFactor(page, email) {
  return page.evaluate(async ({ email, code }) => {
    const clerk = window.Clerk
    if (clerk.session) await clerk.signOut()
    const signIn = await clerk.client.signIn.create({ identifier: email })
    const factor = (signIn.supportedFirstFactors || []).find((entry) => entry.strategy === 'email_code')
    if (!factor) throw new Error('email code sign-in is off for this Clerk instance (Operator setup)')
    await signIn.prepareFirstFactor({ strategy: 'email_code', emailAddressId: factor.emailAddressId })
    const result = await signIn.attemptFirstFactor({ strategy: 'email_code', code })
    if (result.status === 'complete') await clerk.setActive({ session: result.createdSessionId })
    return result.status
  }, { email, code: CLERK_TEST_CODE })
}

async function secondFactor(page, code) {
  return page.evaluate(async (code) => {
    const result = await window.Clerk.client.signIn.attemptSecondFactor({ strategy: 'totp', code })
    if (result.status !== 'complete') throw new Error(`second factor left the sign-in ${result.status}`)
    await window.Clerk.setActive({ session: result.createdSessionId })
    return result.status
  }, code)
}

async function enrollTotp(page, key) {
  const seed = await page.evaluate(async () => (await window.Clerk.user.createTOTP()).secret)
  qaSecret(['totp-store', key], seed)
  const code = totpCode(key)
  await page.evaluate(async (code) => { await window.Clerk.user.verifyTOTP({ code }) }, code)
}

// Signs `key` in on `origin` (its sign-in page at `signInPath`) and returns the
// session's claims, which must carry two_factor_enabled: true.
export async function signIn(page, origin, key, { signInPath = '/login', enrolled = false } = {}) {
  const { email } = identity(key)
  await page.goto(`${origin}${signInPath}`, { waitUntil: 'domcontentloaded' })
  await page.waitForFunction(() => Boolean(window.Clerk?.loaded), null, { timeout: 60_000 })
  const status = await firstFactor(page, email)
  if (status === 'needs_second_factor') {
    await secondFactor(page, totpCode(key))
  } else if (status === 'complete') {
    if (enrolled) throw new Error(`${key} signed in without a second factor after enrolling TOTP`)
    await enrollTotp(page, key)
    return signIn(page, origin, key, { signInPath, enrolled: true })
  } else {
    throw new Error(`${key}'s email code left the sign-in ${status}`)
  }
  const claims = await sessionClaims(page)
  if (claims.two_factor_enabled !== true) throw new Error(`${key}'s session token has no two_factor_enabled claim (Operator setup)`)
  return claims
}

// fetch from the page with the signed-in session's token.
export async function apiCall(page, url, { method = 'GET', companyId, linkId, body } = {}) {
  return page.evaluate(async ({ url, method, companyId, linkId, body }) => {
    const token = await window.Clerk.session.getToken()
    const headers = { Authorization: `Bearer ${token}`, Accept: 'application/json' }
    if (companyId) headers['X-Company-Id'] = String(companyId)
    if (linkId) headers['X-Employee-Link-Id'] = String(linkId)
    if (body !== undefined) headers['Content-Type'] = 'application/json'
    const response = await fetch(url, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) })
    return { status: response.status, body: await response.json().catch(() => null) }
  }, { url, method, companyId, linkId, body })
}

export async function findCompany(page, apiOrigin, fixtureKey) {
  const response = await apiCall(page, `${apiOrigin}/api/v1/admin/companies`)
  const list = response.body?.companies ?? response.body?.data ?? []
  const known = { 'harbor-finch-kitchen': ['harborfinch', 'Harbor Finch Kitchen'], 'harbor-finch-catering': ['harborfinch-catering', 'Harbor Finch Catering'] }
  const [slug, name] = known[fixtureKey] ?? []
  return list.find((company) => company.test_workspace_manifest?.demo_fixture_key === fixtureKey ||
    (slug && company.subdomain_slug === slug) || (name && company.name === name))
}

export function reporter() {
  const results = []
  const record = (name, passed, detail = '') => {
    results.push({ name, passed })
    console.log(`${passed ? 'PASS' : 'FAIL'}  ${name}${detail ? `  (${detail})` : ''}`)
    return passed
  }
  return { results, record, ok: () => results.length > 0 && results.every((result) => result.passed) }
}
