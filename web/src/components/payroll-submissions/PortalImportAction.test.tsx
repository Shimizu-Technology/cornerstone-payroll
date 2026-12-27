// @vitest-environment jsdom
import { cleanup, fireEvent, render as rtlRender, screen, waitFor, type RenderOptions } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, expect, it, vi } from 'vitest';
import { PortalImportAction } from './PortalImportAction';
import type { PeriodDetail } from '@/services/payrollSubmissions';
import { FeedbackProvider } from '@/components/ui/action-feedback';
const render = (ui: Parameters<typeof rtlRender>[0], options?: RenderOptions) => rtlRender(ui, { wrapper: FeedbackProvider, ...options });
const mocks = vi.hoisted(() => ({ preview: vi.fn(), resolve: vi.fn() }));
vi.mock('@/services/api', async original => ({ ...await original<typeof import('@/services/api')>(), payPeriodsApi: { previewPortalSubmission: mocks.preview, resolvePortalSource: mocks.resolve } }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => false, useOptionalSelectedCompanyCapability: () => false, useOptionalWorkerStatusAccess: () => ({ canReactivate: false, canRehire: false }) }));
vi.mock('@/components/import/ImportModal', () => ({ ImportModal: ({ initialPreview, onImportComplete, onOpenChange }: { initialPreview: { portal_source: { revision: number } }; onImportComplete: () => void; onOpenChange: (open: boolean) => void }) => <><div role="dialog">Review portal revision {initialPreview.portal_source.revision}</div><button type="button" onClick={onImportComplete}>Finish import</button><button type="button" onClick={() => onOpenChange(false)}>Close after a failed import</button></> }));
afterEach(() => { cleanup(); vi.clearAllMocks(); });
const period = { pay_period_id: 9, submissions: [{ id: 20, revision: 2, current: true }, { id: 10, revision: 1, current: false }] } as PeriodDetail;

it('opens the current retained revision straight in the existing import modal', async () => {
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 2 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  expect(await screen.findByRole('dialog')).toBeTruthy();
  expect(mocks.preview).toHaveBeenCalledWith(9, 20, expect.objectContaining({ tips_paid_out_from_tips: false }));
  expect(screen.queryByLabelText(/upload/i)).toBeNull();
});

it('requires an explicit reason to select a superseded revision', async () => {
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 1 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Client’s revision'), { target: { value: '10' } });
  expect((screen.getByRole('button', { name: 'Review these submitted files' }) as HTMLButtonElement).disabled).toBe(true);
  fireEvent.change(screen.getByLabelText('Why use an older revision instead of the latest?'), { target: { value: 'Client confirmed revision 2 has wrong dates' } });
  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  await waitFor(() => expect(mocks.preview).toHaveBeenCalledWith(9, 10, expect.objectContaining({ superseded_reason: 'Client confirmed revision 2 has wrong dates' })));
});

it('offers corrected files on the first click without showing an error', async () => {
  mocks.preview.mockResolvedValueOnce({ replacement_required: true, current_package: { package_id: 'retained-package', package_revision: 3 } })
    .mockResolvedValueOnce({ import_id: 31, portal_source: { selection_id: 2, revision: 2 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  expect(await screen.findByText(/already in import review \(import version 3\)/)).toBeTruthy();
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

  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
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

  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  fireEvent.click(await screen.findByLabelText('Use corrected files'));
  fireEvent.change(screen.getByLabelText('What changed?'), { target: { value: 'Corrected hours' } });
  fireEvent.click(screen.getByRole('button', { name: 'Use corrected files' }));

  expect((await screen.findByRole('alert')).textContent).toContain('Revision 2 is now the current source');
  expect(screen.getByText(/already in import review \(import version 2\)/)).toBeTruthy();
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

  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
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
  render(<PortalImportAction period={period} companyId={7} onApplied={done} />);
  fireEvent.click(screen.getByRole('button', { name: 'Don’t use this submission — record why' }));
  fireEvent.change(screen.getByLabelText('Why isn’t the latest revision being used?'), { target: { value: 'Wrong period; client will resend' } });
  fireEvent.click(screen.getByRole('button', { name: 'Save: don’t use the latest revision' }));
  await waitFor(() => expect(done).toHaveBeenCalled());
  expect(mocks.resolve).toHaveBeenCalledWith(9, 20, 'Wrong period; client will resend');
});


it('keeps superseded selection and current disposition reasons independent in both directions', async () => {
  mocks.resolve.mockResolvedValue({ resolved_submission_id: 20 });
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 1 } });
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.change(screen.getByLabelText('Client’s revision'), { target: { value: '10' } });
  fireEvent.change(screen.getByLabelText('Why use an older revision instead of the latest?'), { target: { value: 'Use old hours confirmed by client' } });
  fireEvent.click(screen.getByRole('button', { name: 'Don’t use this submission — record why' }));
  const save = screen.getByRole('button', { name: 'Save: don’t use the latest revision' }) as HTMLButtonElement;
  expect(save.disabled).toBe(true);
  expect((screen.getByLabelText('Why isn’t the latest revision being used?') as HTMLTextAreaElement).value).toBe('');
  fireEvent.change(screen.getByLabelText('Why isn’t the latest revision being used?'), { target: { value: 'New revision has wrong dates' } });
  fireEvent.click(save);
  await waitFor(() => expect(mocks.resolve).toHaveBeenCalledWith(9, 20, 'New revision has wrong dates'));
  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  await waitFor(() => expect(mocks.preview).toHaveBeenCalledWith(9, 10, expect.objectContaining({ superseded_reason: 'Use old hours confirmed by client' })));
});

