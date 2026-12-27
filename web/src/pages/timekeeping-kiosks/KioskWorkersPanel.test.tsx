// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ManagementAudience } from '@/components/timekeeping/ManagementAudience';
import { clientTimekeepingKiosksApi, timekeepingKiosksApi, type AdminKioskCredential, type AdminKioskWorkerRow, type KioskBulkPinsPreview, type TimekeepingKiosksWorkspace } from '@/services/timekeeping-kiosks';
import { ApiError } from '@/services/api';
import { SUPPORT_SESSION_ACCESS_NOTE, setClerkImpersonating } from '@/lib/support-session';
import { KioskWorkersPanel, type KioskWorkersApi } from './KioskWorkersPanel';

const credential = (overrides: Partial<AdminKioskCredential> = {}): AdminKioskCredential => ({
  id: '30', employee_id: '21', worker_code: '1001', status: 'active', configured_at: '2026-12-01T00:00:00Z',
  disabled_at: null, locked_until: null, pin_assigned: true, code_typable: true, ...overrides,
});

const worker = (id: string, name: string, cred: AdminKioskCredential | null, extra: Partial<AdminKioskWorkerRow> = {}): AdminKioskWorkerRow => ({
  employee_id: id, full_name: name, status: 'active', credential: cred, assigned_sites: [{ id: '5', name: 'Tamuning Clinic' }], ...extra,
});

const workspace = (workers: AdminKioskWorkerRow[], mode: 'pin_only' | 'worker_code_and_pin' = 'pin_only'): TimekeepingKiosksWorkspace => ({
  company_id: 7, module_open: true, sites: [], devices: [], workers,
  settings: { identification_mode: mode, pin_length: 6, break_types: [], pairing_duration_days: 90, configured: true },
  pin_only_limit: 100, pin_only_warning_at: 90, active_credential_count: 1,
});

function renderPanel(ws: TimekeepingKiosksWorkspace, props: Partial<React.ComponentProps<typeof KioskWorkersPanel>> = {}) {
  return render(
    <MemoryRouter>
      <KioskWorkersPanel
        workspace={ws}
        notify={vi.fn()}
        reload={vi.fn().mockResolvedValue(undefined)}
        showSlips={vi.fn()}
        switchToWorkerCode={vi.fn().mockResolvedValue(true)}
        {...props}
      />
    </MemoryRouter>,
  );
}

afterEach(() => { cleanup(); vi.restoreAllMocks(); vi.unstubAllGlobals(); });

