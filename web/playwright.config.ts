import { refreshIssuer, refreshJwk } from './e2e/helpers/refresh-session';
import { defineConfig, devices } from '@playwright/test';
import { resolve } from 'node:path';

const refreshLane = process.env.E2E_REFRESH_LANE === 'true';
const refreshPublicJwk = refreshLane ? refreshJwk() : undefined;
const externalBaseUrl = process.env.E2E_BASE_URL;
const releaseLane = process.env.E2E_RELEASE_LANE === 'true' || process.env.E2E_REFRESH_LANE === 'true' || process.env.E2E_PAY_ITEMS_LANE === 'true';
const fixturePath = process.env.E2E_FIXTURE_PATH || resolve(process.cwd(),
  process.env.E2E_PAY_ITEMS_LANE === 'true' ? '.e2e-fixtures/pay-items.json'
    : process.env.E2E_REFRESH_LANE === 'true' ? '.e2e-fixtures/payroll-refresh.json' : '.e2e-fixtures/release.json');
const apiPort = process.env.E2E_API_PORT || '4317';
const webPort = process.env.E2E_WEB_PORT || (releaseLane ? '4318' : '4173');
const localBaseUrl = `http://127.0.0.1:${webPort}`;
// The employee surface (VITE_APP_SURFACE=employee) runs as its own dev server for public-employee-*.spec.ts.
const employeeWebPort = process.env.E2E_EMPLOYEE_WEB_PORT || '4175';
const employeeBaseUrl = `http://127.0.0.1:${employeeWebPort}`;
const localApiUrl = `http://127.0.0.1:${apiPort}`;
// The kiosk specs mock every API call and use only the employee server; E2E_KIOSK_ONLY=1
// (CI's kiosk-e2e job) skips booting the admin server they never open.
const kioskOnly = process.env.E2E_KIOSK_ONLY === '1';
// The kiosk matrix runs hundreds of short tests; a video of each would cost more than the tests.
const kioskUse = { baseURL: externalBaseUrl ? undefined : employeeBaseUrl, video: 'off', trace: 'retain-on-failure' } as const;
const kioskTimeout = 60_000;
// CI's E2E steps set E2E_GLOBAL_TIMEOUT_MS a little under their step timeout, so a hung run
// stops with Playwright's own report and artifacts instead of the job kill. 0 = no limit.
const parsedGlobalTimeout = Number(process.env.E2E_GLOBAL_TIMEOUT_MS);
const globalTimeout = Number.isFinite(parsedGlobalTimeout) && parsedGlobalTimeout > 0 ? parsedGlobalTimeout : 0;

