// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { onboardingApi } from '@/services/onboarding-requests';
import { ClientEmployeeOverview } from './ClientEmployeeOverview';

const apiMocks = vi.hoisted(() => ({
  timeGet: vi.fn(), get: vi.fn(), update: vi.fn(), appGet: vi.fn(), appPost: vi.fn(), refresh: vi.fn(),
  listDocuments: vi.fn(), listRequirements: vi.fn(),
}));
const authState = vi.hoisted(() => ({ isClientViewer: false, user: { id: 41, role: 'client', client_access_level: 'manager' } }));
const companyState = vi.hoisted(() => ({
  activeCompany: { id: 1, test_workspace: true, practice_portal: true, workspace_can_write: false } as Record<string, unknown>,
}));
vi.mock('@/services/api', () => ({
  default: { get: async (path: string) => path.includes('timekeeping') || path.startsWith('/admin/') ? apiMocks.timeGet(path) : undefined },
  apiClient: { get: apiMocks.appGet, post: apiMocks.appPost },
  clientEmployeesApi: { get: apiMocks.get, update: apiMocks.update },
  clientPayStubsApi: { history: async () => ({ pay_stubs: [] }) },
  clientDocumentsApi: { list: apiMocks.listDocuments },
  clientEmployeeDocumentRequirementsApi: { list: apiMocks.listRequirements },
}));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 1, activeCompany: companyState.activeCompany, refreshCompanies: apiMocks.refresh }) }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => authState, useOptionalAuth: () => authState }));
vi.mock('@/components/documents/DocumentPreviewModal', () => ({ DocumentPreviewModal: () => null }));
vi.mock('@/components/employees/EmployeeW4SummaryPanel', () => ({
  EmployeeW4SummaryPanel: ({ audience, employeeId }: { audience: string; employeeId: number }) => (
    <div data-testid="client-w4-summary-panel">{`${audience}:${employeeId}`}</div>
  ),
}));

const dina = {
  id: 2, company_id: 1, first_name: 'Dina', last_name: 'Deposit', status: 'active',
  employment_type: 'hourly', pay_rate: 20, pay_frequency: 'biweekly', email: 'dina.old@example.net', contact_revision: 'rev-1',
  payment_delivery_method: 'direct_deposit', department: { id: 3, name: 'Operations' },
};
const readiness = {
  status: 'incomplete', rates_on: '2026-11-30', w4_on: '2026-12-04', direct_deposit_missing_bank_details: true,
  missing_keys: ['tax_form'], reason: "Can't be paid yet: W-4 missing.",
  items: [{ key: 'tax_form', label: 'W-4', complete: false, applicable: true, missing_label: 'W-4 missing' }],
};
const lifecycle = {
  own_record: false, today: '2026-11-28', former_access_years: 2, compensation_default_on: '2026-12-01',
  approved_runs: [{ start_date: '2026-11-10', end_date: '2026-11-18' }],
  last_committed_period_end: '2026-11-12',
  rehire_readiness: { ...readiness, status: 'ready', missing_keys: [], items: [] },
};
const returned = { id: 30, employee_id: 2, event_kind: 'w4_change', return_note: 'Please confirm the signed W-4 date.' };

function renderOverview(id = 2, suffix = '/overview') {
  return render(
    <MemoryRouter initialEntries={[`/companies/1/employees/${id}${suffix}`]}>
      <FeedbackProvider><Routes><Route path="/companies/:companyId/employees/:id/:tab?" element={<ClientEmployeeOverview />} /></Routes></FeedbackProvider>
    </MemoryRouter>,
  );
}

