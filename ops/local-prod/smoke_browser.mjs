// Browser smoke check for the local production copy (run by smoke.sh): a real
// Clerk sign-in as qa-admin on the staff site (email code 424242, then a TOTP
// code from Keychain through qa_secrets.py, which never prints the seed), the
// session claim MFA needs, the API calls the app itself makes with that
// session, then qa-employee-kitchen on the Kitchen employee address.
import { apiCall, findCompany, playwright, reporter, signIn } from './qa_browser.mjs'

const [webDir, staffOrigin, apiOrigin, tenantOrigin] = process.argv.slice(2)
const { chromium } = playwright(webDir)
const { record, ok } = reporter()

const browser = await chromium.launch()
try {
  const context = await browser.newContext({ ignoreHTTPSErrors: true })
  const page = await context.newPage()
  const claims = await signIn(page, staffOrigin, 'qa-admin')
  record('qa-admin signs in with 424242 and a TOTP code on the staff site', true)
  record('the session token carries two_factor_enabled', claims.two_factor_enabled === true)

  const me = await apiCall(page, `${apiOrigin}/api/v1/auth/me`)
  const user = me.body?.user ?? me.body?.data ?? me.body
  record('the staff API accepts the session as org_admin', me.status === 200 && user?.role === 'org_admin',
    `HTTP ${me.status}${user?.role ? `, role ${user.role}` : ''}`)

  const kitchen = await findCompany(page, apiOrigin, 'harbor-finch-kitchen')
  record('the staff API lists Harbor Finch Kitchen', Boolean(kitchen))
  if (kitchen) {
    const state = await apiCall(page, `${apiOrigin}/api/v1/admin/employee_app_switch`, { companyId: kitchen.id })
    const readiness = state.body?.data?.readiness ?? {}
    const checks = [...(readiness.checks ?? []), ...Object.values(readiness.counsel_checks ?? {})]
    // MFA is enforced here: every check, mfa included, must pass.
    const failing = checks.filter((check) => check.status !== 'passed').map((check) => check.key)
    record('the switch page reports every readiness check passed, mfa included', state.status === 200 && checks.length > 0 && failing.length === 0,
      `HTTP ${state.status}; ${checks.map((check) => `${check.key}=${check.status}`).join(' ')}`)
  }

  const employee = await context.newPage()
  const response = await employee.goto(tenantOrigin, { waitUntil: 'domcontentloaded' })
  const csp = response?.headers()['content-security-policy'] ?? ''
  record('the employee address serves the employee app with its CSP', response?.status() === 200 && csp.includes('employee-api.'),
    `HTTP ${response?.status()}`)
  const employeeClaims = await signIn(employee, tenantOrigin, 'qa-employee-kitchen', { signInPath: '/' })
  record('qa-employee-kitchen signs in with 424242 and TOTP on the Kitchen address', employeeClaims.two_factor_enabled === true)
} catch (error) {
  record('browser smoke', false, error.message)
} finally {
  await browser.close()
}
process.exit(ok() ? 0 : 1)