export default defineConfig({
  testDir: './e2e',
  globalTimeout,
  fullyParallel: true,
  forbidOnly: Boolean(process.env.CI),
  retries: process.env.CI ? 2 : 0,
  // The release lane mutates one shared, production-shaped fixture across a
  // deliberate lifecycle sequence. Keep it single-worker locally as well as in
  // CI so the standalone owner scenario cannot race the serial workflow suite.
  workers: releaseLane ? 1 : process.env.CI ? 3 : undefined,
  // CI sharding proves exact-once coverage from machine-readable reports; see
  // .github/scripts/quality_browser.py. E2E_JSON_REPORT names the JSON output file.
  reporter: process.env.CI
    ? [
        ['html', { open: 'never' }],
        ['github'],
        ...(process.env.E2E_JSON_REPORT ? [['json', { outputFile: process.env.E2E_JSON_REPORT }] as const] : []),
      ]
    : 'list',
  use: {
    baseURL: externalBaseUrl || localBaseUrl,
    trace: 'on-first-retry',
    screenshot: 'only-on-failure',
    video: 'retain-on-failure',
  },
  projects: [
    {
      name: 'public',
      use: { ...devices['Desktop Chrome'] },
      testMatch: /public-.*\.spec\.ts/,
    },
    // The employee app on phones. Chromium (Pixel) runs everywhere; WebKit
    // (iPhone) needs `npx playwright install webkit` and runs in CI.
    {
      name: 'employee-mobile',
      use: { ...devices['Pixel 7'] },
      testMatch: /employee-mobile-.*\.spec\.ts/,
    },
    {
      name: 'employee-mobile-webkit',
      use: { ...devices['iPhone 14'] },
      testMatch: /employee-mobile-.*\.spec\.ts/,
    },
    // The signed-in app and employee shells on an iPhone: the document scrolls below lg.
    {
      name: 'app-shell-mobile-webkit',
      use: { ...devices['iPhone 14'], viewport: { width: 390, height: 844 } },
      testMatch: /app-shell-mobile-.*\.spec\.ts/,
    },
    // The redesigned time clock (kiosk spec 11.4), every API call mocked. Each
    // spec sets its own viewport; the tags pick the five sizes per project:
    // tablets 1180×820, 820×1180 and 1024×672, phones 390×844 and 375×667.
    // The iPad WebKit project runs the 1180×820 set and needs
    // `npx playwright install webkit` (CI's Playwright container has it).
    {
      name: 'kiosk-tablet',
      use: { ...devices['Desktop Chrome'], ...kioskUse },
      testMatch: /kiosk-redesign-.*\.spec\.ts/,
      timeout: kioskTimeout,
      // Every gap runs on a paused fake clock: a retry would only hide a flake.
      retries: 0,
      grep: /@kiosk-tablet/,
    },
    {
      name: 'kiosk-phone',
      use: { ...devices['Pixel 7'], ...kioskUse },
      testMatch: /kiosk-redesign-.*\.spec\.ts/,
      timeout: kioskTimeout,
      // Every gap runs on a paused fake clock: a retry would only hide a flake.
      retries: 0,
      grep: /@kiosk-phone/,
    },
    {
      name: 'kiosk-ipad-webkit',
      use: { ...devices['iPad Pro 11 landscape'], ...kioskUse },
      testMatch: /kiosk-redesign-.*\.spec\.ts/,
      timeout: kioskTimeout,
      // Every gap runs on a paused fake clock: a retry would only hide a flake.
      retries: 0,
      grep: /@kiosk-ipad/,
    },
    {
      name: 'gate0-release',
      use: { ...devices['Desktop Chrome'], timezoneId: 'Pacific/Guam' },
      testMatch: /gate0-payroll-release\.spec\.ts/,
      retries: 0,
    },
    {
      name: 'payroll-refresh',
      use: { ...devices['Desktop Chrome'], timezoneId: 'Pacific/Guam' },
      testMatch: /payroll-refresh-release\.spec\.ts/,
      retries: 0,
    },
    {
      name: 'pay-items',
      use: { ...devices['Desktop Chrome'], timezoneId: 'Pacific/Guam' },
      testMatch: /(pay-item-workflow|client-hours|client-raises)-release\.spec\.ts/,
      retries: 0,
    },
  ],
  webServer: externalBaseUrl
    ? undefined
    : [
        ...(releaseLane
          ? [{
              command: `cd ../api && bundle exec ${refreshLane ? 'ruby ../scripts/e2e/payroll_refresh_qa_server.rb' : 'rails'} server --environment test --binding 127.0.0.1 --port ${apiPort} --pid tmp/pids/e2e-${apiPort}.pid`,
              url: `${localApiUrl}/up`,
              reuseExistingServer: false,
              timeout: 120_000,
              env: {
                ...process.env,
                RAILS_ENV: 'test',
                AUTH_ENABLED: refreshLane ? 'true' : 'false',
                ...(refreshPublicJwk ? {
                  CLERK_ISSUER: refreshIssuer,
                  CLERK_API_BASE: refreshIssuer,
                  CLERK_AUTHORIZED_PARTIES: localBaseUrl,
                  E2E_REFRESH_PUBLIC_JWK: JSON.stringify(refreshPublicJwk),
                } : {}),
                E2E_TEST_MODE: 'true',
                E2E_FIXTURE_PATH: fixturePath,
                CORS_ORIGINS: localBaseUrl,
              },
            }]
          : []),
        ...(!kioskOnly
          ? [{
              command: `npm run dev -- --host 127.0.0.1 --port ${webPort} --strictPort`,
              url: localBaseUrl,
              reuseExistingServer: !process.env.CI,
              env: {
                ...process.env,
                VITE_API_URL: `${localApiUrl}/api/v1`,
                VITE_AUTH_ENABLED: 'false',
                VITE_CLERK_PUBLISHABLE_KEY: '',
              },
            }]
          : []),
        ...(!releaseLane
          ? [{
              command: `npm run dev -- --host 127.0.0.1 --port ${employeeWebPort} --strictPort`,
              url: employeeBaseUrl,
              reuseExistingServer: !process.env.CI,
              env: {
                ...process.env,
                VITE_APP_SURFACE: 'employee',
                VITE_API_URL: `${localApiUrl}/api/v1`,
                VITE_CLERK_PUBLISHABLE_KEY: '',
              },
            }]
          : []),
      ],
});
