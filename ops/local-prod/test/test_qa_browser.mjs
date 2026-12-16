// Offline regressions for qa_browser.mjs's Clerk target check: a fake page (no
// browser, no network) whose window.Clerk records any sign-in attempt. With an
// unapproved (empty) pin, or a page that loaded Clerk for another frontend
// host than the verified one, signIn must refuse before touching Clerk.
//
//   node ops/local-prod/test/test_qa_browser.mjs
import assert from 'node:assert/strict'
import { mkdtempSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import path from 'node:path'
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

console.log(failures === 0 ? 'qa_browser: all passed' : `qa_browser: ${failures} failed`)
process.exit(failures === 0 ? 0 : 1)
