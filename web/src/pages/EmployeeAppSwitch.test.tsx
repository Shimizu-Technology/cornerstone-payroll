// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import type { EmployeeAppSwitchState, ReadinessCheck } from '@/services/employee-app-switch-api';
import { EmployeeAppSwitch } from './EmployeeAppSwitch';

const mocks = vi.hoisted(() => ({
  isSuperAdmin: true,
  get: vi.fn(),
  send: vi.fn(),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 7, role: 'org_admin' }, isSuperAdmin: mocks.isSuperAdmin, isLoading: false, hasCapability: () => true }),
}));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeOrganizationName: 'Tasa Bookkeeping',
    activeCompany: { id: 6, name: 'Example Grill' } as unknown as CompanyListItem,
    activeCompanyId: 6,
    loading: false,
  }),
}));
vi.mock('@/lib/useOptionalStepUpRequest', () => ({
  useOptionalStepUpRequest: () => mocks.send,
}));
vi.mock('@clerk/react/errors', () => ({ isReverificationCancelledError: () => false }));
vi.mock('@/services/employee-app-switch-api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/employee-app-switch-api')>()),
  employeeAppSwitchApi: { get: mocks.get },
}));

const passed = (key: string, name: string): ReadinessCheck => ({ key, name, status: 'passed', detail: null });

function state(overrides: Partial<EmployeeAppSwitchState> = {}, checks?: ReadinessCheck[]): EmployeeAppSwitchState {
  const platform = checks ?? [
    passed('company', 'This is a live client or a demo company'),
    passed('mfa', 'Two-step sign-in is required (REQUIRE_MFA=true with the two-step claim)'),
    { key: 'rls_guard', name: 'The employee service refuses any database read without a company (RLS guard in raise mode)', status: 'failed',
      detail: "The employee service's guard is set to log, not raise." },
    passed('rls_database', 'The database enforces company separation (row-level security on)'),
  ];
  const blocked = platform.filter((check) => check.status === 'failed').map((check) => check.key);
  return {
    company: { id: 6, name: 'Example Grill', demo: false, live: true, subdomain_slug: 'example-grill' },
    switches: [
      { key: 'employee_portal_enabled', label: 'Employee app', description: 'Employees can sign up.', on: false, open_today: false, feature: false, blocked_by: blocked },
      { key: 'employee_portal.features.stubs', label: 'Pay stubs', description: 'Employees can view stubs.', on: false, open_today: false, feature: true, blocked_by: blocked },
    ],
    stays_off: [{ key: 'employee_portal.features.bank_requests', label: 'Bank account changes', description: 'Stays off.' }],
    readiness: {
      checked_at: '2026-11-25T01:00:00Z',
      checks: platform,
      counsel_checks: {
        terms: passed('terms', 'Employee App Terms and Privacy Notice wording is approved by counsel'),
        consent: passed('consent', 'Electronic delivery consent wording is approved by counsel'),
      },
      switch_checks: {},
      observed: { reported: true, fresh: true, verified: true, observed_at: '2026-11-25T00:59:00Z', revision: 'abc', rls_guard_mode: 'log',
        rls_runtime_role_verified: true, rls_kill_switch_bypass: false, dependencies_healthy: true, answered_health_check: true,
        health_check_configured: true },
      database: { phase: 'shadow', enforced: false, kill_switch_bypass: false, enforced_tables: 0, protected_tables: 120 },
      early_access: null,
    },
    early_access: { name: 'Demo early access before database enforcement', can_set: false, max_days: 30, max_companies: 2, demo_companies: [], windows: [] },
    ...overrides,
  };
}

function json(status: number, body: unknown) {
  return { ok: status < 400, status, json: async () => body } as Response;
}

function renderPage() {
  return render(<MemoryRouter><EmployeeAppSwitch /></MemoryRouter>);
}

