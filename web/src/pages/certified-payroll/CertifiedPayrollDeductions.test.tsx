// @vitest-environment jsdom
import { cleanup, render as rtlRender, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { createMemoryRouter, RouterProvider } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import api, { ApiError } from '@/services/api';
import type { CopelandDeductionType, CopelandDeductionsResponse } from '@/services/certified-payroll';
import { CertifiedPayrollDeductions } from './CertifiedPayrollDeductions';

vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isClient: false }) }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title }: { title: string }) => <header><h1>{title}</h1></header>,
}));
vi.mock('@/services/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('@/services/api')>(),
  default: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn() },
}));

function type(overrides: Partial<CopelandDeductionType> = {}): CopelandDeductionType {
  return {
    id: 7, name: 'Tool purchase', category: 'post_tax', sub_category: 'other', active: true,
    copeland_category: 'unclassified', written_authorization_required: false, dol_approval_reference: null, dol_approval_expires_on: null,
    suggestion: { category: 'restricted', reason: 'Tools, uniforms, equipment and job-site housing mainly benefit the employer (29 CFR 3.5, 531.35).' },
    employee_deductions: [],
    ...overrides,
  };
}

function respond(body: CopelandDeductionsResponse) {
  vi.mocked(api.get).mockResolvedValue(body);
}

function renderPage() {
  const router = createMemoryRouter([
    { path: '/companies/:companyId/certified-payroll/deductions', element: <CertifiedPayrollDeductions /> },
  ], { initialEntries: ['/companies/4/certified-payroll/deductions'] });
  rtlRender(<RouterProvider router={router} />, { wrapper: FeedbackProvider });
}