describe('KioskWorkersPanel linked roster', () => {
  it('uses a list with labeled details and a single PIN editor on phones', (): void => {
    vi.stubGlobal('matchMedia', (query: string) => ({
      matches: query === '(width < 48rem)', addEventListener: vi.fn(), removeEventListener: vi.fn(),
    }));
    renderPanel(workspace([worker('21', 'Ana Cruz', credential(), {
      employee_app_status: 'active', review_group_name: 'Clinic leads',
    })], 'worker_code_and_pin'));
    expect(screen.queryByRole('table')).toBeNull();
    const card = within(screen.getByRole('listitem'));
    expect(card.getByRole('link', { name: 'Ana Cruz' }).getAttribute('href')).toContain('/overview#time-clock');
    expect(card.getByText('PIN & app').tagName).toBe('DT');
    expect(card.getByText('Review: Clinic leads')).toBeTruthy();
    fireEvent.click(card.getByRole('button', { name: 'Update PIN' }));
    expect(card.getByLabelText('Worker code')).toBeTruthy();
  });

  it('links every worker straight to the overview time hub, so the hash survives for staff and client', () => {
    renderPanel(workspace([worker('21', 'Ana Cruz', credential()), worker('22', 'Ben Santos', null)]));
    expect(screen.getByRole('link', { name: 'Ana Cruz' }).getAttribute('href')).toBe('/companies/7/employees/21/overview#time-clock');
    expect(screen.getByRole('link', { name: 'Ben Santos' }).getAttribute('href')).toBe('/companies/7/employees/22/overview#time-clock');
  });

  it('shows pay type and rate, sites with review group, and PIN plus app status in compact cells', () => {
    renderPanel(workspace([
      worker('21', 'Ana Cruz', credential(), {
        employment_type: 'hourly', pay_type: 'hourly', pay_rate: '18.5', employee_app_status: 'active', review_group_name: 'Clinic leads',
      }),
      worker('22', 'Ben Santos', null, {
        employment_type: 'salary', pay_type: 'annual', pay_rate: '52000.0', employee_app_status: 'not_invited', assigned_sites: [],
      }),
      worker('23', 'Cai Reyes', credential({ employee_id: '23', pin_assigned: false, pin_self_set_pending: true }), {
        employment_type: 'contractor', pay_type: 'flat_fee', pay_rate: '750', employee_app_status: 'invited',
      }),
    ]));
    const ana = within(screen.getByTestId('worker-row-21'));
    expect(within(screen.getByTestId('worker-pay-21')).getByText('Hourly')).toBeTruthy();
    expect(within(screen.getByTestId('worker-pay-21')).getByText('$18.50 / hour')).toBeTruthy();
    expect(ana.getByText('Tamuning Clinic')).toBeTruthy();
    expect(ana.getByText('Review: Clinic leads')).toBeTruthy();
    expect(screen.getByTestId('worker-app-21').textContent).toBe('App: Active');
    expect(within(screen.getByTestId('worker-pay-22')).getByText('$52,000.00 / year')).toBeTruthy();
    expect(within(screen.getByTestId('worker-row-22')).getByText('None assigned')).toBeTruthy();
    expect(screen.getByTestId('worker-app-22').textContent).toBe('App: Not invited');
    expect(within(screen.getByTestId('worker-pay-23')).getByText('$750.00 flat fee')).toBeTruthy();
    expect(within(screen.getByTestId('worker-row-23')).getByText('Waiting for worker to set PIN')).toBeTruthy();
  });

  it('keeps long names and sites inside narrow screens by letting the table scroll and the cells shrink', () => {
    renderPanel(workspace([worker('21', 'Alexandria-Montgomery-Featherstonehaugh Worthington-Smythe', credential(), {
      employment_type: 'hourly', pay_type: 'hourly', pay_rate: '18', employee_app_status: 'active',
      assigned_sites: [{ id: '5', name: 'The Extraordinarily Long Named Satellite Clinic And Annex' }],
    })]));
    expect(screen.getByTestId('workers-table-scroll').className).toContain('overflow-auto');
    expect(screen.getByRole('rowheader').className).toMatch(/min-w-0/);
    expect(screen.getByTestId('worker-pay-21').className).toMatch(/min-w-0/);
  });

  it('degrades gracefully against a server that sends no roster summary', () => {
    renderPanel(workspace([worker('21', 'Ana Cruz', credential())]));
    expect(within(screen.getByTestId('worker-pay-21')).getByText('—')).toBeTruthy();
    expect(screen.queryByTestId('worker-app-21')).toBeNull();
  });
});

describe('KioskWorkersPanel "needs a PIN" count', () => {
  it('counts exactly the workers Give PINs covers: no credential yet, or active without a PIN', () => {
    renderPanel(workspace([
      worker('21', 'Ana Cruz', null),
      worker('22', 'Ben Santos', credential({ employee_id: '22', pin_assigned: false })),
      worker('23', 'Cai Reyes', credential({ employee_id: '23', pin_assigned: false, pin_self_set_pending: true })),
      worker('24', 'Dee Torres', credential({ employee_id: '24', status: 'disabled', pin_assigned: false })),
      worker('25', 'Eli Park', credential({ employee_id: '25' })),
      worker('26', 'Fay Gone', null, { status: 'inactive' }),
    ]));
    expect(screen.getByTestId('workers-pin-count').textContent).toContain('2 workers need a PIN');
  });

  it('says nothing about needing PINs when everyone eligible has one', () => {
    renderPanel(workspace([worker('21', 'Ana Cruz', credential())]));
    expect(screen.getByTestId('workers-pin-count').textContent).not.toMatch(/needs? a PIN/);
  });
});

describe('KioskWorkersPanel during Sign in as', () => {
  afterEach(() => setClerkImpersonating(false));

  it('lists workers but offers no PIN, unlock or disable, and says why once', () => {
    setClerkImpersonating(true);
    renderPanel(workspace([
      worker('21', 'Ana Cruz', null),
      worker('22', 'Kai Reyes', credential({ id: '31', employee_id: '22', locked_until: '2099-01-01T00:00:00Z' })),
    ]));
    expect(screen.getAllByText('Ana Cruz').length).toBeGreaterThan(0);
    expect(screen.getAllByText(SUPPORT_SESSION_ACCESS_NOTE)).toHaveLength(1);
    expect(screen.queryByRole('button', { name: /PIN|Unlock|Disable/ })).toBeNull();
  });

  it('leaves the note to the page when the page already says it', () => {
    setClerkImpersonating(true);
    renderPanel(workspace([worker('21', 'Ana Cruz', null)]), { supportSessionNote: false });
    expect(screen.queryByText(SUPPORT_SESSION_ACCESS_NOTE)).toBeNull();
    expect(screen.queryByRole('button', { name: /PIN/ })).toBeNull();
  });
});