describe('EmployeeAppSwitch', () => {
  beforeEach(() => {
    mocks.isSuperAdmin = true;
    mocks.get.mockReset();
    mocks.send.mockReset();
  });
  afterEach(cleanup);

  it('shows W-4 demo approvals and the MFA refusal to an organization admin', async () => {
    mocks.isSuperAdmin = false;
    const fixture = state();
    fixture.readiness.w4_checks = [
      { ...passed('counsel_text', 'Self-service signing text'), detail: 'Demo approval uses draft wording.' },
      { ...passed('drt_answer', 'Guam DRT answer or in-house position'), detail: 'Demo approval for synthetic workers.' },
      { key: 'w4_mfa', name: 'W-4 MFA', status: 'failed', detail: 'Online W-4 signing requires two-step sign-in.' },
    ];
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();
    expect(await screen.findByText('Demo approval uses draft wording.')).toBeTruthy();
    expect(screen.getByText('Demo approval for synthetic workers.')).toBeTruthy();
    expect(screen.getByText('Online W-4 signing requires two-step sign-in.')).toBeTruthy();
  });

  it('explains that the company web address needs setting up, and says whether invites use it yet', async () => {
    const host = 'example-grill.shimizu-technology.com';
    const setup = `Shimizu Technology also has to set up ${host} before employees can use it. Let Shimizu Technology know when you turn this on. They'll confirm when it's live, usually within a business day. Until then, invites and sign-up codes can't go out.`;
    const subdomainRow = { key: 'subdomain_enabled', label: 'Company web address', description: "The company's own web address opens its employee app.", on: false, open_today: false, feature: false, blocked_by: [] };
    const off = state();
    off.company = { ...off.company, subdomain_host: host, subdomain_ready: null };
    off.switches.push(subdomainRow);
    mocks.get.mockResolvedValue({ data: off });
    renderPage();
    expect(await screen.findByText(setup)).toBeTruthy();
    await userEvent.click(within(screen.getByText('Company web address').closest('li') as HTMLElement).getByRole('button', { name: 'Turn on' }));
    expect(screen.getByRole('dialog').textContent).toContain(setup);
    expect(screen.getByRole('dialog').textContent).not.toContain('This takes effect today');
    cleanup();

    const waiting = state();
    waiting.company = { ...waiting.company, subdomain_host: host, subdomain_ready: false };
    waiting.switches.push({ ...subdomainRow, on: true, open_today: true });
    mocks.get.mockResolvedValue({ data: waiting });
    renderPage();
    expect(await screen.findByText('Not live yet')).toBeTruthy();
    const notLive = screen.getByText((_text, node) => node?.tagName === 'P' && node.textContent!.startsWith(`${host} doesn't open the employee app yet, so invites and sign-up codes can't go out.`));
    expect(within(notLive).getByRole('link', { name: 'Email Shimizu Technology about this' }).getAttribute('href')).toMatch(/^mailto:support@shimizu-technology\.com\?/);
    expect(screen.queryByText(setup)).toBeNull();
    cleanup();

    const live = state();
    live.company = { ...live.company, subdomain_host: host, subdomain_ready: true };
    live.switches.push({ ...subdomainRow, on: true, open_today: true });
    mocks.get.mockResolvedValue({ data: live });
    renderPage();
    expect((await screen.findByText(`Live. Invites and sign-up codes use ${host}.`)).closest('[role="status"]')).toBeTruthy();
    expect(screen.queryByText('Not live yet')).toBeNull();
  });

  it('shows unfinished checks for a feature that is off as not needed, and keeps the app ready', async () => {
    const fixture = state({}, [passed('company', 'This is a live client or a demo company')]);
    fixture.switches.push(
      { key: 'employee_portal.features.delivery_consent', label: 'Electronic delivery consent', description: 'Consent.', on: false, open_today: false, feature: true, blocked_by: ['consent'] },
      { key: 'employee_portal.features.w4_requests', label: 'Self-service Form W-4', description: 'Sign a new W-4.', on: false, open_today: false, feature: true, blocked_by: ['w4_digital'] },
    );
    fixture.readiness.counsel_checks.consent = { key: 'consent', name: 'Consent wording', status: 'failed', detail: 'No consent wording is loaded for pay statement and W-2GU.' };
    fixture.readiness.w4_checks = [
      { key: 'w4_digital', name: 'Digital W-4', status: 'failed', detail: 'Turn on Digital W-4 for this company in Modules.' },
      { key: 'counsel_text', name: 'Signing text', status: 'failed', detail: 'No final Form W-4 edition is available for 2026.' },
      { key: 'drt_answer', name: 'Guam DRT answer or in-house position', status: 'failed', detail: 'The employee API has not confirmed a recorded Guam DRT answer or in-house position.' },
      { key: 'w4_mfa', name: 'Two-step', status: 'failed', detail: 'Online W-4 signing requires two-step sign-in. Enable REQUIRE_MFA on both services.' },
    ];
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();

    expect(await screen.findByRole('heading', { name: 'Ready to turn on' })).toBeTruthy();
    const w4 = screen.getByText('Digital W-4').closest('li') as HTMLElement;
    expect(within(w4).getByText('Not needed')).toBeTruthy();
    expect(within(w4).getByText('To use it later, turn on Digital W-4 for this company in Modules first.')).toBeTruthy();
    expect(screen.queryByText('Digital W-4 is on')).toBeNull();
    expect(within(w4).getByText('Not needed while Self-service Form W-4 is off.')).toBeTruthy();
    expect(within(w4).queryByText('Not ready')).toBeNull();
    expect(within(w4).queryByText(/does this/)).toBeNull();
    for (const [name, note] of [
      ['Self-service signing text', 'No final Form W-4 edition is available for 2026.'],
      ['Guam DRT answer or in-house position', 'To use it later, your firm records the Guam DRT answer or the in-house position first.'],
      ['Two-step sign-in for self-service W-4', 'To use it later, Shimizu Technology turns on two-step sign-in first.'],
      ['Electronic delivery consent wording', 'To use it later, Shimizu Technology adds the approved consent wording first.'],
    ]) expect(within(screen.getByText(name).closest('li') as HTMLElement).getByText(note)).toBeTruthy();
    expect(document.body.textContent).not.toContain('REQUIRE_MFA');
    const consent = screen.getByText('Electronic delivery consent wording').closest('li') as HTMLElement;
    expect(within(consent).getByText('Not needed while Electronic delivery consent is off.')).toBeTruthy();
    expect(screen.queryByText('Not ready')).toBeNull();
  });

  it('never says Guam DRT answered when only an in-house position is recorded', async () => {
    const fixture = state({}, [passed('company', 'This is a live client or a demo company')]);
    const detail = 'In-house position (DRT not confirmed), recorded on both APIs. Guam DRT has not answered; review continues in parallel.';
    fixture.readiness.w4_checks = [{ ...passed('drt_answer', 'Guam DRT answer or in-house position'), detail }];
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();
    const row = (await screen.findByText('Guam DRT answer or in-house position is recorded')).closest('li') as HTMLElement;
    expect(within(row).getByText('Passed')).toBeTruthy();
    expect(within(row).getByText(detail)).toBeTruthy();
    expect(screen.queryByText('Guam DRT answer is recorded')).toBeNull();
  });

  // The switch names a check exactly as its checklist row does, whichever check is left.
  it.each([
    ['employee_portal.features.delivery_consent', 'Electronic delivery consent', 'consent', 'Electronic delivery consent wording'],
    ['employee_portal.features.w4_requests', 'Self-service Form W-4', 'counsel_text', 'Self-service signing text'],
    ['employee_portal.features.w4_requests', 'Self-service Form W-4', 'drt_answer', 'Guam DRT answer or in-house position'],
    ['employee_portal.features.w4_requests', 'Self-service Form W-4', 'w4_mfa', 'Two-step sign-in for self-service W-4'],
  ])('names the one unfinished check for %s the way the checklist does (%s, %s)', async (key, label, checkKey, title) => {
    const fixture = state({}, [passed('company', 'This is a live client or a demo company')]);
    fixture.switches[0].on = true;
    fixture.switches.push(
      { key: 'employee_portal.features.tax_forms', label: 'Tax forms', description: 'View tax forms.', on: true, open_today: true, feature: true, blocked_by: [] },
      { key, label, description: 'Optional.', on: false, open_today: false, feature: true, blocked_by: [checkKey] },
    );
    const check = { key: checkKey, name: checkKey, status: 'failed' as const, detail: 'Server detail.' };
    if (checkKey === 'consent') fixture.readiness.counsel_checks.consent = check;
    else fixture.readiness.w4_checks = [check];
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();

    expect(await screen.findByText(`Not needed for this client. To use it later, finish 1 check (${title}) under Everything Payroll checks below.`)).toBeTruthy();
    expect(within(screen.getByText(title).closest('li') as HTMLElement).getByText('Not needed')).toBeTruthy();
    const row = screen.getByText(label, { selector: 'p.font-semibold' }).closest('li') as HTMLElement;
    expect(row.textContent).not.toMatch(/is ready|is recorded/);
  });

  it('says an off feature held back only by its own checks is not needed, not an error', async () => {
    const fixture = state({}, [passed('company', 'This is a live client or a demo company')]);
    fixture.switches[0].on = true;
    fixture.switches.push(
      { key: 'employee_portal.features.tax_forms', label: 'Tax forms', description: 'View tax forms.', on: true, open_today: true, feature: true, blocked_by: [] },
      { key: 'employee_portal.features.w4_requests', label: 'Self-service Form W-4', description: 'Sign a new W-4.', on: false, open_today: false, feature: true, blocked_by: ['w4_digital'] },
    );
    fixture.readiness.w4_checks = [{ key: 'w4_digital', name: 'Digital W-4', status: 'failed', detail: null }];
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();

    const row = (await screen.findByText('Self-service Form W-4', { selector: 'p' })).closest('li') as HTMLElement;
    expect(within(row).getByText('Not needed for this client. To use it later, turn on Digital W-4 in Modules first. It\'s off now.')).toBeTruthy();
    expect(within(row).queryByText(/Can't turn on yet/)).toBeNull();
    expect((within(row).getByRole('button', { name: 'Turn on' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('still says an off feature can’t turn on when a check outside it holds it back', async () => {
    const fixture = state({}, [passed('company', 'This is a live client or a demo company')]);
    fixture.switches[0].on = true;
    fixture.switches.push(
      { key: 'employee_portal.features.tax_forms', label: 'Tax forms', description: 'View tax forms.', on: true, open_today: true, feature: true, blocked_by: [] },
      { key: 'employee_portal.features.w4_requests', label: 'Self-service Form W-4', description: 'Sign a new W-4.', on: false, open_today: false, feature: true, blocked_by: ['w4_digital', 'company'] },
    );
    fixture.readiness.w4_checks = [{ key: 'w4_digital', name: 'Digital W-4', status: 'failed', detail: null }];
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();

    const row = (await screen.findByText('Self-service Form W-4', { selector: 'p' })).closest('li') as HTMLElement;
    expect(within(row).getByText(/Can't turn on yet: 2 checks to finish/)).toBeTruthy();
    expect(within(row).queryByText(/Not needed for this client/)).toBeNull();
  });

  it('keeps an unfinished check as Not ready while its feature is on', async () => {
    const fixture = state({}, [passed('company', 'This is a live client or a demo company')]);
    fixture.switches[0].on = true;
    fixture.switches.push(
      { key: 'employee_portal.features.w4_requests', label: 'Self-service Form W-4', description: 'Sign a new W-4.', on: true, open_today: false, feature: true, blocked_by: [] },
    );
    fixture.readiness.w4_checks = [{ key: 'w4_digital', name: 'Digital W-4', status: 'failed', detail: null }];
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();

    const w4 = (await screen.findByText('Digital W-4 is off', { selector: 'p' })).closest('li') as HTMLElement;
    expect(within(w4).getByText('Not ready')).toBeTruthy();
    expect(within(w4).getByText('Tasa Bookkeeping does this')).toBeTruthy();
    expect(within(w4).getByRole('link', { name: 'Turn on Digital W-4 in Modules' }).getAttribute('href')).toBe('/companies/6/operating-profile#company-modules');
    expect(w4.closest('details')!.open).toBe(true);
    expect(screen.getByText(/1 check needs attention/)).toBeTruthy();
  });

  it('warns that switching off Tax forms also switches off self-service W-4', async () => {
    const fixture = state();
    fixture.switches[0].on = true;
    fixture.switches.push(
      { key: 'employee_portal.features.tax_forms', label: 'Tax forms', description: 'View tax forms.', on: true, open_today: true, feature: true, blocked_by: [] },
      { key: 'employee_portal.features.w4_requests', label: 'Self-service Form W-4', description: 'Sign a new W-4.', on: true, open_today: true, feature: true, blocked_by: [] },
    );
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();
    const taxForms = (await screen.findByText('Tax forms', { exact: true })).closest('li') as HTMLLIElement;
    await userEvent.click(within(taxForms).getByRole('button', { name: 'Turn off' }));
    const dialog = await screen.findByRole('dialog', { name: 'Turn off Tax forms' });
    expect(within(dialog).getByText(/This also turns off: Self-service Form W-4/)).toBeTruthy();
  });

  it('names each failing check and keeps turn-on disabled while it fails', async () => {
    mocks.get.mockResolvedValue({ data: state() });
    renderPage();

    expect(await screen.findByText('Everything Payroll checks')).toBeTruthy();
    expect(screen.getByText("The employee service's guard is set to log, not raise.")).toBeTruthy();
    const row = screen.getByText('Employee app', { selector: 'p' }).closest('li') as HTMLElement;
    expect(within(row).getByText(/Can't turn on yet: 1 check to finish \(The employee app's privacy protection isn't on yet\)/)).toBeTruthy();
    expect((within(row).getByRole('button', { name: 'Turn on' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText('Locked off')).toBeTruthy();
    // Observed guard and database state are shown separately.
    expect(screen.getByText('Log only')).toBeTruthy();
    expect(screen.getByText('Shadow (policies installed, not enforced)')).toBeTruthy();
  });

  it('shows two-step sign-in as not required yet while MFA is off, without blocking turn-on', async () => {
    const detail = "Two-step sign-in isn't required yet; it will be turned on for everyone before real employees use the app.";
    mocks.get.mockResolvedValue({ data: state({}, [
      passed('company', 'This is a live client or a demo company'),
      { key: 'mfa', name: 'Two-step sign-in is required (REQUIRE_MFA=true with the two-step claim)', status: 'waived', detail },
      passed('rls_database', 'The database enforces company separation (row-level security on)'),
    ]) });
    renderPage();

    const check = (await screen.findByText(detail)).closest('li') as HTMLElement;
    expect(within(check).getByText('Not required yet')).toBeTruthy();
    expect(screen.queryByText('Waived for demo')).toBeNull();
    const row = screen.getByText('Employee app', { selector: 'p' }).closest('li') as HTMLElement;
    expect((within(row).getByRole('button', { name: 'Turn on' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('puts the switch first, folds the checks away and offers no button for parts that wait on the app', async () => {
    mocks.get.mockResolvedValue({ data: state() });
    renderPage();

    const app = (await screen.findByText('Employee app', { selector: 'p' })).closest('li') as HTMLElement;
    const checks = screen.getByText('Everything Payroll checks').closest('details') as HTMLDetailsElement;
    expect(app.compareDocumentPosition(checks) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(checks.open).toBe(false);
    expect(checks.textContent).toContain('5 of 6 passed, 1 to fix.');
    const stubs = screen.getByText('Pay stubs', { selector: 'p' }).closest('li') as HTMLElement;
    expect(within(stubs).queryByRole('button')).toBeNull();
    expect(screen.getByText('Turn on the employee app first. Then choose the parts employees can use.')).toBeTruthy();
  });

  it('splits what the firm does from one email that asks Shimizu Technology for the rest', async () => {
    mocks.get.mockResolvedValue({ data: state({}, [
      { key: 'company', name: 'Active', status: 'failed', detail: null },
      { key: 'subdomain', name: 'Company address', status: 'failed', detail: null },
      { key: 'rls_guard', name: 'Company isolation', status: 'failed', detail: null },
    ]) });
    renderPage();

    const summary = await screen.findByRole('region', { name: 'Not ready yet: 3 things to fix' });
    expect(within(summary).getByRole('heading', { name: 'Tasa Bookkeeping does this' }).parentElement!.textContent).toContain("This isn't an active client or a demo company");
    expect(summary.textContent).not.toMatch(/Ask the firm admin/);
    const ask = within(summary).getAllByRole('link');
    expect(ask).toHaveLength(1);
    expect(ask[0].textContent).toBe('Ask Shimizu Technology to finish this');
    const href = decodeURIComponent(ask[0].getAttribute('href')!);
    expect(href).toContain('mailto:support@shimizu-technology.com?subject=Employee app setup for Example Grill');
    expect(href).toContain("- The company's web address isn't set yet\n- The employee app's privacy protection isn't on yet");
  });

  it('still shows how to ask Shimizu Technology once the app is on, and for a part that is off', async () => {
    mocks.isSuperAdmin = false;
    const fixture = state({}, [passed('company', 'Active'), { key: 'rls_guard', name: 'Company isolation', status: 'failed', detail: null }]);
    fixture.switches[0] = { ...fixture.switches[0], on: true, blocked_by: [] };
    fixture.switches.push({ key: 'employee_portal.features.delivery_consent', label: 'Electronic delivery', description: 'Agree to get forms online.', on: false, open_today: false, feature: true, blocked_by: ['consent'] });
    fixture.readiness.counsel_checks.consent = { key: 'consent', name: 'Consent wording', status: 'failed', detail: null };
    mocks.get.mockResolvedValue({ data: fixture });
    renderPage();

    const summary = await screen.findByRole('region', { name: 'The employee app is on' });
    const ask = within(summary).getByRole('link', { name: 'Ask Shimizu Technology to finish this' });
    expect(decodeURIComponent(ask.getAttribute('href')!)).toContain("- The employee app's privacy protection isn't on yet\n");
    expect(decodeURIComponent(ask.getAttribute('href')!)).not.toContain('consent wording');

    for (const [title, subject] of [["The employee app's privacy protection isn't on yet", "privacy protection isn't on yet"], ['Electronic delivery consent wording', 'Electronic delivery consent wording']]) {
      const row = screen.getAllByText(title, { selector: 'p' })[0].closest('li') as HTMLElement;
      const href = within(row).getByRole('link', { name: 'Email Shimizu Technology about this' }).getAttribute('href')!;
      expect(decodeURIComponent(href)).toContain(subject);
    }
  });

  it('turns a part off with a reason, without needing the checks', async () => {
    const on = state();
    on.switches[0] = { ...on.switches[0], on: true, open_today: true };
    mocks.get.mockResolvedValue({ data: on });
    const after = state();
    mocks.send.mockResolvedValue(json(200, { data: after }));
    renderPage();

    const row = (await screen.findByText('Employee app', { selector: 'p' })).closest('li') as HTMLElement;
    await userEvent.click(within(row).getByRole('button', { name: 'Turn off' }));
    const dialog = await screen.findByRole('dialog');
    const confirm = within(dialog).getByRole('button', { name: 'Turn off' }) as HTMLButtonElement;
    expect(confirm.disabled).toBe(true);
    await userEvent.type(within(dialog).getByLabelText('Reason'), 'Pause the pilot');
    await userEvent.click(confirm);

    await waitFor(() => expect(screen.getByText('Employee app is off.')).toBeTruthy());
    expect(mocks.send).toHaveBeenCalledWith({ method: 'PATCH', suffix: '', body: { changes: { employee_portal_enabled: false }, reason: 'Pause the pilot' } });
  });

  it.each([true, false])('shows turn-on blockers with diagnostics limited to super admins (super admin: %s)', async (isSuperAdmin) => {
    mocks.isSuperAdmin = isSuperAdmin;
    const technicalDetail = 'Internal employee-service health check timed out.';
    const plainDetail = 'Finish the employee app terms first.';
    const ready = state({}, [passed('company', 'This is a live client or a demo company')]);
    mocks.get.mockResolvedValue({ data: ready });
    mocks.send.mockResolvedValue(json(422, {
      error: 'Not ready to turn on yet. Fix the failing checks first.', code: 'not_ready',
      failing_checks: [
        { key: 'employee_service', name: 'The employee service is running and healthy', status: 'failed', detail: technicalDetail },
        { key: 'terms', name: 'Employee app terms', status: 'failed', detail: plainDetail },
      ],
    }));
    renderPage();

    const row = (await screen.findByText('Employee app', { selector: 'p' })).closest('li') as HTMLElement;
    await userEvent.click(within(row).getByRole('button', { name: 'Turn on' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Reason'), 'Pilot week 1');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Turn on' }));

    expect(await within(dialog).findByText(/The employee service is running and healthy/)).toBeTruthy();
    expect(dialog.textContent).toContain(plainDetail);
    if (isSuperAdmin) {
      expect(dialog.textContent).toContain(technicalDetail);
    } else {
      expect(dialog.textContent).not.toContain(technicalDetail);
    }
    expect(within(dialog).getByText('Not ready to turn on yet. Fix the failing checks first.')).toBeTruthy();
  });

  it.each([
    [403, { clerk_error: { type: 'forbidden', reason: 'reverification-error' } }, "This change needs a fresh sign-in check, and it wasn't completed. Choose the change again and confirm it's you when asked. Nothing was changed."],
    [401, null, 'Your sign-in has ended. Sign in again, then make the change. Nothing was changed.'],
    [502, null, "Payroll couldn't confirm whether the change was saved. Choose Check again (or refresh the page) to see the current state before trying again."],
    [504, { status: 'timeout' }, "Payroll couldn't confirm whether the change was saved. Choose Check again (or refresh the page) to see the current state before trying again."],
  ])('says why a %i refusal with no message of its own failed', async (status, body, message) => {
    mocks.get.mockResolvedValue({ data: state({}, [passed('company', 'This is a live client or a demo company')]) });
    mocks.send.mockResolvedValue(json(status, body));
    renderPage();

    const row = (await screen.findByText('Employee app', { selector: 'p' })).closest('li') as HTMLElement;
    await userEvent.click(within(row).getByRole('button', { name: 'Turn on' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Reason'), 'Pilot week 1');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Turn on' }));

    expect(await within(dialog).findByText(message)).toBeTruthy();
    expect(within(dialog).queryByText(/^Could not save the change\.?$/)).toBeNull();
    // Only refusals made before the write may promise that nothing changed.
    if (status >= 500) expect(within(dialog).queryByText(/Nothing was changed/)).toBeNull();
  });

  it('shows demo early access and the kill switch only for a demo company', async () => {
    const demo = state({
      company: { id: 6, name: 'Harbor Finch Kitchen', demo: true, live: false, subdomain_slug: 'harborfinch' },
      early_access: { name: 'Demo early access before database enforcement', can_set: true, max_days: 30, max_companies: 2,
        demo_companies: [{ id: 6, name: 'Harbor Finch Kitchen' }], windows: [] },
    });
    mocks.get.mockResolvedValue({ data: demo });
    mocks.send.mockResolvedValue(json(200, { data: demo }));
    renderPage();

    expect(await screen.findByText('Demo early access before database enforcement')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Set early access' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Stop demo employee access' }));
    const dialog = await screen.findByRole('dialog');
    await userEvent.type(within(dialog).getByLabelText('Reason'), 'Leak suspected');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Stop demo access' }));
    await waitFor(() => expect(mocks.send).toHaveBeenCalledWith({ method: 'POST', suffix: '/demo_stop', body: { reason: 'Leak suspected' } }));
    expect(await screen.findByText('Demo employee access stopped.')).toBeTruthy();
  });

  it('lets only the owner set or extend early access', async () => {
    const demo = state({
      company: { id: 6, name: 'Harbor Finch Kitchen', demo: true, live: false, subdomain_slug: 'harborfinch' },
      early_access: { name: 'Demo early access before database enforcement', can_set: false, max_days: 30, max_companies: 2,
        demo_companies: [{ id: 6, name: 'Harbor Finch Kitchen' }], windows: [] },
    });
    mocks.get.mockResolvedValue({ data: demo });
    renderPage();

    expect(await screen.findByText('Only the owner (a super admin) can set or extend early access.')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Set early access' })).toBeNull();
  });

  it('hides demo tools for a real company', async () => {
    mocks.get.mockResolvedValue({ data: state() });
    renderPage();
    await screen.findByText('Everything Payroll checks');
    expect(screen.queryByText('Stop all demo employee access')).toBeNull();
  });

  it('leads with a plain summary and keeps plain diagnostic details for super admins', async () => {
    mocks.get.mockResolvedValue({ data: state({}, [
      passed('company', 'This is a live client or a demo company'),
      { key: 'subdomain', name: "The company's web address (subdomain) is set", status: 'failed', detail: "Set this company's subdomain on its employee app settings first." },
      { key: 'mfa', name: 'Two-step sign-in is required (REQUIRE_MFA=true with the two-step claim)', status: 'failed',
        detail: "Payroll isn't requiring two-step sign-in with recorded evidence of the claim yet." },
    ]) });
    renderPage();

    const summary = (await screen.findByRole('heading', { name: 'Not ready yet: 2 things to fix' })).closest('section') as HTMLElement;
    expect(within(summary).getByText('Two-step sign-in is off')).toBeTruthy();
    expect(within(summary).getByRole('heading', { name: 'Shimizu Technology does this' })).toBeTruthy();

    // The checks' setting names are tucked away.
    const mfa = screen.getByText('Two-step sign-in is off', { selector: 'p' }).closest('li') as HTMLElement;
    const technical = within(mfa).getByText('Technical details').closest('details') as HTMLDetailsElement;
    expect(technical.open).toBe(false);
    expect(within(technical).queryByText(/REQUIRE_MFA/)).toBeNull();
    expect(within(technical).getByText(/recorded evidence of the claim/)).toBeTruthy();
    expect(screen.getByText(/Can't turn on yet: 2 checks to finish\./)).toBeTruthy();
  });

  it('says ready to turn on once nothing blocks the employee app', async () => {
    mocks.get.mockResolvedValue({ data: state({}, [passed('company', 'This is a live client or a demo company')]) });
    renderPage();

    expect(await screen.findByRole('heading', { name: 'Ready to turn on' })).toBeTruthy();
    expect(screen.queryByText(/does this/)).toBeNull();
  });

  it('says the database check is waived when demo early access permits turning on', async () => {
    mocks.get.mockResolvedValue({ data: state({}, [
      passed('company', 'This is a live client or a demo company'),
      passed('rls_guard', 'The employee service refuses any database read without a company (RLS guard in raise mode)'),
      { key: 'rls_database', name: 'The database enforces company separation (row-level security on)', status: 'waived',
        detail: 'Waived for this demo company under early access.' },
    ]) });
    renderPage();

    const summary = (await screen.findByRole('heading', { name: 'Ready to turn on' })).closest('section') as HTMLElement;
    expect(within(summary).getByText('Ready to turn on under demo early access (database check waived). Turn it on under Switches below.')).toBeTruthy();
    expect(within(summary).queryByText(/Every check .* passes/)).toBeNull();
  });

  it('describes the two-step sign-in waiver without calling a live company a demo', async () => {
    mocks.get.mockResolvedValue({ data: state({}, [
      passed('company', 'This is a live client or a demo company'),
      { key: 'mfa', name: 'Two-step sign-in is required', status: 'waived', detail: "Two-step sign-in isn't required yet." },
    ]) });
    renderPage();

    const summary = (await screen.findByRole('heading', { name: 'Ready to turn on' })).closest('section') as HTMLElement;
    expect(within(summary).getByText("Every other check the employee app needs passes. Two-step sign-in isn't required yet. Turn it on under Switches below.")).toBeTruthy();
    expect(within(summary).queryByText(/demo early access/)).toBeNull();
  });

  it('names both waivers for a demo under early access', async () => {
    mocks.get.mockResolvedValue({ data: state({}, [
      passed('company', 'This is a live client or a demo company'),
      { key: 'mfa', name: 'Two-step sign-in is required', status: 'waived', detail: "Two-step sign-in isn't required yet." },
      { key: 'rls_database', name: 'The database enforces company separation (row-level security on)', status: 'waived',
        detail: 'Waived for this demo company under early access.' },
    ]) });
    renderPage();

    const summary = (await screen.findByRole('heading', { name: 'Ready to turn on' })).closest('section') as HTMLElement;
    expect(within(summary).getByText("Ready to turn on under demo early access (database check waived). Two-step sign-in isn't required yet. Turn it on under Switches below.")).toBeTruthy();
  });

  it('lists the blocker the server names even when every listed check passed', async () => {
    const data = state({}, [passed('company', 'This is a live client or a demo company')]);
    data.switches = data.switches.map((row) => ({ ...row, blocked_by: ['terms'] }));
    mocks.get.mockResolvedValue({ data });
    renderPage();

    const summary = (await screen.findByRole('heading', { name: 'Not ready yet: 1 thing to fix' })).closest('section') as HTMLElement;
    expect(within(summary).getByText('Finish these, then come back and turn on the employee app.')).toBeTruthy();
    expect(within(summary).getByText("The employee app terms and privacy notice aren't ready yet")).toBeTruthy();
    expect(within(summary).getByRole('link', { name: 'Ask Shimizu Technology to finish this' })).toBeTruthy();
    expect(within(summary).queryByText(/passes/)).toBeNull();
  });
});
