// @vitest-environment jsdom

import { act, cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CheckPrintGeneration, CheckPrintQueueResponse, CheckPrintRun } from '@/types';
import { UnifiedCheckPrintDialog } from './UnifiedCheckPrintDialog';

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

function renderDialog(props?: Partial<React.ComponentProps<typeof UnifiedCheckPrintDialog>>) {
  return render(
    <MemoryRouter>
      <UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} {...props} />
    </MemoryRouter>
  );
}

describe('UnifiedCheckPrintDialog', () => {
  beforeEach(() => {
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
    vi.restoreAllMocks();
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
    const expanded = await screen.findByRole('dialog', { name: `Inspect package #${generatedRun.id}` });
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

  it('prints the original verified file rather than the scaled preview canvas', async () => {
    const user = userEvent.setup();
    const open = vi.spyOn(window, 'open').mockImplementation(() => null);
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [generatedRun] });
    renderDialog();
    await screen.findByText('Page 1 of 2');
    await user.click(screen.getByRole('button', { name: 'Open saved PDF to print' }));
    expect(open).toHaveBeenCalledExactlyOnceWith('blob:checks', '_blank', 'noopener,noreferrer');
    expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();
    expect(apiMocks.updateCheckNumbers).not.toHaveBeenCalled();
    open.mockRestore();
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
    expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Enlarge' }));
    const expanded = await screen.findByRole('dialog', { name: 'Inspect package #42' });
    expect((within(expanded).getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    expect(within(expanded).queryByRole('button', { name: 'Open to print' })).toBeNull();
  });

  it('reopens the latest immutable package without generating another PDF', async () => {
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    expect(await screen.findByText('Package #42')).toBeTruthy();
    expect(screen.getByText('Saved package history')).toBeTruthy();
    expect(screen.getByText('A generated package is a saved snapshot')).toBeTruthy();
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

    expect(await screen.findByText('Package #42')).toBeTruthy();
    expect(screen.getByText('Ada Trainer')).toBeTruthy();
    await user.selectOptions(screen.getByRole('combobox', { name: 'Check status' }), 'unprepared');
    expect(screen.queryByText('Ada Trainer')).toBeNull();
    await user.click(screen.getByRole('button', { name: 'Create another package' }));

    expect((screen.getByRole('combobox', { name: 'Check status' }) as HTMLSelectElement).value).toBe('all');
    // Nothing is picked for you: every check was prepared before.
    expect(screen.getByText('Every check here is already in a saved package.')).toBeTruthy();
    expect(screen.getByText('Ada Trainer')).toBeTruthy();
    const generateButton = screen.getByRole('button', { name: 'Generate and save package' }) as HTMLButtonElement;
    expect(generateButton.disabled).toBe(true);

    await user.click(screen.getByRole('checkbox', { name: 'Select check 4101' }));
    expect(screen.getByText(/selected check was prepared before/)).toBeTruthy();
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

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));

    expect(apiMocks.createPrintGeneration).toHaveBeenCalledWith(9, expect.objectContaining({
      idempotencyKey: expect.any(String),
      printerProfileId: 8,
      printerProfileLockVersion: 3,
      payrollItemIds: [7],
    }));
    expect(await screen.findByText('Generating and saving package')).toBeTruthy();
    expect(screen.getByText(/Safe to close/)).toBeTruthy();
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
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));

    expect(await screen.findByText('Package #42')).toBeTruthy();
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
    expect(screen.getByRole('button', { name: 'Generating package…' }).getAttribute('aria-busy')).toBe('true');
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
    expect(screen.getByText('Package #42')).toBeTruthy();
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

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));
    expect(await screen.findByText('Package not generated', {}, { timeout: 2500 })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Try again with the same selection' }));

    await waitFor(() => expect(apiMocks.createPrintGeneration).toHaveBeenCalledTimes(2));
    const firstKey = apiMocks.createPrintGeneration.mock.calls[0][1].idempotencyKey;
    const secondKey = apiMocks.createPrintGeneration.mock.calls[1][1].idempotencyKey;
    expect(firstKey).not.toBe(secondKey);
    expect(apiMocks.createPrintGeneration.mock.calls[1][1].payrollItemIds).toEqual([7]);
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

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));
    expect(await screen.findByText('Package not generated', {}, { timeout: 2500 })).toBeTruthy();
    const numberInput = screen.getByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(numberInput);
    await user.type(numberInput, '4200');

    const retry = screen.getByRole('button', { name: 'Try again with the same selection' }) as HTMLButtonElement;
    expect(retry.disabled).toBe(true);
    expect(screen.getByText('Save or discard check-number changes before retrying.')).toBeTruthy();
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

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));
    expect(await screen.findByText('Network connection lost')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Generate and save package' }));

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

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));

    expect(await screen.findByText('Generating and saving package')).toBeTruthy();
    expect(screen.queryByText('Request timed out')).toBeNull();
  });

  it('creates a shared printer profile inline and automatically selects it', async () => {
    const user = userEvent.setup();
    const unconfiguredQueue = { ...queue, meta: { ...queue.meta, printer_profile: null } };
    const createdProfile = { ...printerProfile, id: 19, name: 'Front Office Printer', lock_version: 0 };
    apiMocks.printQueue.mockResolvedValueOnce(unconfiguredQueue).mockResolvedValue(queue);
    apiMocks.createPrinterProfile.mockResolvedValue({ printer_profile: createdProfile });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Choose or add a printer' }));
    await user.click(screen.getByRole('button', { name: 'New profile' }));
    await user.type(screen.getByLabelText('Profile name'), 'Front Office Printer');
    await user.click(screen.getByRole('button', { name: 'Create and use profile' }));

    await waitFor(() => expect(apiMocks.createPrinterProfile).toHaveBeenCalledWith(expect.objectContaining({
      name: 'Front Office Printer',
      check_stock_type: 'bottom_check',
    })));
    await waitFor(() => expect(apiMocks.selectPrinterProfile).toHaveBeenCalledWith('bottom_check', 19));
  });

  it('does not create a duplicate profile when automatic selection fails', async () => {
    const user = userEvent.setup();
    const unconfiguredQueue = { ...queue, meta: { ...queue.meta, printer_profile: null } };
    const createdProfile = { ...printerProfile, id: 19, name: 'Front Office Printer', lock_version: 0 };
    apiMocks.printQueue.mockResolvedValue(unconfiguredQueue);
    apiMocks.createPrinterProfile.mockResolvedValue({ printer_profile: createdProfile });
    apiMocks.selectPrinterProfile
      .mockRejectedValueOnce(new Error('Selection unavailable'))
      .mockResolvedValueOnce({ selection: { id: 2 } });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Choose or add a printer' }));
    await user.click(screen.getByRole('button', { name: 'New profile' }));
    await user.type(screen.getByLabelText('Profile name'), 'Front Office Printer');
    await user.click(screen.getByRole('button', { name: 'Create and use profile' }));

    expect(await screen.findByText(/profile was created but could not be selected/i)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Use Front Office Printer' }));

    await waitFor(() => expect(apiMocks.selectPrinterProfile).toHaveBeenCalledTimes(2));
    expect(apiMocks.selectPrinterProfile.mock.calls[1]).toEqual(['bottom_check', 19]);
    expect(apiMocks.createPrinterProfile).toHaveBeenCalledTimes(1);
  });

  it('requires unsaved check-number edits to be discarded before opening history', async () => {
    const user = userEvent.setup();
    const confirmSpy = vi.spyOn(window, 'confirm')
      .mockReturnValueOnce(false)
      .mockReturnValueOnce(true);
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    expect(await screen.findByText('Package #42')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Create another package' }));
    const numberInput = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(numberInput);
    await user.type(numberInput, '4200');
    const historyPackage = screen.getByRole('button', { name: /Package #42 · 1 checks/ });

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

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));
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

    expect(await screen.findByRole('button', { name: 'Generate and save package' })).toBeTruthy();
    expect(screen.queryByText('Generating and saving package')).toBeNull();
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

    await user.click(await screen.findByRole('button', { name: 'Generate and save package' }));
    await waitFor(() => expect(apiMocks.printRuns).toHaveBeenCalledTimes(2));
    expect(onPackageGenerated).toHaveBeenCalledOnce();
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={onPackageGenerated} /></MemoryRouter>);
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={10} onOpenChange={vi.fn()} onPackageGenerated={onPackageGenerated} /></MemoryRouter>);
    await screen.findByRole('button', { name: 'Generate and save package' });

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

    expect(await screen.findByText('This package is outdated.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Open saved PDF to print' }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.queryByRole('button', { name: 'Confirm printed correctly' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Generate replacement package' })).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Generate replacement package' }));
    expect((await screen.findByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).checked).toBe(false);
  });
  const threeChecks = (status: 'unprinted' | 'prepared'): CheckPrintQueueResponse => ({
    ...queue,
    items: [
      { ...queue.items[0], status },
      { ...queue.items[0], key: 'payroll_item:10', source_id: 10, check_number: '4102', payee: 'Ben Cruz', status },
      { ...queue.items[0], key: 'non_employee_check:11', source_type: 'non_employee_check', source_id: 11, check_number: '4103', payee: 'Treasurer of Guam', kind: 'non_employee', kind_label: 'Tax payment', status },
    ],
  });

  it('selects every check in one click to print an already prepared payroll again, and still warns', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Create another package' }));
    expect(screen.getByText('Every check here is already in a saved package.')).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Select all 3 checks' }));

    expect(screen.getByText('3 selected checks were prepared before. Review the selection before generating another package.')).toBeTruthy();
    expect((screen.getByRole('button', { name: 'Select all checks (3)' }) as HTMLButtonElement).disabled).toBe(true);
    await user.click(screen.getByRole('button', { name: 'Generate and save package' }));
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
      { source_type: 'non_employee_check', source_id: 11, check_number: '03129' },
    ], expect.any(String));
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
    expect(screen.getByRole('link', { name: /Check printing setup/ }).getAttribute('href')).toBe('/check-settings');
    expect(screen.getByRole('button', { name: 'Change or add a printer' })).toBeTruthy();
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
    expect((screen.getByRole('button', { name: 'Generate and save package' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it("won't generate a package while a printer change is still saving", async () => {
    const user = userEvent.setup();
    const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    let finishPrinter!: () => void;
    apiMocks.selectPrinterProfile.mockReturnValue(new Promise((resolve) => { finishPrinter = () => resolve({ selection: { id: 9 } }); }));
    renderDialog();

    const generateButton = await screen.findByRole('button', { name: 'Generate and save package' }) as HTMLButtonElement;
    expect(generateButton.disabled).toBe(false);
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '9');
    expect(generateButton.disabled).toBe(true);
    await act(async () => { finishPrinter(); });
    await waitFor(() => expect(generateButton.disabled).toBe(false));
    expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();
  });

  it('keeps the printer manager from starting a second printer change while one is saving', async () => {
    const user = userEvent.setup();
    const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };
    const frontDesk = { ...printerProfile, id: 10, name: 'Front Desk Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter, frontDesk], selections: [], active_printer_profile_id: 8 });
    let finishPrinter!: () => void;
    apiMocks.selectPrinterProfile.mockReturnValueOnce(new Promise((resolve) => { finishPrinter = () => resolve({ selection: { id: 9 } }); }));
    renderDialog();

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    await user.click(screen.getByRole('button', { name: 'Change or add a printer' }));
    const manager = await screen.findByRole('dialog', { name: 'Printer profiles' });
    expect((within(manager).getByRole('button', { name: 'Use Front Desk Printer' }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(manager).getByRole('button', { name: 'New profile' }) as HTMLButtonElement).disabled).toBe(true);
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

  it('lets a printer change and a number save happen only one at a time', async () => {
    const user = userEvent.setup();
    const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    let finishPrinter!: () => void;
    apiMocks.selectPrinterProfile.mockReturnValue(new Promise((resolve) => { finishPrinter = () => resolve({ selection: { id: 9 } }); }));
    let finishSave!: () => void;
    apiMocks.updateCheckNumbers.mockReturnValue(new Promise((resolve) => { finishSave = () => resolve({ updated_count: 1, check_print_queue: queue }); }));
    renderDialog();

    const field = await screen.findByRole('textbox', { name: 'Check number for Ada Trainer' });
    await user.clear(field);
    await user.type(field, '5000');
    await user.selectOptions(screen.getByRole('combobox', { name: 'Printer profile' }), '9');
    expect((screen.getByRole('button', { name: 'Save check numbers' }) as HTMLButtonElement).disabled).toBe(true);
    await act(async () => { finishPrinter(); });
    await waitFor(() => expect((screen.getByRole('button', { name: 'Save check numbers' }) as HTMLButtonElement).disabled).toBe(false));

    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
    expect((screen.getByRole('combobox', { name: 'Printer profile' }) as HTMLSelectElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: /printer$/ }) as HTMLButtonElement).disabled).toBe(true);
    await act(async () => { finishSave(); });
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

  it('keeps Generate off while a printer change saves, even after opening and leaving a saved package', async () => {
    const user = userEvent.setup();
    const officePrinter = { ...printerProfile, id: 9, name: 'Office Printer' };
    apiMocks.listPrinterProfiles.mockResolvedValue({ printer_profiles: [printerProfile, officePrinter], selections: [], active_printer_profile_id: 8 });
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    let finishPrinter!: () => void;
    apiMocks.selectPrinterProfile.mockReturnValue(new Promise((resolve) => { finishPrinter = () => resolve({ selection: { id: 9 } }); }));
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Create another package' }));
    await user.selectOptions(await screen.findByRole('combobox', { name: 'Printer profile' }), '9');
    await user.click(screen.getByRole('button', { name: /Package #42/ }));
    await user.click(await screen.findByRole('button', { name: 'Create another package' }));

    const generateButton = await screen.findByRole('button', { name: 'Generate and save package' }) as HTMLButtonElement;
    await waitFor(() => expect(screen.getByRole('checkbox', { name: 'Select check 4101' }) as HTMLInputElement).toHaveProperty('checked', true));
    expect(generateButton.disabled).toBe(true);
    await user.click(generateButton);
    expect(apiMocks.createPrintGeneration).not.toHaveBeenCalled();

    await act(async () => { finishPrinter(); });
    await waitFor(() => expect(generateButton.disabled).toBe(false));
  });

  it('holds Generate during printer creation across closing and reopening, and never selects a printer created by the old window', async () => {
    const user = userEvent.setup();
    const createdProfile = { ...printerProfile, id: 19, name: 'Front Office Printer', lock_version: 0 };
    let finishCreate!: () => void;
    apiMocks.createPrinterProfile.mockReturnValue(new Promise((resolve) => { finishCreate = () => resolve({ printer_profile: createdProfile }); }));
    const view = renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Change or add a printer' }));
    await user.click(screen.getByRole('button', { name: 'New profile' }));
    await user.type(screen.getByLabelText('Profile name'), 'Front Office Printer');
    await user.click(screen.getByRole('button', { name: 'Create and use profile' }));
    expect((screen.getByRole('button', { name: 'Generate and save package' }) as HTMLButtonElement).disabled).toBe(true);

    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open={false} payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    view.rerender(<MemoryRouter><UnifiedCheckPrintDialog open payPeriodId={9} onOpenChange={vi.fn()} onPackageGenerated={vi.fn()} /></MemoryRouter>);
    const generateButton = await screen.findByRole('button', { name: 'Generate and save package' }) as HTMLButtonElement;
    expect(screen.queryByRole('dialog', { name: 'Printer profiles' })).toBeNull();
    expect(generateButton.disabled).toBe(true);

    await act(async () => { finishCreate(); });
    await waitFor(() => expect(generateButton.disabled).toBe(false));
    expect(apiMocks.selectPrinterProfile).not.toHaveBeenCalled();
    expect(screen.getByTestId('selected-printer').textContent).toBe('Payroll Room Printer');
  });

  it('keeps every selected check after saving filled numbers, so the package has all of them', async () => {
    const user = userEvent.setup();
    apiMocks.printQueue.mockResolvedValue(threeChecks('prepared'));
    apiMocks.printRuns.mockResolvedValue({ check_print_runs: [savedRun] });
    const renumbered = threeChecks('unprinted');
    renumbered.items = renumbered.items.map((item, index) => ({ ...item, check_number: `0312${7 + index}` }));
    apiMocks.updateCheckNumbers.mockResolvedValue({ updated_count: 3, check_print_queue: renumbered });
    renderDialog();

    await user.click(await screen.findByRole('button', { name: 'Create another package' }));
    await user.click(screen.getByRole('button', { name: 'Select all 3 checks' }));
    await user.type(screen.getByRole('textbox', { name: 'Number checks starting from' }), '03127');
    await user.click(screen.getByRole('button', { name: 'Fill 3 numbers' }));
    await user.click(screen.getByRole('button', { name: 'Save check numbers' }));
    await waitFor(() => expect(screen.queryByRole('button', { name: 'Save check numbers' })).toBeNull());

    await user.click(screen.getByRole('button', { name: 'Generate and save package' }));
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

    await user.click(await screen.findByRole('button', { name: 'Create another package' }));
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
    await user.click(screen.getByRole('button', { name: 'Change or add a printer' }));
    const manager = await screen.findByRole('dialog', { name: 'Printer profiles' });
    await user.click(within(manager).getByRole('link', { name: /Open printer calibration and profile library/ }));

    expect(confirm).toHaveBeenCalledWith('Leave without saving the check-number changes?');
    expect((screen.getByRole('textbox', { name: 'Check number for Ada Trainer' }) as HTMLInputElement).value).toBe('4200');
  });
});
