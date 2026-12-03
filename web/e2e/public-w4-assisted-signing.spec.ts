import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page } from '@playwright/test';

const LAUNCH_HANDLE = 'grant_e2e_synthetic'.padEnd(43, '0');
const ROTATED_TOKEN = 'session_e2e_rotated_00000000000000000000000';
const HANDOFF_COOKIE = 'cp-assisted-w4-synthetic';

const SAMPLE_W4_COPY = {
  filing: {
    options: {
      single: 'Single or Married filing separately',
      married: 'Married filing jointly or Qualifying surviving spouse',
      head_of_household: 'Head of household',
    },
    caution: 'Caution: Complete carefully.',
    tip: 'Tip: Use the estimator if needed.',
    skip: 'Complete Steps 2-4 only if they apply to you.',
  },
  jobs: {
    intro: 'Complete this step if you hold more than one job.',
    a: 'Option (a).',
    b: 'Option (b).',
    c: 'Option (c).',
    end: 'End of Step 2.',
  },
  credits: {
    intro: 'Claim dependent and other credits.',
    step3_children_credit: 'Qualifying children credit.',
    step3_other_dependents_credit: 'Other dependents credit.',
    w4_dependent_credit: 'Total credits.',
  },
  adjustments: {
    w4_step4a_other_income: 'Other income.',
    w4_step4b_deductions: 'Deductions.',
    additional_withholding: 'Extra withholding per pay period.',
  },
  exempt: 'You may claim exemption if you had no federal tax liability last year and expect none this year.',
  instructions: ['Official Form W-4 general instructions.'],
  privacy: ['Privacy Act and Paperwork Reduction Act Notice.'],
  jobs_worksheet: { title: 'Multiple Jobs Worksheet', instructions: [], lines: [] },
  deductions_worksheet: { title: 'Deductions Worksheet', instructions: [], lines: [] },
  tables: [{ title: 'Married Filing Jointly', rows: [{ range: '$0 - 9,999', values: [0] }] }],
};

async function checkAccessibility(page: Page) {
  await expect(page.getByRole('main')).toHaveCount(1);
  const result = await new AxeBuilder({ page })
    .include('main')
    .withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'best-practice'])
    .analyze();
  expect(result.violations.map(({ id, nodes }) => ({ id, targets: nodes.map((node) => node.target) }))).toEqual([]);
}

