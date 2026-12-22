// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  NO_ONBOARDING_PERMISSIONS,
  onboardingApi,
  type ContractorOnboardingState,
} from '@/services/onboarding-requests';
import { contractorW9Api, type ContractorW9Overview } from '@/services/w9-digital';
import { AddW9ContractorDialog } from './AddW9ContractorDialog';
import { ContractorW9Section } from './ContractorW9Section';
import { W9IntakePanel } from './W9IntakePanel';

afterEach(() => {
  cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

const allowed = { ...NO_ONBOARDING_PERMISSIONS, engage: true, close_intake: true, cancel_request: true };

function state(overrides: Partial<ContractorOnboardingState> = {}): ContractorOnboardingState {
  return {
    permissions: allowed,
    w9_intake: { pending: true, closed_at: null, w9_applied: false },
    open_request: null,
    quarantined_at: null,
    ...overrides,
  };
}

function overview(onboarding?: ContractorOnboardingState): ContractorW9Overview {
  return {
    employee_id: 7,
    w9_on_file: false,
    recipient_email_default: 'riley.fictional@example.test',
    paper_uploads_enabled: false,
    can_invite: true,
    ceremony_gate_blocked: false,
    can_upload_paper: false,
    can_download_paper: false,
    paper_retention_notice: '',
    invites: [],
    submissions: [],
    ...(onboarding ? { onboarding } : {}),
  };
}

describe('W9IntakePanel', () => {
  it('engages without an applied W-9 only after the taxpayer ID, reason and address are given', async () => {
    const engage = vi.spyOn(onboardingApi, 'engage').mockResolvedValue({
      data: {
        id: 7, first_name: 'Riley', last_name: 'Fictional', business_name: null, contractor_type: 'individual',
        email: null, w9_intake_pending: false, w9_intake_closed_at: null, status: 'active', w9_applied: false,
      },
    });
    const onChanged = vi.fn();
    render(<W9IntakePanel companyId={1} employeeId={7} audience="client" onboarding={state()} onChanged={onChanged} />);

    expect(screen.getByText('Pre-engagement · not on payroll')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Engage' }));
    const submit = screen.getAllByRole('button', { name: 'Engage' }).at(-1)!;
    await userEvent.type(screen.getByLabelText('Amount per pay period'), '500');
    expect(submit).toHaveProperty('disabled', true);

    await userEvent.type(screen.getByLabelText('Taxpayer ID'), '900-55-1234');
    await userEvent.type(screen.getByLabelText("Why there's no applied W-9"), 'Paper W-9 held at the office');
    await userEvent.type(screen.getByLabelText('Street address'), '1 Fictional Way');
    await userEvent.type(screen.getByLabelText('City'), 'Hagatna');
    await userEvent.type(screen.getByLabelText('State'), 'GU');
    await userEvent.type(screen.getByLabelText('ZIP'), '96910');
    expect(submit).toHaveProperty('disabled', true);
    await userEvent.selectOptions(screen.getByLabelText('Taxpayer ID type'), 'itin');
    await userEvent.click(submit);

    await waitFor(() => expect(onChanged).toHaveBeenCalled());
    expect(engage).toHaveBeenCalledWith(1, 'client', 7, expect.objectContaining({
      pay_rate: '500', tin: '900-55-1234', tin_type: 'itin', override_reason: 'Paper W-9 held at the office', contractor_pay_type: 'flat_fee',
    }));
  });

  it('leaves out the taxpayer ID fields once the W-9 is applied', async () => {
    render(<W9IntakePanel companyId={1} employeeId={7} audience="staff"
      onboarding={state({ w9_intake: { pending: true, closed_at: null, w9_applied: true } })} onChanged={vi.fn()} />);
    await userEvent.click(screen.getByRole('button', { name: 'Engage' }));
    expect(screen.queryByLabelText('Taxpayer ID')).toBeNull();
    expect(screen.queryByLabelText('Taxpayer ID type')).toBeNull();
  });

  it("starts the date at Guam's today, not the UTC day, and keeps a picked date", () => {
    vi.useFakeTimers();
    // 6:30 a.m. on January 5 in Guam is still January 4 in UTC.
    vi.setSystemTime(new Date('2027-01-04T20:30:00Z'));
    render(<W9IntakePanel companyId={1} employeeId={7} audience="staff" onboarding={state()} onChanged={vi.fn()} />);
    fireEvent.click(screen.getByRole('button', { name: 'Engage' }));
    const date = screen.getByLabelText('Start date');
    expect(date).toHaveProperty('value', '2027-01-05');
    fireEvent.change(date, { target: { value: '2027-01-11' } });
    expect(date).toHaveProperty('value', '2027-01-11');
  });

  it('sends no override fields when the W-9 is applied while the dialog is open', async () => {
    const engage = vi.spyOn(onboardingApi, 'engage').mockResolvedValue({ data: {} as never });
    const panel = (w9Applied: boolean) => (
      <W9IntakePanel companyId={1} employeeId={7} audience="staff" onChanged={vi.fn()}
        onboarding={state({ w9_intake: { pending: true, closed_at: null, w9_applied: w9Applied } })} />
    );
    const { rerender } = render(panel(false));
    await userEvent.click(screen.getByRole('button', { name: 'Engage' }));
    await userEvent.type(screen.getByLabelText('Amount per pay period'), '500');
    await userEvent.selectOptions(screen.getByLabelText('Taxpayer ID type'), 'ssn');
    await userEvent.type(screen.getByLabelText('Taxpayer ID'), '900-55-1234');
    await userEvent.type(screen.getByLabelText('Street address'), '99 Stale Street');

    rerender(panel(true));
    await userEvent.click(screen.getAllByRole('button', { name: 'Engage' }).at(-1)!);
    await waitFor(() => expect(engage).toHaveBeenCalled());
    expect(Object.keys(engage.mock.calls[0][3]).sort()).toEqual(['contractor_pay_type', 'hire_date', 'pay_frequency', 'pay_rate']);
  });

  it('clears the taxpayer ID on cancel and needs it again', async () => {
    render(<W9IntakePanel companyId={1} employeeId={7} audience="staff" onboarding={state()} onChanged={vi.fn()} />);
    await userEvent.click(screen.getByRole('button', { name: 'Engage' }));
    const input = screen.getByLabelText<HTMLInputElement>('Taxpayer ID');
    await userEvent.type(input, '900-55-1234');
    // Uncontrolled: React never writes the number into the value attribute.
    expect(input.getAttribute('value')).toBe('');
    await userEvent.type(screen.getByLabelText('City'), 'Hagatna');
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(input.value).toBe('');
    await waitFor(() => expect(screen.queryByLabelText('Taxpayer ID')).toBeNull());

    await userEvent.click(screen.getByRole('button', { name: 'Engage' }));
    expect(screen.getByLabelText<HTMLInputElement>('Taxpayer ID').value).toBe('');
    expect(screen.getByLabelText<HTMLInputElement>('City').value).toBe('Hagatna');
    expect(screen.getAllByRole('button', { name: 'Engage' }).at(-1)).toHaveProperty('disabled', true);
  });

  it('hides Engage and Close when the company turned them off', () => {
    render(<W9IntakePanel companyId={1} employeeId={7} audience="client"
      onboarding={state({ permissions: NO_ONBOARDING_PERMISSIONS })} onChanged={vi.fn()} />);
    expect(screen.queryByRole('button', { name: 'Engage' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Close intake' })).toBeNull();
  });

  it('shows a quarantined W-9 as reached the wrong person, with its date and how to resend', () => {
    render(<W9IntakePanel companyId={1} employeeId={7} audience="client"
      onboarding={state({ w9_intake: null, quarantined_at: '2026-12-18T20:00:00Z' })} onChanged={vi.fn()} />);
    const notice = screen.getByTestId('w9-quarantined-notice');
    expect(notice.textContent).toContain('Reached the wrong person');
    expect(notice.textContent).toContain('resend the W-9');
    // 20:00 UTC on Dec 18 is Dec 19 in Guam.
    expect(notice.textContent).toContain('Dec 19, 2026');
  });

  it('dates the open request on the Guam business day', () => {
    render(<W9IntakePanel companyId={1} employeeId={7} audience="client" onChanged={vi.fn()}
      onboarding={state({ open_request: {
        id: 32, employee_id: 7, form_kind: 'w9', channel: 'w9_link', status: 'open', close_reason: null, cancel_reason: null,
        requested_at: '2026-12-21T14:30:00Z', requested_by_id: 2, due_on: '2026-12-29', closed_at: null, employee_w9_invite_id: 4,
      } })} />);
    expect(screen.getByText(/Requested Dec 22, 2026 · due Dec 29, 2026/)).toBeTruthy();
  });

  it('cancels the open request', async () => {
    const cancel = vi.spyOn(onboardingApi, 'cancelRequest').mockResolvedValue({ data: {} as never });
    const onChanged = vi.fn();
    render(<W9IntakePanel companyId={1} employeeId={7} audience="client" onChanged={onChanged}
      onboarding={state({ open_request: {
        id: 31, employee_id: 7, form_kind: 'w9', channel: 'w9_link', status: 'open', close_reason: null, cancel_reason: null,
        requested_at: '2026-12-18T20:00:00Z', requested_by_id: 2, due_on: '2026-12-23', closed_at: null, employee_w9_invite_id: 4,
      } })} />);
    await userEvent.click(screen.getByRole('button', { name: 'Cancel request' }));
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
    expect(cancel).toHaveBeenCalledWith(1, 'client', 31);
  });
});

describe('ContractorW9Section with onboarding', () => {
  it('renders nothing new while the gate is off', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: overview() });
    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={7} audience="client" /></MemoryRouter>);
    await screen.findByText('Send digital W-9 request', { selector: 'h4' });
    expect(screen.queryByTestId('w9-intake-panel')).toBeNull();
  });

  it('hides the send form once intake is closed', async () => {
    vi.spyOn(contractorW9Api, 'get').mockResolvedValue({
      data: overview(state({ w9_intake: { pending: true, closed_at: '2026-12-18T20:00:00Z', w9_applied: false } })),
    });
    render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={7} audience="client" /></MemoryRouter>);
    await screen.findByText('Intake closed');
    expect(screen.queryByText('Send digital W-9 request', { selector: 'h4' })).toBeNull();
  });
});

describe('AddW9ContractorDialog', () => {
  it('needs a business name for a business and sends the contractor', async () => {
    const add = vi.spyOn(onboardingApi, 'addContractor').mockResolvedValue({
      data: {
        id: 9, first_name: 'Riley', last_name: 'Fictional', business_name: 'Fictional Supply LLC', contractor_type: 'business',
        email: 'riley.fictional@example.test', w9_intake_pending: true, w9_intake_closed_at: null, status: 'inactive',
      },
    });
    const onAdded = vi.fn();
    render(<AddW9ContractorDialog open onOpenChange={vi.fn()} companyId={1} audience="client" onAdded={onAdded} />);
    await userEvent.type(screen.getByLabelText('First name'), 'Riley');
    await userEvent.type(screen.getByLabelText('Last name'), 'Fictional');
    await userEvent.type(screen.getByLabelText('Email for the W-9 link'), 'riley.fictional@example.test');
    await userEvent.selectOptions(screen.getByLabelText('Contractor type'), 'business');
    const submit = screen.getByRole('button', { name: 'Add contractor' });
    expect(submit).toHaveProperty('disabled', true);
    await userEvent.type(screen.getByLabelText('Business name'), 'Fictional Supply LLC');
    await userEvent.click(submit);
    await waitFor(() => expect(onAdded).toHaveBeenCalledWith(expect.objectContaining({ id: 9 })));
    expect(add).toHaveBeenCalledWith(1, 'client', expect.objectContaining({ contractor_type: 'business', business_name: 'Fictional Supply LLC' }));
  });
});