it('does not use a disposition reason to enable a superseded source', () => {
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  fireEvent.click(screen.getByRole('button', { name: 'Don’t use this submission — record why' }));
  fireEvent.change(screen.getByLabelText('Why isn’t the latest revision being used?'), { target: { value: 'Current files have wrong dates' } });
  fireEvent.change(screen.getByLabelText('Client’s revision'), { target: { value: '10' } });
  expect((screen.getByRole('button', { name: 'Review these submitted files' }) as HTMLButtonElement).disabled).toBe(true);
  expect((screen.getByLabelText('Why use an older revision instead of the latest?') as HTMLTextAreaElement).value).toBe('');
});

it('names the client submission and the import version separately, with plain-language choices', () => {
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} />);
  expect(screen.getByText(/The import version is separate/)).toBeTruthy();
  const options = Array.from((screen.getByLabelText('Client’s revision') as HTMLSelectElement).options).map(option => option.text);
  expect(options).toEqual(['Revision 2 (latest)', 'Revision 1 (older, replaced by a newer one)']);
  expect(screen.getByRole('button', { name: 'Review these submitted files' })).toBeTruthy();
  expect(screen.getByRole('button', { name: 'Don’t use this submission — record why' })).toBeTruthy();
  expect(screen.queryByText(/disposition|retained import package|Source revision/i)).toBeNull();
});

it('shows a link and passes the downloaded workbook as staff evidence for the selected revision', async () => {
  const linked = { ...period, submissions: [{ ...period.submissions[0], documents: [], changes_link_url: 'https://example.test/workbook', workbook_choice: 'link' }] } as PeriodDetail;
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 2 } });
  render(<PortalImportAction period={linked} companyId={7} onApplied={vi.fn()} />);
  expect(screen.getByRole('link', { name: 'Client’s tips & loans workbook link' }).getAttribute('href')).toBe('https://example.test/workbook');
  expect(screen.getByText('Open it, download the workbook, and attach it here.')).toBeTruthy();
  const file = new File(['synthetic'], 'downloaded.xlsx');
  fireEvent.change(screen.getByLabelText('Downloaded workbook (Excel)'), { target: { files: [file] } });
  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  await waitFor(() => expect(mocks.preview).toHaveBeenCalledWith(9, 20, expect.objectContaining({ staff_workbook: file })));
});


it('clears the downloaded workbook picker when staff select another client revision', async () => {
  const linked = { ...period, submissions: period.submissions.map(row => ({ ...row, documents: [], changes_link_url: 'https://example.test/workbook', workbook_choice: 'link' })) } as PeriodDetail;
  render(<PortalImportAction period={linked} companyId={7} onApplied={vi.fn()} />);
  const picker = screen.getByLabelText('Downloaded workbook (Excel)') as HTMLInputElement;
  await userEvent.upload(picker, new File(['synthetic'], 'downloaded.xlsx'));
  expect(picker.files?.length).toBe(1);
  fireEvent.change(screen.getByLabelText('Client’s revision'), { target: { value: '10' } });
  expect((screen.getByLabelText('Downloaded workbook (Excel)') as HTMLInputElement).files?.length).toBe(0);
});

it('counts a typed reason as unsaved until the import finishes, and keeps it after a failed one', async () => {
  mocks.preview.mockResolvedValue({ import_id: 30, portal_source: { selection_id: 1, revision: 1 } });
  const onUnsavedChange = vi.fn();
  const onApplied = vi.fn();
  render(<PortalImportAction period={period} companyId={7} onApplied={onApplied} onUnsavedChange={onUnsavedChange} />);
  expect(onUnsavedChange).toHaveBeenLastCalledWith(false);
  fireEvent.change(screen.getByLabelText('Client’s revision'), { target: { value: '10' } });
  fireEvent.change(screen.getByLabelText('Why use an older revision instead of the latest?'), { target: { value: 'Client confirmed the older hours' } });
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);

  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  fireEvent.click(await screen.findByRole('button', { name: 'Close after a failed import' }));
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
  expect((screen.getByLabelText('Why use an older revision instead of the latest?') as HTMLTextAreaElement).value).toBe('Client confirmed the older hours');

  fireEvent.click(screen.getByRole('button', { name: 'Review these submitted files' }));
  fireEvent.click(await screen.findByRole('button', { name: 'Finish import' }));
  expect(onApplied).toHaveBeenCalledTimes(1);
  expect(onUnsavedChange).toHaveBeenLastCalledWith(false);
});

it('stops counting a reason as unsaved once its box is closed, and counts it again when reopened', () => {
  const onUnsavedChange = vi.fn();
  render(<PortalImportAction period={period} companyId={7} onApplied={vi.fn()} onUnsavedChange={onUnsavedChange} />);
  const toggle = screen.getByRole('button', { name: 'Don’t use this submission — record why' });
  fireEvent.click(toggle);
  fireEvent.change(screen.getByLabelText('Why isn’t the latest revision being used?'), { target: { value: 'Wrong dates' } });
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
  fireEvent.click(toggle);
  expect(onUnsavedChange).toHaveBeenLastCalledWith(false);
  fireEvent.click(toggle);
  expect((screen.getByLabelText('Why isn’t the latest revision being used?') as HTMLTextAreaElement).value).toBe('Wrong dates');
  expect(onUnsavedChange).toHaveBeenLastCalledWith(true);
});
