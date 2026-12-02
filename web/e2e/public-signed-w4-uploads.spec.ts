import { expect, test } from '@playwright/test';

const companyId = 1;
const employeeId = 42;

const employeePayload = {
  data: {
    id: employeeId,
    company_id: companyId,
    first_name: 'Taylor',
    last_name: 'Synthetic',
    employment_type: 'hourly',
    pay_rate: 22.5,
    pay_frequency: 'biweekly',
    filing_status: 'single',
    allowances: 0,
    additional_withholding: 0,
    w4_dependent_credit: 0,
    w4_step2_multiple_jobs: false,
    w4_step4a_other_income: 0,
    w4_step4b_deductions: 0,
    w4_form_version: 2026,
    w4_effective_on: '2026-02-01',
    w4_signed_on: '2026-01-20',
    w4_source_reference: 'Client office: HR binder B',
    hire_date: '2025-01-01',
    status: 'active',
    department: { id: 1, name: 'Operations' },
    wage_rates: [],
    default_payroll_adjustments: [],
    default_custom_earnings: [],
    w4_elections: [
      {
        id: 102,
        source: 'paper',
        effective_on: '2026-02-01',
        w4_form_version: 2026,
        filing_status: 'single',
        withholding_exempt: false,
        exempt_tax_year: null,
        nonresident_alien: false,
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        w4_step4a_other_income: 0,
        w4_step4b_deductions: 0,
        additional_withholding: 0,
        w4_signed_on: '2026-01-20',
        received_on: '2026-01-21',
        w4_source_reference: 'Client office: HR binder B',
      },
    ],
  },
};

function w4SummaryPayload(signedUploadsEnabled: boolean, audience: 'staff' | 'client' = 'staff') {
  return {
    data: {
      applicable: true,
      audience,
      as_of_pay_date: '2026-06-15',
      guam_today: '2026-06-15',
      default_pay_date: '2026-06-15',
      default_pay_date_source: 'today',
      default_pay_date_label: 'Today',
      signed_form_uploads_enabled: signedUploadsEnabled,
      company: { id: companyId, name: 'Harbor Synthetic Co' },
      employee: {
        id: employeeId,
        full_name: 'Taylor Synthetic',
        status: 'active',
        employment_type: 'hourly',
        hire_date: '2025-01-01',
        department_name: 'Operations',
        ssn_last_four: '1234',
        ssn_masked: '***-**-1234',
      },
      effective_election: {
        id: 102,
        effective_on: '2026-02-01',
        in_effect_for_pay_date: true,
        used_by_payroll: false,
        status_for_pay_date: 'active',
        filing_status: 'single',
        w4_form_version: 2026,
        w4_signed_on: '2026-01-20',
        received_on: '2026-01-21',
        receipt_method: 'paper',
        withholding_exempt: false,
        exempt_tax_year: null,
        nonresident_alien: false,
        signed_by_label: 'Employee (on paper)',
        w4_step2_multiple_jobs: false,
        w4_dependent_credit: 0,
        w4_step4a_other_income: 0,
        w4_step4b_deductions: 0,
        additional_withholding: 0,
        allowances: 0,
        source: 'paper',
        source_label: 'Paper W-4',
        w4_source_reference: 'Client office: HR binder B',
        reason: '2026 paper W-4',
        created_at: '2026-01-21T02:00:00Z',
        entered_by_name: 'Example Staff',
        approved_by_name: null,
        approved_at: null,
        approval_status: 'staff_recorded',
        approval_status_label: 'Entered by Cornerstone staff',
        exempt_claim: {
          claimed: false,
          exempt_year: null,
          renewal_year: null,
          renewal_due_on: null,
          renewal_status: 'none',
          notice: null,
        },
        completeness_hints: [],
      },
      upcoming_election: null,
      elections: [
        {
          id: 102,
          effective_on: '2026-02-01',
          in_effect_for_pay_date: true,
          used_by_payroll: false,
          status_for_pay_date: 'active',
          filing_status: 'single',
          w4_form_version: 2026,
          w4_signed_on: '2026-01-20',
          received_on: '2026-01-21',
          receipt_method: 'paper',
          withholding_exempt: false,
          exempt_tax_year: null,
          nonresident_alien: false,
          signed_by_label: 'Employee (on paper)',
          w4_step2_multiple_jobs: false,
          w4_dependent_credit: 0,
          w4_step4a_other_income: 0,
          w4_step4b_deductions: 0,
          additional_withholding: 0,
          allowances: 0,
          source: 'paper',
          source_label: 'Paper W-4',
          w4_source_reference: 'Client office: HR binder B',
          reason: '2026 paper W-4',
          created_at: '2026-01-21T02:00:00Z',
          entered_by_name: 'Example Staff',
          approved_by_name: null,
          approved_at: null,
          approval_status: 'staff_recorded',
          approval_status_label: 'Entered by Cornerstone staff',
          exempt_claim: {
            claimed: false,
            exempt_year: null,
            renewal_year: null,
            renewal_due_on: null,
            renewal_status: 'none',
            notice: null,
          },
          completeness_hints: [],
        },
      ],
      payroll_usage: {
        has_payroll_item: false,
        pay_period_id: null,
        pay_period_status: null,
        payroll_item_id: null,
        used_election_id: null,
        current_history_election_id: 102,
        differs_from_current_history: false,
        summary_label: null,
        warning: null,
      },
      exempt_renewal: {
        flagged: false,
        election_id: null,
        exempt_year: null,
        renewal_year: null,
        renewal_due_on: null,
        status: 'none',
        paper_only: true,
        notice: null,
      },
      completeness_hints: [],
      linked_documents: [],
      withholding_requirement: null,
    },
  };
}

