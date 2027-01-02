// @vitest-environment jsdom

import { StrictMode } from 'react';
import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CheckPrintGeneration, CheckPrintQueueResponse, CheckPrintRun } from '@/types';
import { UnifiedCheckPrintDialog } from './UnifiedCheckPrintDialog';
import { currentFilePurpose } from '@/lib/file-purpose';

const apiMocks = vi.hoisted(() => ({
  printQueue: vi.fn(),
  printRuns: vi.fn(),
  activePrintGeneration: vi.fn(),
  printGeneration: vi.fn(),
  printRunPdf: vi.fn(),
  createPrintGeneration: vi.fn(),
  updateCheckNumbers: vi.fn(),
  listPrinterProfiles: vi.fn(),
  selectPrinterProfile: vi.fn(),
  createPrinterProfile: vi.fn(),
}));

vi.mock('@/services/api', () => ({
  checksApi: {
    printQueue: apiMocks.printQueue,
    printRuns: apiMocks.printRuns,
    activePrintGeneration: apiMocks.activePrintGeneration,
    printGeneration: apiMocks.printGeneration,
    printRunPdf: apiMocks.printRunPdf,
    createPrintGeneration: apiMocks.createPrintGeneration,
    updateCheckNumbers: apiMocks.updateCheckNumbers,
   
  },
  printerProfilesApi: {
    list: apiMocks.listPrinterProfiles,
    selectForMe: apiMocks.selectPrinterProfile,
    create: apiMocks.createPrinterProfile,
  },
}));

const authMocks = vi.hoisted(() => ({ capabilities: new Set<string>() }));
vi.mock('@/contexts/AuthContext', () => ({
  // No signed-in user (null) unless a test grants capabilities, as before this mock.
  useOptionalAuth: () => (authMocks.capabilities.size > 0 ? { hasCapability: (capability: string) => authMocks.capabilities.has(capability) } : null),
}));

const WRITABLE = { id: 7, workspace_can_write: true };
const companyMocks = vi.hoisted(() => ({ active: null as { id: number; workspace_can_write: boolean } | null }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: companyMocks.active }) }));

const pdfMocks = vi.hoisted(() => ({ getDocument: vi.fn(), getPage: vi.fn(), destroy: vi.fn(), cancel: vi.fn() }));
vi.mock('pdfjs-dist/legacy/build/pdf.mjs', () => ({ GlobalWorkerOptions: { workerSrc: '' }, getDocument: pdfMocks.getDocument }));

const printerProfile = {
  id: 8,
  organization_id: 2,
  name: 'Payroll Room Printer',
  description: null,
  notes: null,
  check_stock_type: 'bottom_check' as const,
  check_offset_x: 0.125,
  check_offset_y: -0.05,
  check_layout_config: {},
  is_default: false,
  created_by_id: 1,
  created_by_name: 'Leon',
  updated_by_id: 1,
  updated_by_name: 'Leon',
  selection_count: 1,
  selected_for_current_user: true,
  lock_version: 3,
  created_at: '2026-09-22T00:00:00Z',
  updated_at: '2026-09-22T00:00:00Z',
};

const queue: CheckPrintQueueResponse = {
  items: [{
    key: 'payroll_item:7',
    source_type: 'payroll_item',
    source_id: 7,
    check_number: '4101',
    payee: 'Ada Trainer',
    amount: 800,
    kind: 'employee',
    kind_label: 'Employee check',
    status: 'unprinted',
    print_count: 0,
    printed_at: null,
    prepared_at: null,
    eligible: true,
    disabled_reason: null,
  }],
  meta: {
    total: 1,
    eligible: 1,
    unprinted: 1,
    prepared: 0,
    printed: 0,
    voided: 0,
    check_stock_type: 'bottom_check',
    // Above every number these tests type, so saving never moves it unless a test says so.
    next_check_number: 9000,
    slot_count: 1,
    printer_profile: { id: 8, name: 'Payroll Room Printer', check_stock_type: 'bottom_check', lock_version: 3, updated_at: '2026-09-22T00:00:00Z' },
  },
};

const savedRun: CheckPrintRun = {
  id: 42,
  pay_period_id: 9,
  status: 'confirmed',
  check_stock_type: 'bottom_check',
  printer_profile_id: 8,
  printer_profile_name: 'Payroll Room Printer',
  printer_profile_lock_version: 3,
  calibration_digest: 'b'.repeat(64),
  starting_slot: 1,
  selected_count: 1,
  manifest: [{ key: 'payroll_item:7', source_type: 'payroll_item', source_id: 7, check_number: '4101', payee: 'Ada Trainer', amount: '800.00' }],
  filename: 'checks.pdf',
  sha256: 'a'.repeat(64),
  byte_size: 100,
  generated_at: '2026-09-22T01:00:00Z',
  confirmed_at: '2026-09-22T01:05:00Z',
  created_by_id: 1,
  created_by_name: 'Leon',
  confirmed_by_id: 1,
  confirmed_by_name: 'Leon',
  confirmation_state: 'confirmed',
  confirmation_issue: null,
};

const generatedRun: CheckPrintRun = {
  ...savedRun,
  status: 'prepared',
  confirmed_at: null,
  confirmed_by_id: null,
  confirmed_by_name: null,
  confirmation_state: 'prepared',
  confirmation_issue: null,
};

const queuedGeneration: CheckPrintGeneration = {
  id: 90,
  pay_period_id: 9,
  status: 'queued',
  phase: 'queued',
  completed_items: 0,
  total_items: 1,
  error_code: null,
  error_message: null,
  check_print_run_id: null,
  created_at: new Date().toISOString(),
  started_at: null,
  completed_at: null,
  failed_at: null,
};

function queueOn(id: number, name: string): CheckPrintQueueResponse {
  return { ...queue, meta: { ...queue.meta, printer_profile: { ...queue.meta.printer_profile!, id, name } } };
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((res, rej) => { resolve = res; reject = rej; });
  return { promise, resolve, reject };
}

const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };

function renderDialog(props?: Partial<React.ComponentProps<typeof UnifiedCheckPrintDialog>>) {
  return render(
    <MemoryRouter>
      <UnifiedCheckPrintDialog open companyId={7} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} {...props} />
    </MemoryRouter>
  );
}

