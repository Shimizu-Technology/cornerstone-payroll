// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { InviteList } from '@/components/employee-app/InviteList';
import type { RolloutPerson } from '@/services/employee-app-rollout-api';
import type { ContactEmployee, EmployeeContactWarning } from '@/types';
import { SHARED_EMAIL_FALLBACK, SharedEmailNote } from './ContactEditor';

afterEach(cleanup);

const shared = {
  id: 5, company_id: 1, first_name: 'Riley', middle_name: null, last_name: 'Synthetic', status: 'active',
  email: 'shared@example.test', contact_details_status: { needs_contact_details: false, missing_fields: [], email_issue: 'shared_with_coworker' },
} as unknown as ContactEmployee;

describe('SharedEmailNote', () => {
  it("prefers the server's message when the save sent one", () => {
    const message = 'Another worker at this company already uses this email address. Family members may share one.';
    const warnings = [{ code: 'shared_company_email', field: 'email', message }] as EmployeeContactWarning[];
    render(<SharedEmailNote employee={shared} warnings={warnings} />);
    expect(screen.getByRole('status').textContent).toBe(message);
  });

  it('falls back to neutral wording from the row status, never "Another employee"', () => {
    render(<SharedEmailNote employee={shared} warnings={[]} />);
    expect(screen.getByRole('status').textContent).toBe(SHARED_EMAIL_FALLBACK);
    expect(SHARED_EMAIL_FALLBACK).toBe('Another worker at this company uses this email.');
    expect(screen.queryByText(/Another employee/)).toBeNull();
  });

  it('falls back when the server message is blank', () => {
    const warnings = [{ code: 'shared_company_email', field: 'email', message: ' ' }] as EmployeeContactWarning[];
    render(<SharedEmailNote employee={shared} warnings={warnings} />);
    expect(screen.getByRole('status').textContent).toBe(SHARED_EMAIL_FALLBACK);
  });

  it('says nothing when the email is not shared', () => {
    const own = { ...shared, contact_details_status: { ...shared.contact_details_status, email_issue: null } } as ContactEmployee;
    const { container } = render(<SharedEmailNote employee={own} warnings={[]} />);
    expect(container.textContent).toBe('');
  });
});

describe('InviteList shared email', () => {
  it('uses neutral wording for an address another worker uses', () => {
    const person = {
      id: 5, name: 'Riley Synthetic', email: 'shared@example.test', contact_revision: null, state: 'missing_email', access_id: null,
      email_problem: 'shared_with_coworker', email_review_required: false, invite_expires_at: null, invite_expired: false,
      invite_delivery: null, reset_pending: false, can_invite: false, can_resend: false, needs_attention: true, own_record: false,
    } as RolloutPerson;
    render(
      <MemoryRouter>
        <InviteList people={[person]} companyId={1} audience="admin" enabled canManage groupRunning={false}
          recordPath={(id) => `/companies/1/employees/${id}`} refresh={vi.fn()} onStarted={vi.fn()} />
      </MemoryRouter>,
    );
    expect(screen.getAllByText(/Another worker at this company uses this email\. Each person needs their own\./).length).toBeGreaterThan(0);
    expect(screen.queryByText(/Another employee/)).toBeNull();
  });
});
