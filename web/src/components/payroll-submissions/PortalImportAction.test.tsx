// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, within, type RenderOptions } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { PortalImportAction } from './PortalImportAction';
import type { PeriodDetail } from '@/services/payrollSubmissions';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });
const mocks = vi.hoisted(() => ({ preview: vi.fn(), resolve: vi.fn(), start: vi.fn(), raises: vi.fn() }));
vi.mock('@/services/api', async original => ({ ...await original<typeof import('@/services/api')>(), payPeriodsApi: { previewPortalSubmission: mocks.preview, resolvePortalSource: mocks.resolve } }));
vi.mock('@/services/payrollSubmissions', async original => ({ ...await original<typeof import('@/services/payrollSubmissions')>(), adminPayrollSubmissionsApi: { startPayroll: mocks.start, raises: mocks.raises } }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => false, useOptionalSelectedCompanyCapability: () => false, useOptionalWorkerStatusAccess: () => ({ canReactivate: false, canRehire: false }) }));
vi.mock('@/components/import/ImportModal', () => ({ ImportModal: ({ initialPreview, onImportComplete, onOpenChange }: { initialPreview: { portal_source: { revision: number } }; onImportComplete: () => void; onOpenChange: (open: boolean) => void }) => <><div role="dialog">Review portal revision {initialPreview.portal_source.revision}</div><button type="button" onClick={onImportComplete}>Finish import</button><button type="button" onClick={() => onOpenChange(false)}>Close after a failed import</button></> }));
afterEach(() => { cleanup(); vi.clearAllMocks(); });
const period = { pay_period_id: 9, submissions: [{ id: 20, revision: 2, current: true, submitted_at: '2026-12-29T01:00:00Z' }, { id: 10, revision: 1, current: false, submitted_at: '2026-12-28T05:10:00Z' }] } as PeriodDetail;

it('opens the current retained revision straight in the existing import modal', async () => {
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 2 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect(await screen.findByRole('dialog')).toBeTruthy();
  expect(mocks.preview).toHaveBeenCalledWith(9, 20, expect.objectContaining({ tips_paid_out_from_tips: false }));
  expect(screen.queryByLabelText(/upload/i)).toBeNull();
});

