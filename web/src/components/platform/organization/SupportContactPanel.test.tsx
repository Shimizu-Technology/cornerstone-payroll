// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { FeedbackProvider } from '@/components/ui/action-feedback';
import { ApiError } from '@/services/api';
import { firmSupportContactApi, type FirmSupportContactSettings } from '@/services/firm-contact';
import { organizationAccess, type OrganizationLock, type OrganizationRole } from './access';
import { SupportContactPanel, SupportContactReminder } from './SupportContactPanel';
import { savedMessage } from './supportContactWords';
import { setClerkImpersonating } from '@/lib/support-session';

vi.mock('@/services/firm-contact', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/firm-contact')>()),
  firmSupportContactApi: { get: vi.fn(), update: vi.fn() },
}));

const settings = (overrides: Partial<FirmSupportContactSettings> = {}): FirmSupportContactSettings => ({
  organization_id: 1, organization_name: 'Harbor Books Example', support_phone: null, support_email: null, ...overrides,
});

function access({ role = 'admin', own = true, lock = null }: { role?: OrganizationRole; own?: boolean; lock?: OrganizationLock | null } = {}) {
  return organizationAccess({ organizationId: 1, organizationName: 'Harbor Books Example', role, userId: 2, lock, ownOrganization: own });
}

function open(options: Parameters<typeof access>[0] = {}) {
  return render(<MemoryRouter><FeedbackProvider><SupportContactPanel access={access(options)} /></FeedbackProvider></MemoryRouter>);
}

beforeEach(() => {
  vi.resetAllMocks();
  vi.mocked(firmSupportContactApi.get).mockResolvedValue(settings());
});
afterEach(() => {
  cleanup();
  setClerkImpersonating(false);
});

