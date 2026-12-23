// @vitest-environment jsdom
import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ApiError } from '@/services/api';
import type { EmployeeSignedForm } from '@/services/employee-signed-forms';

const mocks = vi.hoisted(() => ({ list: vi.fn(), w4Copy: vi.fn(), w9Copy: vi.fn() }));
vi.mock('@/services/employee-signed-forms', () => ({ employeeSignedFormsApi: { list: mocks.list } }));
vi.mock('@/services/w4-reviews', () => ({ w4ReviewsApi: { maskedCopy: mocks.w4Copy } }));
vi.mock('@/services/w9-digital', () => ({ w9ReviewsApi: { maskedCopy: mocks.w9Copy } }));
vi.mock('@/components/documents/PdfPreview', () => ({
  PdfPreviewProvider: ({ children }: { children: React.ReactNode }) => <>{children}</>,
  useMountedPdfPreview: () => (artifact: { title: string }) => { document.body.dataset.previewTitle = artifact.title; },
}));

const { EmployeeSignedFormsCard } = await import('./EmployeeSignedFormsCard');

const w4: EmployeeSignedForm = {
  form: 'w4', review_id: 41, status: 'applied', channel: 'Signed online through an emailed link',
  signed_at: '2026-12-22T23:10:00Z', applied_at: '2026-12-23T01:00:00Z', effective_on: '2026-12-23', pdf: true,
};
const w9: EmployeeSignedForm = {
  form: 'w9', review_id: 52, status: 'pending', channel: 'Signed online through an emailed link',
  signed_at: '2026-12-22T22:00:00Z', applied_at: null, effective_on: null, pdf: true,
};

describe('EmployeeSignedFormsCard', () => {
  beforeEach(() => { vi.resetAllMocks(); delete document.body.dataset.previewTitle; });
  afterEach(cleanup);

  it('lists each signed form with how and when it was signed and applied, and opens its masked PDF', async () => {
    mocks.list.mockResolvedValue({ data: [w4, w9] });
    mocks.w4Copy.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'form-w4-masked.pdf' });
    render(<EmployeeSignedFormsCard companyId={7} employeeId={9} />);

    const rows = await screen.findAllByTestId('signed-form-row');
    expect(rows).toHaveLength(2);
    expect(within(rows[0]).getByText('Form W-4')).toBeTruthy();
    expect(within(rows[0]).getByText('Applied')).toBeTruthy();
    expect(within(rows[0]).getByText(/^Signed online through an emailed link · Signed /)).toBeTruthy();
    expect(within(rows[0]).getByText(/effective Dec 23, 2026/)).toBeTruthy();
    expect(within(rows[1]).getByText('Signed, waiting for review')).toBeTruthy();
    expect(within(rows[1]).queryByText(/^Applied /)).toBeNull();

    await userEvent.click(within(rows[0]).getByRole('button', { name: 'View signed Form W-4 PDF' }));
    await waitFor(() => expect(mocks.w4Copy).toHaveBeenCalledWith(7, 41));
    expect(document.body.dataset.previewTitle).toBe('Masked Form W-4');
    expect(mocks.list).toHaveBeenCalledWith(7, 9, expect.any(AbortSignal));
  });

  it('shows nothing when there are no signed forms or the person cannot open them', async () => {
    mocks.list.mockResolvedValueOnce({ data: [] });
    const { container, unmount } = render(<EmployeeSignedFormsCard companyId={7} employeeId={9} />);
    await waitFor(() => expect(mocks.list).toHaveBeenCalled());
    await waitFor(() => expect(container.innerHTML).toBe(''));
    unmount();

    mocks.list.mockRejectedValueOnce(new ApiError('Forbidden', 403));
    const second = render(<EmployeeSignedFormsCard companyId={7} employeeId={9} />);
    await waitFor(() => expect(second.container.innerHTML).toBe(''));
  });

  it('says so when the list fails to load', async () => {
    mocks.list.mockRejectedValue(new Error('Network error'));
    render(<EmployeeSignedFormsCard companyId={7} employeeId={9} />);
    expect(await screen.findByText('Network error')).toBeTruthy();
  });
});
