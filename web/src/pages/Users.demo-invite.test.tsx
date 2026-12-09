// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import type { ReactNode } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import { Users } from './Users';

const apiMocks = vi.hoisted(() => ({
  users: {
    list: vi.fn(), create: vi.fn(), update: vi.fn(), delete: vi.fn(),
    activate: vi.fn(), deactivate: vi.fn(), resendInvitation: vi.fn(), movePracticeCopy: vi.fn(),
  },
  companies: { list: vi.fn() },
}));

const ApiError = vi.hoisted(() => class ApiError extends Error {
  status: number;
  data?: unknown;
  constructor(message: string, status = 422, _details?: unknown, data?: unknown) {
    super(message);
    this.status = status;
    this.data = data;
  }
});

vi.mock('@/services/api', () => ({
  usersApi: apiMocks.users,
  taxStaffAccessGrantsApi: { update: vi.fn() },
  companiesApi: apiMocks.companies,
  companyAssignmentsApi: { list: vi.fn(), updateClientManagement: vi.fn() },
  auditLogsApi: { list: vi.fn() },
  ApiError,
}));
vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ user: { id: 1, role: 'org_admin' } }),
}));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ actions }: { actions?: ReactNode }) => <header>{actions}</header>,
}));

const live = { id: 1, organization_id: 7, name: 'Sample Bakery', active: true, active_employees: 4, payroll_environment: 'live' } as CompanyListItem;
const demo = { id: 2, organization_id: 7, name: 'Harbor Finch Kitchen', active: true, active_employees: 6, payroll_environment: 'live', demo: true } as CompanyListItem;
const DEMO_NOTE = 'This person will see demo data and get emails from the demo.';
const NOT_APPROVED = "Email isn't approved for this demo. Ask an admin to add this email under Settings → Demo access, or use an approved demo address.";

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

beforeEach(() => {
  vi.resetAllMocks();
  apiMocks.users.list.mockResolvedValue({ data: [] });
  apiMocks.companies.list.mockResolvedValue({ companies: [live, demo] });
  apiMocks.users.create.mockResolvedValue({ data: { id: 9 }, invitation_delivery_status: 'queued', invitation_sent: false });
});

async function openClientInvite() {
  const user = userEvent.setup();
  render(<Users />);
  await user.click(await screen.findByRole('button', { name: 'Invite User' }));
  await user.selectOptions(screen.getByRole('combobox', { name: 'Role' }), 'client');
  return user;
}

function describedBy(element: HTMLElement): string {
  const id = element.getAttribute('aria-describedby');
  return id ? document.getElementById(id)?.textContent ?? '' : '';
}

describe('Inviting a client portal user to a demo', () => {
  it('says plainly what a demo login means only when a demo client is chosen', async () => {
    const user = await openClientInvite();
    expect(screen.queryByText(DEMO_NOTE)).toBeNull();

    await user.click(await screen.findByRole('checkbox', { name: /Sample Bakery/ }));
    expect(screen.queryByText(DEMO_NOTE)).toBeNull();
    await user.click(screen.getByRole('checkbox', { name: /Sample Bakery/ }));

    await user.click(await screen.findByRole('checkbox', { name: /Harbor Finch Kitchen/ }));
    expect(screen.getByRole('note').textContent).toBe(DEMO_NOTE);
  });

  it('keeps only the address when a mailto link is pasted', async () => {
    const user = await openClientInvite();
    const email = screen.getByLabelText('Email address');
    await user.click(email);
    await user.paste('mailto:shimizutechnology+hf-emp10@gmail.com');
    await waitFor(() => expect((email as HTMLInputElement).value).toBe('shimizutechnology+hf-emp10@gmail.com'));

    await user.click(await screen.findByRole('checkbox', { name: /Harbor Finch Kitchen/ }));
    await user.click(screen.getByRole('button', { name: /Send Invitation/ }));
    await waitFor(() => expect(apiMocks.users.create).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({
      email: 'shimizutechnology+hf-emp10@gmail.com', name: 'shimizutechnology+hf-emp10', company_ids: [2],
    })));
  });

  it('cleans a bracketed address when the field loses focus', async () => {
    await openClientInvite();
    const email = screen.getByLabelText('Email address') as HTMLInputElement;
    fireEvent.change(email, { target: { value: ' <Avery@Example.org> ' } });
    fireEvent.blur(email);
    expect(email.value).toBe('Avery@Example.org');
  });

  it('shows the demo refusal as its own sentence, and only the format hint for an invalid address', async () => {
    apiMocks.users.create
      .mockRejectedValueOnce(new ApiError(NOT_APPROVED, 422, undefined, { error: [NOT_APPROVED, 'Email needs a second look'] }))
      .mockRejectedValueOnce(new ApiError('Email is invalid', 422, undefined, { error: ['Email is invalid', NOT_APPROVED] }));
    const user = await openClientInvite();
    const email = screen.getByLabelText('Email address');
    await user.type(email, 'fresh@example.org');
    await user.click(await screen.findByRole('checkbox', { name: /Harbor Finch Kitchen/ }));

    await user.click(screen.getByRole('button', { name: /Send Invitation/ }));
    await waitFor(() => expect(describedBy(email)).toBe(`${NOT_APPROVED}\nEmail needs a second look.`));

    await user.click(screen.getByRole('button', { name: /Send Invitation/ }));
    await waitFor(() => expect(describedBy(email)).toBe('Enter a full email address, like name@example.com.'));
  });
});
