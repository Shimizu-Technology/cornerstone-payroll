// Kiosk journey (M1.2, B5). qa-admin (TOTP) creates a time clock for the
// Kitchen site through the staff API; the kiosk pairs with its one-time code
// and Employee 02 starts a session with the PIN read from Keychain
// (qa_secrets.py kiosk-pin, never printed) and clocks in, through the kiosk
// API the kiosk page calls. It prints its action key and the device's id,
// which punches.rb matches to the persisted row.
//
//   node journeys/kiosk.mjs WEB_DIR STAFF_ORIGIN API_ORIGIN EMPLOYEE_API_ORIGIN
import { apiCall, findCompany, fixtures, playwright, qaSecret, reporter, signIn } from '../qa_browser.mjs'

const [webDir, staffOrigin, apiOrigin, employeeApiOrigin] = process.argv.slice(2)
const { chromium } = playwright(webDir)
const { record, ok } = reporter()
const { timekeeping } = fixtures()
const worker = timekeeping.workers.find((entry) => entry.kiosk_pin)

async function kiosk(page, path, { deviceToken, sessionToken, body, idempotencyKey } = {}) {
  return page.evaluate(async ({ url, deviceToken, sessionToken, body, idempotencyKey }) => {
    const headers = { Accept: 'application/json', 'Content-Type': 'application/json' }
    if (deviceToken) headers['X-Kiosk-Device-Token'] = deviceToken
    if (sessionToken) headers['X-Kiosk-Session-Token'] = sessionToken
    if (idempotencyKey) headers['Idempotency-Key'] = idempotencyKey
    const response = await fetch(url, { method: 'POST', headers, body: JSON.stringify(body ?? {}) })
    return { status: response.status, body: await response.json().catch(() => null) }
  }, { url: `${employeeApiOrigin}/api/v1/kiosk${path}`, deviceToken, sessionToken, body, idempotencyKey })
}

const browser = await chromium.launch()
try {
  const page = await (await browser.newContext({ ignoreHTTPSErrors: true })).newPage()
  await signIn(page, staffOrigin, 'qa-admin')
  const kitchen = await findCompany(page, apiOrigin, timekeeping.company)
  const workspace = await apiCall(page, `${apiOrigin}/api/v1/admin/timekeeping_kiosks`, { companyId: kitchen?.id })
  const site = (workspace.body?.sites ?? []).find((entry) => entry.code === timekeeping.site.code || entry.name === timekeeping.site.name)
  record('staff finds the Kitchen site for a time clock', Boolean(site), `HTTP ${workspace.status}`)
  const created = await apiCall(page, `${apiOrigin}/api/v1/admin/timekeeping_kiosks`,
    { method: 'POST', companyId: kitchen?.id, body: { site_id: site?.id, name: timekeeping.kiosk_device } })
  record('staff creates the Kitchen time clock', created.status === 201 && Boolean(created.body?.pairing_code), `HTTP ${created.status}`)

  const kioskPage = await (await browser.newContext({ ignoreHTTPSErrors: true })).newPage()
  await kioskPage.goto(`${employeeApiOrigin}/up`)
  const paired = await kiosk(kioskPage, '/pair', { body: { pairing_code: created.body?.pairing_code } })
  record('the kiosk pairs with its one-time code', paired.status === 201 && Boolean(paired.body?.device_token), `HTTP ${paired.status}`)
  const pin = qaSecret(['kiosk-pin', worker.employee])
  const session = await kiosk(kioskPage, '/sessions', { deviceToken: paired.body?.device_token, body: { pin } })
  record(`${worker.employee} starts a kiosk session with the PIN from Keychain`, session.status === 201, `HTTP ${session.status} ${session.body?.code ?? ''}`)
  const actionKey = `kiosk-in-journey-${Date.now()}`
  const punch = await kiosk(kioskPage, '/clock/in', { deviceToken: paired.body?.device_token, sessionToken: session.body?.session_token,
    idempotencyKey: actionKey, body: { action_key: actionKey } })
  record('the kiosk clock-in is accepted', [200, 201].includes(punch.status), `HTTP ${punch.status} ${punch.body?.code ?? ''}`)
  console.log(`ACTION_KEY kiosk ${actionKey}`)
  console.log(`DEVICE kiosk ${created.body?.device?.id ?? ''}`)
} catch (error) {
  record('kiosk journey', false, error.message)
} finally {
  await browser.close()
}
process.exit(ok() ? 0 : 1)
