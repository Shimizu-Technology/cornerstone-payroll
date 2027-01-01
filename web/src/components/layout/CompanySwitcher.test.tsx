// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CompanySwitcher } from './CompanySwitcher';

const { companyContext } = vi.hoisted(() => ({
  companyContext: vi.fn(),
}));

vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => companyContext(),
}));

vi.mock('@/lib/keyboard-shortcuts', () => ({
  platformShortcut: () => '⌥K',
}));

describe('CompanySwitcher', () => {
  afterEach(cleanup);
  beforeEach(() => {
    companyContext.mockReturnValue({
      companies: [
        {
          id: 1,
          organization_id: 1,
          name: 'Production Alpha',
          active: true,
          active_employees: 12,
          total_employees: 12,
          pay_frequency: 'biweekly',
          historical_payroll_enabled: false,
          payroll_environment: 'live',
          test_workspace: false,
        },
        {
          id: 2,
          organization_id: 1,
          name: 'Alpha Training',
          active: true,
          active_employees: 12,
          total_employees: 12,
          pay_frequency: 'biweekly',
          historical_payroll_enabled: false,
          payroll_environment: 'migration_rehearsal',
          test_workspace: true,
          workspace_can_write: true,
          test_workspace_purpose_label: 'Training replay',
          migration_rehearsal_status: 'ready',
        },
      ],
      activeCompany: {
        id: 1,
        name: 'Production Alpha',
        active_employees: 12,
        payroll_environment: 'live',
      },
      canSwitchCompany: true,
      activeOrganizationId: 1,
      switchCompany: vi.fn(),
    });
  });

  it('labels the switcher Working on and narrows the list with its own Search clients box', async () => {
    const switchCompany = vi.fn();
    companyContext.mockReturnValue({ ...companyContext(), switchCompany });
    render(
      <MemoryRouter>
        <CompanySwitcher />
      </MemoryRouter>,
    );

    expect(screen.getByText('Working on')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Production Alpha/i }));
    const search = screen.getByRole('searchbox', { name: 'Search clients' });
    expect(search.getAttribute('placeholder')).toBe('Search clients…');

    const user = userEvent.setup();
    await user.type(search, 'training');
    expect(screen.queryByRole('button', { name: 'Production Alpha' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Alpha Training' })).toBeTruthy();

    await user.clear(search);
    await user.type(search, 'nothing like this');
    expect(screen.getByText('No clients match “nothing like this”.')).toBeTruthy();

    // Enter picks the first match.
    await user.clear(search);
    await user.type(search, 'training{Enter}');
    expect(switchCompany).toHaveBeenCalledWith(2);
  });

  it('closes the phone menu when Add a client opens its page', () => {
    const onNavigate = vi.fn();
    const view = render(<MemoryRouter><CompanySwitcher canAddClient onNavigate={onNavigate} /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: /Production Alpha/i }));
    fireEvent.click(screen.getByRole('link', { name: 'Add a client' }));
    expect(onNavigate).toHaveBeenCalledTimes(1);
    companyContext.mockReturnValue({ ...companyContext(), canSwitchCompany: false });
    view.rerender(<MemoryRouter><CompanySwitcher canAddClient onNavigate={onNavigate} /></MemoryRouter>);
    fireEvent.click(screen.getByRole('link', { name: 'Add a client' }));
    expect(onNavigate).toHaveBeenCalledTimes(2);
  });

  it('separates production clients from test workspaces and labels their purpose', () => {
    render(
      <MemoryRouter>
        <CompanySwitcher />
      </MemoryRouter>,
    );

    fireEvent.click(screen.getByRole('button', { name: /Production Alpha/i }));

    expect(screen.getByText('Production clients')).toBeTruthy();
    expect(screen.getByText('Test workspaces')).toBeTruthy();
    expect(screen.getByRole('group', { name: 'Payroll clients' })).toBeTruthy();
    expect(screen.queryByText('Switch', { exact: true })).toBeNull();
    expect(screen.getByText('Training replay · ready')).toBeTruthy();
    expect(screen.queryByText('Demo')).toBeNull();
  });

  it.each([2, 7, 8])('shows a client their %i companies and only adds search when needed', async (count) => {
    const user = userEvent.setup();
    const context = companyContext();
    const companies = Array.from({ length: count }, (_, index) => ({
      ...context.companies[0], id: index + 1, name: `Sample Company ${index + 1}`,
    }));
    companyContext.mockReturnValue({ ...context, companies, activeCompany: companies[0] });
    render(<MemoryRouter><CompanySwitcher isClient /></MemoryRouter>);

    const trigger = screen.getByRole('button', { name: /Sample Company 1/ });
    expect(within(trigger).getByText(`Your companies (${count})`)).toBeTruthy();
    expect(within(trigger).getByText('Switch')).toBeTruthy();
    trigger.focus();
    await user.keyboard('{Enter}');
    const list = screen.getByRole('group', { name: 'Your companies' });
    expect(within(list).queryByText('Production clients')).toBeNull();
    expect(within(list).getAllByRole('button')).toHaveLength(count);
    if (count >= 8) {
      const search = within(list).getByRole('searchbox', { name: 'Search your companies' });
      expect(search.getAttribute('placeholder')).toBe('Search your companies…');
      expect(document.activeElement).toBe(search);
    } else {
      expect(within(list).queryByRole('searchbox')).toBeNull();
      expect(document.activeElement).toBe(within(list).getByRole('button', { name: 'Sample Company 1' }));
    }
    await user.keyboard('{Escape}');
    expect(screen.queryByRole('group', { name: 'Your companies' })).toBeNull();
    expect(document.activeElement).toBe(trigger);
  });

  it('shows a grey Demo chip only for demo companies in the switcher and single-company client header', () => {
    const context = companyContext();
    companyContext.mockReturnValue({
      ...context,
      companies: [
        ...context.companies,
        {
          id: 7,
          organization_id: 1,
          name: 'Sunset Grill',
          active: true,
          active_employees: 5,
          total_employees: 5,
          pay_frequency: 'biweekly',
          historical_payroll_enabled: false,
          payroll_environment: 'live',
          test_workspace: false,
          demo: true,
        },
      ],
      activeCompany: {
        id: 7,
        organization_id: 1,
        name: 'Sunset Grill',
        active_employees: 5,
        payroll_environment: 'live',
        test_workspace: false,
        demo: true,
      },
    });

    const { rerender } = render(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    expect(screen.getByText('Demo')).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: /Sunset Grill/i }));
    // Trigger + dropdown option both carry the Demo chip; Production Alpha does not.
    expect(screen.getAllByText('Demo')).toHaveLength(2);

    // Single-company (e.g. client portal user) view also shows the Demo chip.
    companyContext.mockReturnValue({
      ...context,
      canSwitchCompany: false,
      companies: [{ id: 7, organization_id: 1, name: 'Sunset Grill', payroll_environment: 'live', demo: true }],
      activeCompany: { id: 7, organization_id: 1, name: 'Sunset Grill', payroll_environment: 'live', demo: true },
    });
    rerender(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    expect(screen.getByText('Demo')).toBeTruthy();
  });

  it('shows only clients in the selected organization', () => {
    const context = companyContext();
    companyContext.mockReturnValue({
      ...context,
      companies: [...context.companies, {
        id: 3,
        organization_id: 2,
        name: 'Other firm client',
        active_employees: 2,
        payroll_environment: 'live',
      }],
    });

    render(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    fireEvent.click(screen.getByRole('button', { name: /Production Alpha/i }));
    expect(screen.queryByText('Other firm client')).toBeNull();
  });

  it('distinguishes punctuation and case duplicates without changing company names', async () => {
    const user = userEvent.setup();
    const context = companyContext();
    const companies = [
      { ...context.companies[0], id: 4, name: "MoSa's Hotbox Inc." },
      { ...context.companies[0], id: 6, name: "MOSA’S HOTBOX, INC." },
      { ...context.companies[0], id: 8, name: 'Distinct employer' },
    ];
    companyContext.mockReturnValue({ ...context, companies, activeCompany: companies[1] });
    render(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    const trigger = screen.getByRole('button', { name: 'Working on: MOSA’S HOTBOX, INC. · Client #6' });
    expect(trigger.getAttribute('aria-expanded')).toBe('false');
    await user.click(trigger);
    expect(trigger.getAttribute('aria-expanded')).toBe('true');
    expect(screen.getByRole('button', { name: 'MOSA’S HOTBOX, INC. · Client #6' }).getAttribute('aria-current')).toBe('true');
    expect(screen.getByRole('button', { name: 'Distinct employer' })).toBeTruthy();
    const olderClient = screen.getByRole('button', { name: "MoSa's Hotbox Inc. · Client #4" });
    await user.click(olderClient);
    expect(context.switchCompany).toHaveBeenCalledWith(4);
    expect(screen.queryByRole('group', { name: 'Payroll clients' })).toBeNull();
    expect(companies.map(company => company.name)).toEqual(["MoSa's Hotbox Inc.", 'MOSA’S HOTBOX, INC.', 'Distinct employer']);
  });

  it('updates labels after company context refresh and supports keyboard selection', async () => {
    const user = userEvent.setup();
    const context = companyContext();
    const first = { ...context.companies[0], id: 4, name: "MoSa's Hotbox Inc." };
    const second = { ...context.companies[0], id: 6, name: "MoSa's Hotbox, Inc. — Clean Migration" };
    companyContext.mockReturnValue({ ...context, companies: [first, second], activeCompany: second });
    const rendered = render(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    expect(screen.queryByText(/Client #/)).toBeNull();
    const renamed = { ...second, name: "MoSa's Hotbox, Inc." };
    companyContext.mockReturnValue({ ...context, companies: [first, renamed], activeCompany: renamed });
    rendered.rerender(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    const trigger = screen.getByRole('button', { name: "Working on: MoSa's Hotbox, Inc. · Client #6" });
    trigger.focus();
    await user.keyboard('{Enter}');
    const firstOption = screen.getByRole('button', { name: "MoSa's Hotbox Inc. · Client #4" });
    await user.tab();
    expect(document.activeElement).toBe(firstOption);
    await user.keyboard('{Escape}');
    expect(document.activeElement).toBe(trigger);
    expect(trigger.getAttribute('aria-expanded')).toBe('false');
    await user.keyboard('{Enter}');
    await user.tab();
    await user.keyboard('{Enter}');
    expect(context.switchCompany).toHaveBeenCalledWith(4);
  });

  it('does not disambiguate unique names using another organization', () => {
    const context = companyContext();
    const company = context.companies[0];
    companyContext.mockReturnValue({ ...context, companies: [company, { ...company, id: 9, organization_id: 2 }], activeCompany: company });
    render(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    expect(screen.getByText(company.name)).toBeTruthy();
    expect(screen.queryByText(/Client #/)).toBeNull();
  });

  it('distinguishes duplicate names even when switching is unavailable', () => {
    const context = companyContext();
    const company = context.companies[0];
    companyContext.mockReturnValue({ ...context, companies: [company, { ...company, id: 9 }], activeCompany: company, canSwitchCompany: false });
    render(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
    expect(screen.getByText(`${company.name} · Client #${company.id}`)).toBeTruthy();
  });

});

it('labels the practice portal without calling the client read-only', () => {
  const practice = { id: 12, organization_id: 1, name: 'Practice client', test_workspace: true, practice_portal: true,
    payroll_environment: 'migration_rehearsal', workspace_can_write: false };
  companyContext.mockReturnValue({ companies: [practice], activeCompany: practice, activeOrganizationId: 1, canSwitchCompany: false });
  render(<MemoryRouter><CompanySwitcher /></MemoryRouter>);
  expect(screen.getByText('Practice copy · Client portal')).toBeTruthy();
  expect(screen.queryByText(/Read-only/)).toBeNull();
});