describe('KioskWorkersPanel audience and adapter', () => {
  it('links client roster rows to the same overview time hub', () => {
    render(
      <MemoryRouter>
        <ManagementAudience.Provider value="client">
          <KioskWorkersPanel workspace={workspace([worker('21', 'Ana Cruz', null)])} notify={vi.fn()} reload={vi.fn()} showSlips={vi.fn()} switchToWorkerCode={vi.fn()} />
        </ManagementAudience.Provider>
      </MemoryRouter>,
    );
    expect(screen.getByRole('link', { name: 'Ana Cruz' }).getAttribute('href')).toBe('/companies/7/employees/21/overview#time-clock');
  });

  it('follows the page audience: the client page changes PINs through the client endpoints', async () => {
    const clientAssign = vi.spyOn(clientTimekeepingKiosksApi, 'assignWorkerPin').mockResolvedValue({ pin: '482913', mode: 'generate', credential: credential() });
    const staffAssign = vi.spyOn(timekeepingKiosksApi, 'assignWorkerPin');
    render(
      <MemoryRouter>
        <ManagementAudience.Provider value="client">
          <KioskWorkersPanel
            workspace={workspace([worker('21', 'Ana Cruz', null)])}
            notify={vi.fn()}
            reload={vi.fn().mockResolvedValue(undefined)}
            showSlips={vi.fn()}
            switchToWorkerCode={vi.fn().mockResolvedValue(true)}
          />
        </ManagementAudience.Provider>
      </MemoryRouter>,
    );
    fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
    fireEvent.click(await screen.findByRole('radio', { name: 'Generate one' }));
    fireEvent.click(screen.getByRole('button', { name: 'Generate PIN' }));
    await waitFor(() => expect(clientAssign).toHaveBeenCalledWith('21', { mode: 'generate' }));
    expect(staffAssign).not.toHaveBeenCalled();
  });

  it('sends every change through a supplied adapter', async () => {
    const assignWorkerPin = vi.fn().mockResolvedValue({ pin: '482913', mode: 'generate', credential: credential() });
    const api = {
      assignWorkerPin, unlockWorkerCredential: vi.fn(), disableWorkerCredential: vi.fn(), configureWorkerCredential: vi.fn(),
      assignAllWorkerPins: vi.fn(), checkWorkerPin: vi.fn(),
    } as unknown as KioskWorkersApi;
    const showSlips = vi.fn();
    renderPanel(workspace([worker('21', 'Ana Cruz', null)]), { api, showSlips });
    fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
    fireEvent.click(await screen.findByRole('radio', { name: 'Generate one' }));
    fireEvent.click(screen.getByRole('button', { name: 'Generate PIN' }));
    await waitFor(() => expect(assignWorkerPin).toHaveBeenCalledWith('21', { mode: 'generate' }));
    expect(showSlips).toHaveBeenCalledWith([expect.objectContaining({ employee_id: '21', pin: '482913' })]);
  });
});

