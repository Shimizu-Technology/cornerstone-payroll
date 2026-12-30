// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { MemoryRouter } from 'react-router';
import { EmployerStep } from './EmployerStep';
import { companiesApi } from '@/services/api';
import type { ActiveYearEndStep, YearEndChecklist } from '@/lib/year-end';

vi.mock('@/services/api', () => ({ companiesApi: { get: vi.fn(), update: vi.fn() } }));

const checklist = {
  company: { id: 7, name: 'Tumon Bakery', active: true, test_workspace: false },
  tax_year: 2026, status: 'needs_action', issue_count: 1, next_step: 'employer', files_w2: true, files_1099: false,
  permissions: { can_record_decision: true, can_acknowledge: true, can_mark_ready: true }, steps: [],
} satisfies YearEndChecklist;

function employerStep(issues: ActiveYearEndStep<'employer'>['issues']): ActiveYearEndStep<'employer'> {
  return {
    key: 'employer', number: 2, title: 'Employer details', status: 'action_needed', summary: 'These print on every W-2.', issues,
    data: {
      name: 'Tumon Bakery', ein: '98-7654321', address_line1: '1 Marine Corps Dr', address_line2: null, city: 'Tamuning', state: 'GU', zip: '96913',
      phone: '6715551234', email: 'payroll@tumon.invalidending', filing_contact_name: 'Pat Reyes', kind_of_employer: 'N',
    },
  };
}

const emailIssue = { code: 'EMPLOYER_EFILE_INVALID', field: 'email', message: "Employer contact email doesn't end in a known domain ending such as .com or .net" };

beforeEach(() => {
  vi.mocked(companiesApi.get).mockReset();
  vi.mocked(companiesApi.get).mockResolvedValue({ company: {
    kind_of_employer: 'N', employment_code: 'R', establishment_number: '', phone: '6715551234',
    email: 'payroll@tumon.invalidending', filing_contact_name: 'Pat Reyes', editable_fields: ['phone', 'email', 'filing_contact_name'],
  } } as unknown as Awaited<ReturnType<typeof companiesApi.get>>);
});
afterEach(cleanup);

it('puts an Edit beside a flagged employer email that opens the email field', async () => {
  render(<MemoryRouter><EmployerStep checklist={checklist} step={employerStep([emailIssue])} onSaved={vi.fn()} /></MemoryRouter>);
  const issue = screen.getByText(emailIssue.message).closest('li')!;
  const edit = await screen.findByRole('button', { name: 'Edit employer email' });
  expect(issue.contains(edit)).toBe(true);
  fireEvent.click(edit);
  const email = await screen.findByLabelText('Employer contact email');
  await waitFor(() => expect(document.activeElement).toBe(email));
  expect((email as HTMLInputElement).value).toBe('payroll@tumon.invalidending');
  expect(screen.queryByText(/A manager or admin can change/)).toBeNull();
  expect(companiesApi.get).toHaveBeenCalledWith(7, 7);
});

it('offers no Edit to someone who cannot change the contact details, and says who can', async () => {
  vi.mocked(companiesApi.get).mockResolvedValue({ company: { kind_of_employer: 'N', email: 'payroll@tumon.invalidending', editable_fields: [] } } as unknown as Awaited<ReturnType<typeof companiesApi.get>>);
  render(<MemoryRouter><EmployerStep checklist={checklist} step={employerStep([emailIssue])} onSaved={vi.fn()} /></MemoryRouter>);
  expect(await screen.findByText('A manager or admin can change the filing contact on this page.')).toBeTruthy();
  expect(screen.getByText(emailIssue.message)).toBeTruthy();
  expect(screen.queryByRole('button', { name: /^Edit employer/ })).toBeNull();
});

it('says when it cannot check who may edit, and tries again', async () => {
  vi.mocked(companiesApi.get).mockRejectedValueOnce(new Error('offline'));
  render(<MemoryRouter><EmployerStep checklist={checklist} step={employerStep([emailIssue])} onSaved={vi.fn()} /></MemoryRouter>);
  expect((await screen.findByRole('alert')).textContent).toContain('Could not check which employer details you can edit');
  fireEvent.click(screen.getByRole('button', { name: 'Try again' }));
  expect(await screen.findByRole('button', { name: 'Edit employer email' })).toBeTruthy();
  expect(screen.queryByRole('alert')).toBeNull();
});

it('offers no Edit beside issues the contact form cannot fix', () => {
  render(<MemoryRouter><EmployerStep checklist={checklist}
    step={employerStep([{ code: 'EMPLOYER_EFILE_INVALID', message: 'Social Security wage base differs' }])} onSaved={vi.fn()} /></MemoryRouter>);
  expect(screen.queryByRole('button', { name: /^Edit employer/ })).toBeNull();
});