function mockEmployeeWorkspaceApis(
  page: Page,
  options: {
    role: 'org_admin' | 'client';
    employeeStatus?: 'active' | 'terminated';
    signedOutAfterLaunch?: boolean;
    clientCopyDenied?: boolean;
    ackResponseGate?: Promise<void>;
  },
) {
  let managerSignedOut = false;
  let grantRedeemed = false;
  let grantAborted = false;
  let sessionCancelled = false;
  let redeemRequests = 0;
  let ackStarted = false;
  let telemetryRequests = 0;

  const company = {
    id: 10,
    organization_id: 1,
    name: 'Harbor Synthetic Demo Co',
    pay_frequency: 'biweekly',
    demo: true,
    active: true,
    active_employees: 1,
    total_employees: 1,
    historical_payroll_enabled: false,
    payroll_environment: 'live',
    workspace_can_write: true,
    w4_summary_enabled: false,
    w4_digital_enabled: true,
    w4_assisted_signing_enabled: true,
    employee_lifecycle_mode: 'staff_managed',
  };

  const employee = {
    id: 20,
    company_id: 10,
    first_name: 'Ana',
    middle_name: 'Maria',
    last_name: 'Danon Cruz',
    email: null,
    status: options.employeeStatus ?? 'active',
    employment_type: 'hourly',
    pay_rate: 18.5,
    pay_frequency: 'biweekly',
    filing_status: 'single',
    allowances: 0,
    additional_withholding: 0,
    retirement_rate: 0,
    roth_retirement_rate: 0,
    hire_date: '2025-01-10',
    department: { id: 3, name: 'Operations' },
    payment_delivery_method: 'paper_check',
    created_at: '2025-01-10T00:00:00Z',
    updated_at: '2026-01-15T00:00:00Z',
    w4_elections: [],
  };

  const user = {
    id: 7,
    email: options.role === 'org_admin' ? 'staff@example.test' : 'manager@example.test',
    name: options.role === 'org_admin' ? 'Facilitator Admin' : 'Client Manager',
    role: options.role,
    client_access_level: options.role === 'client' ? 'manager' : null,
    organization_id: 1,
    company_id: 10,
    company_name: company.name,
    assigned_company_ids: [10],
    capabilities: options.role === 'client' ? [] : ['staff_workspace', 'payroll_operations', 'manage_client_configuration'],
    company_capabilities: { '10': options.role === 'client' ? [] : ['staff_workspace', 'payroll_operations', 'manage_client_configuration'] },
  };

  const setup = async () => {
    await page.route(/^https?:\/\/[^/]*posthog\.com/i, (route) => {
      telemetryRequests += 1;
      return route.abort();
    });

    await page.route('**/api/v1/**', async (route) => {
      const req = route.request();
      const url = new URL(req.url());
      const pathname = url.pathname;
      // The default public fixture runs over plain HTTP. The Rails request
      // spec checks the production cookie always carries the Secure flag.
      const cookieAttributes = `Path=/api/v1/assisted_w4/sessions/redeem; HttpOnly; SameSite=Strict${url.protocol === 'https:' ? '; Secure' : ''}`;
      const clearHandoffCookie = `${HANDOFF_COOKIE}=; Max-Age=0; ${cookieAttributes}`;

      if (pathname.endsWith('/auth/me')) {
        if (managerSignedOut) {
          return route.fulfill({ status: 401, json: { error: 'Signed out' } });
        }
        return route.fulfill({
          json: {
            user,
            roles: { staff: options.role !== 'client', client: options.role === 'client', employee_links_count: 0 },
          },
        });
      }

      if (pathname.endsWith('/companies')) {
        return route.fulfill({
          json: {
            companies: [company],
            current_company_id: company.id,
            can_switch_company: false,
            can_manage_clients: false,
          },
        });
      }

      if (pathname.endsWith('/w4_assisted_sessions/eligibility')) {
        return route.fulfill({
          headers: { 'Cache-Control': 'private, no-store' },
          json: {
            data: {
              eligible: true,
              reasons: [],
              ssn_on_file: true,
              second_reviewer_available: true,
              ceremony_available: true,
              has_open_session: false,
              offered_years: [2026],
              id_types: [
                { value: 'guam_driver_license', label: "Guam Driver's License" },
                { value: 'us_passport', label: 'U.S. Passport' },
              ],
              client_w4_pdf_access_enabled: !options.clientCopyDenied,
            },
          },
        });
      }

      if (pathname.endsWith('/w4_assisted_sessions/copies')) {
        if (options.clientCopyDenied && options.role === 'client') {
          return route.fulfill({
            status: 403,
            json: {
              code: 'client_w4_pdf_access_disabled',
              error: 'Client manager W-4 PDF access is off for this company.',
            },
          });
        }
        return route.fulfill({
          json: {
            data: {
              copies: [
                {
                  id: 99,
                  copy_kind: 'electronic',
                  signature_id: 99,
                  election_id: null,
                  form_year: 2026,
                  received_on: '2026-12-03',
                  signing_mode: 'assisted_in_person',
                  status: 'approved',
                },
              ],
              id_types: [
                { value: 'guam_driver_license', label: "Guam Driver's License" },
                { value: 'us_passport', label: 'U.S. Passport' },
              ],
            },
          },
        });
      }

      if (pathname.endsWith('/w4_assisted_sessions/in_person_copy')) {
        return route.fulfill({
          status: 200,
          headers: {
            'Content-Type': 'application/pdf',
            'Content-Disposition': 'attachment; filename="w-4-2026-2026-12-03-masked.pdf"',
            'Cache-Control': 'private, no-store',
          },
          body: Buffer.from('%PDF-1.4\n% synthetic masked w4 copy\n'),
        });
      }

      if (pathname.endsWith('/w4_assisted_sessions') && req.method() === 'POST') {
        expect(url.origin).toBe(new URL(page.url()).origin);
        if (options.signedOutAfterLaunch !== false) {
          managerSignedOut = true;
        }
        return route.fulfill({
          status: 201,
          headers: {
            'Cache-Control': 'private, no-store',
            'Set-Cookie': `${HANDOFF_COOKIE}=synthetic-proof; Max-Age=120; ${cookieAttributes}`,
          },
          json: {
            data: {
              launch_grant: LAUNCH_HANDLE,
              launch_grant_expires_at: new Date(Date.now() + 2 * 60_000).toISOString(),
              form_year: 2026,
              employee_name: 'Ana Danon Cruz',
              company_name: company.name,
              facilitator_name: user.name,
              assisted_id_type: 'guam_driver_license',
              assisted_id_type_label: "Guam Driver's License",
            },
          },
        });
      }

      if (pathname.includes('/assisted_w4/sessions/')) {
        // Zero manager Authorization header and zero client-supplied IDs on isolated endpoints.
        expect(req.headers()['authorization']).toBeUndefined();
        expect(req.url()).not.toContain('session_id');
        expect(req.url()).not.toContain('employee_id');
        expect(req.url()).not.toContain('company_id');

        if (pathname.endsWith('/abort')) {
          expect(url.origin).toBe(new URL(page.url()).origin);
          expect((await req.headerValue('cookie')) ?? '').not.toContain(HANDOFF_COOKIE);
          expect(req.headers()['x-assisted-w4-grant']).toBe(LAUNCH_HANDLE);
          grantAborted = true;
          return route.fulfill({ status: 204, headers: { 'Set-Cookie': clearHandoffCookie } });
        }

        if (pathname.endsWith('/cancel')) {
          expect(url.origin).toBe(new URL(page.url()).origin);
          expect(req.headers()['x-assisted-w4-session']).toBe(ROTATED_TOKEN);
          sessionCancelled = true;
          return route.fulfill({ status: 204 });
        }

        if (pathname.endsWith('/ack')) {
          ackStarted = true;
          await options.ackResponseGate;
          return route.fulfill({
            headers: { 'Cache-Control': 'private, no-store' },
            json: {
              data: {
                acknowledged_at: new Date().toISOString(),
                idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
                expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
              },
            },
          });
        }

        if (pathname.endsWith('/redeem')) {
          expect(url.origin).toBe(new URL(page.url()).origin);
          redeemRequests += 1;
          // WebKit's route interception can run before the network layer adds
          // HttpOnly cookies. Inspect the browser jar at the exact request URL.
          const handoffCookies = await page.context().cookies(req.url());
          if (req.headers()['x-assisted-w4-grant'] !== LAUNCH_HANDLE ||
              !handoffCookies.some((cookie) => cookie.name === HANDOFF_COOKIE && cookie.value === 'synthetic-proof')) {
            return route.fulfill({
              status: 401,
              json: { code: 'w4_assisted_grant_invalid', error: 'This assisted W-4 handoff link is invalid.' },
            });
          }
          if (grantRedeemed) {
            return route.fulfill({
              status: 410,
              json: { code: 'w4_assisted_grant_invalid', error: 'This assisted W-4 handoff link is no longer valid.' },
            });
          }
          grantRedeemed = true;
          return route.fulfill({
            headers: { 'Cache-Control': 'private, no-store', 'Set-Cookie': clearHandoffCookie },
            json: {
              data: {
                session_token: ROTATED_TOKEN,
                company_name: company.name,
                legal_name: 'Ana M. Danon Cruz',
                ssn_on_file: true,
                facilitator_name: user.name,
                assisted_id_type: 'guam_driver_license',
                assisted_id_type_label: "Guam Driver's License",
                identity_note: `Identity verified in person by ${user.name} using Guam Driver's License.`,
                assisted_notice:
                  'You are completing and signing this form yourself in person. Nobody else may enter your withholding choices or sign for you. You can still give your employer a paper Form W-4 instead.',
                form_year: 2026,
                edition: { year: 2026, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: SAMPLE_W4_COPY },
                suggested_entries: {
                  first_name: 'Ana',
                  middle_initial: 'M',
                  last_name: 'Danon Cruz',
                  address_line1: '101 Sample St',
                  city: 'Agana',
                  state: 'GU',
                  zip: '96910',
                },
                idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
                expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
              },
            },
          });
        }

        if (pathname.endsWith('/step')) {
          const body = req.postDataJSON() as { step: string; w4_entries: Record<string, unknown> };
          const stepsOrder = ['identity', 'filing', 'jobs', 'credits', 'adjustments', 'exempt', 'review'];
          const stepIdx = stepsOrder.indexOf(body.step);
          const completed = stepsOrder.slice(0, stepIdx + 1);
          const base = {
            step: body.step,
            year: 2026,
            entries: body.w4_entries,
            steps: completed,
            ssn_verified: true,
            ssn_last4: '4040',
            idle_expires_at: new Date(Date.now() + 15 * 60_000).toISOString(),
            expires_at: new Date(Date.now() + 30 * 60_000).toISOString(),
          };
          if (body.step === 'review') {
            return route.fulfill({
              headers: { 'Cache-Control': 'private, no-store' },
              json: {
                data: {
                  ...base,
                  review: {
                    entries: body.w4_entries,
                    ssn_last4: '4040',
                    payload_sha256: 'a'.repeat(64),
                  },
                  ceremony: {
                    id: '42',
                    digest: 'b'.repeat(64),
                    text: 'Under penalties of perjury, I declare that this certificate, to the best of my knowledge and belief, is true, correct, and complete.\n\nType your full legal name below to sign.',
                  },
                  legal_name: 'Ana M. Danon Cruz',
                  identity_note: `Identity verified in person by ${user.name} using Guam Driver's License.`,
                  assisted_notice:
                    'You are completing and signing this form yourself in person. Nobody else may enter your withholding choices or sign for you. You can still give your employer a paper Form W-4 instead.',
                },
              },
            });
          }
          return route.fulfill({
            headers: { 'Cache-Control': 'private, no-store' },
            json: { data: base },
          });
        }

        if (pathname.endsWith('/sign')) {
          return route.fulfill({
            status: 201,
            headers: { 'Cache-Control': 'private, no-store' },
            json: {
              data: {
                received_on: '2026-12-03',
                facilitator_name: user.name,
                expected_pay_date: '2026-12-15',
                apply_by_pay_date: '2026-12-31',
                due_on: '2027-01-02',
              },
            },
          });
        }
      }

      if (pathname.endsWith('/employees/20')) {
        return route.fulfill({ json: { data: employee } });
      }
      if (pathname.endsWith('/employee_pay_history')) {
        return route.fulfill({ json: { report: { history: [], summary: {} } } });
      }
      if (pathname.endsWith('/employee_app')) {
        return route.fulfill({ json: { data: { enabled: false, status: 'not_invited' } } });
      }
      if (pathname.includes('/pay_stubs')) {
        return route.fulfill({ json: { pay_stubs: [] } });
      }

      return route.fulfill({ json: { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
    });
  };

  return {
    setup,
    state: () => ({ managerSignedOut, grantRedeemed, grantAborted, sessionCancelled, telemetryRequests, redeemRequests, ackStarted }),
  };
}

for (const width of [390, 1280]) {
  test(`assisted in-person W-4 happy path, strict Sign order, zero storage/telemetry residue, and reload/Back wipe at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const mock = mockEmployeeWorkspaceApis(page, { role: 'org_admin' });
    await mock.setup();

    await page.goto('/companies/10/employees/20/pay-setup');
    await expect(page.getByRole('heading', { name: 'In-person assisted Form W-4 signing' })).toBeVisible();

    await page.getByLabel('Government photo ID checked').first().selectOption('guam_driver_license');
    await page.getByRole('checkbox', { name: /verified this person in front of me/i }).check();
    await page.getByRole('button', { name: 'Lock device and hand to employee' }).click();

    await page.waitForURL('**/assisted-w4');
    await expect(page.getByRole('heading', { name: /Step 1\(a\)–\(b\)/i })).toBeVisible();
    await checkAccessibility(page);

    // Every text input has autocomplete="off".
    const ssnField = page.getByLabel('Social Security number');
    await expect(ssnField).toHaveAttribute('autocomplete', 'off');
    await ssnField.fill('900-43-4040');
    await page.getByLabel('No', { exact: true }).check();
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: /Step 1\(c\)/i })).toBeVisible();
    await page.getByLabel(/Married filing jointly/i).check();
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: /Step 2/i })).toBeVisible();
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: /Step 3/i })).toBeVisible();
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: /Step 4/i })).toBeVisible();
    await page.getByLabel(/Extra withholding per pay period/i).fill('25.00');
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: /Exempt from withholding/i })).toBeVisible();
    await page.getByLabel('No', { exact: true }).check();
    await page.getByRole('button', { name: 'Continue' }).click();

    await expect(page.getByRole('heading', { name: /Review your W-4/i })).toBeVisible();
    await page.getByRole('button', { name: 'Continue to sign' }).click();

    // Sign screen: strict §2.1 DOM order & accessibility check.
    await expect(page.getByRole('heading', { name: 'Sign your W-4' })).toBeVisible();
    await checkAccessibility(page);
    const orderValid = await page.evaluate(() => {
      const notice = document.querySelector('[data-testid="assisted-w4-identity-notice"]');
      const selections = document.querySelector('[data-testid="assisted-w4-selections"]');
      const jurat = document.querySelector('[data-testid="assisted-w4-jurat"]');
      const sig = document.querySelector('[data-testid="assisted-w4-signature-entry"]');
      if (!notice || !selections || !jurat || !sig) return false;
      return Boolean(
        (notice.compareDocumentPosition(selections) & Node.DOCUMENT_POSITION_FOLLOWING)
        && (selections.compareDocumentPosition(jurat) & Node.DOCUMENT_POSITION_FOLLOWING)
        && (jurat.compareDocumentPosition(sig) & Node.DOCUMENT_POSITION_FOLLOWING),
      );
    });
    expect(orderValid).toBe(true);

    const typedName = page.getByLabel('Type your full legal name');
    await expect(typedName).toHaveAttribute('autocomplete', 'off');
    await typedName.fill('Ana M. Danon Cruz');
    await page.getByRole('button', { name: 'Sign W-4' }).click();

    // Plain receipt: no SSN, no dollar amounts, no PDF download link.
    await expect(page.getByRole('heading', { name: 'W-4 received' })).toBeVisible();
    await checkAccessibility(page);
    const mainText = (await page.getByRole('main').textContent()) ?? '';
    expect(mainText).toContain('Facilitator Admin');
    expect(mainText).not.toContain('4040');
    expect(mainText).not.toContain('25.00');
    expect(mainText).not.toContain('Download');

    // Zero W-4 entries or tokens in localStorage, sessionStorage, window.name, URL, or telemetry.
    const residue = await page.evaluate(() => ({
      localStorageText: JSON.stringify(localStorage),
      sessionStorageText: JSON.stringify(sessionStorage),
      windowName: window.name,
      url: window.location.href,
    }));
    expect(residue.localStorageText).not.toContain('4040');
    expect(residue.localStorageText).not.toContain('grant_e2e');
    expect(residue.localStorageText).not.toContain('session_e2e');
    expect(residue.sessionStorageText).not.toContain('4040');
    expect(residue.sessionStorageText).not.toContain('grant_e2e');
    expect(residue.sessionStorageText).not.toContain('session_e2e');
    expect(residue.windowName).toBe('');
    expect(residue.url).not.toContain('grant');
    expect(residue.url).not.toContain('token');
    expect((await page.context().cookies()).filter((cookie) => cookie.name === HANDOFF_COOKIE)).toEqual([]);
    expect(mock.state().telemetryRequests).toBe(0);

    await page.getByRole('button', { name: /Finish & close/i }).click();
    await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();
    await checkAccessibility(page);

    // Reloading /assisted-w4 stays on the signed-out screen.
    await page.reload();
    await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();

    // Leaving via Sign in to Payroll performs a full-document navigation so
    // the staff app and analytics start in a fresh document.
    await page.evaluate(() => {
      (window as unknown as { __assistedDocMarker?: string }).__assistedDocMarker = 'assisted-doc';
    });
    await page.getByRole('link', { name: 'Sign in to Payroll' }).click();
    await page.waitForURL('**/login');
    const markerAfterExit = await page.evaluate(
      () => (window as unknown as { __assistedDocMarker?: string }).__assistedDocMarker,
    );
    expect(markerAfterExit).toBeUndefined();
  });

  test(`interrupted handoff cannot be inherited by a later navigation at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const mock = mockEmployeeWorkspaceApis(page, { role: 'org_admin' });
    await mock.setup();
    await page.goto('/companies/10/employees/20/pay-setup');
    const origin = new URL(page.url()).origin;
    const handoff = page.waitForRequest((request) => request.isNavigationRequest() && new URL(request.url()).pathname === '/assisted-w4');
    // A 204 terminates the navigation before any new document can mount.
    await page.route(`${origin}/assisted-w4`, (route) => route.fulfill({ status: 204 }), { times: 1 });

    await page.getByLabel('Government photo ID checked').first().selectOption('guam_driver_license');
    await page.getByRole('checkbox', { name: /verified this person in front of me/i }).check();
    await page.getByRole('button', { name: 'Lock device and hand to employee' }).click();
    const navigation = await handoff;
    expect((await navigation.response())?.status()).toBe(204);
    expect(await page.evaluate(() => window.name)).toBe('');

    // The cookie was issued, but this document never loaded to receive its matching handle.
    expect(await page.context().cookies(`${origin}/api/v1/assisted_w4/sessions/redeem`))
      .toContainEqual(expect.objectContaining({
        name: HANDOFF_COOKIE, secure: origin.startsWith('https:'), httpOnly: true, sameSite: 'Strict',
      }));
    for (const next of [`${origin}/interrupted-handoff`, 'https://unrelated.example.test/']) {
      await page.route(next, async (route) => {
        expect((await route.request().headerValue('cookie')) ?? '').not.toContain(HANDOFF_COOKIE);
        await route.fulfill({ contentType: 'text/html', body: '<p>Unrelated document</p>' });
      }, { times: 1 });
      await page.goto(next);
      expect(await page.evaluate(() => [window.name, location.hash, document.cookie])).toEqual(['', '', '']);
    }

    await page.goto('/assisted-w4');
    await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();
    expect(mock.state().redeemRequests).toBe(0);
  });

  test(`leaving while ACK response is pending revokes by rotated token at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    let releaseAck!: () => void;
    const ackResponseGate = new Promise<void>((resolve) => { releaseAck = resolve; });
    const mock = mockEmployeeWorkspaceApis(page, { role: 'org_admin', ackResponseGate });
    await mock.setup();
    try {
      await page.goto('/companies/10/employees/20/pay-setup');
      await page.getByLabel('Government photo ID checked').first().selectOption('guam_driver_license');
      await page.getByRole('checkbox', { name: /verified this person in front of me/i }).check();
      await page.getByRole('button', { name: 'Lock device and hand to employee' }).click();
      await expect.poll(() => mock.state().ackStarted).toBe(true);
      await expect(page.getByRole('heading', { name: 'Opening Form W-4' })).toBeVisible();

      await page.reload();
      await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();
      await expect.poll(() => mock.state().sessionCancelled).toBe(true);
      expect(mock.state().grantAborted).toBe(false);
    } finally {
      releaseAck();
    }
  });
}

test('failed manager sign-out aborts and revokes grant without rendering employee screens', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 844 });
  const mock = mockEmployeeWorkspaceApis(page, { role: 'org_admin', signedOutAfterLaunch: false });
  await mock.setup();

  await page.goto('/companies/10/employees/20/pay-setup');
  await page.getByLabel('Government photo ID checked').first().selectOption('us_passport');
  await page.getByRole('checkbox', { name: /verified this person in front of me/i }).check();
  await page.getByRole('button', { name: 'Lock device and hand to employee' }).click();

  await page.waitForURL('**/assisted-w4');
  await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();
  await expect(page.getByText(/Manager sign-out could not be confirmed/i)).toBeVisible();
  expect(mock.state().grantAborted).toBe(true);
  expect(mock.state().grantRedeemed).toBe(false);
  expect((await page.context().cookies()).filter((cookie) => cookie.name === HANDOFF_COOKIE)).toEqual([]);
});

test('reloading mid-session revokes the active assisted session and lands on signed-out screen', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  const mock = mockEmployeeWorkspaceApis(page, { role: 'org_admin' });
  await mock.setup();

  await page.goto('/companies/10/employees/20/pay-setup');
  await page.getByLabel('Government photo ID checked').first().selectOption('guam_driver_license');
  await page.getByRole('checkbox', { name: /verified this person in front of me/i }).check();
  await page.getByRole('button', { name: 'Lock device and hand to employee' }).click();

  await page.waitForURL('**/assisted-w4');
  await expect(page.getByRole('heading', { name: /Step 1\(a\)–\(b\)/i })).toBeVisible();

  await page.reload();
  await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();
  expect(mock.state().sessionCancelled).toBe(true);
});

test('open manager tab loses manager access after handoff and Back navigation revokes the assisted session', async ({ browser }) => {
  const context = await browser.newContext({ viewport: { width: 1280, height: 844 } });
  const page = await context.newPage();
  const managerTab = await context.newPage();

  const mock = mockEmployeeWorkspaceApis(page, { role: 'org_admin' });
  await mock.setup();
  // Mirror auth/me status on the already-open manager tab using the same mock state.
  await managerTab.route('**/api/v1/auth/me', (route) =>
    mock.state().managerSignedOut
      ? route.fulfill({ status: 401, json: { error: 'Signed out' } })
      : route.fulfill({ json: { user: { id: 7, name: 'Facilitator Admin', role: 'org_admin', capabilities: [] } } }),
  );
  const managerAuthProbe = managerTab.waitForRequest('**/api/v1/auth/me');
  await managerTab.goto('/login');
  const managerAuthUrl = (await managerAuthProbe).url();

  await page.goto('/companies/10/employees/20/pay-setup');
  await page.getByLabel('Government photo ID checked').first().selectOption('guam_driver_license');
  await page.getByRole('checkbox', { name: /verified this person in front of me/i }).check();
  await page.getByRole('button', { name: 'Lock device and hand to employee' }).click();

  await page.waitForURL('**/assisted-w4');
  await expect(page.getByRole('heading', { name: /Step 1\(a\)–\(b\)/i })).toBeVisible();

  // Already-open manager tab gets 401 on manager API and sees zero employee session tokens in storage.
  const managerCheck = await managerTab.evaluate(async (url) => {
    const res = await fetch(url);
    return {
      status: res.status,
      local: JSON.stringify(localStorage),
      session: JSON.stringify(sessionStorage),
    };
  }, managerAuthUrl);
  expect(managerCheck.status).toBe(401);
  expect(managerCheck.local).not.toContain('session_e2e');
  expect(managerCheck.session).not.toContain('session_e2e');

  // Browser Back/popstate wipes memory, revokes active session, and lands on signed-out screen.
  await page.evaluate(() => window.dispatchEvent(new PopStateEvent('popstate')));
  await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();
  expect(mock.state().sessionCancelled).toBe(true);

  await context.close();
});

test('no-account masked copy issuance refuses client manager when client W-4 PDF access is off and allows Cornerstone staff', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 844 });
  const clientMock = mockEmployeeWorkspaceApis(page, {
    role: 'client',
    employeeStatus: 'terminated',
    clientCopyDenied: true,
  });
  await clientMock.setup();

  await page.goto('/companies/10/employees/20/overview');
  await expect(page.getByText(/Ask Cornerstone staff to fulfill this worker/i)).toBeVisible();
  await expect(page.getByRole('button', { name: /Issue masked W-4 copy/i })).toHaveCount(0);

  // Cornerstone staff can issue the masked copy directly for the same terminated worker.
  await page.unrouteAll({ behavior: 'ignoreErrors' });
  const staffMock = mockEmployeeWorkspaceApis(page, {
    role: 'org_admin',
    employeeStatus: 'terminated',
    clientCopyDenied: true,
  });
  await staffMock.setup();

  await page.goto('/companies/10/employees/20/pay-setup');
  await page.getByLabel('Government photo ID checked').selectOption('us_passport');
  await page.getByRole('checkbox', { name: /checked .* government photo ID in person/i }).check();
  const downloadPromise = page.waitForEvent('download');
  await page.getByRole('button', { name: /Issue masked W-4 copy/i }).click();
  const download = await downloadPromise;
  expect(download.suggestedFilename()).toContain('masked.pdf');
});

test('direct load of /assisted-w4 leaves zero PostHog storage or cookie keys and sends zero telemetry requests', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 844 });
  let telemetryRequests = 0;
  await page.route(/^https?:\/\/[^/]*posthog\.com/i, (route) => {
    telemetryRequests += 1;
    return route.abort();
  });

  await page.goto('/assisted-w4');
  await expect(page.getByRole('heading', { name: 'Session ended' })).toBeVisible();

  const persistence = await page.evaluate(() => ({
    localKeys: Object.keys(localStorage).filter((k) => k.startsWith('ph_') || k.includes('cp_anon')),
    sessionKeys: Object.keys(sessionStorage).filter((k) => k.startsWith('ph_') || k.includes('cp_anon')),
    cookies: document.cookie,
  }));
  expect(persistence.localKeys).toEqual([]);
  expect(persistence.sessionKeys).toEqual([]);
  expect(persistence.cookies).not.toMatch(/ph_|cp_anon_v2/);
  expect(telemetryRequests).toBe(0);
});