for (const width of [390, 1280]) {
  test(`signed paper W-4 upload, legibility confirmation, duplicate handling, and download work at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 844 });
    let uploaded = false;
    let downloadRequests = 0;

    await page.route('**/api/v1/**', async (route) => {
      const request = route.request();
      const path = new URL(request.url()).pathname;

      if (path.endsWith('/auth/me')) {
        await route.fulfill({
          json: {
            user: {
              id: 2,
              email: 'staff@example.test',
              name: 'Example Staff',
              role: 'org_admin',
              organization_id: 1,
              company_id: companyId,
              capabilities: ['payroll_operations', 'manage_i9_verification'],
              company_capabilities: { [companyId]: ['payroll_operations', 'manage_i9_verification'] },
            },
          },
        });
        return;
      }

      if (path.endsWith('/companies')) {
        await route.fulfill({
          json: {
            companies: [
              {
                id: companyId,
                name: 'Harbor Synthetic Co',
                pay_frequency: 'biweekly',
                active: true,
                payroll_environment: 'live',
                w4_summary_enabled: true,
                w4_digital_enabled: true,
                signed_form_uploads_enabled: true,
                w4_signed_form_uploads_enabled: true,
              },
            ],
            current_company_id: companyId,
            can_switch_company: false,
          },
        });
        return;
      }

      if (path.endsWith(`/admin/employees/${employeeId}`)) {
        await route.fulfill({ json: employeePayload });
        return;
      }

      if (path.endsWith(`/admin/employees/${employeeId}/w4_summary`)) {
        await route.fulfill({ json: w4SummaryPayload(true) });
        return;
      }

      if (path.endsWith(`/admin/employees/${employeeId}/signed_form_uploads`) && request.method() === 'GET') {
        await route.fulfill({
          json: {
            data: [],
            meta: {
              can_upload: true,
              can_download: true,
              paper_retention_notice: 'Uploaded scans are supplemental copies only.',
            },
          },
        });
        return;
      }

      if (path.endsWith(`/admin/employees/${employeeId}/signed_form_uploads`) && request.method() === 'POST') {
        if (uploaded) {
          await route.fulfill({
            status: 409,
            json: {
              error: 'This exact file has already been uploaded for this form record.',
              code: 'duplicate_upload',
            },
          });
          return;
        }
        uploaded = true;
        await route.fulfill({
          status: 201,
          json: {
            data: {
              id: 701,
              form_kind: 'w4',
              employee_id: employeeId,
              employee_w4_election_id: 102,
              employee_i9_record_id: null,
              replaces_upload_id: null,
              replaced_by_upload_id: null,
              received_on: '2026-01-21',
              form_year: 2026,
              legibility_confirmed_at: '2026-06-15T02:00:00Z',
              original_filename: 'taylor-signed-w4-2026.pdf',
              content_type: 'application/pdf',
              byte_size: 45,
              sha256: 'a'.repeat(64),
              scan_status: 'not_scanned',
              notes: 'HR binder copy',
              uploaded_by_name: 'Example Staff',
              election_effective_on: '2026-02-01',
              election_source: 'paper',
              can_download: true,
              retention_guidance: 'Supplemental copy only. Keep the signed paper Form W-4.',
              created_at: '2026-06-15T02:00:00Z',
            },
          },
        });
        return;
      }

      if (path.endsWith(`/admin/employees/${employeeId}/signed_form_uploads/701/download`)) {
        downloadRequests += 1;
        await route.fulfill({
          status: 200,
          headers: {
            'Content-Type': 'application/pdf',
            'Content-Disposition': 'attachment; filename="taylor-signed-w4-2026.pdf"',
            'Cache-Control': 'private, no-store',
            'X-Content-Type-Options': 'nosniff',
          },
          body: Buffer.from('%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n'),
        });
        return;
      }

      await route.fulfill({ json: { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
    });

    await page.goto(`/companies/${companyId}/employees/${employeeId}/pay-setup`);

    const uploadsRegion = page.getByRole('region', { name: 'Uploaded signed paper W-4 copies' });
    await expect(uploadsRegion).toBeVisible();
    await expect(uploadsRegion.getByText(/The employer must keep the original signed paper Form W-4/i)).toBeVisible();

    const uploadButton = uploadsRegion.getByRole('button', { name: 'Upload signed copy' });
    await expect(uploadButton).toBeDisabled();

    const fileInput = uploadsRegion.getByLabel('Signed W-4 scan or PDF');
    await fileInput.setInputFiles({
      name: 'taylor-signed-w4-2026.pdf',
      mimeType: 'application/pdf',
      buffer: Buffer.from('%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n'),
    });

    // Still disabled before legibility confirmation
    await expect(uploadButton).toBeDisabled();

    await uploadsRegion.getByRole('checkbox', { name: /complete and legible/i }).check();
    await expect(uploadButton).toBeEnabled();
    await uploadButton.click();

    await expect(uploadsRegion.getByText(/Uploaded taylor-signed-w4-2026\.pdf/i)).toBeVisible();
    await expect(uploadsRegion.getByText('taylor-signed-w4-2026.pdf', { exact: true })).toBeVisible();

    // Download button calls authorized download endpoint
    await uploadsRegion.getByRole('button', { name: 'Download taylor-signed-w4-2026.pdf' }).click();
    await expect.poll(() => downloadRequests).toBe(1);

    // Duplicate upload surfaces conflict error cleanly
    await fileInput.setInputFiles({
      name: 'taylor-signed-w4-2026.pdf',
      mimeType: 'application/pdf',
      buffer: Buffer.from('%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n%%EOF\n'),
    });
    await uploadsRegion.getByRole('checkbox', { name: /complete and legible/i }).check();
    await uploadButton.click();
    await expect(uploadsRegion.getByRole('alert')).toContainText(/already been uploaded/i);

    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  });
}

test('hides signed W-4 uploads when hr.signed_form_uploads is off', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 844 });
  let uploadEndpointHit = false;

  await page.route('**/api/v1/**', async (route) => {
    const path = new URL(route.request().url()).pathname;

    if (path.endsWith('/auth/me')) {
      await route.fulfill({
        json: {
          user: {
            id: 2,
            email: 'staff@example.test',
            name: 'Example Staff',
            role: 'org_admin',
            organization_id: 1,
            company_id: companyId,
            capabilities: ['payroll_operations'],
            company_capabilities: { [companyId]: ['payroll_operations'] },
          },
        },
      });
      return;
    }

    if (path.endsWith('/companies')) {
      await route.fulfill({
        json: {
          companies: [
            {
              id: companyId,
              name: 'Harbor Synthetic Co',
              pay_frequency: 'biweekly',
              active: true,
              payroll_environment: 'live',
              w4_summary_enabled: true,
              w4_digital_enabled: true,
              signed_form_uploads_enabled: false,
            },
          ],
          current_company_id: companyId,
          can_switch_company: false,
        },
      });
      return;
    }

    if (path.endsWith(`/admin/employees/${employeeId}`)) {
      await route.fulfill({ json: employeePayload });
      return;
    }

    if (path.endsWith(`/admin/employees/${employeeId}/w4_summary`)) {
      await route.fulfill({ json: w4SummaryPayload(false) });
      return;
    }

    if (path.includes('/signed_form_uploads')) {
      uploadEndpointHit = true;
      await route.fulfill({ status: 404, json: { code: 'module_switched_off' } });
      return;
    }

    await route.fulfill({ json: { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
  });

  await page.goto(`/companies/${companyId}/employees/${employeeId}/pay-setup`);
  await expect(page.getByRole('heading', { name: 'Paper W-4 summary' })).toBeVisible();
  await expect(page.getByRole('region', { name: 'Uploaded signed paper W-4 copies' })).toHaveCount(0);
  expect(uploadEndpointHit).toBe(false);
});
