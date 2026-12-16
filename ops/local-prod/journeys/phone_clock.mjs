// Phone clock-in journey (M1.2, B5): headless Playwright, because T3's preview
// tools have no geolocation override. The browser grants geolocation and
// places itself inside the Kitchen site's radius (fixtures.json), qa-employee-
// kitchen signs in on the Kitchen address with 424242 and TOTP, and the page
// clocks in through the employee API with the position the browser reports,
// as the employee app does. punches.rb then reads the persisted row.
//
//   node journeys/phone_clock.mjs WEB_DIR TENANT_ORIGIN EMPLOYEE_API_ORIGIN
import { apiCall, fixtures, playwright, reporter, signIn } from '../qa_browser.mjs'

const [webDir, tenantOrigin, employeeApiOrigin] = process.argv.slice(2)
const { chromium } = playwright(webDir)
const { record, ok } = reporter()
const { latitude, longitude } = fixtures().timekeeping.site

const browser = await chromium.launch()
try {
  const context = await browser.newContext({ ignoreHTTPSErrors: true, geolocation: { latitude, longitude, accuracy: 10 } })
  await context.grantPermissions(['geolocation'], { origin: tenantOrigin })
  const page = await context.newPage()
  await signIn(page, tenantOrigin, 'qa-employee-kitchen', { signInPath: '/' })
  record('qa-employee-kitchen signs in on the Kitchen address', true)

  const links = await apiCall(page, `${employeeApiOrigin}/api/v1/employee/links`)
  const link = (links.body?.links ?? []).find((entry) => entry.subdomain_slug === 'harborfinch') ?? links.body?.links?.[0]
  record('the employee API lists the Kitchen employee link', links.status === 200 && Boolean(link?.id), `HTTP ${links.status}`)

  const reading = await page.evaluate(() => new Promise((resolve, reject) => navigator.geolocation.getCurrentPosition(
    (position) => resolve({ status: 'captured', latitude: position.coords.latitude, longitude: position.coords.longitude,
      accuracy_meters: position.coords.accuracy }),
    (error) => reject(new Error(`geolocation: ${error.message}`)), { enableHighAccuracy: true, timeout: 10_000 })))
  record('the browser reports the emulated position', reading.latitude === latitude && reading.longitude === longitude)

  const actionKey = `journey-phone-${Date.now()}`
  const punch = await apiCall(page, `${employeeApiOrigin}/api/v1/employee/clock/in`,
    { method: 'POST', linkId: link?.id, body: { action_key: actionKey, location: reading } })
  record('the phone clock-in is accepted', [200, 201].includes(punch.status),
    `HTTP ${punch.status}${punch.body?.code ? ` ${punch.body.code}` : ''}`)
  console.log(`ACTION_KEY phone ${actionKey}`)
} catch (error) {
  record('phone clock-in journey', false, error.message)
} finally {
  await browser.close()
}
process.exit(ok() ? 0 : 1)
