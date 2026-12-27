// @vitest-environment jsdom
import { cleanup, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { resetFirmContactCache } from '@/hooks/useFirmContact';
import { firmContactApi, type FirmContact } from '@/services/firm-contact';
import { mailtoHref, telHref } from '@/employee/format';
import { WhoToCall } from './WhoToCall';

const auth = vi.hoisted(() => ({ isClient: true, user: { id: 5 } as { id: number } | null }));
const company = vi.hoisted(() => ({ id: 11 as number | null, name: 'Example Noodle House' }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => auth }));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({ activeCompanyId: company.id, activeCompany: company.id ? { id: company.id, name: company.name } : null }),
}));
vi.mock('@/services/firm-contact', () => ({ firmContactApi: { get: vi.fn() } }));

const contact = (overrides: Partial<FirmContact> = {}): FirmContact => ({
  firm_name: 'Harbor Books Example', company_name: 'Example Noodle House',
  support_phone: '(671) 555-0100', support_email: 'help@harbor-books.example', ...overrides,
});

beforeEach(() => {
  vi.resetAllMocks();
  resetFirmContactCache();
  auth.isClient = true; auth.user = { id: 5 };
  company.id = 11; company.name = 'Example Noodle House';
});
afterEach(cleanup);

describe('WhoToCall', () => {
  it('prints the phone and email beside Call and Email links', async () => {
    vi.mocked(firmContactApi.get).mockResolvedValue(contact());
    render(<WhoToCall question="Questions about this payday?" />);
    expect(await screen.findByText('Questions about this payday? Call or email Harbor Books Example.')).toBeTruthy();
    expect(screen.getByText('(671) 555-0100')).toBeTruthy();
    expect(screen.getByText('help@harbor-books.example')).toBeTruthy();
    expect(screen.getByRole('link', { name: 'Call Harbor Books Example' }).getAttribute('href')).toBe('tel:6715550100');
    expect(screen.getByRole('link', { name: 'Email Harbor Books Example' }).getAttribute('href')).toBe('mailto:help@harbor-books.example');
    expect(firmContactApi.get).toHaveBeenCalledWith(11);
  });

  it('shows only what the firm set', async () => {
    vi.mocked(firmContactApi.get).mockResolvedValue(contact({ support_email: null }));
    render(<WhoToCall />);
    expect(await screen.findByText('Questions? Call Harbor Books Example.')).toBeTruthy();
    expect(screen.queryByRole('link', { name: /Email/ })).toBeNull();
    cleanup(); resetFirmContactCache();

    vi.mocked(firmContactApi.get).mockResolvedValue(contact({ support_phone: null }));
    render(<WhoToCall />);
    expect(await screen.findByText('Questions? Email Harbor Books Example.')).toBeTruthy();
    expect(screen.queryByRole('link', { name: /Call/ })).toBeNull();
  });

  it('says to ask a manager at the company when the firm set neither, with no empty line or dead link', async () => {
    vi.mocked(firmContactApi.get).mockResolvedValue(contact({ support_phone: null, support_email: null }));
    render(<WhoToCall question="Questions?" />);
    expect(await screen.findByText('Questions? Ask a manager at Example Noodle House.')).toBeTruthy();
    expect(screen.queryAllByRole('link')).toHaveLength(0);
  });

  it('says to ask a manager when the contact could not be read, and never invents one', async () => {
    vi.mocked(firmContactApi.get).mockRejectedValue(new Error('offline'));
    render(<WhoToCall />);
    expect(await screen.findByText('Questions? Ask a manager at Example Noodle House.')).toBeTruthy();
    expect(screen.queryAllByRole('link')).toHaveLength(0);
  });

  it('gives managers one small urgent line, and nothing when neither is set', async () => {
    vi.mocked(firmContactApi.get).mockResolvedValue(contact());
    render(<WhoToCall quiet />);
    expect(await screen.findByText('Urgent? Call or email Harbor Books Example:')).toBeTruthy();
    expect(screen.getByText('(671) 555-0100')).toBeTruthy();
    cleanup(); resetFirmContactCache();

    vi.mocked(firmContactApi.get).mockResolvedValue(contact({ support_phone: null, support_email: null }));
    const { container } = render(<WhoToCall quiet />);
    await waitFor(() => expect(firmContactApi.get).toHaveBeenCalledTimes(2));
    expect(container.textContent).toBe('');
  });

  it('never shows the last company’s firm while the next company’s loads', async () => {
    vi.mocked(firmContactApi.get).mockImplementation(async (companyId) => companyId === 11
      ? contact()
      : new Promise<FirmContact>(() => {}));
    const { rerender, container } = render(<WhoToCall />);
    expect(await screen.findByText('(671) 555-0100')).toBeTruthy();

    company.id = 12; company.name = 'Example Taco Stand';
    rerender(<WhoToCall />);
    await waitFor(() => expect(firmContactApi.get).toHaveBeenCalledWith(12));
    expect(container.textContent).toBe('');
  });

  it('reads nothing for a staff login', () => {
    auth.isClient = false;
    render(<WhoToCall quiet />);
    expect(firmContactApi.get).not.toHaveBeenCalled();
  });

  it('dials what was typed', () => {
    expect(telHref('(671) 555-0100')).toBe('tel:6715550100');
    expect(telHref('+81 3-5555-0100')).toBe('tel:+81355550100');
  });

  it('can’t be made to copy in a stranger or fill in a subject by an old or odd email', async () => {
    const odd = 'help@harbor-books.example?bcc=someone@stranger.example&subject=Hi#x,also@stranger.example';
    vi.mocked(firmContactApi.get).mockResolvedValue(contact({ support_email: odd }));
    render(<WhoToCall />);
    const href = (await screen.findByRole('link', { name: 'Email Harbor Books Example' })).getAttribute('href')!;
    expect(href).toBe(`mailto:help@${encodeURIComponent('harbor-books.example?bcc=someone@stranger.example&subject=Hi#x,also@stranger.example')}`);
    expect(href.slice('mailto:'.length)).not.toMatch(/[?&#,;=]/);
    expect(href.match(/@/g)).toHaveLength(1);
    expect(mailtoHref('first.last+payroll@tasa-books.example')).toBe('mailto:first.last%2Bpayroll@tasa-books.example');
  });
});