describe('ClientEmployeeOverview', () => {
  beforeEach(() => {
    authState.isClientViewer = false;
    apiMocks.refresh.mockResolvedValue(undefined);
    apiMocks.appGet.mockResolvedValue({ data: { enabled: false, status: 'not_invited' } });
    companyState.activeCompany = { id: 1, test_workspace: true, practice_portal: true, workspace_can_write: false };
  });
  afterEach(() => { cleanup(); vi.clearAllMocks(); });

  function clientManaged(employee: Record<string, unknown> = dina, viewer = false) {
    companyState.activeCompany = { id: 1, employee_lifecycle_mode: 'client_managed', client_view_only: viewer };
    apiMocks.get.mockResolvedValue({ data: { ...employee, readiness, lifecycle_edit_context: lifecycle } });
    apiMocks.appGet.mockImplementation(async (url: string) => url === '/client/verification_items'
      ? { data: [returned], meta: { total_pages: 1 } }
      : { data: { enabled: false, status: 'not_invited' } });
    return renderOverview();
  }

  // Round 3 testers: an owner opened a worker's page, saw 0 files under Documents, and hunted through pay periods for the stubs.
  it('has the worker’s pay stubs on their own tab, and points there from Overview and Documents', async () => {
    apiMocks.get.mockResolvedValue({ data: dina });
    apiMocks.listDocuments.mockResolvedValue({ data: [], meta: { total_count: 0 } });
    apiMocks.listRequirements.mockResolvedValue({ readiness: { ready_for_payroll: true, required: 0 }, data: [] });
    renderOverview();
    expect((await screen.findByRole('link', { name: 'See pay stubs' })).getAttribute('href')).toContain('/companies/1/employees/2/pay-stubs');
    expect(screen.getByRole('link', { name: 'Pay stubs' })).toBeTruthy();
    cleanup();

    renderOverview(2, '/documents');
    expect((await screen.findByRole('link', { name: 'See Dina’s pay stubs' })).getAttribute('href')).toContain('/companies/1/employees/2/pay-stubs');
    cleanup();

    renderOverview(2, '/pay-stubs');
    expect(await screen.findByRole('region', { name: 'Pay stubs' })).toBeTruthy();
    expect(await screen.findByText(/No pay stubs yet/)).toBeTruthy();
  });

  it('offers a call or email to report a last day in a practice copy', async () => {
    apiMocks.get.mockResolvedValue({ data: dina });
    renderOverview();
    expect(await screen.findByText(/Need to report someone’s last day\?/)).toBeTruthy();
    expect(screen.queryByRole('link', { name: /with their last day/ })).toBeNull();
  });

  it.each([['2026-12-31', 'Last paid Dec 31, 2026'], ['2999-01-04', 'Payday Jan 4, 2999'], [null, 'Not paid yet']])('shows when they were last paid, view-only logins included (%s)', async (lastPaidOn, words) => {
    clientManaged({ ...dina, last_paid_on: lastPaidOn }, true);
    expect(await screen.findByText(words)).toBeTruthy();
  });

  it('engages a pre-engagement contractor while digital W-9 is off, then refreshes the whole page', async () => {
    const contractor = { ...dina, employment_type: 'contractor', contractor_type: 'individual', status: 'inactive', pay_rate: 0 };
    let engaged = false;
    companyState.activeCompany = { id: 1, w9_digital_enabled: false };
    apiMocks.get.mockImplementation(async () => ({
      data: engaged ? { ...contractor, status: 'active', pay_rate: 500 } : { ...contractor, w9_intake_pending: true },
    }));
    const permissions = { add_contractor: true, close_intake: true, cancel_request: true, request_w9_first: true, engage: true, quarantine: true };
    const state = vi.spyOn(onboardingApi, 'state').mockImplementation(async () => ({ data: {
      permissions, open_request: null, quarantined_at: null,
      w9_intake: engaged ? null : { pending: true as const, closed_at: null, w9_applied: false },
    } }));
    const engage = vi.spyOn(onboardingApi, 'engage').mockImplementation(async () => { engaged = true; return { data: {} as never }; });
    renderOverview();

    fireEvent.click(await screen.findByRole('button', { name: 'Engage' }));
    for (const [label, value] of [
      ['Amount per pay period', '500'], ['Taxpayer ID type', 'ssn'], ['Taxpayer ID', '900-55-1234'],
      ["Why there's no applied W-9", 'Paper W-9 at the office'], ['Street address', '1 Fictional Way'],
      ['City', 'Hagatna'], ['State', 'GU'], ['ZIP', '96910'],
    ]) fireEvent.change(screen.getByLabelText(label), { target: { value } });
    const appLoads = () => apiMocks.appGet.mock.calls.filter(([url]) => String(url).includes('employee_app')).length;
    fireEvent.click(screen.getAllByRole('button', { name: 'Engage' }).at(-1)!);

    await waitFor(() => expect(screen.queryByTestId('w9-intake-panel')).toBeNull());
    expect(engage).toHaveBeenCalledWith(1, 'client', 2, expect.objectContaining({ tin: '900-55-1234', tin_type: 'ssn' }));
    expect(await screen.findByText('$500.00 / period')).toBeTruthy();
    // A 1099 contractor: contractor wording, and an Employee app card like any employee's.
    expect(screen.getByRole('link', { name: 'Edit contractor' })).toBeTruthy();
    expect(screen.queryByRole('link', { name: 'Edit employee' })).toBeNull();
    await waitFor(() => expect(appLoads()).toBeGreaterThan(0));
    state.mockRestore();
  });

  it('preserves approval-first even if a rolled-back employee still has a readiness result', async () => {
    companyState.activeCompany = { id: 1, employee_lifecycle_mode: 'approval_first' };
    apiMocks.get.mockResolvedValue({ data: { ...dina, readiness, lifecycle_edit_context: lifecycle } });
    renderOverview();
    expect(await screen.findByRole('link', { name: 'Edit employee' })).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Pay setup' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Terminate' })).toBeNull();
    expect(apiMocks.appGet).not.toHaveBeenCalledWith('/client/verification_items', expect.anything());
  });

  it.each(['', '/unknown'])('normalizes missing and unknown tabs (%s) and preserves the return target', async (suffix) => {
    apiMocks.get.mockResolvedValue({ data: dina });
    renderOverview(2, `${suffix}?return_to=%2Fcompanies%2F1%2Fpay-runs`);

    const overview = await screen.findByRole('link', { name: 'Overview' });
    expect(overview.getAttribute('aria-current')).toBe('page');
    expect(screen.getByRole('link', { name: 'Back' }).getAttribute('href')).toBe('/companies/1/pay-runs');
  });

  it('keeps the #time-clock hash when a bare or unknown employee path is sent to Overview', async () => {
    apiMocks.get.mockResolvedValue({ data: dina });
    function Where() { const location = useLocation(); return <p data-testid="where">{`${location.pathname}${location.hash}`}</p>; }
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/unknown#time-clock']}>
        <FeedbackProvider>
          <Where />
          <Routes><Route path="/companies/:companyId/employees/:id/:tab?" element={<ClientEmployeeOverview />} /></Routes>
        </FeedbackProvider>
      </MemoryRouter>,
    );
    await screen.findByRole('link', { name: 'Overview' });
    expect(screen.getByTestId('where').textContent).toBe('/companies/1/employees/2/overview#time-clock');
  });

  it('shows period dates and the correct setup section, and replies without disclosing an SSN in a note', async () => {
    clientManaged();
    expect(await screen.findByText(/Pay setup as of Nov 30, 2026/)).toBeTruthy();
    expect(screen.getByText(/can't be paid yet|can’t be paid yet/i)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Complete setup' }).getAttribute('href')).toMatch(/#employee-tax$/);
    fireEvent.click(await screen.findByRole('button', { name: 'Reply to your payroll firm' }));
    fireEvent.change(screen.getByRole('textbox', { name: 'Reply to your payroll firm' }), { target: { value: 'Date confirmed. 900-11-2233' } });
    apiMocks.appPost.mockResolvedValue({ data: { ...returned, status: 'pending_verification' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send reply' }));
    expect(await screen.findByText('Response sent to your payroll firm for review.')).toBeTruthy();
    expect(apiMocks.appPost).toHaveBeenCalledWith('/client/verification_items/30/respond', { note: 'Date confirmed. •••-••-2233' });
    expect(screen.queryByText(returned.return_note)).toBeNull();
  });

  it('lets a viewer read the checklist and return note with the mutation controls hidden', async () => {
    clientManaged(dina, true);
    expect(await screen.findByText(returned.return_note)).toBeTruthy();
    expect(screen.getByRole('heading', { name: 'Pay setup' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Reply to your payroll firm' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Terminate' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Edit employee' })).toBeNull();
  });

  it.each([false, true])('opens the client Documents tab with ownership and role rules (view-only: %s)', async (viewOnly) => {
    authState.isClientViewer = viewOnly;
    companyState.activeCompany = { id: 1, employee_lifecycle_mode: 'approval_first' };
    const readiness = { total: 1, required: 1, satisfied: 0, ready_for_payroll: false, missing: ['Signed withholding election'] };
    apiMocks.get.mockResolvedValue({ data: { ...dina, document_readiness: readiness } });
    apiMocks.listRequirements.mockResolvedValue({ readiness, data: [{ id: 9, label: 'Signed withholding election', status: 'missing' }] });
    const file = { file_name: 'harbor-finch.txt', category: 'misc', file_size: 20, created_at: '2026-11-21T02:00:00Z', scan_status: 'clean', visible_to_client: true };
    apiMocks.listDocuments.mockResolvedValue({ data: [
      { ...file, id: 8, title: 'Harbor Finch manager upload', uploaded_by_id: 41 },
      { ...file, id: 9, title: 'Harbor Finch staff upload', uploaded_by_id: 42 },
    ] });
    renderOverview();
    const notice = await screen.findByRole('region', { name: 'Documents needed for payroll' });
    fireEvent.click(within(notice).getByRole('link', { name: 'Open documents' }));

    const files = await screen.findByRole('region', { name: 'Saved documents' });
    expect(await within(files).findByText('Harbor Finch manager upload')).toBeTruthy();
    expect(within(files).getByText('Harbor Finch staff upload')).toBeTruthy();
    expect(within(files).getAllByRole('button', { name: 'Preview' })).toHaveLength(2);
    expect(within(files).getAllByRole('button', { name: 'Download' })).toHaveLength(2);
    expect(screen.getByRole('link', { name: 'Documents' }).getAttribute('aria-current')).toBe('page');
    if (!viewOnly) {
      const editHref = screen.getByRole('link', { name: 'Edit employee' }).getAttribute('href')!;
      const returnTo = new URLSearchParams(editHref.split('?')[1]).get('return_to');
      expect(returnTo).toBe(screen.getByRole('link', { name: 'Documents' }).getAttribute('href'));
    }
    expect(Boolean(screen.queryByLabelText('Pay setup checklist item'))).toBe(!viewOnly);
    expect(Boolean(screen.queryByRole('button', { name: 'Upload Employee Document' }))).toBe(!viewOnly);
    expect(Boolean(within(files).queryByRole('button', { name: 'Delete Harbor Finch manager upload' }))).toBe(!viewOnly);
    expect(within(files).queryByRole('button', { name: 'Delete Harbor Finch staff upload' })).toBeNull();
    expect(screen.queryByLabelText('Visible in client portal')).toBeNull();
    expect(screen.queryByLabelText('Readiness outcome')).toBeNull();
    expect(apiMocks.listDocuments).toHaveBeenCalledWith({ employee_id: 2 });
    expect(apiMocks.listRequirements).toHaveBeenCalledWith(2);
  });

  it('previews backdated and re-approval warnings and submits termination with a final-pay note', async () => {
    clientManaged();
    fireEvent.click(await screen.findByRole('button', { name: 'Terminate' }));
    const lastDay = screen.getByLabelText('Last day worked') as HTMLInputElement;
    expect(lastDay.max).toBe('2026-11-28');
    // One date, unless they say employment ended on another.
    expect(screen.queryByLabelText('Employment ended on')).toBeNull();
    fireEvent.change(lastDay, { target: { value: '2026-11-11' } });
    expect(screen.getByText(/already finalized for a period/)).toBeTruthy();
    expect(screen.getByText(/approve the updated payroll again/)).toBeTruthy();
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'voluntary' } });
    fireEvent.change(screen.getByLabelText(/Final pay and unused PTO/), { target: { value: 'Review unused leave.' } });
    apiMocks.appPost.mockResolvedValue({ data: { ...dina, status: 'terminated', lifecycle_edit_context: lifecycle }, message: 'Dina was terminated.', warnings: ['Review finalized payroll.'] });
    fireEvent.click(screen.getAllByRole('button', { name: 'Terminate' }).at(-1)!);
    expect(await screen.findByText('Review finalized payroll.')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Rehire' })).toBeTruthy();
    expect(document.activeElement?.textContent).toBe('Dina was terminated.');
    expect(apiMocks.get).toHaveBeenCalledOnce();
    expect(apiMocks.appPost).toHaveBeenCalledWith('/client/employees/2/terminate', { termination: {
      last_worked_on: '2026-11-11', effective_date: '2026-11-11', reason_category: 'voluntary', final_pay_notes: 'Review unused leave.',
    } });
  });

  it('previews the rehire checklist and sends a date after termination', async () => {
    clientManaged({ ...dina, status: 'terminated', termination_date: '2026-11-15' });
    fireEvent.click(await screen.findByRole('button', { name: 'Rehire' }));
    expect(screen.getByRole('heading', { name: 'Pay setup after rehire' })).toBeTruthy();
    const date = screen.getByLabelText('Rehire date') as HTMLInputElement;
    expect(date.min).toBe('2026-11-16');
    expect(date.max).toBe('2026-11-28');
    apiMocks.appPost.mockResolvedValue({ data: { ...dina, lifecycle_edit_context: lifecycle }, message: 'Dina was rehired.' });
    fireEvent.click(screen.getAllByRole('button', { name: 'Rehire' }).at(-1)!);
    expect(await screen.findByText('Dina was rehired.')).toBeTruthy();
    expect(await screen.findByRole('button', { name: 'Terminate' })).toBeTruthy();
    expect(apiMocks.get).toHaveBeenCalledOnce();
    expect(apiMocks.appPost).toHaveBeenCalledWith('/client/employees/2/rehire', { rehire: { effective_date: '2026-11-28' } });
  });

  it('asks for a second date only when employment ended on another day, and explains dates that can’t be right', async () => {
    clientManaged({ ...dina, hire_date: '2026-10-01' });
    fireEvent.click(await screen.findByRole('button', { name: 'Terminate' }));
    const dialog = screen.getByRole('dialog');
    const worked = within(dialog).getByLabelText('Last day worked') as HTMLInputElement;
    const confirm = within(dialog).getByRole('button', { name: 'Terminate' }) as HTMLButtonElement;
    expect(worked.min).toBe('2026-10-01');
    fireEvent.change(within(dialog).getByLabelText('Reason'), { target: { value: 'voluntary' } });
    fireEvent.change(worked, { target: { value: '2026-09-30' } });
    expect(within(dialog).getByText('The last day worked must be on or after the hire date.')).toBeTruthy();
    fireEvent.change(worked, { target: { value: '2026-11-29' } });
    expect(within(dialog).getByText('The last day worked cannot be in the future.')).toBeTruthy();
    fireEvent.change(worked, { target: { value: '' } });
    expect(within(dialog).getByText('Enter the last day worked.')).toBeTruthy();
    expect(confirm.disabled).toBe(true);
    fireEvent.change(worked, { target: { value: '2026-11-20' } });
    expect(confirm.disabled).toBe(false);

    fireEvent.click(within(dialog).getByRole('button', { name: 'Employment ended on a different date?' }));
    const ended = within(dialog).getByLabelText('Employment ended on') as HTMLInputElement;
    expect(document.activeElement).toBe(ended);
    expect([ended.value, ended.min]).toEqual(['2026-11-20', '2026-11-20']);
    fireEvent.change(ended, { target: { value: '2026-11-19' } });
    expect(ended.getAttribute('aria-invalid')).toBe('true');
    expect(within(dialog).getByText('The date employment ended must be on or after the last day worked.')).toBeTruthy();
    expect(confirm.disabled).toBe(true);
    fireEvent.change(ended, { target: { value: '' } });
    expect(within(dialog).getByText('Enter the date employment ended.')).toBeTruthy();

    // Back to one date, then two again: both are sent as typed.
    fireEvent.click(within(dialog).getByRole('button', { name: 'Same as the last day worked' }));
    expect(within(dialog).queryByLabelText('Employment ended on')).toBeNull();
    expect(document.activeElement).toBe(within(dialog).getByRole('button', { name: 'Employment ended on a different date?' }));
    expect(confirm.disabled).toBe(false);
    fireEvent.click(within(dialog).getByRole('button', { name: 'Employment ended on a different date?' }));
    fireEvent.change(within(dialog).getByLabelText('Employment ended on'), { target: { value: '2026-11-24' } });
    apiMocks.appPost.mockResolvedValue({ data: { ...dina, status: 'terminated', lifecycle_edit_context: lifecycle }, message: 'Dina was terminated.' });
    fireEvent.click(confirm);
    await screen.findByText('Dina was terminated.');
    expect(apiMocks.appPost).toHaveBeenCalledWith('/client/employees/2/terminate', { termination: expect.objectContaining({ last_worked_on: '2026-11-20', effective_date: '2026-11-24' }) });
  });

  it('explains why an incomplete future hire cannot be terminated', async () => {
    clientManaged({ ...dina, hire_date: '2026-12-01' });
    fireEvent.click(await screen.findByRole('button', { name: 'Terminate' }));
    const dialog = within(screen.getByRole('dialog'));
    expect(dialog.getByText(/Update the hire date before recording a termination/)).toBeTruthy();
    expect(dialog.queryByText(/rehire date/i)).toBeNull();
    expect((dialog.getByRole('button', { name: 'Terminate' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('routes a missing legal business name to the tax section independent of the wording', async () => {
    apiMocks.get.mockResolvedValueOnce({ data: {
      ...dina, employment_type: 'contractor', contractor_type: 'business', business_name: null,
      readiness: { ...readiness, items: [
        { key: 'legal_name', label: 'Legal name', applicable: true, complete: false, missing_label: 'Add the legal entity name' },
      ] },
    } });
    clientManaged();
    expect((await screen.findByRole('link', { name: 'Complete setup' })).getAttribute('href')).toMatch(/#employee-tax$/);
  });

  it('refreshes company settings after a lifecycle conflict on a transition or reply', async () => {
    clientManaged();
    const failure = Object.assign(new Error('Mode changed'), { data: { code: 'lifecycle_mode_changed' } });
    apiMocks.appPost.mockRejectedValue(failure);
    fireEvent.click(await screen.findByRole('button', { name: 'Terminate' }));
    const dialog = within(screen.getByRole('dialog'));
    fireEvent.change(dialog.getByLabelText('Reason'), { target: { value: 'voluntary' } });
    fireEvent.click(dialog.getByRole('button', { name: 'Terminate' }));
    expect(await dialog.findByText(/employee settings changed/)).toBeTruthy();
    expect(apiMocks.refresh).toHaveBeenCalledTimes(1);
    fireEvent.click(dialog.getByRole('button', { name: 'Cancel' }));

    fireEvent.click(await screen.findByRole('button', { name: 'Reply to your payroll firm' }));
    fireEvent.change(screen.getByRole('textbox', { name: 'Reply to your payroll firm' }), { target: { value: 'Confirmed.' } });
    fireEvent.click(screen.getByRole('button', { name: 'Send reply' }));
    await waitFor(() => expect(apiMocks.refresh).toHaveBeenCalledTimes(2));
  });

  it('disables returned-item retry during the request and announces each of two replies', async () => {
    clientManaged();
    let resolveRetry: (value: unknown) => void = () => {};
    const queue = vi.fn().mockRejectedValueOnce(new Error('Temporarily unavailable'))
      .mockImplementationOnce(() => new Promise((resolve) => { resolveRetry = resolve; }));
    apiMocks.appGet.mockImplementation(async (url: string) => url === '/client/verification_items'
      ? queue()
      : { data: { enabled: false, status: 'not_invited' } });
    apiMocks.appPost.mockResolvedValue({ data: { status: 'pending_verification' } });
    fireEvent.click(await screen.findByRole('button', { name: 'Try again' }));
    expect((screen.getByRole('button', { name: 'Checking…' }) as HTMLButtonElement).disabled).toBe(true);
    resolveRetry({ data: [returned, { ...returned, id: 31, event_kind: 'profile_change' }], meta: { total_pages: 1 } });

    const toast = 'Response sent to your payroll firm for review.';
    for (const id of [30, 31]) {
      fireEvent.click((await screen.findAllByRole('button', { name: 'Reply to your payroll firm' }))[0]);
      fireEvent.change(screen.getByRole('textbox', { name: 'Reply to your payroll firm' }), { target: { value: 'Confirmed.' } });
      fireEvent.click(screen.getByRole('button', { name: 'Send reply' }));
      const dismiss = await screen.findByRole('button', { name: 'Dismiss notification', description: toast });
      expect(apiMocks.appPost).toHaveBeenCalledWith(`/client/verification_items/${id}/respond`, { note: 'Confirmed.' });
      fireEvent.click(dismiss);
    }
    expect(screen.queryByRole('heading', { name: 'Needs attention' })).toBeNull();
  });

  it('shows the own-record review rules and links a queued email change instead of marking it saved', async () => {
    const profile = { ...dina, readiness, lifecycle_edit_context: { ...lifecycle, own_record: true } };
    apiMocks.get.mockResolvedValueOnce({ data: profile });
    clientManaged();
    apiMocks.get.mockResolvedValue({ data: profile });
    apiMocks.update.mockResolvedValue({ data: dina, change_request: { id: 41, profile_address: false } });
    expect(await screen.findByText(/Address-only changes can be reviewed by another manager or your payroll firm/)).toBeTruthy();
    expect(screen.getByText(/payment method, name, birth date, hire date, or email/)).toBeTruthy();
    // Two edit buttons, each saying what it edits.
    expect(screen.getByRole('link', { name: 'Edit employee' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Edit contact for Dina Deposit' }).textContent?.trim()).toBe('Edit contact');
    fireEvent.click(screen.getByRole('button', { name: 'Edit contact for Dina Deposit' }));
    fireEvent.change(screen.getByLabelText('Email for Dina Deposit'), { target: { value: 'dina.review@example.test' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Dina Deposit' }));

    const request = await screen.findByRole('link', { name: 'Sent to your payroll firm for review' });
    expect(request.getAttribute('href')).toBe('/change-requests?request_id=41');
    expect(screen.getByText('dina.old@example.net')).toBeTruthy();
    expect(screen.queryByText(/^Saved$/)).toBeNull();
  });

  it('opens the Contact card from Edit contact details and reloads the app panel after an email change', async () => {
    apiMocks.get.mockResolvedValue({ data: dina });
    apiMocks.update.mockResolvedValue({ data: { ...dina, email: 'dina.new@example.net', contact_revision: 'rev-2' }, contact_warnings: [], change_request: null });
    renderOverview();

    fireEvent.click(await screen.findByRole('button', { name: 'Edit contact details' }));
    const email = screen.getByLabelText('Email for Dina Deposit') as HTMLInputElement;
    expect(document.activeElement).toBe(email);
    const panelReads = apiMocks.appGet.mock.calls.length;

    fireEvent.change(email, { target: { value: 'dina.new@example.net' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save Dina Deposit' }));

    await waitFor(() => expect(apiMocks.update).toHaveBeenCalledWith(2, expect.objectContaining({
      email: 'dina.new@example.net', row_revision: 'rev-1', baseline_values: { email: 'dina.old@example.net' }, response_view: 'contact',
    })));
    expect(await screen.findByText('dina.new@example.net')).toBeTruthy();
    await waitFor(() => expect(apiMocks.appGet.mock.calls.length).toBeGreaterThan(panelReads));
  });

  describe('"They gave me a paper W-4"', () => {
    const entry = { name: 'They gave me a paper W-4' };
    it.each([
      ['an approval-first company that can be written to', { employee_lifecycle_mode: 'approval_first' }, true],
      ['a client-managed company that can be written to', { employee_lifecycle_mode: 'client_managed' }, true],
      ['an approval-first company that can’t be written to', { employee_lifecycle_mode: 'approval_first', workspace_can_write: false }, false],
      ['an approval-first practice copy that is closed', { employee_lifecycle_mode: 'approval_first', test_workspace: true, practice_portal: true, test_workspace_read_only: true }, false],
      ['a client-managed company that can’t be written to', { employee_lifecycle_mode: 'client_managed', workspace_can_write: false }, false],
      ['a client-managed company in view-only mode', { employee_lifecycle_mode: 'client_managed', client_view_only: true }, false],
    ])('in %s: shown only where Edit employee opens as a form', async (_label, company, shown) => {
      companyState.activeCompany = { id: 1, w4_digital_enabled: true, ...company };
      apiMocks.get.mockResolvedValue({ data: { ...dina, readiness, lifecycle_edit_context: lifecycle } });
      apiMocks.appGet.mockImplementation(async (url: string) => url === '/client/verification_items'
        ? { data: [], meta: { total_pages: 1 } }
        : { data: { enabled: false, status: 'not_invited' } });
      renderOverview();
      await screen.findByText('dina.old@example.net');
      expect(Boolean(screen.queryByRole('link', entry))).toBe(shown);
    });
  });

  it('hides contact editing on a closed practice copy', async () => {
    companyState.activeCompany = { id: 1, test_workspace: true, practice_portal: true, test_workspace_read_only: true };
    apiMocks.get.mockResolvedValue({ data: dina });
    renderOverview();

    expect(await screen.findByText(/employee app isn't turned on/)).toBeTruthy();
    expect(screen.getByText('dina.old@example.net')).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Edit contact details' })).toBeNull();
    expect(screen.queryByRole('link', { name: 'Edit contact details' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Edit contact for Dina Deposit' })).toBeNull();
  });

  it('shows practice clients the profile edit link despite denied staff payroll permission', async () => {
    apiMocks.get.mockResolvedValue({ data: {
      id: 2, company_id: 1, first_name: 'Dina', last_name: 'Deposit', status: 'active',
      employment_type: 'hourly', pay_rate: 20, pay_frequency: 'biweekly',
      payment_delivery_method: 'direct_deposit', department: { id: 3, name: 'Operations' },
    } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/2/overview']}>
        <FeedbackProvider><Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<ClientEmployeeOverview />} /></Routes></FeedbackProvider>
      </MemoryRouter>,
    );

    expect(await screen.findByRole('heading', { name: 'How this employee is paid' })).toBeTruthy();
    expect(await screen.findByText(/employee app isn't turned on/)).toBeTruthy();
    expect(screen.getAllByText('Direct deposit').length).toBeGreaterThan(0);
    expect(screen.getByText(/bank transfer is handled and confirmed outside the app/)).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Edit employee' }).getAttribute('href')).toContain('/employees/2/edit');
  });

  it('shows paper check and when a check number is assigned', async () => {
    apiMocks.get.mockResolvedValue({ data: {
      id: 3, company_id: 1, first_name: 'Pat', last_name: 'Check', status: 'active',
      employment_type: 'hourly', pay_rate: 18, pay_frequency: 'weekly',
      payment_delivery_method: 'paper_check',
    } });
    render(
      <MemoryRouter initialEntries={['/companies/1/employees/3/overview']}>
        <FeedbackProvider><Routes><Route path="/companies/:companyId/employees/:id/:tab" element={<ClientEmployeeOverview />} /></Routes></FeedbackProvider>
      </MemoryRouter>,
    );

    expect(await screen.findByText(/A check number is assigned when a payable run is committed/)).toBeTruthy();
    expect(screen.getAllByText('Paper check').length).toBeGreaterThan(0);
  });

  it('shows the W-4 summary panel only when w4_summary_enabled is true for W-2 employees', async () => {
    companyState.activeCompany = { id: 1, employee_lifecycle_mode: 'approval_first' };
    apiMocks.get.mockResolvedValue({ data: dina });
    renderOverview();
    expect(await screen.findByRole('heading', { name: 'Employee details' })).toBeTruthy();
    expect(screen.queryByTestId('client-w4-summary-panel')).toBeNull();
    cleanup();

    companyState.activeCompany = { id: 1, employee_lifecycle_mode: 'approval_first', w4_summary_enabled: true };
    apiMocks.get.mockResolvedValue({ data: dina });
    renderOverview();
    expect((await screen.findByTestId('client-w4-summary-panel')).textContent).toBe('client:2');
  });
  describe('time hub', () => {
    beforeEach(() => {
      authState.user.client_access_level = 'manager';
      companyState.activeCompany = { id: 1, manage_client_timekeeping: true, workspace_can_write: true };
      apiMocks.get.mockResolvedValue({ data: dina });
      apiMocks.timeGet.mockImplementation(async (path: string) => path.endsWith('kiosks')
        ? { company_id: 1, module_open: true, workers: [{ employee_id: String(dina.id), employee_app_status: 'active' }], settings: { identification_mode: 'pin_only' } }
        : { company_id: 1, workers: [], sites: [], review_groups: [], schedules: [], work_categories: [] });
    });

    it('loads the manager hub and all shortcuts inside the selected company', async () => {
      renderOverview();
      const nav = await screen.findByRole('navigation', { name: 'Time clock shortcuts' });
      expect(nav.closest('#time-clock')).toBeTruthy();
      expect(within(nav).getAllByRole('link').map((link) => link.getAttribute('href'))).toEqual([
        '/companies/1/timekeeping-review', '/companies/1/timekeeping-kiosks?tab=workers', '/companies/1/timekeeping-assignments',
      ]);
      expect(apiMocks.timeGet.mock.calls.map(([path]) => path)).toEqual([
        '/client/timekeeping_kiosks', '/client/timekeeping_assignments',
      ]);
      expect(screen.getByRole('button', { name: 'Ask worker to set PIN' })).toBeTruthy();
    });

    it.each(['viewer', 'off'])('makes no time requests for %s', async (reason) => {
      if (reason === 'viewer') authState.user.client_access_level = 'viewer';
      else companyState.activeCompany.manage_client_timekeeping = false;
      renderOverview();
      await screen.findByText('Employee details');
      expect(document.querySelector('#time-clock')).toBeNull();
      expect(apiMocks.timeGet).not.toHaveBeenCalled();
    });

    it('keeps a view-only manager read-only', async () => {
      companyState.activeCompany.client_view_only = true;
      renderOverview();
      await screen.findByRole('navigation', { name: 'Time clock shortcuts' });
      expect(screen.queryByRole('button', { name: 'Ask worker to set PIN' })).toBeNull();
    });
  });
});
