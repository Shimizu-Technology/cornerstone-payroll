// Offline regressions for qa_browser.mjs's Clerk target check: a fake page (no
// browser, no network) whose window.Clerk records any sign-in attempt. With an
// unapproved (empty) pin, or a page that loaded Clerk for another frontend
// host than the verified one, signIn must refuse before touching Clerk. A first
// sign-in that enrolls TOTP records a pending requirement before Clerk verifies
// the code, and the enrollment only once Clerk says verified === true. These run
// qa_secrets.py with a temporary HOME and the stub `security` (test/stubs).
//
//   node ops/local-prod/test/test_qa_browser.mjs
import assert from 'node:assert/strict'
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import { loadVerifiedTarget, signIn } from '../qa_browser.mjs'

const VERIFIED = 'pinned-local-1.clerk.accounts.dev'
const OTHER = 'other-dev-2.clerk.accounts.dev'
const pk = (host) => `pk_test_${Buffer.from(`${host}$`).toString('base64').replace(/=+$/, '')}`

function fakePage(host) {
  const attempts = []
  const clerk = {
    loaded: true, frontendApi: host, publishableKey: pk(host), session: null,
    signOut: async (callback) => { attempts.push('signOut'); clerk.session = null; callback?.() },
    client: { signIn: { create: async () => { attempts.push('signIn.create'); throw new Error('reached the first factor') } } },
  }
  const page = {
    goto: async () => {},
    waitForFunction: async (fn) => { globalThis.window = { Clerk: clerk }; assert.ok(fn()) },
    evaluate: async (fn, arg) => { globalThis.window = { Clerk: clerk }; return fn(arg) },
  }
  return { page, attempts }
}

const dir = mkdtempSync(path.join(tmpdir(), 'qa-browser-'))
const write = (name, text) => { const file = path.join(dir, name); writeFileSync(file, text); return file }
const targetFile = write('clerk-target.json', JSON.stringify({ instance_id: 'ins_pinnedlocal', frontend_host: VERIFIED, secret_sha256: 'x' }))
const pinFile = write('clerk-instance.pin', 'instance_id=ins_pinnedlocal\n')
let failures = 0
async function check(name, body) {
  try { await body(); console.log(`ok    ${name}`) } catch (error) { failures += 1; console.log(`FAIL  ${name}\n      ${error.message}`) }
}

await check('an empty pin refuses before the page or Clerk is touched', async () => {
  // A temporary empty pin, so the test holds after the operator fills in the real one.
  process.env.LOCAL_PROD_CLERK_TARGET = targetFile
  const { page, attempts } = fakePage(VERIFIED)
  let opened = false
  page.goto = async () => { opened = true }
  await assert.rejects(signIn(page, 'https://payroll.cornerstone.localhost:8443', 'qa-admin', { pinFile: write('unapproved.pin', '# operator setup pending\n') }),
    /names no approved instance/)
  assert.deepEqual(attempts, [])
  assert.equal(opened, false)
})

await check('an empty pin file and a missing verification both refuse', async () => {
  assert.throws(() => loadVerifiedTarget({ pinFile: write('empty.pin', '# operator setup pending\n'), targetFile }), /names no approved instance/)
  assert.throws(() => loadVerifiedTarget({ pinFile, targetFile: '' }), /no verified Clerk target/)
  assert.throws(() => loadVerifiedTarget({ pinFile: write('other.pin', 'instance_id=ins_other\n'), targetFile }), /not the pinned instance/)
})

await check('a page that loaded Clerk for another host is refused before any sign-in attempt', async () => {
  const { page, attempts } = fakePage(OTHER)
  await assert.rejects(signIn(page, 'https://payroll.cornerstone.localhost:8443', 'qa-admin', { target: loadVerifiedTarget({ pinFile, targetFile }) }),
    /loaded Clerk for other-dev-2\.clerk\.accounts\.dev, not the verified pinned-local-1/)
  assert.deepEqual(attempts, [])
})

await check('the verified host is let through to the first factor', async () => {
  const { page, attempts } = fakePage(VERIFIED)
  await assert.rejects(signIn(page, 'https://payroll.cornerstone.localhost:8443', 'qa-admin', { target: loadVerifiedTarget({ pinFile, targetFile }) }),
    /reached the first factor/)
  assert.deepEqual(attempts, ['signIn.create'])
})

await check('an existing session is signed out without navigating, then the target is checked again', async () => {
  const { page, attempts } = fakePage(VERIFIED)
  let loads = 0
  page.goto = async () => { loads += 1 }
  await page.evaluate(() => { window.Clerk.session = { id: 'sess_old' } })
  await assert.rejects(signIn(page, 'https://payroll.cornerstone.localhost:8443', 'qa-admin', { target: loadVerifiedTarget({ pinFile, targetFile }) }),
    /reached the first factor/)
  assert.deepEqual(attempts, ['signOut', 'signIn.create'])
  assert.equal(loads, 2)
})