describe('KioskWorkersPanel bulk PINs match the server', () => {
  const preview = (overrides: Partial<KioskBulkPinsPreview> = {}): KioskBulkPinsPreview => ({
    repair_count: 0, create_count: 0, skipped_for_limit_count: 0, rotate_count: 0, rotate_slip_count: 0, ...overrides,
  });
  const withPreview = (workers: AdminKioskWorkerRow[], bulk: KioskBulkPinsPreview): TimekeepingKiosksWorkspace => ({ ...workspace(workers), bulk_pins: bulk });
  const assignAll = (result: { pins: Array<Record<string, string>>; assigned_count: number; skipped_for_limit_count?: number; skipped_for_unsealed_payroll_count?: number }) =>
    ({ assignAllWorkerPins: vi.fn().mockResolvedValue(result) } as unknown as KioskWorkersApi);

  it('counts the server\'s plan, not every active worker the list can see', () => {
    // Ben is active in the list but no longer eligible on the server, so the server counts only Ana.
    renderPanel(withPreview([worker('21', 'Ana Cruz', null), worker('22', 'Ben Santos', credential({ employee_id: '22', pin_assigned: false }))],
      preview({ create_count: 1 })));
    expect(screen.getByTestId('workers-pin-count').textContent).toContain('1 worker needs a PIN');
  });

  it('explains workers who cannot get a PIN because PIN only is full', () => {
    renderPanel(withPreview([worker('21', 'Ana Cruz', null)], preview({ create_count: 1, skipped_for_limit_count: 2 })));
    expect(screen.getByTestId('workers-pin-count').textContent).toContain('1 worker needs a PIN');
    expect(screen.getByTestId('workers-pin-skipped').textContent).toContain('2 more workers need a PIN, but PIN only is full at 100 workers');
  });

  it('lets the Give PINs button wrap its label on narrow screens', () => {
    renderPanel(workspace([worker('21', 'Ana Cruz', null)]));
    const button = screen.getByRole('button', { name: /Give PINs to workers who need one/ });
    expect(button.className).toContain('whitespace-normal');
    expect(button.className).not.toContain('whitespace-nowrap');
  });

  it('at the PIN-only limit reports one PIN given and the two workers left out', async () => {
    const api = assignAll({ pins: [{ employee_id: '21', full_name: 'Ana Cruz', worker_code: '1001', credential_id: '1', pin: '482913' }], assigned_count: 1, skipped_for_limit_count: 2 });
    const notify = vi.fn();
    const showSlips = vi.fn();
    renderPanel(withPreview([worker('21', 'Ana Cruz', null), worker('22', 'Ben Santos', null), worker('23', 'Cai Reyes', null)], preview({ create_count: 1, skipped_for_limit_count: 2 })),
      { api, notify, showSlips });
    fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));
    await waitFor(() => expect(notify).toHaveBeenCalled());
    expect(showSlips).toHaveBeenCalledTimes(1);
    expect(notify).toHaveBeenCalledWith('success', expect.stringMatching(/^Gave new PINs to 1 worker\. Hand out the slips\. 2 workers still need a PIN, but PIN only is full at 100 workers\./));
  });

  it('says so when nobody got a PIN because PIN only is full', async () => {
    const api = assignAll({ pins: [], assigned_count: 0, skipped_for_limit_count: 3 });
    const notify = vi.fn();
    const showSlips = vi.fn();
    renderPanel(withPreview([worker('21', 'Ana Cruz', null)], preview({ skipped_for_limit_count: 3 })), { api, notify, showSlips });
    fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));
    await waitFor(() => expect(notify).toHaveBeenCalled());
    expect(showSlips).not.toHaveBeenCalled();
    expect(notify).toHaveBeenCalledWith('info', expect.stringMatching(/^No PINs were given\. 3 workers still need a PIN, but PIN only is full at 100 workers\./));
  });

  it('reports workers new to time tracking who were skipped because of earlier payroll, after the PINs it gave', async () => {
    const api = assignAll({ pins: [{ employee_id: '21', full_name: 'Ana Cruz', worker_code: '1001', credential_id: '1', pin: '482913' }], assigned_count: 1, skipped_for_unsealed_payroll_count: 1 });
    const notify = vi.fn();
    const showSlips = vi.fn();
    renderPanel(withPreview([worker('21', 'Ana Cruz', null), worker('22', 'Ben Santos', null)], preview({ create_count: 2 })), { api, notify, showSlips });
    fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));
    await waitFor(() => expect(notify).toHaveBeenCalled());
    expect(showSlips).toHaveBeenCalledTimes(1);
    expect(notify).toHaveBeenCalledWith('success', 'Gave new PINs to 1 worker. Hand out the slips. 1 worker is new to time tracking and didn’t get a PIN: ' +
      'this company has earlier payroll that time tracking can’t start with yet. Cornerstone staff can see the pay runs involved under Modules, Phone clock.');
  });

  it('says no PINs were given when every worker is new to time tracking and skipped because of earlier payroll', async () => {
    const api = assignAll({ pins: [], assigned_count: 0, skipped_for_unsealed_payroll_count: 2 });
    const notify = vi.fn();
    const showSlips = vi.fn();
    renderPanel(withPreview([worker('21', 'Ana Cruz', null), worker('22', 'Ben Santos', null)], preview({ create_count: 2 })), { api, notify, showSlips });
    fireEvent.click(screen.getByRole('button', { name: /Give PINs to workers who need one/ }));
    await waitFor(() => expect(notify).toHaveBeenCalled());
    expect(showSlips).not.toHaveBeenCalled();
    expect(notify).toHaveBeenCalledWith('info', 'No PINs were given. 2 workers are new to time tracking and didn’t get a PIN: ' +
      'this company has earlier payroll that time tracking can’t start with yet. Cornerstone staff can see the pay runs involved under Modules, Phone clock.');
    expect(notify).not.toHaveBeenCalledWith('info', 'Every worker with a time clock sign-in already has a PIN.');
  });

  it('promises the slips the server will print, not the number of active credentials', () => {
    // One valid PIN, one worker setting their own PIN (no slip), one new worker who will get a credential.
    renderPanel(withPreview([
      worker('21', 'Ana Cruz', credential()),
      worker('22', 'Ben Santos', credential({ employee_id: '22', pin_assigned: false, pin_self_set_pending: true })),
      worker('23', 'Cai Reyes', null),
    ], preview({ create_count: 1, rotate_count: 1, rotate_slip_count: 2 })));
    fireEvent.click(screen.getByRole('button', { name: /Rotate all PINs/ }));
    const dialog = screen.getByRole('dialog');
    expect(dialog.textContent).toContain('1 current PIN stops working right away');
    expect(dialog.textContent).toContain('hand out 2 new slips');
  });

  it('refreshes the slip count with the PIN count when the server corrects the rotate confirmation', async () => {
    const rotate = vi.fn().mockRejectedValue(Object.assign(new ApiError('Type ROTATE 3 to give every worker a new PIN.', 422, undefined, {
      code: 'rotation_confirmation_mismatch', valid_pin_count: 3, slip_count: 5,
    })));
    const api = { assignAllWorkerPins: rotate } as unknown as KioskWorkersApi;
    renderPanel(withPreview([worker('21', 'Ana Cruz', credential())], preview({ rotate_count: 1, rotate_slip_count: 2 })), { api });
    fireEvent.click(screen.getByRole('button', { name: /Rotate all PINs/ }));
    const dialog = screen.getByRole('dialog');
    expect(dialog.textContent).toContain('hand out 2 new slips');
    fireEvent.change(within(dialog).getByLabelText(/Type ROTATE 1 to confirm/), { target: { value: 'ROTATE 1' } });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Rotate 1 PIN' }));
    await waitFor(() => expect(within(dialog).getByTestId('rotate-status').textContent).toContain('ROTATE 3'));
    expect(dialog.textContent).toContain('3 current PINs stop working right away');
    expect(dialog.textContent).toContain('hand out 5 new slips');
  });
});