describe('Who clients call', () => {
  it("shows the server's own words for a refusal during Sign in as, not the owner-or-admin line", async () => {
    setClerkImpersonating(true);
    const message = 'Exit Sign in as first. Invites and changes to someone’s sign-in or access go out under your own sign-in.';
    vi.mocked(firmSupportContactApi.get).mockRejectedValue(new ApiError(message, 403, undefined, { error: message, code: 'impersonated' }));
    open({ role: 'admin' });
    expect(await screen.findByText(message)).toBeTruthy();
    expect(screen.queryByText(/owner or an organization admin/)).toBeNull();
  });

  it('keeps the owner-or-admin line for a 403 in a normal session', async () => {
    vi.mocked(firmSupportContactApi.get).mockRejectedValue(new ApiError('Forbidden', 403));
    open({ role: 'admin' });
    expect(await screen.findByText('Only this firm’s owner or an organization admin can see and change this.')).toBeTruthy();
  });

  it('lets the firm owner add a phone number and email, and says who sees them', async () => {
    vi.mocked(firmSupportContactApi.update).mockResolvedValue(settings({ support_phone: '671-555-0100', support_email: 'help@harbor-books.example' }));
    open({ role: 'admin' });
    expect(await screen.findByText(/Your clients have no number to call/)).toBeTruthy();
    expect(screen.getByText(/Logins that can only look see it on Messages/)).toBeTruthy();
    expect(screen.getByText(/Employees in the employee app don’t see it/)).toBeTruthy();

    fireEvent.change(screen.getByLabelText('Phone number'), { target: { value: ' 671-555-0100 ' } });
    fireEvent.change(screen.getByLabelText('Email'), { target: { value: 'help@harbor-books.example' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));

    await waitFor(() => expect(firmSupportContactApi.update).toHaveBeenCalledWith(1, {
      support_phone: '671-555-0100', support_email: 'help@harbor-books.example',
      expected: { support_phone: null, support_email: null },
    }));
    expect(await screen.findByText('Saved. Your clients see this phone number and email the next time they open a page.')).toBeTruthy();
    expect(screen.queryByText(/Your clients have no number to call/)).toBeNull();
    expect((screen.getByRole('button', { name: 'Save' }) as HTMLButtonElement).disabled).toBe(true);
  });

  it('sends an emptied box as nothing set', async () => {
    vi.mocked(firmSupportContactApi.get).mockResolvedValue(settings({ support_phone: '671-555-0100', support_email: 'help@harbor-books.example' }));
    vi.mocked(firmSupportContactApi.update).mockResolvedValue(settings({ support_email: 'help@harbor-books.example' }));
    open({ role: 'org_admin' });
    fireEvent.change(await screen.findByLabelText('Phone number'), { target: { value: '' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(firmSupportContactApi.update).toHaveBeenCalledWith(1, {
      support_phone: null, support_email: 'help@harbor-books.example',
      expected: { support_phone: '671-555-0100', support_email: 'help@harbor-books.example' },
    }));
    expect(await screen.findByText('Saved. Your clients see this email, and no phone number, the next time they open a page.')).toBeTruthy();
  });

  it('keeps another admin’s change: shows what is saved now, keeps what was typed, and saves over it only when asked again', async () => {
    vi.mocked(firmSupportContactApi.get).mockResolvedValue(settings({ support_phone: '671-555-0100' }));
    const current = settings({ support_phone: '671-555-0100', support_email: 'help@harbor-books.example' });
    vi.mocked(firmSupportContactApi.update)
      .mockRejectedValueOnce(new ApiError('Someone else just changed the phone number or email.', 409, undefined,
        { code: 'support_contact_changed', current }))
      .mockResolvedValueOnce(settings({ support_phone: '671-555-0177', support_email: 'help@harbor-books.example' }));
    open();
    fireEvent.change(await screen.findByLabelText('Phone number'), { target: { value: '671-555-0177' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('Someone else just changed the phone number or email. Saved now: phone 671-555-0100, email help@harbor-books.example.');
    expect((screen.getByLabelText('Phone number') as HTMLInputElement).value).toBe('671-555-0177');
    expect((screen.getByLabelText('Email') as HTMLInputElement).value).toBe('');
    expect(screen.queryByText(/^Saved\./)).toBeNull();

    // Saving again is a choice made knowing what is there, and is checked against it.
    fireEvent.change(screen.getByLabelText('Email'), { target: { value: 'help@harbor-books.example' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));
    await waitFor(() => expect(firmSupportContactApi.update).toHaveBeenLastCalledWith(1, {
      support_phone: '671-555-0177', support_email: 'help@harbor-books.example',
      expected: { support_phone: '671-555-0100', support_email: 'help@harbor-books.example' },
    }));
    expect(await screen.findByText('Saved. Your clients see this phone number and email the next time they open a page.')).toBeTruthy();
    expect(screen.queryByText(/Someone else just changed/)).toBeNull();
  });

  it('says a busy save can be tried again, without losing what was typed', async () => {
    vi.mocked(firmSupportContactApi.update).mockRejectedValue(new ApiError('Someone else is saving the phone number and email right now. Try again in a moment.', 409,
      undefined, { code: 'support_contact_busy' }));
    open();
    fireEvent.change(await screen.findByLabelText('Phone number'), { target: { value: '671-555-0100' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));
    expect(await screen.findByText(/Try again in a moment/)).toBeTruthy();
    expect((screen.getByLabelText('Phone number') as HTMLInputElement).value).toBe('671-555-0100');
  });

  it('says exactly what was saved: phone only, email only, both or neither', () => {
    const phone = '671-555-0100';
    const email = 'help@harbor-books.example';
    expect(savedMessage({ support_phone: phone, support_email: email })).toBe('Saved. Your clients see this phone number and email the next time they open a page.');
    expect(savedMessage({ support_phone: phone, support_email: null })).toBe('Saved. Your clients see this phone number, and no email, the next time they open a page.');
    expect(savedMessage({ support_phone: null, support_email: email })).toBe('Saved. Your clients see this email, and no phone number, the next time they open a page.');
    expect(savedMessage({ support_phone: null, support_email: null })).toBe('Saved. Your clients see no phone number or email; logins that can only look are told to ask a manager at their company.');
  });

  it('shows the server’s check beside the box it is about', async () => {
    vi.mocked(firmSupportContactApi.update).mockRejectedValue(new ApiError('Support phone needs 7 to 15 digits', 422, { support_phone: ['needs 7 to 15 digits'] }));
    open();
    fireEvent.change(await screen.findByLabelText('Phone number'), { target: { value: '12345' } });
    fireEvent.click(screen.getByRole('button', { name: 'Save' }));
    expect(await screen.findByText('Phone number needs 7 to 15 digits.')).toBeTruthy();
    expect((screen.getByLabelText('Phone number') as HTMLInputElement).value).toBe('12345');
  });

  it('never asks for another firm’s contact, and explains why', async () => {
    open({ role: 'super_admin', own: false });
    expect(await screen.findByText('Only Harbor Books Example’s own owner or an organization admin can see and change this.')).toBeTruthy();
    expect(firmSupportContactApi.get).not.toHaveBeenCalled();
    expect(screen.queryByLabelText('Phone number')).toBeNull();
  });

  it('is closed to a support view and to roles without firm settings', async () => {
    open({ lock: { kind: 'view_as' } });
    expect(await screen.findByText('This isn’t available in a support view.')).toBeTruthy();
    cleanup();
    open({ role: 'other' });
    expect(await screen.findByText(/own owner or an organization admin/)).toBeTruthy();
    expect(firmSupportContactApi.get).not.toHaveBeenCalled();
  });

  it('shows the contact but no Save while a demo company locks firm changes', async () => {
    vi.mocked(firmSupportContactApi.get).mockResolvedValue(settings({ support_phone: '671-555-0100' }));
    open({ lock: { kind: 'contained', companyName: 'Demo Diner', liveCompany: null } });
    expect(((await screen.findByLabelText('Phone number')) as HTMLInputElement).disabled).toBe(true);
    expect(screen.queryByRole('button', { name: 'Save' })).toBeNull();
  });

  it('reminds firm staff once, on the other tabs, while clients have no number to call', async () => {
    const { rerender } = render(<MemoryRouter><SupportContactReminder access={access()} /></MemoryRouter>);
    expect((await screen.findByRole('link', { name: 'Add them under Who clients call' })).getAttribute('href'))
      .toBe('/settings/organization-package?tab=client-contact');
    vi.mocked(firmSupportContactApi.get).mockResolvedValue(settings({ support_email: 'help@harbor-books.example' }));
    rerender(<MemoryRouter><SupportContactReminder key="set" access={access()} /></MemoryRouter>);
    await waitFor(() => expect(screen.queryByText(/no number to call/)).toBeNull());
  });
});