// A Clerk whose email code completes the sign-in for a user without TOTP, so
// signIn enrolls it; verifyTOTP answers with `verify()`'s result.
function enrollingPage(verify) {
  const attempts = []
  const clerk = {
    loaded: true, frontendApi: VERIFIED, publishableKey: pk(VERIFIED), session: null,
    user: {
      id: 'user_admin',
      createTOTP: async () => { attempts.push('createTOTP'); return { secret: 'JBSWY3DPEHPK3PXP' } },
      verifyTOTP: async () => { attempts.push('verifyTOTP'); return verify() },
    },
    setActive: async () => { attempts.push('setActive') },
    client: { signIn: { create: async () => ({
      supportedFirstFactors: [{ strategy: 'email_code', emailAddressId: 'idn_admin' }],
      prepareFirstFactor: async () => {},
      attemptFirstFactor: async () => ({ status: 'complete', createdSessionId: 'sess_new' }),
    }) } },
  }
  const { page } = fakePage(VERIFIED)
  page.waitForFunction = async (fn) => { globalThis.window = { Clerk: clerk }; assert.ok(fn()) }
  page.evaluate = async (fn, arg) => { globalThis.window = { Clerk: clerk }; return fn(arg) }
  return { page, attempts }
}

// A temporary HOME holding an inventory with qa-admin's user, and the stub security.
function qaHome() {
  const home = mkdtempSync(path.join(tmpdir(), 'qa-home-'))
  const cplp = path.join(home, '.cplp')
  mkdirSync(cplp, { mode: 0o700 })
  writeFileSync(path.join(cplp, 'clerk-inventory.json'), JSON.stringify({
    version: 1, instance_id: 'ins_pinnedlocal', identities: { 'qa-admin': { user_id: 'user_admin', email: 'qa-admin+clerk_test@example.com' } },
  }))
  const stubs = path.join(path.dirname(fileURLToPath(import.meta.url)), 'stubs')
  Object.assign(process.env, { HOME: home, STUB_DIR: home, STUB_LOG: path.join(home, 'stub.log'), PATH: `${stubs}:${process.env.PATH}` })
  return { cplp, inventory: () => JSON.parse(readFileSync(path.join(cplp, 'clerk-inventory.json'), 'utf8')) }
}

const savedEnv = { ...process.env }
await check('Clerk answering verified: false records a pending requirement and no enrollment', async () => {
  const home = qaHome()
  const { page, attempts } = enrollingPage(() => ({ verified: false }))
  await assert.rejects(signIn(page, 'https://payroll.cornerstone.localhost:8443', 'qa-admin', { target: loadVerifiedTarget({ pinFile, targetFile }) }),
    /Clerk did not verify qa-admin's TOTP code; its enrollment is not recorded/)
  assert.deepEqual(attempts, ['setActive', 'createTOTP', 'verifyTOTP'])
  const inventory = home.inventory()
  assert.equal(inventory.totp_pending['qa-admin'].user_id, 'user_admin')
  assert.equal(inventory.totp_required, undefined)
  assert.equal(inventory.identities['qa-admin'].totp_enrolled_at, undefined)
})

await check('a verified enrollment whose inventory record fails to write keeps its pending requirement', async () => {
  const home = qaHome()
  // Clerk verifies; the inventory directory then refuses the finishing write.
  const { page } = enrollingPage(() => { chmodSync(home.cplp, 0o500); return { verified: true } })
  try {
    await assert.rejects(signIn(page, 'https://payroll.cornerstone.localhost:8443', 'qa-admin', { target: loadVerifiedTarget({ pinFile, targetFile }) }),
      /qa_secrets\.py totp-enrolled failed/)
  } finally {
    chmodSync(home.cplp, 0o700)
  }
  const inventory = home.inventory()
  assert.deepEqual(Object.keys(inventory.totp_pending), ['qa-admin'])
  assert.equal(inventory.totp_required, undefined)
})

await check('a signed-in user that is not the identity\'s gets no TOTP and no Keychain seed', async () => {
  const home = qaHome()
  const { page, attempts } = enrollingPage(() => ({ verified: true }))
  await page.evaluate(() => { window.Clerk.user.id = 'user_someone_else' })
  await assert.rejects(signIn(page, 'https://payroll.cornerstone.localhost:8443', 'qa-admin', { target: loadVerifiedTarget({ pinFile, targetFile }) }),
    /totp-pending failed: .*not qa-admin's user/)
  assert.deepEqual(attempts, ['setActive'])
  assert.equal(existsSync(path.join(process.env.HOME, 'security.stdin')), false, 'a seed reached Keychain')
  const inventory = home.inventory()
  assert.equal(inventory.totp_pending, undefined)
  assert.equal(inventory.totp_required, undefined)
})
for (const name of Object.keys(process.env)) if (!(name in savedEnv)) delete process.env[name]
Object.assign(process.env, savedEnv)

console.log(failures === 0 ? 'qa_browser: all passed' : `qa_browser: ${failures} failed`)
process.exit(failures === 0 ? 0 : 1)