it('requires an explicit reason to select a superseded revision', async () => {
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 1 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Files the client sent'), { target: { value: '10' } });
  expect((screen.getByRole('button', { name: 'Use the client’s files' }) as HTMLButtonElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Why use older files instead of the latest?'), { target: { value: 'Client confirmed revision 2 has wrong dates' } });
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  await waitFor(() => expect(mocks.preview).toHaveBeenCalledWith(9, 10, expect.objectContaining({ superseded_reason: 'Client confirmed revision 2 has wrong dates' })));
});

it('offers corrected files on the first click without showing an error', async () => {
  mocks.preview.mockResolvedValueOnce({ replacement_required: true, current_package: { package_id: 'retained-package', package_revision: 3 } })
    .mockResolvedValueOnce({ import_id: 31, portal_source: { selection_id: 2, revision: 2 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect(await screen.findByText(/Other files for this period are already being reviewed/)).toBeTruthy();
  expect(screen.queryByRole('alert')).toBeNull();
  expect(mocks.preview).toHaveBeenCalledWith(9, 20, expect.objectContaining({ offer_replacement: true }));
  fireEvent.click(screen.getByLabelText('Use corrected files'));
  fireEvent.change(screen.getByLabelText('What changed?'), { target: { value: 'Corrected hours' } });
  fireEvent.click(screen.getByRole('button', { name: 'Use corrected files' }));
  expect(await screen.findByRole('dialog')).toBeTruthy();
  expect(mocks.preview).toHaveBeenLastCalledWith(9, 20, expect.objectContaining({ supersedes_package_id: 'retained-package', supersession_reason: 'Corrected hours' }));
});

it('also offers corrected files while the previous API version is still serving requests', async () => {
  mocks.preview.mockRejectedValueOnce(Object.assign(new Error('Confirm replacement'), {
    details: { replacement_required: true, current_package: { package_id: 'retained-package', package_revision: 3 } },
  }));
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);

  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect(await screen.findByLabelText('Use corrected files')).toBeTruthy();
  expect(screen.queryByRole('alert')).toBeNull();
});

it('explains a stale confirmation and offers the now-current import version', async () => {
  mocks.preview
    .mockResolvedValueOnce({ replacement_required: true, current_package: { package_id: 'package-1', package_revision: 1 } })
    .mockRejectedValueOnce(Object.assign(new Error('Revision 2 is now the current source.'), {
      details: { replacement_required: true, current_package: { package_id: 'package-2', package_revision: 2 } },
    }))
    .mockResolvedValueOnce({ import_id: 31, portal_source: { selection_id: 2, revision: 2 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);

  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  fireEvent.click(await screen.findByLabelText('Use corrected files'));
  fireEvent.change(screen.getByLabelText('What changed?'), { target: { value: 'Corrected hours' } });
  fireEvent.click(screen.getByRole('button', { name: 'Use corrected files' }));

  expect((await screen.findByRole('alert')).textContent).toContain('Revision 2 is now the current source');
  expect(screen.getByText(/Other files for this period are already being reviewed/)).toBeTruthy();
  expect(screen.queryByLabelText('What changed?')).toBeNull();
  fireEvent.click(screen.getByLabelText('Use corrected files'));
  fireEvent.change(screen.getByLabelText('What changed?'), { target: { value: 'Reviewed against version 2' } });
  fireEvent.click(screen.getByRole('button', { name: 'Use corrected files' }));

  expect(await screen.findByRole('dialog')).toBeTruthy();
  expect(mocks.preview).toHaveBeenLastCalledWith(9, 20, expect.objectContaining({ supersedes_package_id: 'package-2' }));
});

it('opens a new import when the latest revision returns to previously reviewed files', async () => {
  const withReturn = { ...period, submissions: [
    { id: 40, revision: 3, current: true }, ...period.submissions.map(revision => ({ ...revision, current: false })),
  ] } as PeriodDetail;
  mocks.preview
    .mockResolvedValueOnce({ replacement_required: true, current_package: { package_id: 'revision-2-package', package_revision: 2 } })
    .mockResolvedValueOnce({ import_id: 41, portal_source: { selection_id: 3, revision: 3 } });
  render(<PortalImportAction period={withReturn} companyId={7} onApplied={vi.fn()} />);

  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  fireEvent.click(await screen.findByLabelText('Use corrected files'));
  fireEvent.change(screen.getByLabelText('What changed?'), { target: { value: 'Client confirmed the original hours' } });
  fireEvent.click(screen.getByRole('button', { name: 'Use corrected files' }));

  expect((await screen.findByRole('dialog')).textContent).toBe('Review portal revision 3');
  expect(mocks.preview).toHaveBeenLastCalledWith(9, 40, expect.objectContaining({
    supersedes_package_id: 'revision-2-package',
    supersession_reason: 'Client confirmed the original hours',
  }));
});

it('records a reason against the current revision when staff disposition a wrong-period source', async () => {
  mocks.resolve.mockResolvedValue({ resolved_submission_id: 20 });
  const done = vi.fn();
  // The Inbox badge re-reads its count as soon as the change is saved.
  const changed = vi.fn();
  window.addEventListener('portal-work-changed', changed);
  render(<PortalImportAction period={period} companyId={7} onApplied={done} />);
  fireEvent.click(screen.getByRole('button', { name: 'Don’t use these files' }));
  fireEvent.change(screen.getByLabelText('Why aren’t the latest files being used?'), { target: { value: 'Wrong period; client will resend' } });
  expect(changed).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole('button', { name: 'Save: don’t use the latest files' }));
  await waitFor(() => expect(done).toHaveBeenCalled());
  expect(mocks.resolve).toHaveBeenCalledWith(9, 20, 'Wrong period; client will resend');
  expect(changed).toHaveBeenCalledTimes(1);
  window.removeEventListener('portal-work-changed', changed);
});


it('keeps superseded selection and current disposition reasons independent in both directions', async () => {
  mocks.resolve.mockResolvedValue({ resolved_submission_id: 20 });
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 1 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Files the client sent'), { target: { value: '10' } });
  fireEvent.change(screen.getByLabelText('Why use older files instead of the latest?'), { target: { value: 'Use old hours confirmed by client' } });
  fireEvent.click(screen.getByRole('button', { name: 'Don’t use these files' }));
  const save = screen.getByRole('button', { name: 'Save: don’t use the latest files' }) as HTMLButtonElement;
  expect(save.disabled).toBe(true);
  expect((screen.getByLabelText('Why aren’t the latest files being used?') as HTMLTextAreaElement).value).toBe('');
  fireEvent.change(screen.getByLabelText('Why aren’t the latest files being used?'), { target: { value: 'New revision has wrong dates' } });
  fireEvent.click(save);
  await waitFor(() => expect(mocks.resolve).toHaveBeenCalledWith(9, 20, 'New revision has wrong dates'));
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  await waitFor(() => expect(mocks.preview).toHaveBeenCalledWith(9, 10, expect.objectContaining({ superseded_reason: 'Use old hours confirmed by client' })));
});

it('does not use a disposition reason to enable a superseded source', () => {
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Don’t use these files' }));
  fireEvent.change(screen.getByLabelText('Why aren’t the latest files being used?'), { target: { value: 'Current files have wrong dates' } });
  fireEvent.change(screen.getByLabelText('Files the client sent'), { target: { value: '10' } });
  expect((screen.getByRole('button', { name: 'Use the client’s files' }) as HTMLButtonElement).disabled).toBe(true);
  expect((screen.getByLabelText('Why use older files instead of the latest?') as HTMLTextAreaElement).value).toBe('');
});

it('names each set of files by when it was sent, with plain-language choices', () => {
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  expect(screen.queryByText(/import version/)).toBeNull();
  const options = Array.from((screen.getByLabelText('Files the client sent') as HTMLSelectElement).options).map(option => option.text);
  expect(options).toEqual(['Sent Dec 29, 11:00 AM Guam time (latest)', 'Sent Dec 28, 3:10 PM Guam time (older, replaced by newer files)']);
  expect(options.join(' ')).not.toMatch(/revision/i);
  expect(screen.getByRole('button', { name: 'Use the client’s files' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Don’t use these files' })).toBeTruthy();
  expect(screen.queryByText(/disposition|retained import package|Source revision/i)).toBeNull();
});

it('asks whether staff already got the tips, says what each answer does to the check, and sends the answer', async () => {
  const user = userEvent.setup();
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 2 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  const question = within(screen.getByRole('group', { name: 'Did staff already get these tips?' }));
  const no = question.getByRole('radio', { name: /No, pay them on the check/ });
  const yes = question.getByRole('radio', { name: /Yes, they already have them/ });
  expect((no as HTMLInputElement).checked).toBe(true);
  expect(question.getByText('The tips are taxed but not paid again on the check.')).toBeTruthy();
  expect(question.getByText('The tips are taxed and added to what the check pays.')).toBeTruthy();
  await user.click(yes);
  await user.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  expect(mocks.preview).toHaveBeenCalledWith(9, 20, expect.objectContaining({ tips_paid_out_from_tips: true }));
});

it('adds the seconds when two sets were sent in the same minute', () => {
  const sent = ['2026-12-29T01:00:45Z', '2026-12-29T01:00:05Z'];
  render(<PortalImportAction period={{ ...period, submissions: period.submissions.map((row, index) => ({ ...row, submitted_at: sent[index] })) }} companyId={7} onApplied={vi.fn()} />);
  const options = Array.from((screen.getByLabelText('Files the client sent') as HTMLSelectElement).options).map(option => option.text);
  expect(options).toEqual(['Sent Dec 29, 11:00:45 AM Guam time (latest)', 'Sent Dec 29, 11:00:05 AM Guam time (older, replaced by newer files)']);
});

it('shows a link and passes the downloaded workbook as staff evidence for the selected revision', async () => {
  const linked = { ...period, submissions: [{ ...period.submissions[0], documents: [], changes_link_url: 'https://example.test/workbook', workbook_choice: 'link' }] } as PeriodDetail;
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 2 } });
  render(<PortalImportAction period={linked} companyId={7} onApplied={vi.fn()} />);
  expect(screen.getByRole('link', { name: 'Client’s tips & loans workbook link' }).getAttribute('href')).toBe('https://example.test/workbook');
  expect(screen.getByText('Open it, download the workbook, and attach it here.')).toBeTruthy();
  const file = new File(['synthetic'], 'downloaded.xlsx');
  fireEvent.change(screen.getByLabelText('Downloaded workbook (Excel)'), { target: { files: [file] } });
  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  await waitFor(() => expect(mocks.preview).toHaveBeenCalledWith(9, 20, expect.objectContaining({ staff_workbook: file })));
});


it('clears the downloaded workbook picker when staff select another client revision', async () => {
  const linked = { ...period, submissions: period.submissions.map(row => ({ ...row, documents: [], changes_link_url: 'https://example.test/workbook', workbook_choice: 'link' })) } as PeriodDetail;
  render(<PortalImportAction period={linked} companyId={7} onApplied={vi.fn()} />);
  const picker = screen.getByLabelText('Downloaded workbook (Excel)') as HTMLInputElement;
  await userEvent.upload(picker, new File(['synthetic'], 'downloaded.xlsx'));
  expect(picker.files?.length).toBe(1);
  fireEvent.change(screen.getByLabelText('Files the client sent'), { target: { value: '10' } });
  expect((screen.getByLabelText('Downloaded workbook (Excel)') as HTMLInputElement).files?.length).toBe(0);
});

it('counts a typed reason as unsaved until the import finishes, and keeps it after a failed one', async () => {
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 1 } });
  const onUnsavedChange = vi.fn();
  const onApplied = vi.fn();
  render(<PortalImportAction period={period} companyId={7} onApplied={onApplied} onUnsavedChange={onUnsavedChange} />);
  expect(onUnsavedChange).toHaveBeenLastCalledWith(false);
  fireEvent.change(screen.getByLabelText('Files the client sent'), { target: { value: '10' } });
  fireEvent.change(screen.getByLabelText('Why use older files instead of the latest?'), { target: { value: 'Client confirmed the older hours' } });
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);

  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  fireEvent.click(await screen.findByRole('button', { name: 'Close after a failed import' }));
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
  expect((screen.getByLabelText('Why use older files instead of the latest?') as HTMLTextAreaElement).value).toBe('Client confirmed the older hours');

  fireEvent.click(screen.getByRole('button', { name: 'Use the client’s files' }));
  fireEvent.click(await screen.findByRole('button', { name: 'Finish import' }));
  expect(onApplied).toHaveBeenCalledTimes(1);
  expect(onUnsavedChange).toHaveBeenLastCalledWith(false);
});

it('stops counting a reason as unsaved once its box is closed, and counts it again when reopened', () => {
  const onUnsavedChange = vi.fn();
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} onUnsavedChange={onUnsavedChange} />);
  const toggle = screen.getByRole('button', { name: 'Don’t use these files' });
  fireEvent.click(toggle);
  fireEvent.change(screen.getByLabelText('Why aren’t the latest files being used?'), { target: { value: 'Wrong dates' } });
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
  fireEvent.click(toggle);
  expect(onUnsavedChange).toHaveBeenLastCalledWith(false);
  fireEvent.click(toggle);
  expect((screen.getByLabelText('Why aren’t the latest files being used?') as HTMLTextAreaElement).value).toBe('Wrong dates');
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
});

