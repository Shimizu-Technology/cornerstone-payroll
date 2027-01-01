import { expect, test } from '@playwright/test';
import { openPart } from './helpers/operating-profile';

const companyId = 1;
const employeeId = 42;
const guamToday = '2026-11-30';

for (const width of [390, 1280]) {
  test(`staff publishes policy v2, checks compliance report, and configures credential types at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 850 });

    const policies = [
      {
        id: 10,
        title: 'Employee Handbook',
        owner_party: 'client',
        audience_rule: { scope: 'all_active' },
        ack_due_days: 14,
        status: 'active',
        archived_at: null,
        latest_version: {
          id: 101, version_number: 1, version_label: 'v1', effective_on: '2026-11-01',
          summary: 'Initial handbook', master_copy_location: 'Manager binder, tab 1',
          published_at: '2026-11-01T00:00:00Z', published_by_name: 'Example Admin',
          requires_reacknowledgment: true, acknowledged_count: 1, covered_count: 2, pending_count: 1,
        },
        versions: [
          {
            id: 101, version_number: 1, version_label: 'v1', effective_on: '2026-11-01',
            summary: 'Initial handbook', master_copy_location: 'Manager binder, tab 1',
            published_at: '2026-11-01T00:00:00Z', published_by_name: 'Example Admin',
            requires_reacknowledgment: true, acknowledged_count: 1, covered_count: 2, pending_count: 1,
          },
        ],
      },
    ];

    const credTypes = [
      {
        id: 20,
        name: 'DPHSS Ordinary Health Certificate',
        category: 'health_certificate',
        owner_party: 'client',
        applies_to: { scope: 'assigned_only' },
        reminder_days: [30, 7, 0],
        renewal_note: 'Ordinary DPHSS certificates run one year from application.',
        status: 'active',
        archived_at: null,
        counts: { current: 1, expiring_soon: 1, expired: 0, total_active: 2 },
      },
    ];

    const activeCredentials = [
      {
        id: 301, employee_id: employeeId, employee_name: 'Alex Rivera', employee_status: 'active',
        company_credential_type_id: 20, credential_type_name: 'DPHSS Ordinary Health Certificate',
        owner_party: 'client', issued_on: '2025-12-08', expires_on: '2026-12-08',
        days_until_expiry: 8, derived_status: 'expiring_soon', verified_at: '2025-12-09T02:00:00Z',
      },
    ];

    await page.route('**/api/v1/**', async route => {
      const request = route.request();
      const path = new URL(request.url()).pathname;
      if (path.endsWith('/auth/me')) {
        return route.fulfill({
          json: {
            user: {
              id: 2, email: 'staff@example.test', name: 'Example Admin', role: 'org_admin',
              organization_id: 1, company_id: companyId,
              capabilities: ['payroll_operations', 'manage_organization', 'manage_client_configuration'],
              company_capabilities: { [companyId]: ['manage_client_configuration'] },
            },
          },
        });
      }
      if (path.endsWith('/companies')) {
        return route.fulfill({
          json: {
            companies: [{ id: companyId, name: 'Example Client', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
            current_company_id: companyId, can_switch_company: false,
          },
        });
      }
      if (path.endsWith('/admin/policies')) {
        return route.fulfill({
          json: { turned_off_at: null, active: true, can_manage: true, guam_today: guamToday, policies },
        });
      }
      if (path.endsWith('/admin/policies/10/versions') && request.method() === 'POST') {
        const input = request.postDataJSON();
        const v2 = {
          id: 102, version_number: 2, version_label: input.version_label, effective_on: input.effective_on,
          summary: input.summary, master_copy_location: input.master_copy_location,
          published_at: '2026-11-30T00:00:00Z', published_by_name: 'Example Admin',
          requires_reacknowledgment: input.requires_reacknowledgment, acknowledged_count: 0, covered_count: 2, pending_count: 2,
        };
        policies[0] = { ...policies[0], latest_version: v2, versions: [v2, ...policies[0].versions] };
        return route.fulfill({ status: 201, json: policies[0] });
      }
      if (path.endsWith('/admin/policies/10')) {
        return route.fulfill({
          json: {
            turned_off_at: null, active: true, can_manage: true,
            policy: policies[0], selected_version_id: policies[0].latest_version.id, status_only: false,
            acknowledgments_report: [
              { employee_id: employeeId, employee_name: 'Alex Rivera', employee_status: 'active', in_current_audience: true, status: 'pending', acknowledged_on: null, method: null },
            ],
          },
        });
      }
      if (path.endsWith('/admin/credential_types')) {
        if (request.method() === 'POST') {
          const input = request.postDataJSON();
          const created = {
            id: 21, name: input.name, category: input.category, owner_party: input.owner_party,
            applies_to: input.applies_to, reminder_days: input.reminder_days, renewal_note: input.renewal_note,
            status: 'active', archived_at: null, counts: { current: 0, expiring_soon: 0, expired: 0, total_active: 0 },
          };
          credTypes.push(created);
          return route.fulfill({ status: 201, json: created });
        }
        return route.fulfill({
          json: {
            turned_off_at: null, active: true, can_manage: true, guam_today: guamToday,
            summary: { current: 1, expiring_soon: 1, expired: 0, total_active: 2 },
            credential_types: credTypes, credentials: activeCredentials,
          },
        });
      }
      return route.fulfill({ json: { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
    });

    await page.goto(`/companies/${companyId}/policies`);
    await expect(page.getByRole('heading', { name: 'Employee Handbook' })).toBeVisible();
    await page.getByRole('button', { name: 'Publish new version' }).click();
    await page.getByLabel('Summary of changes').fill('Updated break and attendance section');
    await page.getByRole('button', { name: 'Publish version' }).click();
    await expect(page.getByText('Published v2 for Employee Handbook.')).toBeVisible();
    await page.getByRole('button', { name: 'Compliance report' }).click();
    await expect(page.getByText('Alex Rivera')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);

    await page.goto(`/companies/${companyId}/credentials`);
    await expect(page.getByText('DPHSS Ordinary Health Certificate').first()).toBeVisible();
    await expect(page.getByText('Expiring soon').first()).toBeVisible();
    await page.getByRole('button', { name: 'Add credential type' }).click();
    await page.getByLabel('Credential type name').fill('Food Safety Manager Certificate');
    await page.getByRole('button', { name: 'Save credential type' }).click();
    await expect(page.getByText('Added Food Safety Manager Certificate.')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  });

  test(`client manager records paper sign-off and renews a credential on employee profile at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 850 });

    let employeePolicies = {
      turned_off_at: null,
      active: true,
      guam_today: guamToday,
      policies: [
        {
          id: 10, title: 'Employee Handbook', owner_party: 'client', status: 'active',
          status_only: false, writable: true,
          latest_version: {
            id: 101, version_number: 1, version_label: 'v1', effective_on: '2026-11-01',
            summary: 'Workplace standards', master_copy_location: 'Manager binder',
            published_at: '2026-11-01T00:00:00Z', requires_reacknowledgment: true,
          },
          current_acknowledgment: null,
          acknowledgments: [],
        },
        {
          id: 11, title: 'Cornerstone Conduct Policy', owner_party: 'cornerstone', status: 'active',
          status_only: true, writable: false,
          latest_version: {
            id: 111, version_number: 1, version_label: 'v1', effective_on: '2026-11-01',
            published_at: '2026-11-01T00:00:00Z', requires_reacknowledgment: true,
          },
          current_acknowledgment: null,
          acknowledgments: [],
        },
      ],
    };

    let employeeCredentials = {
      turned_off_at: null,
      active: true,
      guam_today: guamToday,
      credential_types: [
        {
          id: 20, name: 'DPHSS Health Certificate', category: 'health_certificate',
          owner_party: 'client', reminder_days: [30, 7, 0], renewal_note: null, writable: true,
        },
      ],
      linkable_documents: [
        { id: 99, title: 'Health Cert Copy', file_name: 'cert.pdf', category: 'misc', scan_status: 'clean' },
      ],
      credentials: [
        {
          id: 301, company_credential_type_id: 20, credential_type_name: 'DPHSS Health Certificate',
          category: 'health_certificate', owner_party: 'client', renewal_note: null,
          issued_on: '2025-12-08', expires_on: '2026-12-08', days_until_expiry: 8,
          state: 'active', derived_status: 'expiring_soon', identifier_last4: '4821',
          verified_at: null, verified_by_name: null, recorded_by_name: 'Example Manager',
          replaces_credential_id: null, replaced_by_credential_id: null,
          status_only: false, writable: true, can_waive: false, paper_location: 'Kitchen binder',
        },
      ],
    };

    await page.route('**/api/v1/**', async route => {
      const request = route.request();
      const path = new URL(request.url()).pathname;
      if (path.endsWith('/auth/me')) {
        return route.fulfill({
          json: {
            user: {
              id: 5, email: 'manager@example.test', name: 'Example Manager', role: 'client',
              organization_id: 1, company_id: companyId, capabilities: [], company_capabilities: {},
            },
          },
        });
      }
      if (path.endsWith('/companies')) {
        return route.fulfill({
          json: {
            companies: [{ id: companyId, name: 'Example Client', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
            current_company_id: companyId, can_switch_company: false,
          },
        });
      }
      if (path.endsWith(`/client/employees/${employeeId}`)) {
        return route.fulfill({
          json: {
            data: {
              id: employeeId, company_id: companyId, first_name: 'Alex', last_name: 'Rivera',
              full_name: 'Alex Rivera', status: 'active', employment_type: 'hourly',
              pay_frequency: 'biweekly', pay_rate: 15, hire_date: '2025-01-10',
              email: 'alex@example.test', contact_revision: 'rev-1',
            },
          },
        });
      }
      if (path.includes('/pay_stubs')) {
        return route.fulfill({ json: { pay_stubs: [] } });
      }
      if (path.includes('/employee_app')) {
        return route.fulfill({ json: { data: { enabled: false, status: 'not_invited' } } });
      }
      if (path.endsWith(`/client/employees/${employeeId}/hr_tasks`)) {
        return route.fulfill({ json: { turned_off_at: null, tasks: [] } });
      }
      if (path.endsWith(`/client/employees/${employeeId}/policies`)) {
        return route.fulfill({ json: employeePolicies });
      }
      if (path.endsWith(`/client/employees/${employeeId}/policy_acknowledgments`) && request.method() === 'POST') {
        const input = request.postDataJSON();
        const ack = {
          id: 501, company_policy_version_id: input.company_policy_version_id, version_label: 'v1',
          method: 'paper_recorded', acknowledged_on: input.acknowledged_on,
          paper_location: input.paper_location, recorded_by_name: 'Example Manager', note: input.note ?? null,
        };
        employeePolicies = {
          ...employeePolicies,
          policies: employeePolicies.policies.map(pol => pol.id === 10
            ? { ...pol, writable: false, current_acknowledgment: ack, acknowledgments: [ack] }
            : pol),
        };
        return route.fulfill({ status: 201, json: ack });
      }
      if (path.endsWith(`/client/employees/${employeeId}/credentials`)) {
        if (request.method() === 'POST') {
          const input = request.postDataJSON();
          const renewed = {
            id: 302, company_credential_type_id: 20, credential_type_name: 'DPHSS Health Certificate',
            category: 'health_certificate', owner_party: 'client', renewal_note: null,
            issued_on: input.issued_on, expires_on: input.expires_on, days_until_expiry: 365,
            state: 'active', derived_status: 'current', identifier_last4: input.identifier_last4 ?? null,
            verified_at: null, verified_by_name: null, recorded_by_name: 'Example Manager',
            replaces_credential_id: input.replaces_credential_id, replaced_by_credential_id: null,
            status_only: false, writable: true, can_waive: false, paper_location: input.paper_location,
            client_document: input.client_document_id ? { id: 99, title: 'Health Cert Copy', file_name: 'cert.pdf', scan_status: 'clean' } : null,
          };
          employeeCredentials = {
            ...employeeCredentials,
            credentials: [
              renewed,
              { ...employeeCredentials.credentials[0], state: 'replaced', derived_status: 'replaced', writable: false, replaced_by_credential_id: 302 },
            ],
          };
          return route.fulfill({ status: 201, json: renewed });
        }
        return route.fulfill({ json: employeeCredentials });
      }
      return route.fulfill({ json: { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
    });

    await page.goto(`/companies/${companyId}/employees/${employeeId}/overview`);
    await expect(page.getByText('Policies & paper acknowledgments')).toBeVisible();
    await expect(page.getByText('Cornerstone Conduct Policy')).toBeVisible();
    await expect(page.getByRole('button', { name: /Cornerstone Conduct Policy/ })).toHaveCount(0);

    await page.getByRole('button', { name: 'Record paper sign-off for Employee Handbook' }).click();
    await page.getByLabel('Where the signed paper is kept').fill('Front office HR binder');
    await page.getByRole('button', { name: 'Save paper acknowledgment' }).click();
    await expect(page.getByText('Acknowledged', { exact: true })).toBeVisible();

    await page.getByRole('button', { name: 'Renew DPHSS Health Certificate' }).click();
    await page.getByLabel('Printed expiration date (optional)').fill('2027-11-30');
    await page.getByLabel('Where the paper copy is kept').fill('Kitchen binder');
    await page.getByRole('button', { name: 'Save renewal' }).click();
    await expect(page.getByText('Current', { exact: true })).toBeVisible();
    await expect(page.getByText('Replaced', { exact: true })).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  });

  test(`pre-activation credential setup unlocks turn-on and unsaved new-policy form warns on navigation and reload at ${width}px`, async ({ page }) => {
    await page.setViewportSize({ width, height: 850 });

    const credTypes: Array<{
      id: number;
      name: string;
      category: string;
      owner_party: string;
      applies_to: { scope: string };
      reminder_days: number[];
      renewal_note: string | null;
      status: string;
      archived_at: string | null;
      counts: { current: number; expiring_soon: number; expired: number; total_active: number };
    }> = [];
    let credentialsOn = false;

    const moduleStatus = () => ({
      practice_copy: false,
      guam_today: guamToday,
      modules: [
        {
          key: 'hr.checklists', label: 'Staff checklists', on: true, latest_id: 1,
          parent_label: null, parent_on: true, required_checks: {}, activation_blocker: null,
          missed_notifications: 0, history: [{ id: 1, on: true, at: '2026-11-30T00:00:00Z', by: 'Example Admin' }],
        },
        {
          key: 'hr.policies', label: 'Policies', on: false, latest_id: null,
          parent_label: 'Staff checklists', parent_on: true, required_checks: {}, activation_blocker: null,
          missed_notifications: 0, history: [],
        },
        {
          key: 'hr.credentials', label: 'Credentials', on: credentialsOn, latest_id: credentialsOn ? 2 : null,
          parent_label: 'Staff checklists', parent_on: true, required_checks: {},
          activation_blocker: credTypes.length === 0 ? 'Add at least one active credential type before turning on Credentials.' : null,
          missed_notifications: 0,
          history: credentialsOn
            ? [{ id: 2, on: true, at: '2026-11-30T01:00:00Z', by: 'Example Admin', checks: [{ key: 'credential_type', label: 'At least one active credential type defined', result: `1 active type: ${credTypes[0].name}` }] }]
            : [],
        },
      ],
    });

    await page.route('**/api/v1/**', async route => {
      const request = route.request();
      const path = new URL(request.url()).pathname;
      if (path.endsWith('/auth/me')) {
        return route.fulfill({
          json: {
            user: {
              id: 2, email: 'staff@example.test', name: 'Example Admin', role: 'org_admin',
              organization_id: 1, company_id: companyId,
              capabilities: ['payroll_operations', 'manage_organization', 'manage_client_configuration'],
              company_capabilities: { [companyId]: ['manage_client_configuration'] },
            },
          },
        });
      }
      if (path.endsWith('/companies')) {
        return route.fulfill({
          json: {
            companies: [{ id: companyId, name: 'Example Client', pay_frequency: 'biweekly', active: true, payroll_environment: 'live' }],
            current_company_id: companyId, can_switch_company: false,
          },
        });
      }
      if (path.endsWith('/operating_profile')) {
        return route.fulfill({
          json: {
            as_of: guamToday, client_name: 'Example Client', lock_version: 0,
            available_effective_dates: [], effective: { effective_on: guamToday, options: {}, persisted: false },
            history: [], catalog: [], editable_keys: [], locked_keys: [], offering_presets: {}, connected_source_active: false,
          },
        });
      }
      if (path.endsWith('/module_switches')) {
        if (request.method() === 'PATCH') {
          const input = request.postDataJSON();
          if (input.key === 'hr.credentials' && input.on) {
            if (credTypes.length === 0) {
              return route.fulfill({ status: 422, json: { error: 'Add at least one active credential type before turning on Credentials.' } });
            }
            credentialsOn = true;
          }
        }
        return route.fulfill({ json: moduleStatus() });
      }
      if (path.endsWith('/admin/credential_types')) {
        if (request.method() === 'POST') {
          const input = request.postDataJSON();
          const created = {
            id: 21, name: input.name, category: input.category, owner_party: input.owner_party,
            applies_to: input.applies_to, reminder_days: input.reminder_days, renewal_note: input.renewal_note ?? null,
            status: 'active', archived_at: null, counts: { current: 0, expiring_soon: 0, expired: 0, total_active: 0 },
          };
          credTypes.push(created);
          return route.fulfill({ status: 201, json: created });
        }
        return route.fulfill({
          json: {
            turned_off_at: null, active: credentialsOn, never_activated: !credentialsOn, can_manage: true, guam_today: guamToday,
            summary: { current: 0, expiring_soon: 0, expired: 0, total_active: 0 },
            credential_types: credTypes, credentials: [],
          },
        });
      }
      if (path.endsWith('/admin/policies')) {
        return route.fulfill({
          json: {
            turned_off_at: null, active: false, never_activated: true, can_manage: true, guam_today: guamToday, policies: [],
          },
        });
      }
      return route.fulfill({ json: { data: [], meta: { current_page: 1, total_pages: 1, total_count: 0 } } });
    });

    // 1. Modules shows Credentials blocked with zero types and exposes pre-activation setup links.
    await page.goto(`/companies/${companyId}/operating-profile`);
    await openPart(page, 'Modules');
    await expect(page.getByText('Add at least one active credential type before turning on Credentials.')).toBeVisible();
    await expect(page.getByRole('button', { name: 'Turn on Credentials' })).toHaveCount(0);
    await page.getByRole('link', { name: 'Set up credential types (not active yet)' }).click();

    // 2. Credential setup page clearly states "not active yet" and lets admin add a type before activation.
    await expect(page.getByText('Credentials are not active yet.')).toBeVisible();
    await page.getByRole('button', { name: 'Add credential type' }).click();
    await page.getByLabel('Credential type name').fill('DPHSS Ordinary Health Certificate');
    await page.getByRole('button', { name: 'Save credential type' }).click();
    await expect(page.getByText('Added DPHSS Ordinary Health Certificate.')).toBeVisible();
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);

    // 3. Returning to Modules unlocks Credentials turn-on without any typed attestation box.
    await page.getByRole('link', { name: 'Open client modules' }).click();
    await page.getByRole('button', { name: 'Turn on Credentials' }).click();
    await page.getByRole('button', { name: 'Confirm turn on' }).click();
    await expect(page.getByText('Credentials turned on.')).toBeVisible();

    // 4. Policies setup screen is available before activation and guards unsaved new-policy edits on navigation and reload.
    await page.getByRole('link', { name: 'Set up policies (not active yet)' }).click();
    await expect(page.getByText('Policies are not active yet.')).toBeVisible();
    await page.getByRole('button', { name: 'Add policy' }).click();
    await page.getByLabel('Policy title').fill('Unsaved Safety Handbook');
    await page.getByLabel('Where the master policy copy is kept').fill('Front office binder');
    await page.getByLabel('Summary').fill('Draft summary before reload');

    let inAppConfirmMessage = '';
    page.once('dialog', async dialog => {
      inAppConfirmMessage = dialog.message();
      await dialog.dismiss();
    });
    await page.getByRole('link', { name: 'Open client modules' }).click();
    expect(inAppConfirmMessage).toContain('unsaved policy changes');
    await expect(page.getByLabel('Policy title')).toHaveValue('Unsaved Safety Handbook');

    const beforeUnloadBlocked = await page.evaluate(() => !window.dispatchEvent(new Event('beforeunload', { cancelable: true })));
    expect(beforeUnloadBlocked).toBe(true);
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(width);
  });
}
