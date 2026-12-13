// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { AdminKioskCredential, AdminKioskWorkerRow, TimekeepingKiosksWorkspace } from '@/services/timekeeping-kiosks';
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
        givePins={vi.fn().mockResolvedValue(true)}
        switchToWorkerCode={vi.fn().mockResolvedValue(true)}
        {...props}
      />
    </MemoryRouter>,
  );
}

afterEach(() => { cleanup(); vi.clearAllMocks(); });

describe('KioskWorkersPanel linked roster', () => {
  it('links every worker to their Employee page time hub', () => {
    renderPanel(workspace([worker('21', 'Ana Cruz', credential()), worker('22', 'Ben Santos', null)]));
    expect(screen.getByRole('link', { name: 'Ana Cruz' }).getAttribute('href')).toBe('/companies/7/employees/21#time-clock');
    expect(screen.getByRole('link', { name: 'Ben Santos' }).getAttribute('href')).toBe('/companies/7/employees/22#time-clock');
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

describe('KioskWorkersPanel audience and adapter', () => {
  it('shows the roster read-only for the client audience without an adapter', () => {
    renderPanel(workspace([worker('21', 'Ana Cruz', credential({ locked_until: '2999-01-01T00:00:00Z' }))], 'worker_code_and_pin'), { audience: 'client' });
    expect(screen.getByRole('link', { name: 'Ana Cruz' })).toBeTruthy();
    expect(screen.queryByRole('button', { name: /PIN/ })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Unlock' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Disable' })).toBeNull();
  });

  it('sends every change through a supplied adapter', async () => {
    const assignWorkerPin = vi.fn().mockResolvedValue({ pin: '482913', mode: 'generate', credential: credential() });
    const api = {
      assignWorkerPin, unlockWorkerCredential: vi.fn(), disableWorkerCredential: vi.fn(), configureWorkerCredential: vi.fn(),
      assignAllWorkerPins: vi.fn(), checkWorkerPin: vi.fn(),
    } as unknown as KioskWorkersApi;
    const showSlips = vi.fn();
    renderPanel(workspace([worker('21', 'Ana Cruz', null)]), { audience: 'client', api, showSlips });
    fireEvent.click(screen.getByRole('button', { name: 'Assign PIN' }));
    fireEvent.click(await screen.findByRole('radio', { name: 'Generate one' }));
    fireEvent.click(screen.getByRole('button', { name: 'Generate PIN' }));
    await waitFor(() => expect(assignWorkerPin).toHaveBeenCalledWith('21', { mode: 'generate' }));
    expect(showSlips).toHaveBeenCalledWith([expect.objectContaining({ employee_id: '21', pin: '482913' })]);
  });
});
