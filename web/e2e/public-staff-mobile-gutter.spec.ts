import { expect, test, type Page } from '@playwright/test';

async function mockStaffRoutes(page: Page) {
  await page.route('**/api/v1/**', async (route) => {
    const url = new URL(route.request().url());
    const pathname = url.pathname;
    let body: unknown = { data: [] };

    if (pathname.endsWith('/auth/me')) {
      body = {
        user: {
          id: 1,
          email: 'owner@example.test',
          name: 'Review Owner',
          role: 'super_admin',
          organization_id: 1,
          company_id: 14,
          capabilities: [
            'payroll_operations',
            'manage_organization',
            'manage_client_configuration',
            'manage_client_administration',
          ],
        },
      };
    } else if (pathname.endsWith('/companies')) {
      body = {
        companies: [
          {
            id: 14,
            name: 'Harbor Finch Kitchen',
            active: true,
            demo: true,
            pay_frequency: 'biweekly',
            active_employees: 6,
            total_employees: 6,
            payroll_environment: 'live',
            client_capabilities: ['manage_client_configuration', 'manage_client_administration'],
          },
        ],
        current_company_id: 14,
        can_switch_company: false,
      };
    } else if (pathname.endsWith('/admin/timekeeping_location_rules')) {
      body = {
        company_id: 14,
        can_manage: true,
        place_search_available: true,
        radius_bounds: { min_meters: 30, max_meters: 2000, default_meters: 150 },
        policy: { enforcement: 'off', unavailable_action: 'flag', updated_at: null, updated_by_name: null },
        sites: [{ id: '1', name: 'Main Kitchen', code: 'MK', status: 'active', pin: null }],
      };
    } else if (pathname.endsWith('/admin/timekeeping_roles_access')) {
      body = {
        company: { id: 14, name: 'Harbor Finch Kitchen' },
        self_review: {
          key: 'blocked',
          label: 'Blocked',
          description: 'Nobody can approve their own shifts.',
        },
        roles: [
          {
            key: 'employee',
            name: 'Employee',
            scope: 'Own shifts only',
            can: ['Clock in and out'],
            cannot: ['Approve shifts'],
          },
        ],
        viewer: {
          role: 'firm_administrator',
          review_groups: [],
          employee_view_available: false,
        },
      };
    } else if (pathname.endsWith('/admin/timekeeping_reviews')) {
      body = {
        company_id: 14,
        timezone: 'Pacific/Guam',
        workweek_starts_on_weekday: 0,
        assigned_review_groups: [],
        summary: {
          total_shifts: 0,
          pending_count: 0,
          approved_count: 0,
          denied_count: 0,
          needs_correction_count: 0,
          exceptions_count: 0,
          overtime_flagged_count: 0,
        },
        shifts: [],
        cutoff_controls_enabled: false,
        can_correct_locked_time: true,
        pagination: { next_cursor: null },
      };
    } else if (pathname.endsWith('/admin/timekeeping_period_locks')) {
      body = {
        company_id: 14,
        timezone: 'Pacific/Guam',
        can_lock: true,
        can_unlock: true,
        locks: [],
      };
    } else if (pathname.endsWith('/admin/timekeeping_workforce_exports')) {
      body = {
        company: { id: 14, name: 'Harbor Finch Kitchen', demo: true },
        scope: {
          from_date: '2026-12-01',
          to_date: '2026-12-14',
          review_groups: [],
          unassigned_included: true,
          employee_id: null,
          timezone: 'Pacific/Guam',
        },
        audience: 'staff',
        formats: [
          { key: 'hours_summary_pdf', label: 'Hours summary' },
          { key: 'timesheet_pdf', label: 'Signable timesheets' },
          { key: 'detailed_csv', label: 'Detailed shifts' },
          { key: 'summary_csv', label: 'Summary by worker' },
        ],
        review_group_options: [],
        pay_periods: [],
        rows: [],
        open_shifts: [],
        workers: [],
        totals: {
          shift_count: 0,
          denied_shift_count: 0,
          worked_seconds: 0,
          regular_seconds: 0,
          overtime_seconds: 0,
          paid_break_seconds: 0,
          unpaid_break_seconds: 0,
          approved_seconds: 0,
          pending_seconds: 0,
          needs_correction_seconds: 0,
          denied_seconds: 0,
          worked_hours: '0.00',
          regular_hours: '0.00',
          overtime_hours: '0.00',
          paid_break_hours: '0.00',
          unpaid_break_hours: '0.00',
          approved_hours: '0.00',
          pending_hours: '0.00',
          needs_correction_hours: '0.00',
          denied_hours: '0.00',
        },
        notes: [],
        reference: 'EXP-20261214',
        generated_at: '2026-12-10T00:00:00Z',
      };
    } else if (pathname.endsWith('/admin/timekeeping_activity_history')) {
      body = {
        company_id: 14,
        timezone: 'Pacific/Guam',
        audience: 'staff',
        filters: { categories: [], review_groups: [], actors: [], workers: [] },
        events: [],
        pagination: { next_cursor: null },
      };
    } else if (pathname.endsWith('/admin/payroll_go_live')) {
      body = {
        data: null,
        source_companies: [],
        historical_imports: [],
        eligible_pay_periods: [],
        permissions: {
          can_preview_setup: false,
          can_apply_setup: false,
          can_record_parallel: false,
          can_review_company_setup: false,
          can_sign_technical: false,
          can_sign_operations: false,
        },
        acknowledgements: { apply_setup: 'CONFIRM', technical: 'CONFIRM', operations: 'CONFIRM' },
      };
    } else if (pathname.endsWith('/admin/w4_reviews') || pathname.endsWith('/admin/w9_reviews')) {
      body = { data: [] };
    }

    await route.fulfill({ contentType: 'application/json', body: JSON.stringify(body) });
  });
}

