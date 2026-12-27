// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { HelpContactNudge } from './HelpContactNudge';

const { get, capability, company } = vi.hoisted(() => ({
  get: vi.fn(),
  capability: { value: true },
  company: { value: { id: 7, workspace_can_write: true } as Record<string, unknown> },
}));
vi.mock('@/services/employee-app-settings-api', () => ({ employeeAppSettingsApi: () => ({ get }) }));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => capability.value }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: company.value }) }));

function contacts(count: number): void {
  get.mockResolvedValue({ data: { help_contacts: Array.from({ length: count }, (_, index) => ({ name: `Contact ${index}` })) } });
}

beforeEach(() => { capability.value = true; company.value = { id: 7, workspace_can_write: true }; });
afterEach(() => { cleanup(); vi.clearAllMocks(); });

describe('turning on the employee app with no Help contact', () => {
  it('asks for one, with a link to set it up, and never blocks', async () => {
    contacts(0);
    render(<MemoryRouter><HelpContactNudge companyName="Harbor Finch Kitchen" /></MemoryRouter>);
    const note = await screen.findByTestId('help-contact-nudge');
    expect(note.textContent).toContain('Ask your manager at Harbor Finch Kitchen.');
    expect(note.textContent).toContain('You can still turn the app on now.');
    expect(screen.getByRole('link', { name: 'Set up Help contacts' }).getAttribute('href')).toBe('/companies/7/employee-app');
    expect(get).toHaveBeenCalledWith(7);
  });

  it('says nothing once a contact is set up', async () => {
    contacts(1);
    render(<MemoryRouter><HelpContactNudge companyName="Harbor Finch Kitchen" /></MemoryRouter>);
    await waitFor(() => expect(get).toHaveBeenCalled());
    expect(screen.queryByTestId('help-contact-nudge')).toBeNull();
  });

  it.each([
    { name: 'without client administration', can: false, write: true },
    { name: 'in a read-only workspace', can: true, write: false },
  ])('is never shown to someone who can\'t set contacts ($name)', async ({ can, write }) => {
    capability.value = can;
    company.value = { id: 7, workspace_can_write: write };
    contacts(0);
    render(<MemoryRouter><HelpContactNudge companyName="Harbor Finch Kitchen" /></MemoryRouter>);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(get).not.toHaveBeenCalled();
    expect(screen.queryByTestId('help-contact-nudge')).toBeNull();
  });

  it('shows nothing when the lookup fails', async () => {
    get.mockRejectedValue(new Error('offline'));
    render(<MemoryRouter><HelpContactNudge companyName="Harbor Finch Kitchen" /></MemoryRouter>);
    await waitFor(() => expect(get).toHaveBeenCalled());
    expect(screen.queryByTestId('help-contact-nudge')).toBeNull();
  });
});