describe('when no payroll exists for these dates yet', () => {
  const unstarted = { ...period, id: 5, ref: '2024-01-01', start_date: '2024-01-01', end_date: '2024-01-14', pay_period_id: null } as unknown as PeriodDetail;

  it('starts the payroll and opens the client’s files without picking them again', async () => {
    mocks.start.mockResolvedValue({ data: { ...unstarted, pay_period_id: 12 }, pay_period_id: 12, created: true });
    mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 2 } });
    const started = vi.fn();
    render(<PortalImportAction period={unstarted} companyId={7} onApplied={vi.fn()} onStarted={started} />);
    expect(screen.queryByRole('button', { name: 'Use the client’s files' })).toBeNull();
    fireEvent.click(screen.getByRole('button', { name: /^Start the .* payroll$/ }));
    expect(await screen.findByRole('dialog')).toBeTruthy();
    expect(mocks.start).toHaveBeenCalledWith('5', undefined);
    expect(mocks.preview).toHaveBeenCalledWith(12, 20, expect.anything());
    expect(started).toHaveBeenCalledWith(expect.objectContaining({ pay_period_id: 12 }));
  });

  it('asks to confirm the pay date, then sends back the date it showed', async () => {
    mocks.start.mockRejectedValueOnce(new ApiError('Confirm the pay date for this payroll.', 422, undefined, { code: 'pay_date_confirmation_required', pay_date: '2026-12-18' }))
      .mockRejectedValueOnce(new ApiError('The payday for these dates is now Dec 19, 2026, not Dec 18, 2026 as you confirmed. Check it, then confirm again.', 422, undefined, { code: 'pay_date_confirmation_required', pay_date: '2026-12-19' }))
      .mockResolvedValueOnce({ data: { ...unstarted, pay_period_id: 12 }, pay_period_id: 12, created: true });
    mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 2 } });
    render(<PortalImportAction period={unstarted} companyId={7} onApplied={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: /^Start the .* payroll$/ }));
    expect((await screen.findByRole('alert')).textContent).toContain('Confirm the pay date');
    fireEvent.click(screen.getByRole('button', { name: /^Use Dec 18, 2026 and start$/ }));
    await waitFor(() => expect(mocks.start).toHaveBeenLastCalledWith('5', '2026-12-18'));
    // The payday moved: the new date is shown, and confirming sends that one.
    expect((await screen.findByRole('alert')).textContent).toContain('now Dec 19, 2026');
    fireEvent.click(screen.getByRole('button', { name: /^Use Dec 19, 2026 and start$/ }));
    await waitFor(() => expect(mocks.start).toHaveBeenLastCalledWith('5', '2026-12-19'));
    expect(await screen.findByRole('dialog')).toBeTruthy();
  });

  it('says why when more than one payroll has these dates, and opens nothing', async () => {
    mocks.start.mockRejectedValue(new ApiError('More than one payroll has these dates. Open the right one and use the client’s files there.', 422));
    render(<PortalImportAction period={unstarted} companyId={7} onApplied={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: /^Start the .* payroll$/ }));
    expect((await screen.findByRole('alert')).textContent).toContain('More than one payroll has these dates');
    expect(screen.queryByRole('button', { name: /^Use .* and start$/ })).toBeNull();
    expect(mocks.preview).not.toHaveBeenCalled();
  });

  it('waits for the downloaded workbook before opening the review', async () => {
    const linked = { ...unstarted, submissions: [{ ...period.submissions[0], documents: [], changes_link_url: 'https://example.test/workbook', workbook_choice: 'link' }] } as unknown as PeriodDetail;
    mocks.start.mockResolvedValue({ data: { ...linked, pay_period_id: 12 }, pay_period_id: 12, created: true });
    render(<PortalImportAction period={linked} companyId={7} onApplied={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: /^Start the .* payroll$/ }));
    expect(await screen.findByLabelText('Downloaded workbook (Excel)')).toBeTruthy();
    expect(mocks.preview).not.toHaveBeenCalled();
  });
});