describe('UnifiedCheckPrintDialog', () => {
  beforeEach(() => {
    companyMocks.active = WRITABLE;
    pdfMocks.getPage.mockReset().mockResolvedValue({ getViewport: () => ({ width: 612, height: 792 }), render: () => ({ promise: Promise.resolve(), cancel: pdfMocks.cancel }) });
    pdfMocks.destroy.mockReset();
    pdfMocks.getDocument.mockReset().mockImplementation(() => ({ promise: Promise.resolve({ numPages: 2, getPage: pdfMocks.getPage }), destroy: pdfMocks.destroy }));
    apiMocks.printQueue.mockReset().mockResolvedValue(queue);
    apiMocks.printRuns.mockReset().mockResolvedValue({ check_print_runs: [] });
    apiMocks.activePrintGeneration.mockReset().mockResolvedValue({ check_print_generation: null });
    apiMocks.printGeneration.mockReset();
    const blob = new Blob(['%PDF-1.4'], { type: 'application/pdf' });
    Object.defineProperty(blob, 'arrayBuffer', { value: async () => new Uint8Array([37, 80, 68, 70]).buffer });
    apiMocks.printRunPdf.mockReset().mockResolvedValue({ blob, filename: 'checks.pdf' });
    apiMocks.createPrintGeneration.mockReset().mockResolvedValue({ check_print_generation: queuedGeneration });
    apiMocks.updateCheckNumbers.mockReset();
    apiMocks.listPrinterProfiles.mockReset().mockResolvedValue({ printer_profiles: [printerProfile], selections: [], active_printer_profile_id: 8 });
    apiMocks.selectPrinterProfile.mockReset().mockResolvedValue({ selection: { id: 1 } });
    apiMocks.createPrinterProfile.mockReset();
    vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:checks');
    vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  });

  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.restoreAllMocks();
  });

  it.each([[0, ' · version 1'], [2, ' · version 3'], [null, '']] as const)(
    'shows the saved printer revision for lock version %s',
    async (version, suffix) => {
      apiMocks.printRuns.mockResolvedValue({ check_print_runs: [{ ...generatedRun, printer_profile_lock_version: version }] });
      renderDialog();
      const verified = await screen.findByText('Saved checks verified');
      expect(verified.closest('[role="status"]')?.textContent).toBe(
        `Saved checks verified · #42 · Payroll Room Printer${suffix}`
      );
      const snapshot = screen.getByText('Saved printer settings');
      expect(snapshot.nextElementSibling?.textContent).toBe(`Payroll Room Printer${suffix}`);
      expect(screen.getByText(/^Printer settings saved with this PDF/).textContent).toBe(
        `Printer settings saved with this PDF${suffix}. Later printer changes leave this PDF as saved.`
      );
    }
  );

  it('bounds both desktop columns between fixed controls and stacks them in one mobile scroller', async () => {
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
    renderDialog();
    const sidebar = (await screen.findByText('Saved checks')).closest('aside')!;
    const grid = sidebar.parentElement!;
    const body = grid.parentElement!;
    expect(screen.getByRole('dialog').classList.contains('overflow-clip!')).toBe(true);
    expect(body.classList.contains('overflow-y-auto')).toBe(true);
    expect(body.classList.contains('lg:overflow-clip')).toBe(true);
    expect(grid.classList.contains('lg:h-full')).toBe(true);
    expect(grid.children).toHaveLength(2);
    for (const column of grid.children) {
      expect(column.classList.contains('lg:overflow-y-auto')).toBe(true);
    }
    expect(screen.getByText('Print checks').closest('.shrink-0')).toBeTruthy();
    expect(body.nextElementSibling?.classList.contains('shrink-0')).toBe(true);
  });

  it('moves keyboard focus inside the dialog as it opens, and keeps it there when loading finishes', async () => {
    const opener = document.createElement('button');
    document.body.appendChild(opener);
    // No animation frame runs (a background tab, or a scripted open), so the
    // shared Dialog's own initial focus never happens.
    const frames = vi.spyOn(window, 'requestAnimationFrame').mockImplementation(() => 0);
    const loading = deferred<CheckPrintQueueResponse>();
    apiMocks.printQueue.mockReturnValue(loading.promise);
    try {
      const view = renderDialog({ open: false });
      act(() => { (document.activeElement as HTMLElement | null)?.blur(); });
      expect(document.activeElement).toBe(document.body);
      view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
      const dialog = screen.getByRole('dialog', { name: 'Print checks' });
      expect(dialog.contains(document.activeElement)).toBe(true);

      // Loading swaps the workspace out and back; focus must not fall to the page.
      await act(async () => { loading.resolve(queue); });
      await screen.findAllByText('Ada Trainer');
      expect(document.activeElement).not.toBe(document.body);
      expect(screen.getByRole('dialog', { name: 'Print checks' }).contains(document.activeElement)).toBe(true);
    } finally {
      frames.mockRestore();
      opener.remove();
    }
  });

  describe('payment release hold', () => {
    const UNSEALED = 'This payroll was committed without a time record for its native hours. Review the native hours with an admin before releasing payment.';
    const STALE = 'Time changed after this payroll was committed. Record an approved late-correction plan that pays the change through one later payroll before releasing payment.';
    const UNSEALED_WORDS = /committed without a saved time record for its hours.*No one can clear this hold in the app, administrators included: contact support and give them this pay run’?'?s pay date\. Printing can resume once the hold is cleared\./;
    const paycheck = (id: number, reason: string | null, overrides: Partial<CheckPrintQueueResponse['items'][number]> = {}) => ({
      ...queue.items[0], key: `payroll_item:${id}`, source_id: id, check_number: String(4100 + id), payee: `Demo Worker ${id}`,
      eligible: reason === null, disabled_reason: reason, ...overrides,
    });
    const vendorCheck = (id: number) => ({
      ...queue.items[0], key: `non_employee_check:${id}`, source_type: 'non_employee_check' as const, source_id: id, check_number: String(4200 + id),
      payee: `Demo Vendor ${id}`, kind: 'non_employee' as const, kind_label: 'Non-employee check', eligible: true, disabled_reason: null,
    });
    const queueOf = (items: CheckPrintQueueResponse['items']): CheckPrintQueueResponse => ({
      items, meta: { ...queue.meta, total: items.length, eligible: items.filter((item) => item.eligible).length, unprinted: items.length },
    });
    const heldQueue = (reason: string): CheckPrintQueueResponse => queueOf([
      paycheck(7, reason),
      paycheck(8, reason),
      paycheck(9, 'Checks with no net pay cannot be printed', { amount: 0 }),
    ]);
    const hoverTitle = (button: HTMLElement): string => (button.parentElement as HTMLElement).title;

    const expectHeldButtons = (plainWords: RegExp, title: string, selectAllName: string) => {
      const banner = screen.getByRole('alert', { name: title });
      const reason = within(banner).getByText(plainWords);
      expect(reason.id).toBe('check-print-hold-reason');

      const selectAll = screen.getByRole('button', { name: selectAllName }) as HTMLButtonElement;
      expect(selectAll.disabled).toBe(true);
      // Disabled buttons take no pointer events, so the hover text is on the wrapper.
      expect(hoverTitle(selectAll)).toMatch(plainWords);
      expect(selectAll.getAttribute('aria-describedby')).toBe('check-print-hold-reason');

      const generate = screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement;
      expect(generate.disabled).toBe(true);
      expect(hoverTitle(generate)).toMatch(plainWords);
      expect(generate.getAttribute('aria-describedby')?.split(' ')).toEqual(['check-print-hold-footer', 'check-print-hold-reason']);
      expect(document.getElementById('check-print-hold-footer')?.textContent).toMatch(/Payment is on hold, so no checks can print yet/);
      return banner;
    };

    it('explains an unsealed payroll hold in plain words and on both disabled buttons', async () => {
      apiMocks.printQueue.mockResolvedValue(heldQueue(UNSEALED));
      renderDialog();
      await screen.findByText('Demo Worker 8');
      const banner = expectHeldButtons(UNSEALED_WORDS, 'Printing is paused: payment is on hold for 2 paychecks', 'Select all checks (0 of 2 can print)');
      // The server's exact wording stays visible so nothing factual is lost.
      expect(within(banner).getByText(`Payroll's note: ${UNSEALED}`)).toBeTruthy();
      expect(within(banner).queryByText(/then you can print/i)).toBeNull();
      // The no-net-pay check keeps its own reason and does not count as held.
      expect(screen.getAllByText('Checks with no net pay cannot be printed').length).toBeGreaterThan(0);
    });

    it('explains a time-changed-after-commit hold the same way', async () => {
      apiMocks.printQueue.mockResolvedValue(heldQueue(STALE));
      renderDialog();
      await screen.findByText('Demo Worker 8');
      const banner = expectHeldButtons(/changed time after this payroll was committed.*An Organization Admin clears it by opening the pay run and recording an approved late-correction plan.*Printing can resume once the hold is cleared/,
        'Printing is paused: payment is on hold for 2 paychecks', 'Select all checks (0 of 2 can print)');
      expect(within(banner).getByText(`Payroll's note: ${STALE}`)).toBeTruthy();
      // A way forward: a link to the pay run, where the plan is recorded. It
      // doesn't tell someone who can't clear the hold to clear it.
      expect(within(banner).getByRole('link', { name: 'Go to the pay run' }).getAttribute('href')).toBe('/pay-periods/9');
      expect(within(banner).queryByRole('link', { name: /clear the hold/ })).toBeNull();
    });

    it('tells someone who can clear a time-changed hold that they can, rather than to ask an admin', async () => {
      authMocks.capabilities = new Set(['approve_late_time_correction']);
      try {
        apiMocks.printQueue.mockResolvedValue(heldQueue(STALE));
        const onOpenChange = vi.fn();
        renderDialog({ onOpenChange });
        await screen.findByText('Demo Worker 8');
        const banner = screen.getByRole('alert', { name: 'Printing is paused: payment is on hold for 2 paychecks' });
        expect(within(banner).getByText(/You can clear it: open the pay run and record an approved late-correction plan there/)).toBeTruthy();
        expect(within(banner).queryByText(/Ask an administrator|An Organization Admin clears it/)).toBeNull();
        fireEvent.click(within(banner).getByRole('link', { name: 'Go to the pay run to clear the hold' }));
        expect(onOpenChange).toHaveBeenCalledWith(false);
      } finally {
        authMocks.capabilities = new Set();
      }
    });

    it('never sends an admin to ask an admin about a hold no one can clear in the app', async () => {
      authMocks.capabilities = new Set(['approve_late_time_correction']);
      try {
        apiMocks.printQueue.mockResolvedValue(heldQueue(UNSEALED));
        renderDialog();
        await screen.findByText('Demo Worker 8');
        const banner = screen.getByRole('alert', { name: 'Printing is paused: payment is on hold for 2 paychecks' });
        expect(within(banner).getByText(UNSEALED_WORDS)).toBeTruthy();
        expect(within(banner).queryByText(/Ask an administrator/)).toBeNull();
        expect(within(banner).queryByRole('link', { name: /clear the hold/ })).toBeNull();
      } finally {
        authMocks.capabilities = new Set();
      }
    });

    it('hides the printer, numbering and slot controls while printing is paused, and shows them when a check can print', async () => {
      apiMocks.printQueue.mockResolvedValue({ ...heldQueue(UNSEALED), meta: { ...heldQueue(UNSEALED).meta, printer_profile: null, check_stock_type: 'first_hawaiian_4up' } });
      const view = renderDialog();
      await screen.findByText('Demo Worker 8');
      const printer = screen.getByRole('region', { name: 'Printer' });
      expect(within(printer).getByText(/Printing is paused, so there is no printer to choose yet/)).toBeTruthy();
      expect(within(printer).queryByRole('combobox', { name: 'Printer profile' })).toBeNull();
      expect(within(printer).queryByRole('button', { name: /Choose a printer|Change printer/ })).toBeNull();
      expect(screen.queryByText('No printer chosen yet')).toBeNull();
      expect(screen.queryByText(/Choose a printer before you save the checks/)).toBeNull();
      expect(screen.queryByText('Number checks starting from')).toBeNull();
      expect(screen.queryByText('First sheet starts at slot')).toBeNull();
      // The way to set printers up stays.
      expect(within(printer).getByRole('link', { name: /Check printing setup/ })).toBeTruthy();
      view.unmount();

      // A hold on one paycheck leaves the rest printable: the controls are back.
      const correction = 'Connect corrected hours and wait for Source confirmation before preparing or issuing payment';
      apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, correction), paycheck(8, null)]));
      renderDialog();
      await screen.findByText('Demo Worker 8');
      expect(screen.getByRole('combobox', { name: 'Printer profile' })).toBeTruthy();
      expect(screen.getByText('Number checks starting from')).toBeTruthy();
      expect(screen.queryByText(/Printing is paused, so there is no printer to choose yet/)).toBeNull();
    });

    it('keeps a failed printer switch’s Try again and Keep the saved printer when a hold arrives with the reload', async () => {
      const user = userEvent.setup();
      apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
      renderDialog();
      const choose = await screen.findByRole('combobox', { name: 'Printer profile' });
      // The reload after the switch brings a hold, and still the old printer.
      apiMocks.printQueue.mockResolvedValue(heldQueue(UNSEALED));
      await user.selectOptions(choose, '9');

      const printer = await screen.findByRole('region', { name: 'Printer' });
      const failed = await within(printer).findByRole('alert');
      expect(failed.textContent).toContain("Couldn't switch the printer. Try again.");
      expect(within(failed).getByRole('button', { name: 'Try again' })).toBeTruthy();
      expect(within(failed).getByRole('button', { name: 'Keep the saved printer' })).toBeTruthy();
      // The note above the checks sends people "Under Printing on" to these buttons.
      expect(screen.getByText(/The printer switch didn't finish/)).toBeTruthy();
      expect(within(printer).getByText('Printing on')).toBeTruthy();
      // The ordinary printer choice stays hidden while printing is paused.
      expect(within(printer).getByText(/Printing is paused, so there is no printer to choose yet/)).toBeTruthy();
      expect(within(printer).queryByRole('combobox', { name: 'Printer profile' })).toBeNull();
      expect(within(printer).queryByRole('button', { name: /Choose a printer|Change printer/ })).toBeNull();

      await user.click(within(failed).getByRole('button', { name: 'Keep the saved printer' }));
      await waitFor(() => expect(within(printer).queryByRole('alert')).toBeNull());
      expect(within(printer).getByText(/Printing is paused, so there is no printer to choose yet/)).toBeTruthy();
      expect(within(printer).queryByRole('combobox', { name: 'Printer profile' })).toBeNull();
    });

    it('says 1 paycheck for a single held paycheck', async () => {
      apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, UNSEALED)]));
      renderDialog();
      await screen.findByText('Demo Worker 7');
      expectHeldButtons(UNSEALED_WORDS, 'Printing is paused: payment is on hold for 1 paycheck', 'Select all checks (0 of 1 can print)');
    });

    it('holds a non-employee check with the pay run, under every source filter', async () => {
      const user = userEvent.setup();
      apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, UNSEALED), vendorCheck(21)]));
      renderDialog();
      await screen.findByText('Demo Vendor 21');
      const banner = expectHeldButtons(UNSEALED_WORDS, 'Printing is paused: payment is on hold for 1 paycheck', 'Select all checks (0 of 2 can print)');
      expect(within(banner).getByText(/The other check on this pay run waits too: all checks for this payday wait/)).toBeTruthy();
      screen.getAllByRole('checkbox', { name: 'Select check 4221' }).forEach((box) => expect((box as HTMLInputElement).disabled).toBe(true));
      expect(screen.getAllByText("Waiting for this pay run's payment hold. See the note at the top.").length).toBeGreaterThan(0);

      await user.click(screen.getByRole('button', { name: 'Non-employees' }));
      expectHeldButtons(UNSEALED_WORDS, 'Printing is paused: payment is on hold for 1 paycheck', 'Select all shown (0 of 1 can print)');
      await user.click(screen.getByRole('button', { name: 'Employees' }));
      expectHeldButtons(UNSEALED_WORDS, 'Printing is paused: payment is on hold for 1 paycheck', 'Select all shown (0 of 1 can print)');
      expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();
    });

    it('keeps a one-paycheck hold to that paycheck, so other checks stay selectable under filters', async () => {
      const user = userEvent.setup();
      const correction = 'Connect corrected hours and wait for Source confirmation before preparing or issuing payment';
      apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, correction), paycheck(8, null), vendorCheck(21)]));
      renderDialog();
      await screen.findByText('Demo Vendor 21');
      const banner = screen.getByRole('alert', { name: 'Printing is paused: payment is on hold for 1 paycheck' });
      expect(within(banner).getByText(correction).id).toBe('check-print-hold-reason');
      expect(within(banner).queryByText(/waits too/)).toBeNull();
      await user.click(screen.getByRole('button', { name: 'Clear selection' }));

      await user.click(screen.getByRole('button', { name: 'Employees' }));
      const selectShown = screen.getByRole('button', { name: 'Select all shown (1 of 2 can print)' }) as HTMLButtonElement;
      expect(selectShown.disabled).toBe(false);
      expect(selectShown.hasAttribute('aria-describedby')).toBe(false);
      await user.click(selectShown);
      const generate = screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement;
      expect(generate.disabled).toBe(false);
      expect(generate.hasAttribute('aria-describedby')).toBe(false);
      expect(hoverTitle(generate)).toBe('');
      expect(document.getElementById('check-print-hold-footer')).toBeNull();

      await user.click(screen.getByRole('button', { name: 'Non-employees' }));
      expect(screen.getByRole('button', { name: 'Select all shown (1)' })).toBeTruthy();
      expect(screen.getByRole('alert', { name: 'Printing is paused: payment is on hold for 1 paycheck' })).toBeTruthy();
    });

    it('lists distinct holds together next to ordinary voided and no-pay checks', async () => {
      apiMocks.printQueue.mockResolvedValue(queueOf([
        paycheck(7, UNSEALED),
        paycheck(8, 'Payroll time is no longer authorized to pay this payroll.'),
        paycheck(9, 'Voided checks cannot be printed', { status: 'voided' }),
        paycheck(10, 'Checks with no net pay cannot be printed', { amount: 0 }),
      ]));
      renderDialog();
      await screen.findByText('Demo Worker 10');
      const banner = expectHeldButtons(/committed without a saved time record.*Payroll time is no longer authorized to pay this payroll\./,
        'Printing is paused: payment is on hold for 2 paychecks', 'Select all checks (0 of 2 can print)');
      // Only the translated message is repeated as Payroll's note.
      expect(within(banner).getByText(`Payroll's note: ${UNSEALED}`)).toBeTruthy();
      expect(within(banner).queryByText(/Voided|no net pay/)).toBeNull();
    });

    it('shows an unfamiliar hold in the server words', async () => {
      const other = 'Payroll time is no longer authorized to pay this payroll.';
      apiMocks.printQueue.mockResolvedValue(heldQueue(other));
      renderDialog();
      await screen.findByText('Demo Worker 8');
      const banner = expectHeldButtons(/no longer authorized/, 'Printing is paused: payment is on hold for 2 paychecks', 'Select all checks (0 of 2 can print)');
      expect(within(banner).getByText(other).id).toBe('check-print-hold-reason');
      expect(within(banner).queryByText(/Payroll's note/)).toBeNull();
    });

    describe('with the W-F hold rule on', () => {
      const UNCONFIRMED = "Time clock hours were recorded for dates this payroll covers, but they weren't part of it when it was committed. An Organization Admin needs to check whether those hours were already paid before payment is released.";
      const MISSING_SEAL = "This payroll was paid from time clock hours, but its saved time record is missing. Contact support with this pay run's pay date. Admins can't clear this one.";
      const UNCONFIRMED_BODY = /Someone needs to check whether those hours were already paid\. Nothing is wrong with the checks themselves, and no amounts have changed\./;
      const TITLE = 'Printing is paused for this payroll';

      afterEach(() => { authMocks.capabilities = new Set(); });

      it('shows an Organization Admin the plain words and the review button, with no server note', async () => {
        authMocks.capabilities = new Set(['confirm_payroll_time_source', 'approve_late_time_correction']);
        apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, UNCONFIRMED), paycheck(8, UNCONFIRMED), vendorCheck(21)]));
        const onOpenChange = vi.fn();
        renderDialog({ onOpenChange });
        await screen.findByText('Demo Worker 8');

        const banner = expectHeldButtons(UNCONFIRMED_BODY, TITLE, 'Select all checks (0 of 3 can print)');
        expect(within(banner).getByText('Review the hours and mark each worker as already paid or still owed. It takes your second sign-in step.')).toBeTruthy();
        expect(within(banner).getByText('Other checks on this pay run wait as well, because the print file covers the whole pay run.')).toBeTruthy();
        expect(within(banner).queryByText(/Payroll's note/)).toBeNull();
        expect(within(banner).queryByText(/Ask an Organization Admin/)).toBeNull();
        // The vendor check waits with the pay run and says why.
        // Every row, the held paychecks too, reads the short note, never the server's sentence.
        expect(screen.getAllByText("Waiting on this payroll's time review. See the note at the top.").length).toBeGreaterThanOrEqual(3);
        expect(screen.queryByText(UNCONFIRMED)).toBeNull();

        const review = within(banner).getByRole('link', { name: 'Review time for this payroll' });
        expect(review.getAttribute('href')).toBe('/companies/7/pay-runs/9/work#payroll-source-freshness');
        fireEvent.click(review);
        expect(onOpenChange).toHaveBeenCalledWith(false);
      });

      it('tells other staff to ask an Organization Admin, with a button to open the pay run', async () => {
        apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, UNCONFIRMED)]));
        renderDialog();
        await screen.findByText('Demo Worker 7');

        const banner = screen.getByRole('alert', { name: TITLE });
        expect(within(banner).getByText("Ask an Organization Admin to open this pay run and choose Review time for this payroll. Don't write replacement checks by hand: the hours could be paid twice.")).toBeTruthy();
        expect(within(banner).getByRole('link', { name: 'Open the pay run' }).getAttribute('href')).toBe('/companies/7/pay-runs/9/work#payroll-source-freshness');
        expect(within(banner).queryByRole('link', { name: 'Review time for this payroll' })).toBeNull();
      });

      it.each([
        ['can only view this company', { id: 7, workspace_can_write: false }],
        ['is working in another company', { id: 8, workspace_can_write: true }],
      ])('tells an Organization Admin who %s who can clear it', async (_name, active) => {
        authMocks.capabilities = new Set(['confirm_payroll_time_source']);
        companyMocks.active = active;
        apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, UNCONFIRMED)]));
        renderDialog();
        await screen.findByText('Demo Worker 7');

        const banner = screen.getByRole('alert', { name: TITLE });
        expect(within(banner).getByText(/^Ask an Organization Admin to open this pay run/)).toBeTruthy();
        expect(within(banner).getAllByRole('link').map((link) => link.textContent)).toEqual(['Open the pay run']);
      });

      it.each([['on', '/companies/7/pay-runs/9/work#payroll-source-freshness'], [undefined, '/pay-periods/9']] as const)('links a time-changed hold to the time review only with the rule on (%s)', async (rule, href) => {
        const held = queueOf([paycheck(7, STALE, { hold_code: 'payroll_source_changed' })]);
        apiMocks.printQueue.mockResolvedValue({ ...held, meta: { ...held.meta, hold_rule: rule } });
        renderDialog();
        await screen.findByText('Demo Worker 7');
        expect(screen.getByRole('link', { name: 'Go to the pay run' }).getAttribute('href')).toBe(href);
      });

      it('shows the missing record hold with a link to the pay run and nothing to clear, for any role', async () => {
        authMocks.capabilities = new Set(['confirm_payroll_time_source']);
        apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, MISSING_SEAL), paycheck(8, MISSING_SEAL)]));
        renderDialog();
        await screen.findByText('Demo Worker 8');

        const banner = expectHeldButtons(/saved time record is missing\. Contact support with this pay run's pay date\. Admins can't clear this one\./, TITLE, 'Select all checks (0 of 2 can print)');
        expect(within(banner).getAllByRole('link').map((link) => [link.textContent, link.getAttribute('href')])).toEqual([['Open the pay run', '/companies/7/pay-runs/9/work#payroll-source-freshness']]);
        expect(within(banner).queryByText(/Payroll's note/)).toBeNull();
      });

      it('chooses the words by hold_code, not the sentence', async () => {
        const reworded = 'Payment waits for an Organization Admin to review this payroll’s time clock hours.';
        apiMocks.printQueue.mockResolvedValue(queueOf([
          paycheck(7, reworded, { hold_code: 'payroll_source_unconfirmed' }),
          paycheck(8, reworded, { hold_code: 'payroll_source_unconfirmed' }),
        ]));
        renderDialog();
        await screen.findByText('Demo Worker 8');
        expectHeldButtons(UNCONFIRMED_BODY, TITLE, 'Select all checks (0 of 2 can print)');
        expect(screen.queryByText(reworded)).toBeNull();
      });

      it('trusts a null hold_code over matching words', async () => {
        apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, UNCONFIRMED, { hold_code: null })]));
        renderDialog();
        await screen.findByText('Demo Worker 7');
        expect(screen.queryByText(TITLE)).toBeNull();
        expect(screen.getByRole('alert', { name: 'Printing is paused: payment is on hold for 1 paycheck' })).toBeTruthy();
      });

      it('keeps today’s words when the code is payroll_source_unsealed (rule off)', async () => {
        apiMocks.printQueue.mockResolvedValue(queueOf([
          paycheck(7, UNSEALED, { hold_code: 'payroll_source_unsealed' }),
          paycheck(8, UNSEALED, { hold_code: 'payroll_source_unsealed' }),
        ]));
        renderDialog();
        await screen.findByText('Demo Worker 8');
        const banner = expectHeldButtons(UNSEALED_WORDS, 'Printing is paused: payment is on hold for 2 paychecks', 'Select all checks (0 of 2 can print)');
        expect(within(banner).getByText(`Payroll's note: ${UNSEALED}`)).toBeTruthy();
        expect(screen.queryByText(TITLE)).toBeNull();
      });

      it('keeps today’s words when the code is payroll_source_changed', async () => {
        apiMocks.printQueue.mockResolvedValue(queueOf([paycheck(7, STALE, { hold_code: 'payroll_source_changed' })]));
        renderDialog();
        await screen.findByText('Demo Worker 7');
        const banner = screen.getByRole('alert', { name: 'Printing is paused: payment is on hold for 1 paycheck' });
        expect(within(banner).getByText(`Payroll's note: ${STALE}`)).toBeTruthy();
      });

      it('keeps today’s words for the unsealed hold, which only exists with the rule off', async () => {
        authMocks.capabilities = new Set(['confirm_payroll_time_source']);
        apiMocks.printQueue.mockResolvedValue(heldQueue(UNSEALED));
        renderDialog();
        await screen.findByText('Demo Worker 8');

        const banner = expectHeldButtons(UNSEALED_WORDS, 'Printing is paused: payment is on hold for 2 paychecks', 'Select all checks (0 of 2 can print)');
        expect(within(banner).getByText(`Payroll's note: ${UNSEALED}`)).toBeTruthy();
        expect(within(banner).queryByRole('link', { name: 'Review time for this payroll' })).toBeNull();
        expect(screen.queryByText(TITLE)).toBeNull();
      });
    });

    it('shows no hold banner and keeps select-all and generate working for a normal pay run', async () => {
      const user = userEvent.setup();
      renderDialog();
      await screen.findByText('Ada Trainer');
      expect(screen.queryByText(/Printing is paused/)).toBeNull();
      expect(document.getElementById('check-print-hold-reason')).toBeNull();
      await user.click(screen.getByRole('button', { name: 'Clear selection' }));
      const selectAll = screen.getByRole('button', { name: 'Select all checks (1)' }) as HTMLButtonElement;
      expect(hoverTitle(selectAll)).toBe('');
      expect(selectAll.hasAttribute('aria-describedby')).toBe(false);
      await user.click(selectAll);
      const generate = screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement;
      expect(generate.disabled).toBe(false);
      expect(generate.hasAttribute('aria-describedby')).toBe(false);
      expect(screen.getByText('Payroll Room Printer', { selector: 'strong' })).toBeTruthy();
      await user.click(generate);
      expect(apiMocks.createPrintGeneration).toHaveBeenCalledTimes(1);
    });
  });

  it('renders both saved pages compact and enlarged without another preparation', async () => {
    const user = userEvent.setup();
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
    const onPackageGenerated = vi.fn();
    renderDialog({ onPackageGenerated });
    await screen.findByText('Page 1 of 2');
    expect(screen.getByLabelText('Page 1 preview').tagName).toBe('CANVAS');
    await user.click(screen.getByRole('button', { name: 'Next' }));
    await screen.findByText('Page 2 of 2');
    await user.click(screen.getByRole('button', { name: 'Enlarge' }));
    const expanded = await screen.findByRole('dialog', { name: `Review saved checks #${generatedRun.id}` });
    await within(expanded).findByText('Page 1 of 2');
    await user.click(within(expanded).getByRole('button', { name: 'Next' }));
    await within(expanded).findByText('Page 2 of 2');
    expect(within(expanded).getByLabelText('Page 2 preview').tagName).toBe('CANVAS');
    expect(screen.queryByTitle('Expanded check package preview')).toBeNull();
    expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();
    expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();
    expect(onPackageGenerated).not.toHaveBeenCalled();
  });

  it('shows rendering failure while retaining the verified original download', async () => {
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
    pdfMocks.getDocument.mockImplementation(() => ({ promise: Promise.reject(new Error('Unsupported PDF rendering')), destroy: pdfMocks.destroy }));
    renderDialog();
    expect(await screen.findByRole('alert')).toHaveProperty('textContent', expect.stringContaining('PDF could not be displayed'));
    expect(screen.getByRole('button', { name: 'Download' })).toBeTruthy();
    expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();
    expect(apiMocks.printRunPdf).toHaveBeenCalledExactlyOnceWith(generatedRun.id);
  });

  it('opens the original PDF only after a fresh server check', async () => {
    const user = userEvent.setup();
    const popup = { opener: window, location: { replace: vi.fn() }, close: vi.fn() };
    const open = vi.spyOn(window, 'open').mockReturnValue(popup as unknown as Window);
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    const response = deferred<{ blob: Blob; filename: string }>();
    apiMocks.printRunPdf.mockReturnValueOnce(response.promise);

    await user.click(screen.getByRole('button', { name: 'Open saved PDF to print' }));
    expect(apiMocks.printRunPdf.mock.calls).toEqual([[generatedRun.id], [generatedRun.id]]);
    expect(popup.location.replace).not.toHaveBeenCalled();
    response.resolve({ blob: new Blob(['%PDF']), filename: 'checks.pdf' });
    await waitFor(() => expect(popup.location.replace).toHaveBeenCalledExactlyOnceWith('blob:checks'));
    expect(popup.opener).toBeNull();
    expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();
    expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();
    open.mockRestore();
  });

  it('says why the saved checks are fetched: to look at, to print, to save', async () => {
    const user = userEvent.setup();
    const open = vi.spyOn(window, 'open').mockReturnValue({ location: { replace: vi.fn() }, close: vi.fn() } as unknown as Window);
    const purposes: unknown[] = [];
    const savedPdf = apiMocks.printRunPdf.getMockImplementation()!;
    apiMocks.printRunPdf.mockImplementation((...args: unknown[]) => { purposes.push(currentFilePurpose()); return savedPdf(...args); });
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
    renderDialog();
    await screen.findByText('Page 1 of 2');

    await user.click(screen.getByRole('button', { name: 'Open saved PDF to print' }));
    await waitFor(() => expect((screen.getByRole('button', { name: 'Download' }) as HTMLButtonElement).disabled).toBe(false));
    await user.click(screen.getByRole('button', { name: 'Download' }));

    await waitFor(() => expect(purposes).toEqual(['view', 'print', 'save']));
    open.mockRestore();
  });

  it('closes the expanded preview when the server refuses to release the saved package', async () => {
    const user = userEvent.setup();
    const popup = { opener: window, location: { replace: vi.fn() }, close: vi.fn() };
    const open = vi.spyOn(window, 'open').mockReturnValue(popup as unknown as Window);
    try {
      apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
      renderDialog();
      await screen.findByText('Page 1 of 2');
      await user.click(screen.getByRole('button', { name: 'Enlarge' }));
      const expanded = await screen.findByRole('dialog', { name: 'Review saved checks #42' });
      apiMocks.printRunPdf.mockRejectedValueOnce(new Error('Printing is paused for this payroll.'));

      await user.click(within(expanded).getByRole('button', { name: 'Open saved PDF to print' }));

      expect(await screen.findByText('Printing is paused for this payroll.')).toBeTruthy();
      expect(popup.close).toHaveBeenCalledOnce();
      expect(popup.location.replace).not.toHaveBeenCalled();
      await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Review saved checks #42' })).toBeNull());
      expect(screen.queryByLabelText('Page 1 preview')).toBeNull();
      expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    } finally {
      open.mockRestore();
    }
  });

  it.each([
    ['closes the open copy and reloads the checks when a download is refused', 422, false],
    ['keeps the open copy when a download only fails to connect', 0, true],
  ])('%s', async (_name, status, stays) => {
    const user = userEvent.setup();
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    await user.click(screen.getByRole('button', { name: 'Enlarge' }));
    const expanded = await screen.findByRole('dialog', { name: 'Review saved checks #42' });
    const loads = apiMocks.printQueue.mock.calls.length;
    apiMocks.printRunPdf.mockRejectedValueOnce(Object.assign(new Error('Printing is paused for this payroll.'), { status }));

    await user.click(within(expanded).getByRole('button', { name: 'Download' }));

    expect(await screen.findByText('Printing is paused for this payroll.')).toBeTruthy();
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Review saved checks #42' }) !== null).toBe(stays));
    expect(apiMocks.printQueue.mock.calls.length - loads).toBe(stays ? 0 : 1);
  });

  it.each([[true, 1], [false, 0]])('leaves the package that is open now alone when an earlier download is refused late (hold rule on=%s: %i reload)', async (ruleOn, reloads) => {
    const user = userEvent.setup();
    if (ruleOn) apiMocks.printQueue.mockResolvedValue({ ...queue, meta: { ...queue.meta, hold_rule: 'on' } });
    const other = { ...savedRun, id: 41 };
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun, other] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    let refuse!: (reason: Error) => void;
    apiMocks.printRunPdf.mockReturnValueOnce(new Promise((_, reject) => { refuse = reject; }));
    await user.click(screen.getByRole('button', { name: 'Download' }));

    await user.click(screen.getByRole('button', { name: /Saved checks #41/ }));
    await waitFor(() => expect(apiMocks.printRunPdf).toHaveBeenLastCalledWith(41));
    await screen.findByText('Page 1 of 2');
    const loads = apiMocks.printQueue.mock.calls.length;
    await act(async () => { refuse(Object.assign(new Error('Printing is paused.'), { status: 409 })); });

    expect(await screen.findByText("Saved checks #42 wasn't downloaded: Printing is paused.")).toBeTruthy();
    expect(apiMocks.printQueue.mock.calls.length - loads).toBe(reloads);
    expect(screen.getByText('Page 1 of 2')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(false);
  });

  // The reload a late refusal starts, while another package is open.
  async function reloadWith(next: CheckPrintQueueResponse) {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue({ ...queue, meta: { ...queue.meta, hold_rule: 'on' } });
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun, { ...savedRun, id: 41 }] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    let refuse!: (reason: Error) => void;
    apiMocks.printRunPdf.mockReturnValueOnce(new Promise((_, reject) => { refuse = reject; }));
    await user.click(screen.getByRole('button', { name: 'Download' }));
    await user.click(screen.getByRole('button', { name: /Saved checks #41/ }));
    await waitFor(() => expect(apiMocks.printRunPdf).toHaveBeenLastCalledWith(41));
    await screen.findByText('Page 1 of 2');
    await user.click(screen.getByRole('button', { name: 'Enlarge' }));
    await screen.findByRole('dialog', { name: 'Review saved checks #41' });
    const loads = apiMocks.printQueue.mock.calls.length;
    apiMocks.printQueue.mockResolvedValue(next);
    await act(async () => { refuse(Object.assign(new Error('Printing is paused.'), { status: 409 })); });
    await waitFor(() => expect(apiMocks.printQueue.mock.calls.length - loads).toBe(1));
    return user;
  }
  const printable = () => !(screen.getByRole('button', { name: 'Open saved PDF to print', hidden: true }) as HTMLButtonElement).disabled;

  it.each(['payroll_source_unconfirmed', 'payroll_source_changed', 'payroll_source_missing_seal'])('a reload that finds the payroll on hold (%s) closes the open copy', async (hold_code) => {
    await reloadWith({ ...queue, meta: { ...queue.meta, hold_rule: 'on' }, items: queue.items.map((item) => ({ ...item, eligible: false, disabled_reason: 'Payment is on hold.', hold_code })) });
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Review saved checks #41' })).toBeNull());
    expect(screen.queryByText('Page 1 of 2')).toBeNull();
    expect(printable()).toBe(false);
  });

  it('a reload that finds no hold keeps the open copy', async () => {
    await reloadWith({ ...queue, meta: { ...queue.meta, hold_rule: 'on' } });
    await act(async () => { await new Promise((resolve) => setTimeout(resolve, 20)); });
    expect(screen.getByRole('dialog', { name: 'Review saved checks #41' })).toBeTruthy();
    await userEvent.setup().click(screen.getByRole('button', { name: 'Back to saved checks' }));
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Review saved checks #41' })).toBeNull());
    expect(screen.getByText('Page 1 of 2')).toBeTruthy();
    expect(printable()).toBe(true);
  });

  it('closes the open copy when its download is refused after the same package was opened again', async () => {
    const user = userEvent.setup();
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    let refuse!: (reason: Error) => void;
    apiMocks.printRunPdf.mockReturnValueOnce(new Promise((_, reject) => { refuse = reject; }));
    await user.click(screen.getByRole('button', { name: 'Download' }));
    await user.click(screen.getByRole('button', { name: /Saved checks #42/ }));
    await screen.findByText('Page 1 of 2');
    await act(async () => { refuse(Object.assign(new Error('Printing is paused.'), { status: 409 })); });

    expect(await screen.findByText('Printing is paused.')).toBeTruthy();
    await waitFor(() => expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true));
    expect(apiMocks.printQueue).toHaveBeenCalledTimes(2);
  });

  it('never shows a preview that was still loading when the package was refused', async () => {
    const user = userEvent.setup();
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    let refuse!: (reason: Error) => void;
    let preview!: (pdf: { blob: Blob; filename: string }) => void;
    apiMocks.printRunPdf.mockReturnValueOnce(new Promise((_, reject) => { refuse = reject; }))
      .mockReturnValueOnce(new Promise((resolve) => { preview = resolve; }));
    await user.click(screen.getByRole('button', { name: 'Download' }));
    await user.click(screen.getByRole('button', { name: /Saved checks #42/ }));
    await act(async () => { refuse(Object.assign(new Error('Printing is paused.'), { status: 409 })); });
    await act(async () => { preview({ blob: new Blob(['%PDF']), filename: 'checks.pdf' }); });

    expect(await screen.findByText('Printing is paused.')).toBeTruthy();
    expect(screen.queryByText('Page 1 of 2')).toBeNull();
    expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    await waitFor(() => expect((screen.getByRole('button', { name: 'Retry preview' }) as HTMLButtonElement).disabled).toBe(false));
  });

  it('reloads the checks when a saved package is refused, so a new hold shows', async () => {
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    apiMocks.printRunPdf.mockRejectedValue(Object.assign(new Error('Printing is paused.'), { status: 409 }));
    renderDialog();

    expect(await screen.findByText(/the preview did not load: Printing is paused\./)).toBeTruthy();
    await waitFor(() => expect(apiMocks.printQueue).toHaveBeenCalledTimes(2));
  });

  it('destroys the renderer and ignores late page responses after closing the workspace', async () => {
    let resolvePage!: (page: { getViewport: () => { width: number; height: number }; render: () => { promise: Promise<void>; cancel: () => void } }) => void;
    pdfMocks.getPage.mockReturnValue(new Promise((resolve) => { resolvePage = resolve; }));
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
    const view = renderDialog();
    await screen.findByText('Page 1 of 2');
    await waitFor(() => expect(pdfMocks.getPage).toHaveBeenCalled());
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    const paint = vi.fn(() => ({ promise: Promise.resolve(), cancel: vi.fn() }));
    await act(async () => { resolvePage({ getViewport: () => ({ width: 612, height: 792 }), render: paint }); });
    expect(paint).not.toHaveBeenCalled();
    expect(pdfMocks.destroy).toHaveBeenCalled();
    expect(screen.queryByLabelText('Page 1 preview')).toBeNull();
  });

  it('keeps legacy packages inspectable but disables all original-file printing', async () => {
    const user = userEvent.setup();
    const legacy = { ...savedRun, status: 'generated' as const, confirmed_at: null, confirmation_state: 'legacy' as const };
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [legacy] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    expect(screen.getByText('These are older saved checks. Get them ready again before you mark them issued or paid.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Enlarge' }));
    const expanded = await screen.findByRole('dialog', { name: 'Review saved checks #42' });
    expect((within(expanded).getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    expect(within(expanded).queryByRole('button', { name: 'Open to print' })).toBeNull();
  });

  it('reopens the latest immutable package without generating another PDF', async () => {
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    expect(await screen.findByText('Saved checks #42')).toBeTruthy();
    expect(screen.getByText('Saved checks')).toBeTruthy();
    expect(screen.getByText('What gets saved')).toBeTruthy();
    expect(apiMocks.printRunPdf).toHaveBeenCalledWith(42);
    expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();
  });

  it('keeps prepared checks visible and allows an intentional second package', async () => {
    const user = userEvent.setup();
    const printedQueue: CheckPrintQueueResponse = {
      ...queue,
      items: [{ ...queue.items[0], status: 'prepared', prepared_at: '2026-09-22T01:05:00Z' }],
      meta: { ...queue.meta, unprinted: 0, prepared: 1 },
    };
    apiMocks.printQueue.mockResolvedValue(printedQueue);
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    expect(await screen.findByText('Saved checks #42')).toBeTruthy();
    expect(screen.getByText('Ada Trainer')).toBeTruthy();
    await user.selectOptions(screen.getByRole('combobox', { name: 'Check status' }), 'unprepared');
    expect(screen.queryByText('Ada Trainer')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Get more checks ready' }));

    expect((screen.getByRole('combobox', { name: 'Check status' }) as HTMLSelectElement).value).toBe('all');
    // Nothing is picked for you: every check was saved before.
    expect(screen.getByText('All these checks are already saved.')).toBeTruthy();
    expect(screen.getByText('Ada Trainer')).toBeTruthy();
    const generateButton = screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement;
    expect(generateButton.disabled).toBe(true);

    await user.click(screen.getByRole('checkbox', { name: 'Select check 4101' }));
    expect(screen.getByText(/selected check was saved before/)).toBeTruthy();
    expect(generateButton.disabled).toBe(false);
    await user.click(generateButton);

    expect(apiMocks.createPrintGeneration).toHaveBeenCalledWith(9, expect.objectContaining({ payrollItemIds: [7] }));
  });

  it('shows delivered and paid checks in the prepared filter', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue({
      ...queue,
      items: [
        { ...queue.items[0], status: 'delivered' },
        { ...queue.items[0], key: 'non_employee_check:8', source_type: 'non_employee_check', source_id: 8, payee: 'Tax Office', kind: 'non_employee', status: 'paid' },
      ],
    });
    renderDialog();

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Check status' }), 'prepared');
    expect(screen.getByText('Ada Trainer')).toBeTruthy();
    expect(screen.getByText('Tax Office')).toBeTruthy();
    expect(screen.getByText('Paid')).toBeTruthy();
  });

  it('resets check filters when the workspace reopens', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue({
      ...queue,
      items: [{ ...queue.items[0], status: 'printed' }],
      meta: { ...queue.meta, unprinted: 0, printed: 1 },
    });
    const onOpenChange = vi.fn();
    const onPackageGenerated = vi.fn();
    const dialog = (open: boolean) => (
      <MemoryRouter>
        <UnifiedCheckPrintDialog open={open} payPeriodId={9} onOpenChange={onOpenChange} onPackageGenerated={onPackageGenerated} />
      </MemoryRouter>
    );
    const view = render(dialog(true));
    expect(await screen.findByText('Ada Trainer')).toBeTruthy();
    await user.selectOptions(screen.getByRole('combobox', { name: 'Check status' }), 'unprepared');
    expect(screen.queryByText('Ada Trainer')).toBeNull();

    view.rerender(dialog(false));
    view.rerender(dialog(true));
    expect(await screen.findByText('Ada Trainer')).toBeTruthy();
    expect((screen.getByRole('combobox', { name: 'Check status' }) as HTMLSelectElement).value).toBe('all');
  });

  it('keeps an explicitly selected printed check through a printer-profile refresh', async () => {
    const user = userEvent.setup();
    const alternateProfile = { ...printerProfile, id: 19, name: 'Office Printer' };
    apiMocks.printQueue.mockResolvedValue({
      ...queue,
      items: [{ ...queue.items[0], status: 'printed' }],
      meta: { ...queue.meta, unprinted: 0, printed: 1 },
    });
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, alternateProfile], selections: [], active_printer_profile_id: 8 });
    renderDialog();

    const checkbox = await screen.findByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement;
    expect(checkbox.checked).toBe(false);
    await user.click(checkbox);
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '19');

    await waitFor(() => expect(apiMocks.printQueue).toHaveBeenCalledTimes(2));
    expect(checkbox.checked).toBe(true);
    expect(apiMocks.selectPrinterProfile).toHaveBeenCalledWith('bottom_check', 19);
  });

  it('drops a selection when a check becomes printed during a printer-profile refresh', async () => {
    const user = userEvent.setup();
    const alternateProfile = { ...printerProfile, id: 19, name: 'Office Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, alternateProfile], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue({
      ...queue,
      items: [{ ...queue.items[0], status: 'printed', printed_at: '2026-09-22T01:05:00Z' }],
      meta: { ...queue.meta, unprinted: 0, printed: 1 },
    });
    renderDialog();

    const checkbox = await screen.findByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement;
    expect(checkbox.checked).toBe(true);
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '19');

    await waitFor(() => expect(apiMocks.printQueue).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(checkbox.checked).toBe(false));
  });

  it('starts a background generation with a unique key and real selection', async () => {
    const user = userEvent.setup();
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));

    expect(apiMocks.createPrintGeneration).toHaveBeenCalledWith(9, expect.objectContaining({
      idempotencyKey: expect.any(String),
      printerProfileId: 8,
      printerProfileLockVersion: 3,
      payrollItemIds: [7],
    }));
    expect(await screen.findByText('Getting checks ready')).toBeTruthy();
    expect(screen.getByText(/You can close this window while we get the checks ready/)).toBeTruthy();
  });

  it('opens a ready generation returned directly by an idempotent create retry', async () => {
    const user = userEvent.setup();
    apiMocks.printRuns
      .mockResolvedValueOnce({ check_print_runs: [] })
      .mockResolvedValueOnce({ check_print_runs: [generatedRun] });
    apiMocks.createPrintGeneration.mockResolvedValue({
      check_print_generation: {
        ...queuedGeneration,
        status: 'ready',
        phase: 'ready',
        completed_items: 1,
        check_print_run_id: generatedRun.id,
        completed_at: new Date().toISOString(),
      },
    });
    const preview = deferred<{ blob: Blob }>();
    apiMocks.printRunPdf.mockReturnValueOnce(preview.promise);
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));

    expect(await screen.findByText('Saved checks #42')).toBeTruthy();
    const print = screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement;
    expect(print.disabled).toBe(true);
    expect(screen.queryByText('Saved checks verified')).toBeNull();
    preview.resolve({ blob: new Blob(['%PDF']) });
    expect(await screen.findByText('Saved checks verified')).toBeTruthy();
    expect(print.disabled).toBe(false);
    expect(apiMocks.printRunPdf).toHaveBeenCalledWith(42);
    expect(screen.queryByRole('button', { name: 'Confirm printed correctly' })).toBeNull();
  });

  it('reconnects to an active generation and announces progress', async () => {
    apiMocks.activePrintGeneration.mockResolvedValue({
      check_print_generation: { ...queuedGeneration, status: 'processing', phase: 'rendering', completed_items: 1, total_items: 3 },
    });
    apiMocks.printGeneration.mockResolvedValue({
      check_print_generation: { ...queuedGeneration, status: 'processing', phase: 'rendering', completed_items: 2, total_items: 3 },
    });
    renderDialog();

    expect(await screen.findByText('1 of 3 checks')).toBeTruthy();
    expect(screen.getByRole('progressbar')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Getting checks ready…' }).getAttribute('aria-busy')).toBe('true');
  });

  it('refreshes prepared checks after polling completes while package history is loading', async () => {
    const preparedQueue: CheckPrintQueueResponse = {
      ...queue,
      items: [{ ...queue.items[0], status: 'prepared', prepared_at: '2026-09-22T01:05:00Z' }],
      meta: { ...queue.meta, unprinted: 0, prepared: 1 },
    };
    let resolveHistory!: (value: { check_print_runs: CheckPrintRun[] }) => void;
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(preparedQueue);
    apiMocks.printRuns
      .mockResolvedValueOnce({ check_print_runs: [] })
      .mockReturnValueOnce(new Promise((resolve) => { resolveHistory = resolve; }));
    apiMocks.activePrintGeneration.mockResolvedValue({
      check_print_generation: { ...queuedGeneration, status: 'processing', phase: 'rendering' },
    });
    apiMocks.printGeneration.mockResolvedValue({
      check_print_generation: { ...queuedGeneration, status: 'ready', phase: 'ready', check_print_run_id: generatedRun.id },
    });
    const onPackageGenerated = vi.fn();
    renderDialog({ onPackageGenerated });

    await waitFor(() => expect(apiMocks.printGeneration).toHaveBeenCalledTimes(1));
    await act(async () => { resolveHistory({ check_print_runs: [generatedRun] }); });

    await waitFor(() => expect(onPackageGenerated).toHaveBeenCalledTimes(1));
    expect(apiMocks.printQueue).toHaveBeenCalledTimes(2);
    expect(screen.getByText('Saved checks #42')).toBeTruthy();
  });

  it('keeps the selection after failure and retries with a new idempotency key', async () => {
    const user = userEvent.setup();
    apiMocks.printGeneration.mockResolvedValue({
      check_print_generation: {
        ...queuedGeneration,
        status: 'failed',
        phase: 'failed',
        error_code: 'generation_failed',
        error_message: 'The package could not be generated. Try again.',
        failed_at: new Date().toISOString(),
      },
    });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    expect(await screen.findByText('Checks could not be saved', {}, { timeout: 2500 })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Try again with the same selection' }));

    await waitFor(() => expect(apiMocks.createPrintGeneration).toHaveBeenCalledTimes(2));
    const firstKey = apiMocks.createPrintGeneration.mock.calls[0][1].idempotencyKey;
    const secondKey = apiMocks.createPrintGeneration.mock.calls[1][1].idempotencyKey;
    expect(firstKey).not.toBe(secondKey);
    expect(apiMocks.createPrintGeneration.mock.calls[1][1].payrollItemIds).toEqual([7]);
  });

  it.each(['queued', 'failed'] as const)('after a failure (%s first), waits for the current checks and keeps only the ones that were ticked', async (firstStatus) => {
    const user = userEvent.setup();
    const failed = { ...queuedGeneration, status: 'failed' as const, phase: 'failed' as const, error_code: 'generation_failed',
      error_message: 'The package could not be generated. Try again.', failed_at: new Date().toISOString() };
    const two = { ...queue, items: [queue.items[0], { ...queue.items[0], key: 'payroll_item:8', source_id: 8, check_number: '4102', payee: 'Ben Trainer' }] };
    let refuse!: (reason: Error) => void;
    apiMocks.printQueue.mockReset();
    apiMocks.printQueue.mockResolvedValueOnce(two)
      .mockReturnValueOnce(new Promise((_, reject) => { refuse = reject; }))
      .mockResolvedValue(two);
    apiMocks.createPrintGeneration.mockResolvedValue({ check_print_generation: firstStatus === 'failed' ? failed : queuedGeneration });
    apiMocks.printGeneration.mockResolvedValue({ check_print_generation: failed });
    renderDialog();

    await user.click(await screen.findByRole('checkbox', { name: 'Select check 4102' }));
    await user.click(screen.getByRole('button', { name: 'Get checks ready' }));
    await screen.findByText('Checks could not be saved', {}, { timeout: 2500 });
    await waitFor(() => expect(apiMocks.printQueue).toHaveBeenCalledTimes(2));
    const retry = screen.getByRole('button', { name: 'Try again with the same selection' }) as HTMLButtonElement;
    expect(retry.disabled).toBe(true);

    await act(async () => { refuse(new Error('Network error')); });
    expect(await screen.findByText("Couldn't load the current checks. Try again.")).toBeTruthy();
    expect(retry.disabled).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Try again' }));

    await waitFor(() => expect(retry.disabled).toBe(false));
    expect((screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).checked).toBe(true);
    expect((screen.getByRole('checkbox', { name: 'Select check 4102' }) as HTMLInputElement).checked).toBe(false);
  });

  it('loads the current checks before another try when the package could not be started', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockReset();
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue({ ...queue, items: [{ ...queue.items[0], check_number: '4201' }] });
    apiMocks.createPrintGeneration.mockRejectedValueOnce(Object.assign(new Error('Printing is busy. Try again.'), { status: 503 }));
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));

    expect(await screen.findByText('Printing is busy. Try again.')).toBeTruthy();
    expect(await screen.findByText(/#4101 \(Ada Trainer\) was renumbered to #4201/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('after a failure, takes out a check someone renumbered meanwhile and says so', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockReset();
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue({ ...queue, items: [{ ...queue.items[0], check_number: '4201' }] });
    apiMocks.printGeneration.mockResolvedValue({ check_print_generation: { ...queuedGeneration, status: 'failed', phase: 'failed',
      error_code: 'generation_failed', error_message: 'A check changed.', failed_at: new Date().toISOString() } });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    await screen.findByText('Checks could not be saved', {}, { timeout: 2500 });

    expect(await screen.findByText(/#4101 \(Ada Trainer\) was renumbered to #4201/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Try again with the same selection' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.getByText('Select at least one check first.')).toBeTruthy();
  });

  it('blocks a failed-generation retry while visible check numbers are unsaved', async () => {
    const user = userEvent.setup();
    apiMocks.printGeneration.mockResolvedValue({
      check_print_generation: {
        ...queuedGeneration,
        status: 'failed',
        phase: 'failed',
        error_code: 'generation_failed',
        error_message: 'The package could not be generated. Try again.',
        failed_at: new Date().toISOString(),
      },
    });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    expect(await screen.findByText('Checks could not be saved', {}, { timeout: 2500 })).toBeTruthy();
    const numberInput = screen.getByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(numberInput);
    await user.type(numberInput, '4200');

    const retry = screen.getByRole('button', { name: 'Try again with the same selection' }) as HTMLButtonElement;
    expect(retry.disabled).toBe(true);
    expect(screen.getByText('Save or discard the check-number changes first.')).toBeTruthy();
    expect(apiMocks.createPrintGeneration).toHaveBeenCalledTimes(1);

    await user.click(screen.getByRole('button', { name: 'Discard' }));
    expect(retry.disabled).toBe(false);
  });

  it('reuses the pending generation key after a transport failure', async () => {
    const user = userEvent.setup();
    apiMocks.createPrintGeneration
      .mockRejectedValueOnce(new Error('Network connection lost'))
      .mockResolvedValueOnce({ check_print_generation: queuedGeneration });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    expect(await screen.findByText('Network connection lost')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Get checks ready' }));

    await waitFor(() => expect(apiMocks.createPrintGeneration).toHaveBeenCalledTimes(2));
    expect(apiMocks.createPrintGeneration.mock.calls[0][1].idempotencyKey)
      .toBe(apiMocks.createPrintGeneration.mock.calls[1][1].idempotencyKey);
  });

  it('reconnects to a generation whose start response was lost', async () => {
    const user = userEvent.setup();
    apiMocks.createPrintGeneration.mockRejectedValueOnce(new Error('Request timed out'));
    apiMocks.activePrintGeneration
      .mockResolvedValueOnce({ check_print_generation: null })
      .mockResolvedValueOnce({ check_print_generation: queuedGeneration });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));

    expect(await screen.findByText('Getting checks ready')).toBeTruthy();
    expect(screen.queryByText('Request timed out')).toBeNull();
  });

  it('requires unsaved check-number edits to be discarded before opening history', async () => {
    const user = userEvent.setup();
    const confirmSpy = vi.spyOn(window, 'confirm')
      .mockReturnValueOnce(false)
      .mockReturnValueOnce(true);
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    expect(await screen.findByText('Saved checks #42')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Get more checks ready' }));
    const numberInput = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(numberInput);
    await user.type(numberInput, '4200');
    const historyPackage = screen.getByRole('button', { name: /Saved checks #42 · 1 checks/ });

    await user.click(historyPackage);
    expect(confirmSpy).toHaveBeenCalledTimes(1);
    expect(apiMocks.printRunPdf).toHaveBeenCalledTimes(1);
    expect(screen.getByText('1 unsaved check-number change')).toBeTruthy();

    await user.click(historyPackage);
    await waitFor(() => expect(apiMocks.printRunPdf).toHaveBeenCalledTimes(2));
    expect(screen.queryByText('1 unsaved check-number change')).toBeNull();
  });

  it('ignores a generation response from a closed or replaced workspace', async () => {
    const user = userEvent.setup();
    let resolveGeneration!: (value: { check_print_generation: CheckPrintGeneration }) => void;
    apiMocks.createPrintGeneration.mockReturnValue(new Promise((resolve) => {
      resolveGeneration = resolve;
    }));
    const onOpenChange = vi.fn();
    const onPackageGenerated = vi.fn();
    const view = render(
      <MemoryRouter>
        <UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={onOpenChange} onPackageGenerated={onPackageGenerated} />
      </MemoryRouter>
    );

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    await waitFor(() => expect(apiMocks.createPrintGeneration).toHaveBeenCalledTimes(1));
    view.rerender(
      <MemoryRouter>
        <UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={onOpenChange} onPackageGenerated={onPackageGenerated} />
      </MemoryRouter>
    );
    view.rerender(
      <MemoryRouter>
        <UnifiedCheckPrintDialog open payPeriodId={10} onOpenChange={onOpenChange} onPackageGenerated={onPackageGenerated} />
      </MemoryRouter>
    );
    resolveGeneration({ check_print_generation: queuedGeneration });

    expect(await screen.findByRole('button', { name: 'Get checks ready' })).toBeTruthy();
    expect(screen.queryByText('Getting checks ready')).toBeNull();
  });

  it('notifies prepared payroll before preview loading and ignores late history after workspace changes', async () => {
    const user = userEvent.setup();
    let resolveHistory!: (value: { check_print_runs: CheckPrintRun[] }) => void;
    apiMocks.printRuns
      .mockResolvedValueOnce({ check_print_runs: [] })
      .mockReturnValueOnce(new Promise((resolve) => { resolveHistory = resolve; }))
      .mockResolvedValue({ check_print_runs: [] });
    apiMocks.createPrintGeneration.mockResolvedValue({
      check_print_generation: { ...queuedGeneration, status: 'ready', check_print_run_id: generatedRun.id },
    });
    const onPackageGenerated = vi.fn();
    const view = renderDialog({ onPackageGenerated });

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    await waitFor(() => expect(apiMocks.printRuns).toHaveBeenCalledTimes(2));
    expect(onPackageGenerated).toHaveBeenCalledOnce();
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={onPackageGenerated} /></MemoryRouter>);
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={10} onOpenChange={vi.fn()} onPackageGenerated={onPackageGenerated} /></MemoryRouter>);
    await screen.findByRole('button', { name: 'Get checks ready' });

    await act(async () => { resolveHistory({ check_print_runs: [generatedRun] }); });
    expect(apiMocks.printQueue).toHaveBeenCalledTimes(2);
    expect(onPackageGenerated).toHaveBeenCalledOnce();
  });

  it('blocks printing and confirmation for an outdated package and offers replacement generation', async () => {
    const user = userEvent.setup();
    const outdatedRun: CheckPrintRun = {
      ...savedRun,
      status: 'generated',
      confirmed_at: null,
      confirmation_state: 'outdated',
      confirmation_issue: 'Check #4101 changed after this package was generated.',
    };
    apiMocks.printQueue.mockResolvedValue({
      ...queue,
      items: [{ ...queue.items[0], status: 'printed' }],
      meta: { ...queue.meta, unprinted: 0, printed: 1 },
    });
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [outdatedRun] });
    renderDialog();

    expect(await screen.findByText('These saved checks are outdated.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.queryByRole('button', { name: 'Confirm printed correctly' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Get replacement checks ready' })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Get replacement checks ready' }));
    expect((await screen.findByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).checked).toBe(false);
  });
  const threeChecks = (status: 'unprinted' | 'prepared'): CheckPrintQueueResponse => ({
    ...queue,
    items: [
      { ...queue.items[0], status },
      { ...queue.items[0], key: 'payroll_item:10', source_id: 10, check_number: '4102', payee: 'Ben Cruz', status },
      { ...queue.items[0], key: 'non_employee_check:11', source_type: 'non_employee_check', source_id: 11, check_number: '4103', payee: 'Treasurer of Guam', kind: 'non_employee', kind_label: 'Tax payment', status,
        version: '2026-12-01T00:00:00.000000Z~c3' },
    ],
  });

  it('selects every check in one click to print an already prepared payroll again, and still warns', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
    expect(screen.getByText('All these checks are already saved.')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Select all 3 checks' }));

    expect(screen.getByText('3 selected checks were saved before. Review your selection before saving the checks again.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Select all checks (3)' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Get checks ready' }));
    expect(apiMocks.createPrintGeneration).toHaveBeenCalledWith(9, expect.objectContaining({ payrollItemIds: [7, 10], nonEmployeeCheckIds: [11] }));
  });

  it('numbers the selected checks in order from a starting number, keeping leading zeros, and saves only on request', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('unprinted'));
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 3, check_print_queue: threeChecks('unprinted') });
    renderDialog();

    await user.type(await screen.findByRole('textbox', { name: 'Number checks starting from' }), '03127');
    await user.click(screen.getByRole('button', { name: 'Fill 3 numbers' }));

    expect((screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }) as HTMLInputElement).value).toBe('03127');
    expect((screen.getByRole('textbox', { name: 'Check number for Ben Cruz' }) as HTMLInputElement).value).toBe('03128');
    expect((screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement).value).toBe('03129');
    expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();

    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
    expect(apiMocks.updateCheckNumbers).toHaveBeenCalledWith(9, [
      { source_type: 'payroll_item', source_id: 7, check_number: '03127' },
      { source_type: 'payroll_item', source_id: 10, check_number: '03128' },
      // A standalone check's row says the number and saved version the list showed.
      { source_type: 'non_employee_check', source_id: 11, check_number: '03129', expected_check_number: '4103', expected_version: '2026-12-01T00:00:00.000000Z~c3' },
    ], expect.any(String));
  });

  it('names the other check when a number is typed twice, but not for two saved spellings nobody touched', async () => {
    const user = userEvent.setup();
    const queue = threeChecks('unprinted');
    queue.items[0].check_number = '03128';
    queue.items[1].check_number = '3128';
    apiMocks.printQueue.mockResolvedValue(queue);
    renderDialog();

    const ada = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    expect(ada.getAttribute('aria-invalid')).toBe('false');
    const tax = screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' });
    await user.clear(tax);
    await user.type(tax, '3128');

    expect(ada.getAttribute('aria-invalid')).toBe('true');
    expect(screen.getAllByText("Check #3128 is also on Ada Trainer's check and 1 more.").length).toBeGreaterThan(0);
    expect((screen.getByRole('button', { name: 'Save check numbers' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('names the record that already uses a refused number, links to it, and closes the dialog to open it', async () => {
    const user = userEvent.setup();
    const onOpenChange = vi.fn();
    apiMocks.updateCheckNumbers.mockRejectedValue(Object.assign(new Error('used'), { status: 422, data: {
      code: 'check_number_conflict', error: 'Check number 3129 is already used by the GRT check for November 2026 (#03129). Use a different number.',
      conflict: { number: '3129', kind: 'payment', live: true, description: 'the GRT check for November 2026 (#03129)',
        message: 'Check number 3129 is already used by the GRT check for November 2026 (#03129). Use a different number.',
        link: { path: '/checks-payments?payment=78', label: 'Open that check' } } } }));
    renderDialog({ onOpenChange });

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '3129');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toBe('Not saved. Check #3129 is already used by the GRT check for November 2026 (#03129). Put back the saved numbers, or type a different number.');
    const link = screen.getByRole('link', { name: 'Open that check' });
    expect(link.getAttribute('href')).toBe('/checks-payments?payment=78');
    await user.click(link);
    expect(onOpenChange).toHaveBeenCalledWith(false);
  });

  it('refuses a starting number that is not a check number, in plain words', async () => {
    const user = userEvent.setup();
    renderDialog();
    await user.type(await screen.findByRole('textbox', { name: 'Number checks starting from' }), '31a');
    await user.click(screen.getByRole('button', { name: 'Fill 1 number' }));
    expect(screen.getByRole('alert').textContent).toBe('Enter the first check number using digits only, for example 03127.');
    expect((screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }) as HTMLInputElement).value).toBe('4101');
  });

  it('shows a number the server refused next to Save and on the field that holds it', async () => {
    const user = userEvent.setup();
    apiMocks.updateCheckNumbers.mockRejectedValue(new Error('Check number 3129 is already used by another non-employee check'));
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '3129');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toBe('Not saved. Check number 3129 is already used by another non-employee check. Change the number marked in red, then save again.');
    expect(screen.getAllByText('#3129 is already used. Pick another number.').length).toBeGreaterThan(0);
    expect(field.getAttribute('aria-invalid')).toBe('true');

    await user.clear(field);
    await user.type(field, '3130');
    expect(screen.queryByText(/Not saved\./)).toBeNull();
    expect(field.getAttribute('aria-invalid')).toBe('false');
  });

  it('names the printer the package will be lined up for before it is saved, with a way to setup', async () => {
    renderDialog();
    expect((await screen.findByTestId('selected-printer')).textContent).toBe('Payroll Room Printer');
    expect(screen.getByText('Payroll Room Printer', { selector: 'strong' })).toBeTruthy();
    expect(screen.getByRole('link', { name: /Check printing setup/ }).getAttribute('href')).toBe('/check-settings?return_to=%2F');
    expect(screen.getByRole('button', { name: 'Change printer' })).toBeTruthy();
  });

  it('keeps filled check numbers when you switch printers', async () => {
    const user = userEvent.setup();
    const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue
      .mockResolvedValueOnce(queue)
      .mockResolvedValue({ ...queue, meta: { ...queue.meta, printer_profile: { ...queue.meta.printer_profile!, id: 9, name: 'Office Printer' } } });
    renderDialog();

    await user.type(await screen.findByRole('textbox', { name: 'Number checks starting from' }), '03127');
    await user.click(screen.getByRole('button', { name: 'Fill 1 number' }));
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '9');

    await waitFor(() => expect(screen.getByTestId('selected-printer').textContent).toBe('Office Printer'));
    expect(apiMocks.selectPrinterProfile).toHaveBeenCalledWith('bottom_check', 9);
    expect((screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }) as HTMLInputElement).value).toBe('03127');
    expect(screen.getByRole('button', { name: 'Save check numbers' })).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('keeps the printer manager from starting a second printer change while one is saving', async () => {
    const user = userEvent.setup();
    const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };
    const frontDesk = { ...printerProfile, id: 10, name: 'Front Desk Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter, frontDesk], selections: [], active_printer_profile_id: 8 });
    let finishPrinter!: () => void;
    apiMocks.selectPrinterProfile.mockReturnValueOnce(new Promise((resolve) => { finishPrinter = () => resolve({ selection: { id: 9 } }); }));
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(queueOn(9, 'Office Printer'));
    renderDialog();

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    await user.click(screen.getByRole('button', { name: 'Change printer' }));
    const manager = await screen.findByRole('dialog', { name: 'Choose a printer' });
    const frontDeskButton = within(manager).getByRole('button', { name: 'Use Front Desk Printer' }) as HTMLButtonElement;
    expect(frontDeskButton.disabled).toBe(true);
    // A second choice while the first is saving sends nothing.
    fireEvent.click(frontDeskButton);
    expect(apiMocks.selectPrinterProfile).toHaveBeenCalledTimes(1);

    await act(async () => { finishPrinter(); });
    await waitFor(() => expect((within(manager).getByRole('button', { name: 'Use Front Desk Printer' }) as HTMLButtonElement).disabled).toBe(false));
  });

  it('ignores a printer change that finishes after the window was closed and opened again', async () => {
    const user = userEvent.setup();
    const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    let finishPrinter!: () => void;
    apiMocks.selectPrinterProfile.mockReturnValueOnce(new Promise((resolve) => { finishPrinter = () => resolve({ selection: { id: 9 } }); }));
    const view = renderDialog();

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    await screen.findByTestId('selected-printer');
    const loadsBefore = apiMocks.printQueue.mock.calls.length;

    await act(async () => { finishPrinter(); });

    expect(apiMocks.printQueue.mock.calls.length).toBe(loadsBefore);
    expect(screen.getByTestId('selected-printer').textContent).toBe('Payroll Room Printer');
    expect(screen.queryByRole('alert')).toBeNull();
  });

  it('shows the saved numbers from the save itself, without another load', async () => {
    const user = userEvent.setup();
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 1, check_print_queue: { ...queue, items: [{ ...queue.items[0], check_number: '5000' }] } });
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '5000');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    await waitFor(() => expect(screen.queryByRole('button', { name: 'Save check numbers' })).toBeNull());
    expect((screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }) as HTMLInputElement).value).toBe('5000');
    expect(apiMocks.printQueue).toHaveBeenCalledOnce();
  });

  it('says a save worked even when the list could not refresh afterwards', async () => {
    const user = userEvent.setup();
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 1 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockRejectedValue(new Error('Network down'));
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '5000');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    expect(await screen.findByText("The check numbers were saved, but the list didn't refresh. Close and reopen Print checks to see them.")).toBeTruthy();
    expect(screen.queryByText(/Not saved\./)).toBeNull();
  });

  it('asks before leaving for Check printing setup with unsaved check numbers', async () => {
    const user = userEvent.setup();
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    renderDialog();
    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '4200');
    await user.click(screen.getByRole('link', { name: /Check printing setup/ }));
    expect(confirm).toHaveBeenCalledWith('Leave without saving the check-number changes?');
    expect((screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }) as HTMLInputElement).value).toBe('4200');
  });

  it('keeps every selected check after saving filled numbers, so the package has all of them', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    const renumbered = threeChecks('unprinted');
    renumbered.items = renumbered.items.map((item, index) => ({ ...item, check_number: `0312${7 + index}` }));
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 3, check_print_queue: renumbered });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
    await user.click(screen.getByRole('button', { name: 'Select all 3 checks' }));
    await user.type(screen.getByRole('textbox', { name: 'Number checks starting from' }), '03127');
    await user.click(screen.getByRole('button', { name: 'Fill 3 numbers' }));
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Save check numbers' })).toBeNull());

    await user.click(screen.getByRole('button', { name: 'Get checks ready' }));
    expect(apiMocks.createPrintGeneration).toHaveBeenCalledWith(9, expect.objectContaining({ payrollItemIds: [7, 10], nonEmployeeCheckIds: [11] }));
  });

  it('ignores a printer list from a closed window that arrives late', async () => {
    const user = userEvent.setup();
    const stalePrinter = { ...printerProfile, id: 30, name: 'Stale Printer' };
    let finishRetry!: (ok: boolean) => void;
    apiMocks.listPrinterProfiles
      .mockRejectedValueOnce(new Error('Printers unavailable'))
      .mockReturnValueOnce(new Promise((resolve, reject) => {
        finishRetry = (ok) => ok
          ? resolve({ printer_profiles: [printerProfile, stalePrinter], selections: [], active_printer_profile_id: 8 })
          : reject(new Error('Old window failed'));
      }));
    const view = renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Retry printer profiles' }));
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    const printers = await screen.findByRole('combobox', { name: 'Printer profile' });
    await waitFor(() => expect(within(printers).getAllByRole('option').map((option) => option.textContent)).toContain('Payroll Room Printer'));

    await act(async () => { finishRetry(true); });
    expect(within(printers).queryByRole('option', { name: 'Stale Printer' })).toBeNull();
  });

  it('ignores a failed printer list from a closed window', async () => {
    const user = userEvent.setup();
    let failRetry!: () => void;
    apiMocks.listPrinterProfiles
      .mockRejectedValueOnce(new Error('Printers unavailable'))
      .mockReturnValueOnce(new Promise((_resolve, reject) => { failRetry = () => reject(new Error('Old window failed')); }));
    const view = renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Retry printer profiles' }));
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    await screen.findByRole('combobox', { name: 'Printer profile' });

    await act(async () => { failRetry(); });
    expect(screen.queryByText('Old window failed')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Retry printer profiles' })).toBeNull();
  });

  it('leaves printed non-employee checks out of the number fill and says why', async () => {
    const user = userEvent.setup();
    const mixed = threeChecks('unprinted');
    mixed.items[2] = { ...mixed.items[2], status: 'printed', print_count: 1 };
    apiMocks.printQueue.mockResolvedValue(mixed);
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 2, check_print_queue: mixed });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Clear selection' }));
    await user.type(screen.getByRole('textbox', { name: 'Number checks starting from' }), '03127');
    expect(screen.getByText('Leaves out 1 non-employee check that was already printed. A printed non-employee check keeps its number.')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Fill 2 numbers' }));

    expect((screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' }) as HTMLInputElement).value).toBe('4103');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
    expect(apiMocks.updateCheckNumbers).toHaveBeenCalledWith(9, [
      { source_type: 'payroll_item', source_id: 7, check_number: '03127' },
      { source_type: 'payroll_item', source_id: 10, check_number: '03128' },
    ], expect.any(String));
  });

  it('shows every check when selecting all to reprint under a filter, so the selection and the number fill match', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
    await user.click(screen.getByRole('button', { name: 'Employees' }));
    expect(screen.queryByText('Treasurer of Guam')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Show and select all 3 checks' }));

    expect(screen.getByRole('textbox', { name: 'Check number for Treasurer of Guam' })).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Fill 3 numbers' })).toBeTruthy();
    expect((screen.getByRole('checkbox', { name: 'Select check 4103' }) as HTMLInputElement).checked).toBe(true);
  });

  it('asks before leaving for the calibration library from the printer manager with unsaved check numbers', async () => {
    const user = userEvent.setup();
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    renderDialog();
    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '4200');
    await user.click(screen.getByRole('button', { name: 'Change printer' }));
    const manager = await screen.findByRole('dialog', { name: 'Choose a printer' });
    await user.click(within(manager).getByRole('link', { name: /Add or adjust a printer on the Check printing setup page/ }));

    expect(confirm).toHaveBeenCalledWith('Leave without saving the check-number changes?');
    expect((screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }) as HTMLInputElement).value).toBe('4200');
  });
  // Codex round 2, #1 and #2: a printer switch is one blocking, visible step.
  it('makes a printer switch one visible step: the worksheet is read-only until a fresh list confirms the printer', async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(queueOn(9, 'Office Printer'));
    const selection = deferred<{ selection: { id: number } }>();
    apiMocks.selectPrinterProfile.mockReturnValue(selection.promise);
    renderDialog({ printerStepTimeoutMs: 60_000 });

    const printers = await screen.findByRole('combobox', { name: 'Printer profile' });
    await user.selectOptions(printers, '9');

    const region = screen.getByRole('region', { name: 'Printer' });
    expect(region.getAttribute('aria-busy')).toBe('true');
    expect(within(region).getByText('Switching printer to Office Printer…')).toBeTruthy();
    expect(screen.getByText('Switching printer to Office Printer…', { selector: '[aria-live]' })).toBeTruthy();
    expect(document.activeElement).toBe(region);
    const locked = [
      screen.getByRole('checkbox', { name: 'Select check 4101' }),
      screen.getByRole('button', { name: 'Clear selection' }),
      screen.getByRole('textbox', { name: 'Number checks starting from' }),
      screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }),
      screen.getByRole('button', { name: 'Get checks ready' }),
      printers,
    ] as HTMLInputElement[];
    locked.forEach((control) => expect(control.disabled).toBe(true));

    await act(async () => { selection.resolve({ selection: { id: 9 } }); });

    await waitFor(() => expect(screen.getByTestId('selected-printer').textContent).toBe('Office Printer'));
    expect(region.getAttribute('aria-busy')).toBe('false');
    expect(screen.getByText('Printer switched. Checks will be lined up for Office Printer.', { selector: '[aria-live]' })).toBeTruthy();
    locked.forEach((control) => expect(control.disabled).toBe(false));
    expect(document.activeElement).toBe(printers);
  });

  it("doesn't end a switch the fresh list doesn't confirm, and Keep the saved printer reconciles it", async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    renderDialog();

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain("Couldn't switch the printer. Try again.");
    expect(alert.textContent).toContain('The saved printer is still Payroll Room Printer.');
    expect((screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).disabled).toBe(true);

    await user.click(screen.getByRole('button', { name: 'Keep the saved printer' }));
    await waitFor(() => expect(screen.queryByRole('alert')).toBeNull());
    expect(screen.getByTestId('selected-printer').textContent).toBe('Payroll Room Printer');
    expect((screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('ends a stalled switch after the time limit, and Try again finishes it', async () => {
    // The test drives the clock: the limit is far longer than any real run, so
    // only the explicit advances below can reach it, here or during Try again.
    const limit = 20_000;
    vi.useFakeTimers({ shouldAdvanceTime: true });
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(queueOn(9, 'Office Printer'));
    apiMocks.selectPrinterProfile.mockReturnValueOnce(new Promise(() => {})).mockResolvedValue({ selection: { id: 9 } });
    renderDialog({ printerStepTimeoutMs: limit });

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    await act(async () => { await vi.advanceTimersByTimeAsync(limit - 1_000); });
    expect(screen.queryByRole('alert')).toBeNull();
    await act(async () => { await vi.advanceTimersByTimeAsync(1_000); });
    expect(screen.getByRole('alert').textContent).toContain('The printer did not answer in time.');
    expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Try again' }));

    await user.click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(screen.getByTestId('selected-printer').textContent).toBe('Office Printer'));
    expect(screen.queryByRole('alert')).toBeNull();
    expect(apiMocks.selectPrinterProfile).toHaveBeenCalledTimes(2);
  });

  // Codex round 2, #6: a refused dropdown change is caught, and Retry names its reason.
  it('catches a refused printer change and names why a failed package must wait', async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printGeneration.mockResolvedValue({ check_print_generation: { ...queuedGeneration, status: 'failed', phase: 'failed', error_code: 'generation_failed',
      error_message: 'The package could not be generated. Try again.', failed_at: new Date().toISOString() } });
    apiMocks.selectPrinterProfile.mockRejectedValue(new Error('Printer service is down'));
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    expect(await screen.findByText('Checks could not be saved', {}, { timeout: 2500 })).toBeTruthy();
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '9');

    expect((await screen.findByRole('alert')).textContent).toContain('Printer service is down');
    const retry = screen.getByRole('button', { name: 'Try again with the same selection' }) as HTMLButtonElement;
    expect(retry.disabled).toBe(true);
    expect(screen.getByText('The printer switch did not finish. Try the switch again or keep the saved printer first.')).toBeTruthy();

    await user.click(screen.getByRole('button', { name: 'Keep the saved printer' }));
    await waitFor(() => expect(retry.disabled).toBe(false));
  });

  it("keeps a finished switch from closing a printer manager that was opened during it", async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(queueOn(9, 'Office Printer'));
    const selection = deferred<{ selection: { id: number } }>();
    apiMocks.selectPrinterProfile.mockReturnValue(selection.promise);
    renderDialog();

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    await user.click(screen.getByRole('button', { name: 'Change printer' }));
    const manager = await screen.findByRole('dialog', { name: 'Choose a printer' });
    expect(within(manager).getByText(/Print checks is switching printers/)).toBeTruthy();

    await act(async () => { selection.resolve({ selection: { id: 9 } }); });
    await waitFor(() => expect(screen.getByTestId('selected-printer').textContent).toBe('Office Printer'));
    // Past the dialog's close animation, the manager is still open.
    await act(async () => { await new Promise((resolve) => window.setTimeout(resolve, 200)); });
    expect(screen.getByRole('dialog', { name: 'Choose a printer' }).closest('[data-dialog-portal]')?.getAttribute('data-state')).toBe('open');
  });

  it('lets a printer switch and a number save happen only one at a time', async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(queueOn(9, 'Office Printer'));
    const selection = deferred<{ selection: { id: number } }>();
    apiMocks.selectPrinterProfile.mockReturnValue(selection.promise);
    const save = deferred<{ updated_count: number; check_print_queue: CheckPrintQueueResponse }>();
    apiMocks.updateCheckNumbers.mockReturnValue(save.promise);
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '5000');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '9');
    expect((screen.getByRole('button', { name: 'Save check numbers' }) as HTMLButtonElement).disabled).toBe(true);
    await act(async () => { selection.resolve({ selection: { id: 9 } }); });
    await waitFor(() => expect((screen.getByRole('button', { name: 'Save check numbers' }) as HTMLButtonElement).disabled).toBe(false));

    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
    expect((screen.getByRole('combobox', { name: 'Printer profile' }) as HTMLSelectElement).disabled).toBe(true);
    await act(async () => { save.resolve({ updated_count: 1, check_print_queue: queueOn(9, 'Office Printer') }); });
  });

  // Codex round 2, #3: only the expected renumbering keeps a check selected.
  it('drops a check from the selection when a save shows an unexpected change, and says why', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    const saved = threeChecks('unprinted');
    saved.items = [
      { ...saved.items[0], check_number: '03127' },
      { ...saved.items[1], check_number: '03128', status: 'delivered' },
      { ...saved.items[2], check_number: '4103' },
    ];
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 3, check_print_queue: saved });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
    await user.click(await screen.findByRole('button', { name: 'Select all 3 checks' }));
    await user.type(screen.getByRole('textbox', { name: 'Number checks starting from' }), '03127');
    await user.click(screen.getByRole('button', { name: 'Fill 3 numbers' }));
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    expect((await screen.findByText(/taken out of the selection/)).textContent).toBe(
      '2 checks were taken out of the selection because they changed while you worked: #03128 (Ben Cruz) is now issued; '
      + '#4103 (Treasurer of Guam) has a different number than the one you saved. Look them over before you add them back.'
    );
    await user.click(screen.getByRole('button', { name: 'Get checks ready' }));
    expect(apiMocks.createPrintGeneration).toHaveBeenCalledWith(9, expect.objectContaining({ payrollItemIds: [7], nonEmployeeCheckIds: [] }));
  });

  it('names a single check that left the selection in the singular', async () => {
    const user = userEvent.setup();
    const saved = { ...queue, items: [{ ...queue.items[0], check_number: '5000', status: 'delivered' as const }] };
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 1, check_print_queue: saved });
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '5000');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    expect((await screen.findByText(/taken out of the selection/)).textContent).toBe(
      'A check was taken out of the selection because it changed while you worked: #5000 (Ada Trainer) is now issued. Look it over before you add it back.'
    );
  });

  // Codex round 2, #4: the worksheet waits for the fresh list after Get more checks ready.
  it('keeps the worksheet read-only while Get more checks ready loads the current checks', async () => {
    const user = userEvent.setup();
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    const reload = deferred<CheckPrintQueueResponse>();
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockReturnValueOnce(reload.promise);
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
    expect(screen.getByText('Loading the current checks…')).toBeTruthy();
    const checkbox = screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement;
    expect(checkbox.disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement).disabled).toBe(true);

    await act(async () => { reload.resolve(queue); });
    await waitFor(() => expect(checkbox.disabled).toBe(false));
    expect(screen.queryByText('Loading the current checks…')).toBeNull();
    expect(checkbox.checked).toBe(true);
  });
  // Codex round 3, #1: every switch ends, and a finished package keeps editing locked while it opens.
  it('keeps editing locked while a finished package opens', async () => {
    const user = userEvent.setup();
    const history = deferred<{ check_print_runs: CheckPrintRun[] }>();
    apiMocks.printRuns.mockResolvedValueOnce({ check_print_runs: [] }).mockReturnValueOnce(history.promise);
    apiMocks.printGeneration.mockResolvedValue({ check_print_generation: { ...queuedGeneration, status: 'ready', phase: 'ready', check_print_run_id: 42 } });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    expect(await screen.findByText('Opening the saved checks…', {}, { timeout: 2500 })).toBeTruthy();
    expect((screen.getByRole('combobox', { name: 'Printer profile' }) as HTMLSelectElement).disabled).toBe(true);
    expect((screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).disabled).toBe(true);

    await act(async () => { history.resolve({ check_print_runs: [generatedRun] }); });
    expect(await screen.findByText('Saved checks #42')).toBeTruthy();
    expect(screen.queryByText('Opening the saved checks…')).toBeNull();
  });

  // Codex round 3, #2: a check this window didn't renumber stays selected only if its number and status are unchanged.
  it('drops a selected check that someone else renumbered while this window saved others', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('unprinted'));
    const saved = threeChecks('unprinted');
    saved.items = [
      { ...saved.items[0], check_number: '5000' },
      { ...saved.items[1], check_number: '4999' },
      saved.items[2],
    ];
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 1, check_print_queue: saved });
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '5000');
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

    expect((await screen.findByText(/taken out of the selection/)).textContent).toBe(
      'A check was taken out of the selection because it changed while you worked: #4102 (Ben Cruz) was renumbered to #4999. Look it over before you add it back.'
    );
    expect((screen.getByRole('checkbox', { name: 'Select check 5000' }) as HTMLInputElement).checked).toBe(true);
    expect((screen.getByRole('checkbox', { name: 'Select check 4999' }) as HTMLInputElement).checked).toBe(false);
    expect((screen.getByRole('checkbox', { name: 'Select check 4103' }) as HTMLInputElement).checked).toBe(true);
  });

  // Codex round 3, #3: a failed or stalled reload after Get more checks ready stays paused.
  it.each([['fails', 'reject'], ['stalls past the time limit', 'hang']])(
    'keeps the checks paused with Try again when the Get more checks ready reload %s',
    async (_label, mode) => {
      const user = userEvent.setup();
      apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
      apiMocks.printQueue.mockResolvedValueOnce(queue);
      if (mode === 'reject') apiMocks.printQueue.mockRejectedValueOnce(new Error('Network down'));
      else apiMocks.printQueue.mockReturnValueOnce(new Promise(() => {}));
      apiMocks.printQueue.mockResolvedValue(queue);
      renderDialog({ printerStepTimeoutMs: 40 });

      await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
      expect((await screen.findByRole('alert', {}, { timeout: 2000 })).textContent).toContain("Couldn't load the current checks. Try again.");
      const checkbox = screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement;
      expect(checkbox.disabled).toBe(true);
      expect((screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement).disabled).toBe(true);

      await user.click(screen.getByRole('button', { name: 'Try again' }));
      await waitFor(() => expect(checkbox.disabled).toBe(false));
      expect(screen.queryByRole('alert')).toBeNull();
    },
  );

  // Codex round 3, #4: the four-up starting slot is part of the read-only worksheet.
  it('locks the four-up starting slot during a printer switch', async () => {
    const user = userEvent.setup();
    const fourUp = { ...printerProfile, check_stock_type: 'first_hawaiian_4up' as const };
    const fourUpOffice = { ...officePrinter, check_stock_type: 'first_hawaiian_4up' as const };
    const fourUpQueue = { ...queue, meta: { ...queue.meta, check_stock_type: 'first_hawaiian_4up' as const, slot_count: 4 } };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [fourUp, fourUpOffice], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValue(fourUpQueue);
    apiMocks.selectPrinterProfile.mockReturnValue(new Promise(() => {}));
    renderDialog();

    const slot = await screen.findByRole('button', { name: '2' }) as HTMLButtonElement;
    expect(slot.disabled).toBe(false);
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '9');
    expect(slot.disabled).toBe(true);
  });

  // Codex round 3, #6: the manager lets go at once when a printer is chosen.
  it('closes the printer manager at once on a choice, and acts only once', async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.selectPrinterProfile.mockReturnValue(new Promise(() => {}));
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Change printer' }));
    const use = within(screen.getByRole('dialog', { name: 'Choose a printer' })).getByRole('button', { name: 'Use Office Printer' });
    // Two clicks in the same tick, before the manager can re-render.
    act(() => { use.click(); use.click(); });

    expect(screen.queryByRole('dialog', { name: 'Choose a printer' })).toBeNull();
    expect(apiMocks.selectPrinterProfile).toHaveBeenCalledTimes(1);
  });

  // Codex round 3, #8: recovery keeps focus in the printer area, and announcements wait for the manager.
  it('keeps focus in the printer area through Try again and back on the dropdown after', async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(queueOn(9, 'Office Printer'));
    const retried = deferred<{ selection: { id: number } }>();
    apiMocks.selectPrinterProfile.mockRejectedValueOnce(new Error('Printer service is down')).mockReturnValueOnce(retried.promise);
    renderDialog();

    const printers = await screen.findByRole('combobox', { name: 'Printer profile' });
    await user.selectOptions(printers, '9');
    await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Try again' })));
    await user.click(screen.getByRole('button', { name: 'Try again' }));
    expect(document.activeElement).toBe(screen.getByRole('region', { name: 'Printer' }));

    await act(async () => { retried.resolve({ selection: { id: 9 } }); });
    await waitFor(() => expect(document.activeElement).toBe(printers));
  });

  it('holds an announcement until the printer manager has closed', async () => {
    const user = userEvent.setup();
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockResolvedValue(queueOn(9, 'Office Printer'));
    const selection = deferred<{ selection: { id: number } }>();
    apiMocks.selectPrinterProfile.mockReturnValue(selection.promise);
    renderDialog();

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    await user.click(screen.getByRole('button', { name: 'Change printer' }));
    await act(async () => { selection.resolve({ selection: { id: 9 } }); });
    await waitFor(() => expect(screen.getByTestId('selected-printer').textContent).toBe('Office Printer'));
    const live = document.querySelector('[aria-live="polite"]');
    expect(live?.textContent).toBe('Switching printer to Office Printer…');

    await user.click(within(screen.getByRole('dialog', { name: 'Choose a printer' })).getByRole('button', { name: 'Done' }));
    await waitFor(() => expect(live?.textContent).toBe('Printer switched. Checks will be lined up for Office Printer.'));
  });

  // Codex round 3, #9: a failed package's Retry waits for the same reasons Generate does.
  it('gives a failed package Retry the same reasons as Generate, including no checks and no printer', async () => {
    const user = userEvent.setup();
    apiMocks.printGeneration.mockResolvedValue({ check_print_generation: { ...queuedGeneration, status: 'failed', phase: 'failed', error_code: 'generation_failed',
      error_message: 'The package could not be generated. Try again.', failed_at: new Date().toISOString() } });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Get checks ready' }));
    expect(await screen.findByText('Checks could not be saved', {}, { timeout: 2500 })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Clear selection' }));
    const retry = screen.getByRole('button', { name: 'Try again with the same selection' }) as HTMLButtonElement;
    expect(retry.disabled).toBe(true);
    expect(screen.getByText('Select at least one check first.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Get checks ready' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('names a missing printer as the reason a package must wait', async () => {
    apiMocks.printQueue.mockResolvedValue({ ...queue, meta: { ...queue.meta, printer_profile: null } });
    apiMocks.activePrintGeneration.mockResolvedValue({ check_print_generation: { ...queuedGeneration, status: 'failed', phase: 'failed', error_code: 'generation_failed',
      error_message: 'The package could not be generated. Try again.', failed_at: new Date().toISOString() } });
    renderDialog();

    const retry = await screen.findByRole('button', { name: 'Try again with the same selection' }) as HTMLButtonElement;
    expect(retry.disabled).toBe(true);
    expect(screen.getByText('Choose a printer first.')).toBeTruthy();
  });
  // Codex final round, #1: Print checks only chooses printers; adding one happens on the setup page.
  it('only chooses existing printers, and sends people to Check printing setup to add one', async () => {
    const user = userEvent.setup();
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '4200');
    await user.click(screen.getByRole('button', { name: 'Change printer' }));
    const manager = await screen.findByRole('dialog', { name: 'Choose a printer' });
    expect(within(manager).queryByRole('button', { name: /New profile|Create/ })).toBeNull();
    expect(within(manager).queryByLabelText('Profile name')).toBeNull();
    const link = within(manager).getByRole('link', { name: /Add or adjust a printer on the Check printing setup page/ });
    expect(link.getAttribute('href')).toBe('/check-settings?return_to=%2F');

    await user.click(link);
    expect(confirm).toHaveBeenCalledWith('Leave without saving the check-number changes?');
    expect(apiMocks.createPrinterProfile).not.toHaveBeenCalled();
  });

  describe('with no printer set up for this paper', () => {
    const second = { ...queue.items[0], key: 'payroll_item:8', source_id: 8, check_number: '4102', payee: 'Ben Sample', amount: 500 };
    const noPrinter: CheckPrintQueueResponse = { items: [queue.items[0], second], meta: { ...queue.meta, total: 2, eligible: 2, unprinted: 2, printer_profile: null } };
    const created = { ...printerProfile, id: 21, name: 'Office printer (bottom check)', check_offset_x: 0, check_offset_y: 0, lock_version: 0 };

    beforeEach(() => {
      apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [], selections: [], active_printer_profile_id: null });
      apiMocks.printQueue.mockResolvedValue(noPrinter);
    });
    afterEach(() => { authMocks.capabilities = new Set(); });

    it('keeps the footer setup action disabled while check numbers are saving', async () => {
      const user = userEvent.setup();
      const save = deferred<{ updated_count: number; check_print_queue: CheckPrintQueueResponse }>();
      apiMocks.updateCheckNumbers.mockReturnValueOnce(save.promise);
      renderDialog();
      const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
      await user.clear(field);
      await user.type(field, '4001');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(apiMocks.updateCheckNumbers).toHaveBeenCalledOnce());
      expect(screen.getByRole('button', { name: 'Set up a printer' })).toHaveProperty('disabled', true);
      await act(async () => save.resolve({ updated_count: 1, check_print_queue: noPrinter }));
      expect(screen.getByRole('button', { name: 'Set up a printer' })).toHaveProperty('disabled', false);
    });

    it('sets one up inside the print window with standard alignment, and keeps the checks picked', async () => {
      const user = userEvent.setup();
      apiMocks.printQueue.mockResolvedValueOnce(noPrinter).mockResolvedValue({ ...noPrinter, meta: { ...noPrinter.meta,
        printer_profile: { id: 21, name: created.name, check_stock_type: 'bottom_check', lock_version: 0, updated_at: '2026-12-28T00:00:00Z' } } });
      apiMocks.createPrinterProfile.mockResolvedValue({ printer_profile: created });
      renderDialog();

      const help = await screen.findByText(/Set up your printer once so the check lines up/);
      expect(help.textContent).toContain('Checks you picked stay picked if their details are still the same.');
      const close = screen.getByRole('button', { name: /^Close$/ });
      expect(help.compareDocumentPosition(close) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Get checks ready' })).toBeNull();
      const first = screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement;
      const other = screen.getByRole('checkbox', { name: 'Select check 4102' }) as HTMLInputElement;
      if (!first.checked) await user.click(first);
      if (other.checked) await user.click(other);

      await user.click(screen.getByRole('button', { name: 'Set up a printer' }));
      const manager = await screen.findByRole('dialog', { name: 'Set up a printer' });
      expect((within(manager).getByLabelText('Printer name') as HTMLInputElement).value).toBe('Office printer (bottom check)');
      expect(within(manager).getByRole('link', { name: /Check printing setup page/ })).toBeTruthy();
      await user.click(within(manager).getByRole('button', { name: 'Set up this printer' }));

      await waitFor(() => expect(screen.getByTestId('selected-printer').textContent).toBe('Office printer (bottom check)'));
      expect(screen.queryByRole('dialog', { name: 'Set up a printer' })).toBeNull();
      expect(apiMocks.createPrinterProfile).toHaveBeenCalledWith({ name: 'Office printer (bottom check)', check_stock_type: 'bottom_check', check_offset_x: 0, check_offset_y: 0, check_layout_config: {} });
      expect(apiMocks.selectPrinterProfile).toHaveBeenCalledWith('bottom_check', 21);
      expect((screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).checked).toBe(true);
      expect((screen.getByRole('checkbox', { name: 'Select check 4102' }) as HTMLInputElement).checked).toBe(false);
    });

    it.each(['before', 'after'])('shows why setup failed when the printer window is reopened %s the answer', async (reopened) => {
      const user = userEvent.setup();
      const save = deferred<{ printer_profile: typeof created }>();
      apiMocks.createPrinterProfile.mockReturnValue(save.promise);
      apiMocks.printQueue.mockResolvedValue(noPrinter);
      renderDialog();

      await user.click(await screen.findByRole('button', { name: 'Set up a printer' }));
      const manager = screen.getByRole('dialog', { name: 'Set up a printer' });
      await user.click(within(manager).getByRole('button', { name: 'Set up this printer' }));
      await user.click(within(manager).getByRole('button', { name: 'Done' }));
      if (reopened === 'before') await user.click(screen.getByRole('button', { name: 'Set up a printer' }));
      await act(async () => save.reject(Object.assign(new Error('You can’t add printers right now.'), { status: 403 })));
      if (reopened === 'after') await user.click(screen.getByRole('button', { name: 'Set up a printer' }));

      expect(within(screen.getByRole('dialog', { name: 'Set up a printer' })).getByRole('alert').textContent).toContain('You can’t add printers right now.');
    });

    it('selects the saved printer after closing and reopening setup in Strict Mode', async () => {
      const user = userEvent.setup();
      const save = deferred<{ printer_profile: typeof created }>();
      apiMocks.createPrinterProfile.mockReturnValue(save.promise);
      // Strict Mode starts the initial work twice. Both reads before selection
      // must still report no printer.
      apiMocks.printQueue.mockImplementation(() => Promise.resolve(
        apiMocks.selectPrinterProfile.mock.calls.length ? queueOn(created.id, created.name) : noPrinter
      ));
      render(<StrictMode><MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter></StrictMode>);

      await user.click(await screen.findByRole('button', { name: 'Set up a printer' }));
      let manager = screen.getByRole('dialog', { name: 'Set up a printer' });
      await user.click(within(manager).getByRole('button', { name: 'Set up this printer' }));
      await user.click(within(manager).getByRole('button', { name: 'Done' }));
      await user.click(screen.getByRole('button', { name: 'Set up a printer' }));
      manager = screen.getByRole('dialog', { name: 'Set up a printer' });
      expect((within(manager).getByRole('button', { name: 'Set up this printer' }) as HTMLButtonElement).disabled).toBe(true);
      await act(async () => save.resolve({ printer_profile: created }));

      await waitFor(() => expect(screen.getByTestId('selected-printer').textContent).toBe(created.name));
      expect(apiMocks.createPrinterProfile).toHaveBeenCalledOnce();
      expect(apiMocks.selectPrinterProfile).toHaveBeenCalledExactlyOnceWith('bottom_check', created.id);
    });

    it.each([
      ['amount', { amount: 501 }, '4102'],
      ['payee', { payee: 'New Payee Demo' }, '4102'],
      ['number', { check_number: '4103' }, '4103'],
      ['status', { status: 'prepared' as const }, '4102'],
    ])('takes out a check after its %s changes during setup and leaves it out of the package request', async (_field, changed, newNumber) => {
      const user = userEvent.setup();
      apiMocks.createPrinterProfile.mockResolvedValue({ printer_profile: created });
      apiMocks.createPrintGeneration.mockResolvedValue({ check_print_generation: queuedGeneration });
      apiMocks.printQueue.mockResolvedValueOnce(noPrinter).mockResolvedValue({
        ...queueOn(created.id, created.name),
        items: [noPrinter.items[0], { ...second, ...changed }],
      });
      renderDialog();

      expect((await screen.findByRole('checkbox', { name: 'Select check 4102' }) as HTMLInputElement).checked).toBe(true);
      await user.click(screen.getByRole('button', { name: 'Set up a printer' }));
      await user.click(screen.getByRole('button', { name: 'Set up this printer' }));

      expect(await screen.findByText(/taken out of the selection/)).toBeTruthy();
      expect((screen.getByRole('checkbox', { name: `Select check ${newNumber}` }) as HTMLInputElement).checked).toBe(false);
      expect((screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).checked).toBe(true);
      await user.click(screen.getByRole('button', { name: 'Get checks ready' }));
      expect(apiMocks.createPrintGeneration).toHaveBeenCalledExactlyOnceWith(9, expect.objectContaining({
        payrollItemIds: [7], nonEmployeeCheckIds: [], printerProfileId: created.id,
      }));
    });

    it('offers no setup to someone who cannot add printers, and points them to who can', async () => {
      const user = userEvent.setup();
      authMocks.capabilities = new Set(['use_printer_profiles']);
      renderDialog();

      await user.click(await screen.findByRole('button', { name: 'Set up a printer' }));
      const manager = await screen.findByRole('dialog', { name: 'Set up a printer' });
      expect(within(manager).queryByRole('button', { name: 'Set up this printer' })).toBeNull();
      expect(within(manager).getByText(/Ask someone who sets up printers to add one on the Check printing setup page/)).toBeTruthy();
      expect(apiMocks.createPrinterProfile).not.toHaveBeenCalled();
    });

    it('keeps asking to choose a printer when the printer list did not load', async () => {
      apiMocks.listPrinterProfiles.mockRejectedValue(new Error('Could not load printer profiles.'));
      renderDialog();

      expect(await screen.findByText('Choose a printer before you save the checks. To add one, use Check printing setup below.')).toBeTruthy();
      expect(screen.getByRole('button', { name: 'Choose a printer' })).toBeTruthy();
      expect(screen.queryByRole('button', { name: 'Set up a printer' })).toBeNull();
    });
  });

  // Codex final round, #3: one time limit for the whole switch, and nothing stays busy past it.
  it('gives the whole switch one time limit, even when each request alone would fit', async () => {
    const user = userEvent.setup();
    const limit = 200;
    const late = <T,>(value: T) => new Promise<T>((resolve) => { window.setTimeout(() => resolve(value), 150); });
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.selectPrinterProfile.mockImplementation(() => late({ selection: { id: 9 } }));
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockImplementation(() => late(queueOn(9, 'Office Printer')));
    renderDialog({ printerStepTimeoutMs: limit });

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    const started = Date.now();
    const region = screen.getByRole('region', { name: 'Printer' });
    await waitFor(() => expect(region.getAttribute('aria-busy')).toBe('false'), { timeout: 2000 });
    expect(Date.now() - started).toBeLessThan(limit + 150);
    expect(screen.getByRole('alert').textContent).toContain('The printer did not answer in time.');
  });

  it.each([['saving the printer choice', 'select'], ['reloading the checks', 'queue']])(
    'never leaves the printer area busy past the configured limit while %s',
    async (_label, hang) => {
      const user = userEvent.setup();
      const limit = 120;
      apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
      if (hang === 'select') apiMocks.selectPrinterProfile.mockReturnValue(new Promise(() => {}));
      else apiMocks.printQueue.mockResolvedValueOnce(queue).mockReturnValue(new Promise(() => {}));
      renderDialog({ printerStepTimeoutMs: limit });

      await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
      const started = Date.now();
      const region = screen.getByRole('region', { name: 'Printer' });
      await waitFor(() => expect(region.getAttribute('aria-busy')).toBe('false'), { timeout: 2000 });
      expect(Date.now() - started).toBeLessThan(limit + 150);
      expect(screen.getByRole('alert').textContent).toContain("Couldn't switch the printer. Try again.");
    },
  );

  // Codex final round, #2: package refreshes can't overlap, and only the current reload unlocks the checks.
  it('keeps Get more checks ready and package history off while a package preview loads', async () => {
    const user = userEvent.setup();
    const preview = deferred<{ blob: Blob; filename: string }>();
    const blob = new Blob(['%PDF-1.4'], { type: 'application/pdf' });
    Object.defineProperty(blob, 'arrayBuffer', { value: async () => new Uint8Array([37, 80, 68, 70]).buffer });
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun, { ...savedRun, id: 41 }] });
    apiMocks.printRunPdf.mockResolvedValueOnce({ blob, filename: 'checks.pdf' }).mockReturnValueOnce(preview.promise);
    renderDialog();

    await user.click(await screen.findByRole('button', { name: /Saved checks #41/ }));
    const another = screen.getByRole('button', { name: 'Get more checks ready' }) as HTMLButtonElement;
    expect(another.disabled).toBe(true);
    expect((screen.getByRole('button', { name: /Saved checks #42/ }) as HTMLButtonElement).disabled).toBe(true);

    await act(async () => { preview.resolve({ blob, filename: 'checks.pdf' }); });
    await waitFor(() => expect(another.disabled).toBe(false));
    expect((screen.getByRole('button', { name: /Saved checks #42/ }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('keeps the checks paused when a newer reload replaces one, and never shows a replaced list', async () => {
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    const first = deferred<CheckPrintQueueResponse>();
    const second = deferred<CheckPrintQueueResponse>();
    apiMocks.printQueue.mockResolvedValueOnce(queue).mockReturnValueOnce(first.promise).mockReturnValueOnce(second.promise)
      .mockResolvedValue(threeChecks('unprinted'));
    renderDialog();

    const another = await screen.findByRole('button', { name: 'Get more checks ready' });
    await waitFor(() => expect((another as HTMLButtonElement).disabled).toBe(false));
    // Two clicks in one tick start two reloads; the second replaces the first.
    act(() => { another.click(); another.click(); });

    // The replaced reload answers with #4101 on a different check: it is dropped, and the checks stay paused.
    await act(async () => { first.resolve({ ...queue, items: [{ ...queue.items[0], key: 'payroll_item:10', source_id: 10, payee: 'Ben Cruz' }] }); });
    expect(screen.getByText('Loading the current checks…')).toBeTruthy();
    expect(screen.queryByText('Ben Cruz')).toBeNull();
    expect((screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).disabled).toBe(true);

    // The current reload fails: still paused, with Try again.
    await act(async () => { second.reject(new Error('Network down')); });
    expect((await screen.findByRole('alert')).textContent).toContain("Couldn't load the current checks. Try again.");
    expect((screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).disabled).toBe(true);
    expect(screen.queryByText('Ben Cruz')).toBeNull();

    await userEvent.setup().click(screen.getByRole('button', { name: 'Try again' }));
    await waitFor(() => expect(screen.getByText('Ben Cruz')).toBeTruthy());
    expect((screen.getByRole('checkbox', { name: 'Select check 4102' }) as HTMLInputElement).disabled).toBe(false);
  });
  describe('#1340 cold-user polish', () => {
    it('keeps the header subtitle light on the dark header, so it reads at WCAG AA', async () => {
      renderDialog();
      const dialog = await screen.findByRole('dialog', { name: 'Print checks' });
      const subtitle = within(dialog).getByText(/Get the selected checks ready and save them as a PDF/);
      expect(subtitle.className).toContain('text-neutral-300');
      // The shared default grey would win in the stylesheet, so it must not be there at all.
      expect(subtitle.className).not.toContain('text-neutral-600');
    });

    it('names the check paper in plain words and suggests an unpadded starting number', async () => {
      renderDialog();
      const dialog = await screen.findByRole('dialog', { name: 'Print checks' });
      expect(within(dialog).getByText('Bottom-of-page check paper')).toBeTruthy();
      expect(within(dialog).queryByText('BOTTOM CHECK')).toBeNull();
      expect((screen.getByRole('textbox', { name: 'Number checks starting from' }) as HTMLInputElement).placeholder).toBe('e.g. 1041');
    });

    it('says what happens to earlier packages when every check is already packaged, and in history', async () => {
      const user = userEvent.setup();
      apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
      apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
      renderDialog();

      await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
      const note = screen.getByTestId('earlier-packages-note');
      expect(note.textContent).toContain('Earlier files stay in Saved checks.');
      expect(note.textContent).toContain('Saving another file does not automatically mark an earlier one Outdated.');
      expect(note.textContent).toContain("Review the check numbers before printing so you don't print a check twice.");
      const history = screen.getByText('Saved checks').closest('section')!;
      expect(history.textContent).toContain('Saving another file does not automatically mark an earlier one Outdated.');
      expect(history.textContent).toContain("Review the check numbers before printing so you don't print a check twice.");
    });

    it('offers one Select all while every check is already packaged', async () => {
      const user = userEvent.setup();
      apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
      apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
      renderDialog();

      await user.click(await screen.findByRole('button', { name: 'Get more checks ready' }));
      expect(screen.getByRole('button', { name: 'Select all 3 checks' })).toBeTruthy();
      expect(screen.queryByRole('button', { name: /^Select all checks/ })).toBeNull();
      expect(screen.getAllByRole('button', { name: /^Select all/ })).toHaveLength(1);

      await user.click(screen.getByRole('button', { name: 'Select all 3 checks' }));
      expect(screen.queryByRole('button', { name: 'Select all 3 checks' })).toBeNull();
      expect(screen.getAllByRole('button', { name: /^Select all/ })).toHaveLength(1);
    });

    it('confirms Save check numbers in green, and the confirmation goes with the next edit', async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 1, check_print_queue: { ...queue, items: [{ ...queue.items[0], check_number: '5000' }] } });
      renderDialog();

      const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
      await user.clear(field);
      await user.type(field, '5000');
      expect(screen.queryByText('Saved check numbers.')).toBeNull();
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

      const saved = await screen.findByText('Saved check numbers.');
      expect(saved.closest('[role="status"]')).toBeTruthy();
      await user.type(screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }), '1');
      expect(screen.queryByText('Saved check numbers.')).toBeNull();
    });

    it('does not confirm a refused save', async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockRejectedValue(new Error('Check #5000 is already used'));
      renderDialog();

      const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
      await user.clear(field);
      await user.type(field, '5000');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(await screen.findByText(/Not saved\./)).toBeTruthy();
      expect(screen.queryByText('Saved check numbers.')).toBeNull();
    });

    it('gives Download its own busy state, so it never ends a preview load early', async () => {
      const user = userEvent.setup();
      const blob = new Blob(['%PDF-1.4'], { type: 'application/pdf' });
      Object.defineProperty(blob, 'arrayBuffer', { value: async () => new Uint8Array([37, 80, 68, 70]).buffer });
      const preview = deferred<{ blob: Blob; filename: string }>();
      const download = deferred<{ blob: Blob; filename: string }>();
      apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun, { ...generatedRun, id: 41 }] });
      apiMocks.printRunPdf.mockImplementation((id: number, disposition?: string) => {
        if (disposition === 'attachment') return download.promise;
        return id === 41 ? preview.promise : Promise.resolve({ blob, filename: 'checks.pdf' });
      });
      vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});
      renderDialog();

      await user.click(await screen.findByRole('button', { name: /Saved checks #41/ }));
      const another = screen.getByRole('button', { name: 'Get more checks ready' }) as HTMLButtonElement;
      expect(another.disabled).toBe(true);
      await user.click(screen.getByRole('button', { name: 'Download' }));
      expect(screen.getByRole('button', { name: 'Preparing…' })).toBeTruthy();

      await act(async () => { download.resolve({ blob, filename: 'checks.pdf' }); });
      await waitFor(() => expect(screen.queryByRole('button', { name: 'Preparing…' })).toBeNull());
      // The preview is still loading, so what it guards stays off.
      expect(another.disabled).toBe(true);

      await act(async () => { preview.resolve({ blob, filename: 'checks.pdf' }); });
      await waitFor(() => expect(another.disabled).toBe(false));
    });

    it('sends Check printing setup a safe way back to this page', async () => {
      render(
        <MemoryRouter initialEntries={['/companies/7/pay-runs/9?tab=checks']}>
          <UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} />
        </MemoryRouter>
      );
      const link = await screen.findByRole('link', { name: /Check printing setup/ });
      expect(link.getAttribute('href')).toBe(`/check-settings?return_to=${encodeURIComponent('/companies/7/pay-runs/9?tab=checks')}`);
    });

    it('shows the first printer version and labels the saved note in the printer chooser', async () => {
      const user = userEvent.setup();
      apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [{ ...printerProfile, lock_version: 0, description: 'Load paper face down' }], selections: [], active_printer_profile_id: 8 });
      renderDialog();

      await user.click(await screen.findByRole('button', { name: 'Change printer' }));
      const manager = await screen.findByRole('dialog', { name: 'Choose a printer' });
      expect(within(manager).getByText(/ · Version 1$/)).toBeTruthy();
      expect(within(manager).getByText('Load paper face down', { exact: false }).textContent).toBe('Note: Load paper face down');
      expect(within(manager).getByText(/Printers lined up for bottom-of-page check paper/)).toBeTruthy();
    });
  });

  describe('moving the next check number forward', () => {
    // The brief's case: 1037..1040 were typed as 5001..5004 by mistake.
    const counterQueue: CheckPrintQueueResponse = {
      ...queue,
      items: [{ ...queue.items[0], check_number: '1040' }],
      meta: { ...queue.meta, next_check_number: 1041 },
    };
    const savedQueue: CheckPrintQueueResponse = {
      ...counterQueue,
      items: [{ ...counterQueue.items[0], check_number: '5004' }],
      meta: { ...counterQueue.meta, next_check_number: 5005 },
    };
    const confirmation = (current: number, proposed: number) => ({
      confirm_next_check_number_advance: true, expected_next_check_number: current, confirmed_next_check_number: proposed,
    });
    const staleCounter = (current: number, proposed: number) => Object.assign(
      new Error(`Next check number will change from ${current} to ${proposed}. Confirm to save these check numbers.`),
      { status: 409, data: { code: 'next_check_number_advance_confirmation_required', current_next_check_number: current, proposed_next_check_number: proposed } },
    );

    async function typeNumber(user: ReturnType<typeof userEvent.setup>, value: string) {
      const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
      await user.clear(field);
      await user.type(field, value);
      return field;
    }

    beforeEach(() => {
      apiMocks.printQueue.mockResolvedValue(counterQueue);
    });

    it('asks first, in plain words, and Cancel keeps the numbers to review without saving', async () => {
      const user = userEvent.setup();
      renderDialog();
      const field = await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

      const heading = screen.getByText('Next check number will change from 1041 to 5005.');
      const prompt = heading.closest('section')!;
      // Focus lands on Cancel, which reads out the question.
      expect(document.activeElement).toBe(within(prompt).getByRole('button', { name: 'Cancel — review numbers' }));
      expect(prompt.textContent).toContain('Future pay periods will start at check 5005 instead of 1041.');
      expect(prompt.textContent).toContain('Someone with Check printing setup access can also set the next check number back down later');
      expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();
      expect(screen.queryByRole('button', { name: 'Save check numbers' })).toBeNull();

      await user.click(within(prompt).getByRole('button', { name: 'Cancel — review numbers' }));
      expect(screen.queryByText('Next check number will change from 1041 to 5005.')).toBeNull();
      expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();
      expect((field as HTMLInputElement).value).toBe('5004');
      expect((field as HTMLInputElement).disabled).toBe(false);
      expect(screen.getByRole('button', { name: 'Save check numbers' })).toBeTruthy();
    });

    it('keeps keyboard focus on the question inside the dialog: Tab goes from Cancel to Confirm, and Cancel returns to Save', async () => {
      // jsdom lays nothing out, so every control looks hidden to the dialog's Tab order; give them a parent.
      const offsetParent = Object.getOwnPropertyDescriptor(HTMLElement.prototype, 'offsetParent');
      Object.defineProperty(HTMLElement.prototype, 'offsetParent', { configurable: true, get(this: HTMLElement) { return this.parentElement; } });
      try {
        await tabThroughQuestion();
      } finally {
        if (offsetParent) Object.defineProperty(HTMLElement.prototype, 'offsetParent', offsetParent);
      }
    });

    it('returns to Save when a confirmed number is refused and the next free one is used', async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockRejectedValue(Object.assign(new Error('used'), { status: 422, data: {
        code: 'check_number_conflict', error: "Check number 5004 can't be used.", suggested_check_numbers: ['5005'],
        conflict: { number: '5004', kind: 'voided_paycheck', live: false, description: 'voided check #5004', message: "Check number 5004 can't be used." } } }));
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));

      await user.click(await screen.findByRole('button', { name: 'Use 5005' }));
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Save check numbers' }));
    });

    async function tabThroughQuestion() {
      const user = userEvent.setup();
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

      const cancel = screen.getByRole('button', { name: 'Cancel — review numbers' });
      expect(document.activeElement).toBe(cancel);
      expect(cancel.getAttribute('aria-describedby')?.split(' ').map((id) => document.getElementById(id)?.textContent).join(' '))
        .toContain('Next check number will change from 1041 to 5005.');
      await user.tab();
      expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Confirm and save check numbers' }));
      await user.tab({ shift: true });
      expect(document.activeElement).toBe(cancel);

      await user.keyboard('{Enter}');
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      await waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Save check numbers' })));
    }

    it.each([
      ['the check type filter', async (user: ReturnType<typeof userEvent.setup>) => user.click(screen.getByRole('button', { name: 'Employees' }))],
      ['the status filter', async (user: ReturnType<typeof userEvent.setup>) => user.selectOptions(screen.getByRole('combobox', { name: 'Check status' }), 'prepared')],
      ['the starting number', async (user: ReturnType<typeof userEvent.setup>) => user.type(screen.getByRole('textbox', { name: 'Number checks starting from' }), '7')],
    ])('drops the question when %s changes, so hidden checks are never confirmed', async (_label, change) => {
      const user = userEvent.setup();
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(screen.getByText('Next check number will change from 1041 to 5005.')).toBeTruthy();

      await change(user);
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();
      expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();
    });

    it('says the next check number changed, reloads it, and never claims the old number when someone moved it past the save', async () => {
      const user = userEvent.setup();
      const movedQueue = { ...counterQueue, meta: { ...counterQueue.meta, next_check_number: 6000 } };
      apiMocks.updateCheckNumbers
        .mockRejectedValueOnce(Object.assign(new Error("This client's next check number changed to 6000 before you confirmed. Your check numbers were not saved—review the updated list and save again."), {
          status: 409,
          data: {
            code: 'next_check_number_changed',
            error: "This client's next check number changed to 6000 before you confirmed. Your check numbers were not saved—review the updated list and save again.",
            current_next_check_number: 6000,
            proposed_next_check_number: null,
          },
        }))
        .mockResolvedValueOnce({ updated_count: 1, check_print_queue: { ...movedQueue, items: [{ ...movedQueue.items[0], check_number: '5004' }] } });
      renderDialog();
      const field = await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      apiMocks.printQueue.mockResolvedValue(movedQueue);
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));

      const alert = await screen.findByText(/before you confirmed/);
      expect(alert.closest('[role="alert"]')!.textContent).toBe("Not saved. This client's next check number changed to 6000 before you confirmed. Your check numbers were not saved—review the updated list and save again.");
      expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();
      await waitFor(() => expect(apiMocks.printQueue).toHaveBeenCalledTimes(2));
      expect((field as HTMLInputElement).value).toBe('5004');
      expect(screen.queryByText(/5005/)).toBeNull();

      // Below the counter now, so the next save goes straight through.
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(apiMocks.updateCheckNumbers).toHaveBeenLastCalledWith(9, [{ source_type: 'payroll_item', source_id: 7, check_number: '5004' }], expect.any(String));
      const saved = await screen.findByText('Saved check numbers.');
      expect(saved.closest('[role="status"]')!.textContent).not.toMatch(/next check number is now/);
    });

    const changedTo6000 = () => Object.assign(new Error('changed'), {
      status: 409,
      data: {
        code: 'next_check_number_changed',
        error: "This client's next check number changed to 6000 before you confirmed. Your check numbers were not saved—review the updated list and save again.",
        current_next_check_number: 6000,
        proposed_next_check_number: null,
      },
    });
    const refusal = "Not saved. This client's next check number changed to 6000 before you confirmed. Your check numbers were not saved—review the updated list and save again.";

    it("keeps the person's number and the refusal when someone else changed the same check and the counter meanwhile", async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockRejectedValueOnce(changedTo6000());
      renderDialog();
      const field = await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      // Meanwhile another person saved this check as 5999 and moved the counter to 6000.
      apiMocks.printQueue.mockResolvedValue({ ...counterQueue, items: [{ ...counterQueue.items[0], check_number: '5999' }], meta: { ...counterQueue.meta, next_check_number: 6000 } });
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));

      await waitFor(() => expect(apiMocks.printQueue).toHaveBeenCalledTimes(2));
      expect(screen.getByText(/before you confirmed/).closest('[role="alert"]')!.textContent).toBe(refusal);
      expect((field as HTMLInputElement).value).toBe('5004');
      expect(screen.getByText('1 unsaved check-number change')).toBeTruthy();
    });

    it('keeps the refusal even when the reload leaves nothing unsaved', async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockRejectedValueOnce(changedTo6000());
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      apiMocks.printQueue.mockResolvedValue({ ...counterQueue, items: [{ ...counterQueue.items[0], check_number: '5004' }], meta: { ...counterQueue.meta, next_check_number: 6000 } });
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));

      await waitFor(() => expect(apiMocks.printQueue).toHaveBeenCalledTimes(2));
      expect(screen.queryByText(/unsaved check-number change/)).toBeNull();
      expect(screen.getByText(/before you confirmed/).closest('[role="alert"]')!.textContent).toBe(refusal);
    });

    it("takes the server's next check number at once, so a failed reload can't propose the old one again", async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockRejectedValueOnce(changedTo6000()).mockResolvedValueOnce({ updated_count: 1 });
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      apiMocks.printQueue.mockRejectedValue(new Error('Network down'));
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));
      expect(await screen.findByText(/before you confirmed/)).toBeTruthy();

      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      expect(apiMocks.updateCheckNumbers).toHaveBeenLastCalledWith(9, [{ source_type: 'payroll_item', source_id: 7, check_number: '5004' }], expect.any(String));
    });

    it('does not open a question that answers after the check type filter changed, but keeps its next check number', async () => {
      const user = userEvent.setup();
      let answer!: () => void;
      apiMocks.updateCheckNumbers
        .mockImplementationOnce(() => new Promise((_resolve, reject) => {
          answer = () => reject(Object.assign(new Error('ask'), { status: 409, data: { code: 'next_check_number_advance_confirmation_required', current_next_check_number: 4000, proposed_next_check_number: 5005 } }));
        }))
        .mockResolvedValueOnce({ updated_count: 1 });
      apiMocks.printQueue.mockResolvedValue({ ...counterQueue, meta: { ...counterQueue.meta, next_check_number: undefined as unknown as number } });
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await waitFor(() => expect(apiMocks.updateCheckNumbers).toHaveBeenCalledOnce());

      await user.click(screen.getByRole('button', { name: 'Non-employees' }));
      await act(async () => { answer(); });
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();

      // The next Save knows the server's 4000, so it asks before sending anything.
      await user.click(screen.getByRole('button', { name: 'All checks' }));
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(screen.getByText('Next check number will change from 4000 to 5005.')).toBeTruthy();
      expect(apiMocks.updateCheckNumbers).toHaveBeenCalledOnce();
    });

    it.each([
      ['a confirmation question', () => Promise.reject(Object.assign(new Error('ask'), { status: 409, data: { code: 'next_check_number_advance_confirmation_required', current_next_check_number: 1041, proposed_next_check_number: 5005 } }))],
      ['a save', () => Promise.resolve({ updated_count: 1, check_print_queue: { ...counterQueue, items: [{ ...counterQueue.items[0], check_number: '1039' }] } })],
    ])('ignores %s that answers after the window moved to another pay period', async (_label, answer) => {
      const user = userEvent.setup();
      const pending = deferred<void>();
      apiMocks.updateCheckNumbers.mockImplementation(() => pending.promise.then(answer));
      const view = renderDialog();
      await typeNumber(user, '1039');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(apiMocks.updateCheckNumbers).toHaveBeenCalledOnce();

      const otherPeriod = { ...counterQueue, items: [{ ...counterQueue.items[0], key: 'payroll_item:70', source_id: 70, payee: 'Other Period Payee', check_number: '2000' }] };
      apiMocks.printQueue.mockResolvedValue(otherPeriod);
      view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={10} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
      expect(await screen.findByRole('textbox', { name: 'Check number for Other Period Payee' })).toBeTruthy();

      await act(async () => { pending.resolve(); await pending.promise; });
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      expect(screen.queryByText('Saved check numbers.')).toBeNull();
      expect((screen.getByRole('textbox', { name: 'Check number for Other Period Payee' }) as HTMLInputElement).value).toBe('2000');
      expect((screen.getByRole('textbox', { name: 'Check number for Other Period Payee' }) as HTMLInputElement).disabled).toBe(false);
    });

    it('saves with the exact confirmed change and says the new next number', async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 1, check_print_queue: savedQueue });
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));

      expect(apiMocks.updateCheckNumbers).toHaveBeenCalledWith(9, [
        { source_type: 'payroll_item', source_id: 7, check_number: '5004' },
      ], expect.any(String), confirmation(1041, 5005));
      const saved = await screen.findByText('Saved check numbers.');
      expect(saved.closest('[role="status"]')!.textContent).toContain('The next check number is now 5005.');
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
    });

    it('compares a leading-zero number by its value', async () => {
      const user = userEvent.setup();
      renderDialog();
      await typeNumber(user, '05001');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(screen.getByText('Next check number will change from 1041 to 5002.')).toBeTruthy();
    });

    it("asks again with the server's numbers when someone else moved the next check number", async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers
        .mockRejectedValueOnce(staleCounter(2000, 5005))
        .mockResolvedValueOnce({ updated_count: 1, check_print_queue: savedQueue });
      renderDialog();
      await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));

      expect(await screen.findByText('Next check number will change from 2000 to 5005.')).toBeTruthy();
      expect(screen.queryByText(/Not saved\./)).toBeNull();
      await user.click(screen.getByRole('button', { name: 'Confirm and save check numbers' }));
      expect(apiMocks.updateCheckNumbers).toHaveBeenLastCalledWith(9, expect.any(Array), expect.any(String), confirmation(2000, 5005));
      expect(await screen.findByText('Saved check numbers.')).toBeTruthy();
    });

    it('drops the question when a number is edited, so changed numbers are never confirmed', async () => {
      const user = userEvent.setup();
      renderDialog();
      const field = await typeNumber(user, '5004');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
      expect(screen.getByText('Next check number will change from 1041 to 5005.')).toBeTruthy();

      await user.type(field, '0');
      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      expect(screen.queryByRole('button', { name: 'Confirm and save check numbers' })).toBeNull();
      expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();
    });

    it('saves numbers that stay below the next check number without asking', async () => {
      const user = userEvent.setup();
      apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 1, check_print_queue: { ...counterQueue, items: [{ ...counterQueue.items[0], check_number: '1039' }] } });
      renderDialog();
      await typeNumber(user, '1039');
      await user.click(screen.getByRole('button', { name: 'Save check numbers' }));

      expect(screen.queryByText(/Next check number will change/)).toBeNull();
      expect(apiMocks.updateCheckNumbers).toHaveBeenCalledWith(9, [
        { source_type: 'payroll_item', source_id: 7, check_number: '1039' },
      ], expect.any(String));
      const saved = await screen.findByText('Saved check numbers.');
      expect(saved.closest('[role="status"]')!.textContent).not.toContain('next check number is now');
    });
  });
});
