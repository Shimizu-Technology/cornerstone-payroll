// up.sh's post-start activate_tenants phase (M1.2). Kitchen's employee app
// can't be turned on during bootstrap: EmployeeAppSwitch::Update needs a
// recent step-up, enforced RLS and a healthy employee-service attestation. So
// this runs after RLS enforcement, Caddy and the employee API are up: qa-admin
// (org_admin) signs in with TOTP, which is the step-up, and turns Kitchen's
// employee app and web address on through the staff API the switch page calls
// (PATCH /api/v1/admin/employee_app_switch). Catering stays off. Both outcomes
// are read back and written to OUTPUT.json; any difference fails up.sh.
//
//   node activate_tenants.mjs WEB_DIR STAFF_ORIGIN API_ORIGIN OUTPUT.json
import { writeFileSync } from 'node:fs'
import { apiCall, findCompany, playwright, reporter, signIn } from './qa_browser.mjs'

const [webDir, staffOrigin, apiOrigin, output] = process.argv.slice(2)
const { chromium } = playwright(webDir)
const { record, ok } = reporter()
const REASON = 'Local mirror activation (ops/local-prod activate_tenants): Kitchen employee app on for synthetic audits.'
const TURN_ON = ['employee_portal_enabled', 'subdomain_enabled']
const outcome = { at: new Date().toISOString(), actor: 'qa-admin', companies: {} }

const switchState = (body) => Object.fromEntries((body?.data?.switches ?? []).map((entry) => [entry.key, entry.on]))

const browser = await chromium.launch()
try {
  const page = await (await browser.newContext({ ignoreHTTPSErrors: true })).newPage()
  await signIn(page, staffOrigin, 'qa-admin')
  record('qa-admin signs in with TOTP (the step-up)', true)

  const kitchen = await findCompany(page, apiOrigin, 'harbor-finch-kitchen')
  const catering = await findCompany(page, apiOrigin, 'harbor-finch-catering')
  if (!kitchen || !catering) throw new Error('Harbor Finch Kitchen or Catering is missing from the staff API')

  const url = `${apiOrigin}/api/v1/admin/employee_app_switch`
  let kitchenState = await apiCall(page, url, { companyId: kitchen.id })
  for (const key of TURN_ON) {
    if (switchState(kitchenState.body)[key]) continue
    const saved = await apiCall(page, url, { method: 'PATCH', companyId: kitchen.id, body: { changes: { [key]: true }, reason: REASON } })
    record(`Kitchen ${key} turns on through the staff API`, saved.status === 200,
      `HTTP ${saved.status}${saved.body?.error ? `: ${saved.body.error}` : ''}${saved.body?.failing ? ` failing ${JSON.stringify(saved.body.failing)}` : ''}`)
    kitchenState = await apiCall(page, url, { companyId: kitchen.id })
  }
  const kitchenOn = switchState(kitchenState.body)
  outcome.companies[kitchen.id] = { fixture: 'harbor-finch-kitchen', switches: kitchenOn }
  record('Kitchen reads back with its employee app and web address on', TURN_ON.every((key) => kitchenOn[key] === true), JSON.stringify(kitchenOn))

  const cateringOn = switchState((await apiCall(page, url, { companyId: catering.id })).body)
  outcome.companies[catering.id] = { fixture: 'harbor-finch-catering', switches: cateringOn }
  record('Catering reads back with its employee app off', cateringOn.employee_portal_enabled === false, JSON.stringify(cateringOn))
} catch (error) {
  record('activate_tenants', false, error.message)
} finally {
  await browser.close()
  outcome.passed = ok()
  writeFileSync(output, `${JSON.stringify(outcome, null, 2)}\n`, { mode: 0o600 })
}
process.exit(ok() ? 0 : 1)
