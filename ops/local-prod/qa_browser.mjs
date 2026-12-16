// Shared Playwright helpers for the mirror's browser checks (smoke_browser.mjs,
// activate_tenants.mjs, journeys/*.mjs). Signs a fixtures.json identity in on
// a real page through Clerk's frontend API, exactly the calls Clerk's own
// sign-in form makes: the +clerk_test email code 424242, then the TOTP code.
// An identity without TOTP enrolls it on first sign-in in its own session
// (user.createTOTP / verifyTOTP), its seed goes straight into Keychain through
// qa_secrets.py (never printed), and it signs in again with the second factor.
//
// Before anything that changes Clerk state, the page's loaded Clerk frontend
// host (Clerk.frontendApi and its publishable key) must be the host up.sh's
// Clerk target guard verified for the pinned instance (clerk-target.json, named
// by LOCAL_PROD_CLERK_TARGET); with no pin or no verification, nothing runs.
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

// The verified target: the pin's instance id must name the instance the
// snapshot verified. Refuses an unapproved (empty) pin or a missing verification.
export function loadVerifiedTarget({ pinFile = path.join(LP_DIR, 'clerk-instance.pin'), targetFile = process.env.LOCAL_PROD_CLERK_TARGET } = {}) {
  const pin = Object.fromEntries(readFileSync(pinFile, 'utf8').split('\n').map((line) => line.trim())
    .filter((line) => line && !line.startsWith('#')).map((line) => line.split('=', 2).map((part) => part.trim())))
  if (!/^ins_[A-Za-z0-9]+$/.test(pin.instance_id ?? '')) throw new Error('clerk-instance.pin names no approved instance; refusing any Clerk sign-in')
  if (!targetFile) throw new Error('no verified Clerk target (LOCAL_PROD_CLERK_TARGET); refusing any Clerk sign-in')
  const target = JSON.parse(readFileSync(targetFile, 'utf8'))
  if (target.instance_id !== pin.instance_id || !target.frontend_host) {
    throw new Error('the verified Clerk target is not the pinned instance; refusing any Clerk sign-in')
  }
  return target
}

export function publishableHost(key) {
  if (typeof key !== 'string' || !key.startsWith('pk_test_')) return null
  const decoded = Buffer.from(key.slice('pk_test_'.length), 'base64').toString('utf8')
  return decoded.endsWith('$') ? decoded.slice(0, -1) : null
}

// The Clerk frontend host this page actually loaded must be the verified one.
export async function assertLoadedTarget(page, target) {
  const loaded = await page.evaluate(() => ({ frontendApi: window.Clerk?.frontendApi ?? null, publishableKey: window.Clerk?.publishableKey ?? null }))
  const hosts = [...new Set([loaded.frontendApi, publishableHost(loaded.publishableKey)].filter((host) => host !== null))]
  if (hosts.length === 0 || hosts.some((host) => host !== target.frontend_host)) {
    throw new Error(`the page loaded Clerk for ${hosts.join(', ') || 'an unknown host'}, not the verified ${target.frontend_host}; refusing to sign in`)
  }
}

// The session token's claims, decoded in the page (the token itself stays there).
export async function sessionClaims(page) {
  return page.evaluate(async () => {
    const token = await window.Clerk.session.getToken({ skipCache: true })
    const body = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/')
    return JSON.parse(atob(body + '='.repeat((4 - (body.length % 4)) % 4)))
  })
}

// Ends an existing session without Clerk's sign-out navigation (the callback
// form skips the redirect), then reloads the sign-in page and checks the
// loaded target again before anything else runs on it.
async function signOutQuietly(page, url, target) {
  await page.evaluate(() => new Promise((resolve, reject) => {
    window.Clerk.signOut(() => resolve()).catch(reject)
  })).catch(() => {})
  await page.goto(url, { waitUntil: 'domcontentloaded' })
  await page.waitForFunction(() => Boolean(window.Clerk?.loaded), null, { timeout: 60_000 })
  await assertLoadedTarget(page, target)
  if (await page.evaluate(() => Boolean(window.Clerk.session))) throw new Error('the previous Clerk session is still active after sign-out')
}

async function firstFactor(page, email) {
  return page.evaluate(async ({ email, code }) => {
    const clerk = window.Clerk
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
  // The signed-in user must be key's user in the inventory (totp-pending
  // refuses any other) before a TOTP exists or a seed reaches Keychain. The
  // pending requirement is recorded before Clerk is asked: if verification
  // succeeds and the record below never gets written, clerk_setup.py keeps it.
  qaSecret(['totp-pending', key, await page.evaluate(() => window.Clerk.user.id)])
  const seed = await page.evaluate(async () => (await window.Clerk.user.createTOTP()).secret)
  qaSecret(['totp-store', key], seed)
  const code = totpCode(key)
  const verified = await page.evaluate(async (code) => (await window.Clerk.user.verifyTOTP({ code }))?.verified === true, code)
  if (!verified) throw new Error(`Clerk did not verify ${key}'s TOTP code; its enrollment is not recorded`)
  // Only now, with Clerk's verification done, does the inventory record it.
  qaSecret(['totp-enrolled', key])
}

// Signs `key` in on `origin` (its sign-in page at `signInPath`) and returns the
// session's claims, which must carry two_factor_enabled: true.
// pinFile and target default to the checkout's pin and LOCAL_PROD_CLERK_TARGET.
export async function signIn(page, origin, key, { signInPath = '/login', enrolled = false, pinFile, target = loadVerifiedTarget({ pinFile }) } = {}) {
  const { email } = identity(key)
  const url = `${origin}${signInPath}`
  await page.goto(url, { waitUntil: 'domcontentloaded' })
  await page.waitForFunction(() => Boolean(window.Clerk?.loaded), null, { timeout: 60_000 })
  await assertLoadedTarget(page, target)
  if (await page.evaluate(() => Boolean(window.Clerk.session))) await signOutQuietly(page, url, target)
  const status = await firstFactor(page, email)
  if (status === 'needs_second_factor') {
    await secondFactor(page, totpCode(key))
  } else if (status === 'complete') {
    if (enrolled) throw new Error(`${key} signed in without a second factor after enrolling TOTP`)
    await enrollTotp(page, key)
    return signIn(page, origin, key, { signInPath, enrolled: true, target })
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