describe('CertifiedPayrollDeductions', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(cleanup);

  it('shows the off state when the module is off', async () => {
    vi.mocked(api.get).mockRejectedValue(new ApiError('Certified payroll is turned off for this company.', 403, undefined, { code: 'module_off', error: 'Certified payroll is turned off for this company.' }));
    renderPage();
    expect(await screen.findByRole('heading', { name: 'Certified payroll is turned off for this company.' })).toBeTruthy();
  });

  it('counts unclassified types and saves a suggested class with the DOL reference', async () => {
    respond({ can_manage: true, categories: [], deduction_types: [type()] });
    vi.mocked(api.patch).mockResolvedValue({ deduction_type: type({ copeland_category: 'restricted' }) });
    renderPage();
    expect(await screen.findByText('1 of 1 deduction still need a class. A paycheck with covered hours and an unclassified deduction can\'t be approved.')).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: 'Use the suggestion for Tool purchase' }));
    const form = screen.getByRole('form', { name: 'Classify Tool purchase' });
    expect((within(form).getByLabelText('Class') as HTMLSelectElement).value).toBe('restricted');
    await userEvent.type(within(form).getByLabelText('DOL approval reference'), 'WHD-3.6-0002');
    await userEvent.click(within(form).getByRole('button', { name: 'Save class' }));

    expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/deductions/7', {
      copeland_category: 'restricted', written_authorization_required: false,
      dol_approval_reference: 'WHD-3.6-0002', dol_approval_expires_on: null,
    }, { companyId: 4 });
  });

  it('records a worker\'s written authorization date', async () => {
    respond({
      can_manage: true, categories: [],
      deduction_types: [type({
        id: 8, name: 'Medical', sub_category: 'insurance', copeland_category: 'permitted_3_5', written_authorization_required: true, suggestion: null,
        employee_deductions: [{ id: 31, employee_name: 'Ana Reyes', active: true, written_authorization_on_file_on: null }],
      })],
    });
    vi.mocked(api.patch).mockResolvedValue({ employee_deduction: { id: 31, employee_name: 'Ana Reyes', active: true, written_authorization_on_file_on: '2026-06-01' } });
    renderPage();
    const form = await screen.findByRole('form', { name: 'Authorization for Ana Reyes, Medical' });
    expect(screen.getByText('Not on file')).toBeTruthy();
    await userEvent.type(within(form).getByLabelText('Signed on'), '2026-06-01');
    await userEvent.click(within(form).getByRole('button', { name: 'Save date' }));
    expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/deduction_authorizations/31',
      { written_authorization_on_file_on: '2026-06-01' }, { companyId: 4 });
  });

  it('keeps other workers\' unsaved dates when one authorization saves', async () => {
    const medical = (first: string | null) => type({
      id: 8, name: 'Medical', sub_category: 'insurance', copeland_category: 'permitted_3_5', written_authorization_required: true, suggestion: null,
      employee_deductions: [
        { id: 31, employee_name: 'Ana Reyes', active: true, written_authorization_on_file_on: first },
        { id: 32, employee_name: 'Ben Cruz', active: true, written_authorization_on_file_on: null },
      ],
    });
    vi.mocked(api.get)
      .mockResolvedValueOnce({ can_manage: true, categories: [], deduction_types: [medical(null)] })
      .mockResolvedValueOnce({ can_manage: true, categories: [], deduction_types: [medical('2026-06-01')] });
    vi.mocked(api.patch).mockResolvedValue({ employee_deduction: { id: 31, employee_name: 'Ana Reyes', active: true, written_authorization_on_file_on: '2026-06-01' } });
    renderPage();
    const ana = await screen.findByRole('form', { name: 'Authorization for Ana Reyes, Medical' });
    const ben = screen.getByRole('form', { name: 'Authorization for Ben Cruz, Medical' });
    await userEvent.type(within(ben).getByLabelText('Signed on'), '2026-05-20');
    await userEvent.type(within(ana).getByLabelText('Signed on'), '2026-06-01');
    await userEvent.click(within(ana).getByRole('button', { name: 'Save date' }));

    await waitFor(() => expect(api.get).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(within(screen.getByRole('form', { name: 'Authorization for Ana Reyes, Medical' })).getByRole('button', { name: 'Save date' }).hasAttribute('disabled')).toBe(true));
    const benAfter = screen.getByRole('form', { name: 'Authorization for Ben Cruz, Medical' });
    expect((within(benAfter).getByLabelText('Signed on') as HTMLInputElement).value).toBe('2026-05-20');
    expect(within(benAfter).getByRole('button', { name: 'Save date' }).hasAttribute('disabled')).toBe(false);
  });

  it('shows the server\'s normalized class values after a save', async () => {
    vi.mocked(api.get)
      .mockResolvedValueOnce({ can_manage: true, categories: [], deduction_types: [type({ suggestion: null })] })
      .mockResolvedValueOnce({ can_manage: true, categories: [], deduction_types: [type({ suggestion: null, copeland_category: 'restricted', dol_approval_reference: 'WHD-1' })] });
    vi.mocked(api.patch).mockResolvedValue({ deduction_type: type({ copeland_category: 'restricted', dol_approval_reference: 'WHD-1' }) });
    renderPage();
    const form = await screen.findByRole('form', { name: 'Classify Tool purchase' });
    await userEvent.selectOptions(within(form).getByLabelText('Class'), 'restricted');
    await userEvent.type(within(form).getByLabelText('DOL approval reference'), '  WHD-1  ');
    await userEvent.click(within(form).getByRole('button', { name: 'Save class' }));
    await waitFor(() => expect((within(screen.getByRole('form', { name: 'Classify Tool purchase' })).getByLabelText('DOL approval reference') as HTMLInputElement).value).toBe('WHD-1'));
  });

  it('drops the spaces when a save normalizes back to the saved reference (CodeRabbit)', async () => {
    const savedType = type({ suggestion: null, copeland_category: 'restricted', dol_approval_reference: 'WHD-1' });
    respond({ can_manage: true, categories: [], deduction_types: [savedType] });
    vi.mocked(api.patch).mockResolvedValue({ deduction_type: savedType });
    renderPage();
    const form = await screen.findByRole('form', { name: 'Classify Tool purchase' });
    const reference = within(form).getByLabelText('DOL approval reference') as HTMLInputElement;
    expect(within(form).getByRole('button', { name: 'Save class' })).toHaveProperty('disabled', true);
    await userEvent.clear(reference);
    await userEvent.type(reference, ' WHD-1 ');
    await userEvent.click(within(form).getByRole('button', { name: 'Save class' }));
    await waitFor(() => expect(reference.value).toBe('WHD-1'));
    expect(within(form).getByRole('button', { name: 'Save class' })).toHaveProperty('disabled', true);
    expect(api.patch).toHaveBeenCalledWith('/admin/certified_payroll/deductions/7', expect.objectContaining({ dol_approval_reference: 'WHD-1' }), { companyId: 4 });
  });

  it('shows the class read-only without manage access', async () => {
    respond({ can_manage: false, categories: [], deduction_types: [type({ copeland_category: 'statutory', suggestion: null })] });
    renderPage();
    expect(await screen.findByText('Required by law (garnishment or support)')).toBeTruthy();
    expect(screen.queryByRole('form', { name: 'Classify Tool purchase' })).toBeNull();
  });
});