const ROUTES: Array<{ path: string; heading: RegExp; checkLink?: string }> = [
  { path: '/companies/14/timekeeping-location-rules', heading: /^Site location rules$/ },
  { path: '/companies/14/timekeeping-roles-access', heading: /^Timekeeping access$/ },
  { path: '/companies/14/timekeeping-review', heading: /^Review shifts$/ },
  { path: '/companies/14/timekeeping-review?tab=report', heading: /^Review shifts$/ },
  { path: '/companies/14/timekeeping-workforce-exports', heading: /^Hours exports$/ },
  { path: '/companies/14/timekeeping-activity-history', heading: /Activity/i },
  { path: '/companies/14/payroll-go-live', heading: /^Go-live checklist$/ },
  { path: '/companies/14/employees/w4-reviews', heading: /^W-4s to review$/, checkLink: 'Back to Employees' },
  { path: '/companies/14/employees/w9-reviews', heading: /^W-9s to review$/, checkLink: 'Back to Employees' },
];

for (const vp of [{ width: 375, height: 667 }, { width: 390, height: 844 }]) {
  test(`staff pages keep side gutter and zero horizontal overflow at ${vp.width}x${vp.height}`, async ({ page }) => {
    await page.setViewportSize(vp);
    await mockStaffRoutes(page);

    for (const item of ROUTES) {
      await page.goto(item.path);
      const heading = page.getByRole('heading', { level: 1, name: item.heading });
      await expect(heading, `${item.path} heading`).toBeVisible();

      const hBox = await heading.boundingBox();
      expect(hBox, `${item.path} heading box`).not.toBeNull();
      expect(hBox!.x, `${item.path} h1 left gutter`).toBeGreaterThanOrEqual(15);

      if (item.checkLink) {
        const link = page.getByRole('link', { name: item.checkLink });
        await expect(link).toBeVisible();
        const lBox = await link.boundingBox();
        expect(lBox, `${item.path} link box`).not.toBeNull();
        expect(lBox!.x, `${item.path} body content left gutter`).toBeGreaterThanOrEqual(15);
      }

      const scrollWidth = await page.evaluate(() => document.documentElement.scrollWidth);
      expect(scrollWidth, `${item.path} horizontal overflow`).toBeLessThanOrEqual(vp.width);
    }
  });
}