describe('KioskWorkersPanel AIRE PINs not yet moved', () => {
  const legacyWorkspace = (overrides: Partial<NonNullable<TimekeepingKiosksWorkspace['legacy_pins']>> = {}) => ({
    ...workspace([
      worker('21', 'Test Alpha', null, { legacy_pin_waiting: true }),
      worker('22', 'Test Bravo', null),
    ]),
    legacy_pins: { key_configured: true, waiting_count: 1, stored_count: 1, expires_at: '2027-02-14T14:00:00Z', ...overrides },
  });

  it('shows the count, keeps waiting workers out of "needs a PIN", and expires them after confirming', async () => {
    const expire = vi.spyOn(timekeepingKiosksApi, 'expireLegacyPins')
      .mockResolvedValue({ deleted_count: 1, legacy_pins: { key_configured: true, waiting_count: 0, stored_count: 0, expires_at: null } });
    const reload = vi.fn().mockResolvedValue(undefined);
    const notify = vi.fn();
    renderPanel(legacyWorkspace(), { reload, notify });

    const card = screen.getByTestId('workers-legacy-pins');
    expect(within(card).getByRole('heading', { name: 'AIRE PINs not yet moved: 1' })).toBeTruthy();
    expect(screen.getByTestId('workers-pin-count').textContent).toContain('1 worker needs a PIN');
    expect(screen.getAllByText('Keeps their AIRE PIN (moves at first sign-in)').length).toBeGreaterThan(0);

    fireEvent.click(within(card).getByRole('button', { name: 'Expire AIRE PINs' }));
    const dialog = await screen.findByRole('dialog');
    expect(dialog.textContent).toContain('1 AIRE PIN will stop working');
    fireEvent.click(within(dialog).getByRole('button', { name: 'Expire AIRE PINs' }));
    await waitFor(() => expect(expire).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(reload).toHaveBeenCalled());
    expect(notify).toHaveBeenCalledWith('success', 'Removed 1 AIRE PIN.');
  });

  it('shows the summary the expire returned even when the refresh after it fails', async () => {
    vi.spyOn(timekeepingKiosksApi, 'expireLegacyPins')
      .mockResolvedValue({ deleted_count: 1, legacy_pins: { key_configured: true, waiting_count: 0, stored_count: 0, expires_at: null } });
    const reload = vi.fn().mockRejectedValue(new Error('offline'));
    const notify = vi.fn();
    renderPanel(legacyWorkspace(), { reload, notify });

    fireEvent.click(within(screen.getByTestId('workers-legacy-pins')).getByRole('button', { name: 'Expire AIRE PINs' }));
    fireEvent.click(within(await screen.findByRole('dialog')).getByRole('button', { name: 'Expire AIRE PINs' }));
    await waitFor(() => expect(reload).toHaveBeenCalled());
    // Nothing stored any more, so the AIRE card goes away without waiting for the refresh.
    await waitFor(() => expect(screen.queryByTestId('workers-legacy-pins')).toBeNull());
    expect(notify).toHaveBeenCalledWith('success', 'Removed 1 AIRE PIN.');
    expect(notify).not.toHaveBeenCalledWith('error', expect.anything());
  });

  it('warns when the AIRE key is missing, and hides the expire action from the client portal', () => {
    render(
      <MemoryRouter>
        <ManagementAudience.Provider value="client">
          <KioskWorkersPanel workspace={legacyWorkspace({ key_configured: false, waiting_count: 0 })} notify={vi.fn()}
            reload={vi.fn().mockResolvedValue(undefined)} showSlips={vi.fn()} switchToWorkerCode={vi.fn().mockResolvedValue(true)} />
        </ManagementAudience.Provider>
      </MemoryRouter>,
    );
    const card = screen.getByTestId('workers-legacy-pins');
    expect(card.textContent).toContain('Payroll doesn’t have AIRE’s PIN key');
    expect(within(card).queryByRole('button', { name: 'Expire AIRE PINs' })).toBeNull();
  });

  it('keeps the card and the expire action when the time clocks are not on PIN only', () => {
    renderPanel({ ...legacyWorkspace(), settings: workspace([], 'worker_code_and_pin').settings });
    const card = screen.getByTestId('workers-legacy-pins');
    expect(card.textContent).toContain('can’t sign in until they do');
    expect(within(card).getByRole('button', { name: 'Expire AIRE PINs' })).toBeTruthy();
  });

  it('names workers whose AIRE PIN was refused, without the AIRE copy once nothing is stored', () => {
    // After Expire the key is removed on purpose (runbook step 6), so no missing-key warning either.
    renderPanel(legacyWorkspace({ stored_count: 0, waiting_count: 0, key_configured: false, conflict_employee_ids: [22] }));
    const card = screen.getByTestId('workers-legacy-pins');
    expect(within(card).getByTestId('workers-legacy-pin-conflicts').textContent).toContain('This worker needs a Payroll PIN: Test Bravo.');
    expect(card.textContent).not.toContain('Payroll doesn’t have AIRE’s PIN key');
    expect(card.textContent).not.toContain('These workers can sign in');
    expect(within(card).queryByRole('heading')).toBeNull();
    // Nothing stored, so nothing to expire.
    expect(within(card).queryByRole('button', { name: 'Expire AIRE PINs' })).toBeNull();
  });

  it('counts PINs to rotate: shorter than the minimum or carried over from AIRE', () => {
    renderPanel({ ...legacyWorkspace({ stored_count: 0, waiting_count: 0 }), pin_rotation_count: 2 });
    expect(screen.getByTestId('workers-pin-rotation').textContent)
      .toContain('2 workers should get a new PIN: shorter than 6 digits, or carried over from AIRE');
    expect(screen.queryByTestId('workers-legacy-pins')).toBeNull();
  });

  it('shows nothing when no AIRE PINs are stored', () => {
    renderPanel(legacyWorkspace({ stored_count: 0, waiting_count: 0 }));
    expect(screen.queryByTestId('workers-legacy-pins')).toBeNull();
  });
});