it('points staff to payroll after applying and lets them reopen the file controls', async () => {
  const applied = { ...period, submissions: [ { ...period.submissions[0],
    imports: [{ id: 31, pay_period_id: 9, status: 'applied' }] } ] };
  render(<MemoryRouter><PortalImportAction period={applied} companyId={7} onApplied={vi.fn()} /></MemoryRouter>);
  expect(screen.getByRole('heading', { name: 'Client files added to payroll' })).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Open payroll' }).getAttribute('href')).toBe('/companies/7/pay-runs/9/work');
  expect(screen.queryByRole('button', { name: 'Use the client’s files' })).toBeNull();
  fireEvent.click(screen.getByRole('button', { name: 'Review the files' }));
  expect(screen.getByRole('button', { name: 'Use the client’s files' })).toBeTruthy();
});

it('does not open the import by itself while raises wait, and says why', async () => {
  mocks.raises.mockResolvedValue({ data: { rows: [], removed: [], waiting: 2, can_decide: true } });
  rtlRender(<MemoryRouter><FeedbackProvider><PortalImportAction autoOpen period={{ ...period, raises_waiting: 2 }} companyId={7} onApplied={vi.fn()} /></FeedbackProvider></MemoryRouter>);
  expect(await screen.findByRole('heading', { name: 'Raises the client asked for' })).toBeTruthy();
  expect(screen.getByText(/The import itself waits until all 2 raises above are approved or declined/)).toBeTruthy();
  expect(mocks.preview).not.toHaveBeenCalled();
  // Looking through the files is still allowed.
  expect((screen.getByRole('button', { name: 'Use the client’s files' }) as HTMLButtonElement).disabled).toBe(false);
});

it('starts a payroll without opening the import while raises wait', async () => {
  mocks.raises.mockResolvedValue({ data: { rows: [], removed: [], waiting: 1, can_decide: true } });
  const detail = { ...period, pay_period_id: null, raises_waiting: 1, start_date: '2026-11-02', end_date: '2026-11-15' } as PeriodDetail;
  mocks.start.mockResolvedValue({ data: { ...detail, pay_period_id: 9 }, pay_period_id: 9, created: true });
  const onStarted = vi.fn();
  rtlRender(<MemoryRouter><FeedbackProvider><PortalImportAction period={detail} companyId={7} onApplied={vi.fn()} onStarted={onStarted} /></FeedbackProvider></MemoryRouter>);
  fireEvent.click(await screen.findByRole('button', { name: /^Start the / }));
  await waitFor(() => expect(onStarted).toHaveBeenCalled());
  expect(mocks.preview).not.toHaveBeenCalled();
});
