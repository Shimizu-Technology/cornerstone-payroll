import AxeBuilder from '@axe-core/playwright';
import { expect, test, type Page } from '@playwright/test';

const SYNTHETIC_ITIN = '900-70-3030';

async function checkAccessibility(page: Page) {
  await expect(page.getByRole('main')).toHaveCount(1);
  const result = await new AxeBuilder({ page }).include('main')
    .withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', 'best-practice']).analyze();
  expect(result.violations.map(({ id, nodes }) => ({ id, targets: nodes.map((node) => node.target) }))).toEqual([]);
}

for (const width of [390, 1280]) {
  test(`contractor digital W-9 e-sign flow (including W-8 redirect, ITIN, item 2 strikeout) at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const signedIn = width === 1280;
    let previewCalled = 0;
    let signCalled = 0;
    let sendCalled = 0;
    let authMeCalled = 0;

    // Signed in at 1280px (a staff browser that remembers its company, with a
    // session /auth/me would accept), signed out at 390px. The page works the
    // same either way: it runs on the link's token and never asks who is signed in.
    if (signedIn) {
      await page.addInitScript(() => localStorage.setItem('activeCompanyId', '1'));
    }
    await page.route('**/api/v1/auth/me', (route) => {
      authMeCalled += 1;
      return signedIn
        ? route.fulfill({ json: { user: {
          id: 41, name: 'Casey Synthetic', email: 'casey@example.test', role: 'portal_employee',
          organization_id: 1, company_id: 1, capabilities: [],
        } } })
        : route.fulfill({ status: 401, json: { error: 'Not signed in' } });
    });

    await page.route(/\/api\/v1\/public\/w9_invites(?:\/.*)?$/, async (route) => {
      const request = route.request();
      const path = new URL(request.url()).pathname;

      expect(request.method()).toBe('POST');
      expect(request.url()).not.toContain('tok-w9-demo');
      if (path.endsWith('/exchange')) {
        expect(request.postDataJSON()).toEqual({ token: 'tok-w9-demo' });
        return route.fulfill({ json: { data: { state: 'ready', link_session: 'w9-link-session-demo' } } });
      }
      expect(JSON.stringify(request.headers()) + (request.postData() ?? '')).not.toContain('tok-w9-demo');

      if (path.endsWith('/send_otp')) {
        sendCalled += 1;
        expect(request.headers()['x-w9-link-session']).toBe('w9-link-session-demo');
        return route.fulfill({ json: { data: { state: 'code_sent' } } });
      }

      if (path.endsWith('/verify_otp')) {
        expect(request.postDataJSON()).toMatchObject({ code: '246810' });
        return route.fulfill({
          json: {
            data: {
              session_token: 'w9-session-demo',
              verified_at: '2026-12-03T00:01:00Z',
              request: {
                company_name: 'Harbor Synthetic Co',
                demo_company: false,
                form_revision: '2024-03',
                form_label: 'Form W-9 (Rev. March 2024)',
                official_form_url: 'https://www.irs.gov/pub/irs-pdf/fw9.pdf',
                paper_alternative_notice: 'Electronic Form W-9 signing is optional. You may provide a paper Form W-9 instead.',
                ceremony: {
                  id: 7,
                  version: '2024-03-approved-1',
                  form_revision: '2024-03',
                  certification_text:
                    'Under penalties of perjury, I certify that:\n1. The number shown on this form is my correct taxpayer identification number.\n2. I am not subject to backup withholding.\n3. I am a U.S. citizen or other U.S. person.\n4. The FATCA code(s) entered on this form (if any) are correct.',
                  program_notice: 'Electronic Form W-9 signing is optional. You may provide a paper Form W-9 instead.',
                  digest: 'a'.repeat(64),
                  status: 'approved',
                },
              },
              prefill: { line1_name: 'Casey Synthetic' },
            },
          },
        });
      }

      if (path.endsWith('/step')) {
        return route.fulfill({ json: { data: { ok: true } } });
      }

      if (path.endsWith('/preview')) {
        previewCalled += 1;
        expect(request.headers()['x-w9-session-token']).toBe('w9-session-demo');
        const body = request.postDataJSON() as { w9: Record<string, unknown> };
        expect(body.w9.tin_type).toBe('itin');
        expect(body.w9.backup_withholding_item2_struck).toBe(true);
        return route.fulfill({
          json: {
            data: {
              canonical_payload: {
                form_revision: '2024-03',
                line1_name: 'Casey Synthetic',
                line2_business_name: 'Island Design Studio',
                line3a_tax_classification: 'individual_sole_proprietor',
                line3a_llc_tax_code: null,
                line3a_other_description: null,
                line3b_foreign_partners: false,
                line4_exempt_payee_code: null,
                line4_fatca_exemption_code: null,
                line5_address: '100 Marine Corps Dr',
                line6_city: 'Tamuning',
                line6_state: 'GU',
                line6_zip: '96913',
                line7_account_numbers: null,
                tin_type: 'itin',
                tin_last4: '3030',
                backup_withholding_item2_struck: true,
                us_person_certified: true,
              },
              payload_sha256: 'c'.repeat(64),
              preview_token: 'preview-synthetic',
              masked_tin: 'XXX-XX-3030',
              ceremony: {
                id: 7,
                version: '2024-03-approved-1',
                form_revision: '2024-03',
                certification_text: 'Under penalties of perjury, I certify that:',
                program_notice: 'Electronic Form W-9 signing is optional.',
                digest: 'a'.repeat(64),
                status: 'approved',
              },
            },
          },
        });
      }

      if (path.endsWith('/sign')) {
        signCalled += 1;
        expect(request.headers()['x-w9-session-token']).toBe('w9-session-demo');
        if (signCalled === 1) {
          return route.fulfill({ status: 401, json: { error: 'Verification expired', code: 'otp_verification_required' } });
        }
        expect(request.postDataJSON()).toMatchObject({
          payload_sha256: 'c'.repeat(64),
          typed_name: 'Casey Synthetic',
          preview_token: 'preview-synthetic',
          ceremony_version_id: 7,
        });
        return route.fulfill({
          status: 201,
          json: {
            data: {
              submission_id: 88,
              received_on: '2026-12-03',
              tin_type: 'itin',
              masked_tin: 'XXX-XX-3030',
              backup_withholding_item2_struck: true,
              applied_for: false,
              status: 'pending',
            },
          },
        });
      }

      return route.fulfill({ status: 404, json: { error: 'Not found' } });
    });

    await page.goto('/w9#t=tok-w9-demo');
    await expect(page.getByRole('button', { name: 'Send code' })).toBeVisible();
    expect(authMeCalled).toBe(0);
    expect(await page.evaluate(() => localStorage.getItem('activeCompanyId'))).toBe(signedIn ? '1' : null);
    expect(new URL(page.url()).hash).toBe('');
    expect(sendCalled).toBe(0);
    await expect(page.locator('body')).not.toContainText('Harbor Synthetic Co');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);

    await checkAccessibility(page);

    // Step 0: Email OTP
    await page.getByRole('button', { name: 'Send code' }).click();
    await page.getByLabel('6-digit verification code').fill('246810');
    await page.getByRole('button', { name: 'Verify code & continue' }).click();

    // Step 1: Name & Tax Classification (check LLC + Line 3b visibility, then return to individual for ITIN)
    await expect(page.getByText('Step 1: Name & Federal Tax Classification (Lines 1–4)')).toBeVisible();
    await page.getByLabel('Line 3a — Federal tax classification').selectOption('llc');
    await page.getByLabel(/LLC tax classification code/i).selectOption('P');
    await expect(page.getByText(/Line 3b:/i)).toBeVisible();
    await page.getByLabel('Line 3a — Federal tax classification').selectOption('individual_sole_proprietor');
    await page.getByRole('button', { name: 'Continue to Address & TIN' }).click();

    // Step 2: Address & Part I TIN (ITIN)
    await expect(page.getByText('Step 2: Address & Part I Taxpayer Identification Number')).toBeVisible();
    await page.getByLabel(/Line 5 — Address/).fill('100 Marine Corps Dr');
    await page.getByLabel('Line 6 — City').fill('Tamuning');
    await page.getByLabel('ZIP code').fill('96913');
    await page.getByLabel('TIN type').selectOption('itin');
    const tinInput = page.getByLabel('ITIN (9XX-XX-XXXX)');
    await expect(tinInput).toHaveAttribute('inputmode', 'numeric');
    await tinInput.fill(SYNTHETIC_ITIN);
    await page.getByRole('button', { name: 'Show taxpayer ID' }).click();
    await expect(tinInput).toHaveAttribute('type', 'text');
    await expect(tinInput).toHaveValue(SYNTHETIC_ITIN);
    await page.getByRole('button', { name: 'Hide taxpayer ID' }).click();
    await expect(tinInput).toHaveAttribute('type', 'password');
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    await page.getByRole('button', { name: 'Continue to Part II Certification' }).click();

    // Step 3: Part II Certification (W-8/8233 redirect check, then item 2 strikeout)
    await expect(page.getByLabel(/Yes — I am a U.S. citizen/i)).not.toBeChecked();
    await expect(page.getByLabel(/No — I am a foreign person or foreign entity/i)).not.toBeChecked();
    await page.getByLabel(/No — I am a foreign person or foreign entity/i).check();
    await expect(page.getByText(/Do not use Form W-9 — furnish Form W-8 or Form 8233 instead/i)).toBeVisible();
    await expect(page.getByRole('button', { name: 'Review & Sign Form W-9' })).toBeDisabled();
    await page.getByLabel(/Yes — I am a U\.S\. citizen or other U\.S\. person/i).check();
    await page.getByLabel(/I have been notified by the IRS that I am currently subject to backup withholding/i).check();
    await page.getByRole('button', { name: 'Review & Sign Form W-9' }).click();

    // Step 4: Review & Sign
    await expect(page.getByText('Review & Sign Form W-9')).toBeVisible();
    await expect(page.getByText('ITIN · XXX-XX-3030')).toBeVisible();
    await expect(page.getByText('Part II item 2 crossed out (backup withholding)')).toBeVisible();
    await expect(page.locator('body')).not.toContainText(SYNTHETIC_ITIN);

    await checkAccessibility(page);
    await page.getByLabel('Type your full legal name').fill('Casey Synthetic');
    await page.getByRole('button', { name: 'Sign Form W-9' }).click();

    await page.getByRole('button', { name: 'Verify email again' }).click();
    await page.getByRole('button', { name: 'Send code' }).click();
    await page.getByLabel('6-digit verification code').fill('246810');
    await page.getByRole('button', { name: 'Verify code & continue' }).click();
    await expect(page.getByLabel(/Yes — I am a U.S. citizen/i)).toBeChecked();
    await page.getByRole('button', { name: 'Review & Sign Form W-9' }).click();
    await expect(page.getByLabel('Type your full legal name')).toHaveValue('Casey Synthetic');
    await page.getByRole('button', { name: 'Sign Form W-9' }).click();

    // Step 5: Receipt
    await expect(page.getByText('Form W-9 received')).toBeVisible();
    await expect(page.getByText('XXX-XX-3030')).toBeVisible();
    await expect(page.locator('body')).not.toContainText(SYNTHETIC_ITIN);
    expect(previewCalled).toBe(2);
    expect(signCalled).toBe(2);
    expect(authMeCalled).toBe(0);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  });

  test(`a misdirected W-9 link stops in two steps at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    let stopped = 0;
    await page.route('**/api/v1/auth/me', (route) => route.fulfill({ status: 401, json: { error: 'Not signed in' } }));
    await page.route('**/api/v1/public/w9_invites/*', (route) => {
      const action = new URL(route.request().url()).pathname.split('/').pop();
      if (action === 'exchange' && !stopped) {
        return route.fulfill({ json: { data: { state: 'ready', link_session: 'w9-link-session-demo' } } });
      }
      if (action === 'not_meant_for_me') {
        stopped += 1;
        return route.fulfill({ json: { data: { state: 'stopped' } } });
      }
      return route.fulfill({ status: 404, json: { error: "This Form W-9 link can't be used.", code: 'link_unavailable' } });
    });

    await page.goto('/w9#t=tok-w9-demo');
    await page.getByRole('button', { name: "This wasn't meant for me" }).click();
    expect(stopped).toBe(0);
    await checkAccessibility(page);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
    await page.getByRole('button', { name: 'Confirm' }).click();
    await expect(page.getByText(/This link is stopped/)).toBeVisible();
    expect(stopped).toBe(1);
    await checkAccessibility(page);

    // A reload has no token, and the link itself no longer opens.
    await page.reload();
    await expect(page.getByText('Open the link in your email again to continue.')).toBeVisible();
    await page.goto('/w9#t=tok-w9-demo');
    await expect(page.getByRole('alert')).toContainText("This Form W-9 link can't be used.");
    await checkAccessibility(page);
  });

  test(`staff apply and invalidate a W-9 review at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    const rows = [
      {
        id: 51,
        employee_id: 201,
        employee_name: 'Casey Synthetic',
        company_name: 'Harbor Synthetic Co',
        status: 'pending' as 'pending' | 'applied' | 'applied_for_pending_tin' | 'rejected' | 'superseded',
        source: 'contractor_esigned' as const,
        received_on: '2026-12-02',
        tin_type: 'itin' as const,
        masked_tin: 'XXX-XX-3030',
        applied_for: false,
        tin_follow_up_due_on: null,
        backup_withholding_item2_struck: true,
        line1_name: 'Casey San Nicolas Jr.',
        line2_business_name: 'Island Design Studio',
        line3a_tax_classification: 'individual_sole_proprietor',
        line3a_llc_tax_code: null,
        line3b_foreign_partners: false,
        flags: ['Item 2 struck (backup withholding)'],
      },
      {
        id: 52,
        employee_id: 202,
        employee_name: 'Morgan AppliedFor',
        company_name: 'Harbor Synthetic Co',
        status: 'pending' as 'pending' | 'applied' | 'applied_for_pending_tin' | 'rejected' | 'superseded',
        source: 'contractor_esigned' as const,
        received_on: '2026-12-02',
        tin_type: 'applied_for' as const,
        masked_tin: null,
        applied_for: true,
        tin_follow_up_due_on: '2027-01-31',
        backup_withholding_item2_struck: false,
        line1_name: 'Morgan AppliedFor',
        line2_business_name: null,
        line3a_tax_classification: 'individual_sole_proprietor',
        line3a_llc_tax_code: null,
        line3b_foreign_partners: false,
        flags: ['Applied For (60-day follow-up)'],
      },
    ];

    const paper = {
      ...rows[0],
      id: 53,
      employee_id: 203,
      employee_name: 'Avery Paper',
      source: 'paper_upload',
      signed_form_upload_id: 36,
      masked_tin: null,
      backup_withholding_item2_struck: false,
      can_review: true,
      can_download_agency_copy: false,
      form: null,
      comparison: [],
      flags: [],
      paper_profile: { name: 'Avery Paper', masked_tin: '***-**-1010', address: '100 Synthetic Way, Tamuning', version: 'profile-fixture' },
    };

    let applyCount = 0;
    let invalidCount = 0;
    let releaseDecision: (() => void) | undefined;

    await page.route('**/api/v1/**', async (route) => {
      const request = route.request();
      const path = new URL(request.url()).pathname;

      if (path.endsWith('/auth/me')) {
        return route.fulfill({
          json: {
            user: {
              id: 2,
              name: 'Example Admin',
              email: 'admin@example.test',
              role: 'org_admin',
              organization_id: 1,
              company_id: 1,
              capabilities: ['payroll_operations', 'manage_client_configuration'],
              company_capabilities: { 1: ['payroll_operations', 'manage_client_configuration'] },
            },
          },
        });
      }

      if (path.endsWith('/companies')) {
        return route.fulfill({
          json: {
            companies: [{ id: 1, name: 'Harbor Synthetic Co', active: true, w9_digital_enabled: true }],
            current_company_id: 1,
            can_switch_company: false,
          },
        });
      }

      if (path.endsWith('/w9_reviews')) {
        return route.fulfill({
          json: { data: [...rows, paper].filter((item) => item.status === 'pending') },
        });
      }

      if (path.endsWith('/w9_reviews/53')) return route.fulfill({ json: { data: paper } });
      if (path.endsWith('/w9_reviews/53/apply')) {
        expect(request.postDataJSON()).toMatchObject({ profile_matches_scan: true, profile_version: 'profile-fixture' });
        paper.status = 'applied';
        return route.fulfill({ json: { data: { ...paper, can_review: false } } });
      }
      if (path.endsWith('/signed_form_uploads/36/download')) {
        return route.fulfill({
          contentType: 'image/png',
          body: Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jY2kAAAAASUVORK5CYII=', 'base64'),
        });
      }

      const match = path.match(/\/w9_reviews\/(\d+)(?:\/(apply|invalid))?$/);
      const row = rows.find((item) => item.id === Number(match?.[1]));
      if (row && match) {
        if (match[2] === 'apply') {
          expect(request.postDataJSON()).toMatchObject({
            name: { first_name: 'Casey', last_name: 'San Nicolas', name_suffix: 'JR' },
          });
          applyCount += 1;
          if (applyCount > 1) return route.fulfill({ status: 409, json: { error: 'W-9 already decided' } });
          await new Promise<void>((resolve) => { releaseDecision = resolve; });
          row.status = 'applied';
        } else if (match[2] === 'invalid') {
          invalidCount += 1;
          if (invalidCount > 1) return route.fulfill({ status: 409, json: { error: 'W-9 already decided' } });
          expect(request.postDataJSON()).toMatchObject({ reason: 'incomplete_or_illegible', note: 'Missing signature line' });
          await new Promise<void>((resolve) => { releaseDecision = resolve; });
          row.status = 'rejected';
        }
        return route.fulfill({
          json: {
            data: {
              ...row,
              can_review: row.status === 'pending',
              can_download_agency_copy: true,
              signed_form_upload_id: null,
              submission_id: row.id + 100,
              proposed_name: row.id === 51 && row.status === 'pending'
                ? { first_name: 'Casey', middle_name: null, last_name: 'Synthetic', name_suffix: null }
                : null,
              signed_at: '2026-12-02T00:00:00Z',
              typed_name: row.employee_name,
              signer_title: null,
              review_note: null,
              rejection_reason: null,
              form: {
                line1_name: row.line1_name,
                line2_business_name: row.line2_business_name,
                line3a_tax_classification: row.line3a_tax_classification,
                line3a_tax_classification_label: 'Individual / sole proprietor',
                line3a_llc_tax_code: null,
                line3a_other_description: null,
                line3b_foreign_partners: false,
                line4_exempt_payee_code: null,
                line4_fatca_exemption_code: null,
                line5_address: '100 Marine Corps Dr',
                line6_city: 'Tamuning',
                line6_state: 'GU',
                line6_zip: '96913',
                line7_account_numbers: null,
                tin_type: row.tin_type,
                masked_tin: row.masked_tin,
                backup_withholding_item2_struck: row.backup_withholding_item2_struck,
              },
              comparison: row.applied_for ? [
                { label: 'W-9 on file', before: 'Yes', after: 'No' },
                { label: 'Signed contractor tax form', before: 'Verified', after: 'Missing' },
              ] : [
                { label: 'Name (Line 1)', before: row.employee_name, after: row.line1_name },
                { label: 'TIN', before: 'On file', after: row.masked_tin || 'Applied For' },
              ],
            },
          },
        });
      }

      return route.fulfill({ json: { data: [] } });
    });

    await page.goto('/companies/1/employees/w9-reviews');
    await expect(page.getByRole('link', { name: 'Casey Synthetic' })).toBeVisible();
    await checkAccessibility(page);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);

    await page.getByRole('link', { name: 'Casey Synthetic' }).click();
    await expect(page.getByText(/Part II item 2 was crossed out by the signer/i)).toBeVisible();
    await expect(page.getByText('ITIN · XXX-XX-3030')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);

    await expect(page.getByLabel('Last name (include all parts)')).toHaveValue('Synthetic');
    await page.getByLabel('Last name (include all parts)').fill('San Nicolas');
    await page.getByLabel('Suffix').selectOption('JR');
    const applyBtn = page.getByRole('button', { name: 'Apply W-9 to contractor' });
    await applyBtn.evaluate((button) => {
      button.dispatchEvent(new MouseEvent('click', { bubbles: true }));
      button.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    });
    await expect(page.getByRole('button', { name: 'Applying…' })).toBeDisabled();
    await expect.poll(() => Boolean(releaseDecision)).toBe(true);
    releaseDecision?.();
    await expect(page.getByText('W-9 applied', { exact: true })).toBeVisible();
    expect(applyCount).toBe(1);

    await page.getByRole('link', { name: 'Back to W-9 reviews' }).click();
    await page.getByRole('link', { name: 'Morgan AppliedFor' }).click();
    await expect(page.getByText(/without a complete W-9 on file/i)).toBeVisible();
    await expect(page.getByText('The taxpayer ID and mailing address on file stay in place until a complete W-9 is applied.')).toBeVisible();
    await expect(page.getByText('Signed contractor tax form', { exact: true })).toBeVisible();

    await page.getByRole('button', { name: 'Treat as invalid' }).click();
    await page.getByLabel('Reason').selectOption('incomplete_or_illegible');
    await page.getByLabel(/Staff note/i).fill('Missing signature line');
    releaseDecision = undefined;
    await page.getByRole('button', { name: 'Confirm invalid' }).click();
    await expect.poll(() => Boolean(releaseDecision)).toBe(true);
    releaseDecision?.();
    await expect(page.getByText('W-9 marked invalid', { exact: true })).toBeVisible();
    expect(invalidCount).toBe(1);
    await page.getByRole('link', { name: 'Back to W-9 reviews' }).click();
    await page.getByRole('link', { name: 'Avery Paper' }).click();
    await expect(page.getByText('***-**-1010')).toBeVisible();
    await expect(page.getByText('100 Synthetic Way, Tamuning')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Apply W-9 to contractor' })).toBeDisabled();
    await page.getByRole('button', { name: 'Open signed paper W-9 scan' }).click();
    await expect(page.getByRole('img', { name: 'Signed paper W-9 scan' })).toBeVisible();
    await checkAccessibility(page);
    await page.getByRole('checkbox', { name: /I checked the scan/i }).check();
    await page.getByRole('button', { name: 'Apply W-9 to contractor' }).click();
    await expect(page.getByText('W-9 applied', { exact: true })).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth)).toBe(true);
  });
}
