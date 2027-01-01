// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { CommandPalette } from './CommandPalette';

const access = vi.hoisted(() => ({
  configuration: false, fields: false, viewAs: false, tax: false, taxOnly: false,
  companies: [] as Array<{ id: number; name: string; organization_id: number }>,
  listClients: vi.fn(), listReturns: vi.fn(),
}));
vi.mock('@/hooks/useSelectedCompanyCapability', () => ({ useSelectedCompanyCapability: () => access.configuration }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({
  user: { id: 3, role: access.taxOnly ? 'tax_only' : 'accountant', organization_id: 1, tax_staff: access.tax, tax_workspace_active: access.tax },
  isAdmin: false, isSuperAdmin: false, isAccountant: true, isClient: false,
  hasCapability: (capability: string) =>
    (capability === 'manage_payroll_fields' && access.fields)
    || (capability === 'start_view_as' && access.viewAs),
}) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({
  companies: access.companies, activeCompany: { id: 1 }, activeCompanyId: 1, activeOrganizationId: 1,
  canViewClientManagement: false, canSwitchCompany: access.companies.length > 1, switchCompany: vi.fn(),
}) }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: { listClients: access.listClients, listReturns: access.listReturns } }));
beforeEach(() => {
  access.configuration = false;
  access.fields = false;
  access.viewAs = false;
  access.tax = false;
  access.taxOnly = false;
  access.companies = [];
  access.listClients.mockReset();
  access.listReturns.mockReset();
  Element.prototype.scrollIntoView = vi.fn();
});
afterEach(cleanup);

describe('Payroll Fields command permission', () => {
  it.each([
    { configuration: false, fields: true },
    { configuration: true, fields: false },
    { configuration: false, fields: false },
  ])('matches the route permission for %j', async ({ configuration, fields }) => {
    access.configuration = configuration;
    access.fields = fields;
    const user = userEvent.setup();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'Pay items & deductions');
    expect(screen.queryByRole('button', { name: /^Pay items & deductions/ }) !== null).toBe(fields);
  });
});

describe('View as this client (was Sign in as) command discoverability', () => {
  it('surfaces View as this client when searching "view as" if the user has start_view_as capability', async () => {
    access.viewAs = true;
    const user = userEvent.setup();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'view as');
    expect(screen.getByRole('button', { name: /View as this client/i })).toBeTruthy();
  });

  it('hides View as this client without start_view_as capability', async () => {
    access.viewAs = false;
    const user = userEvent.setup();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'view as');
    expect(screen.queryByRole('button', { name: /View as this client/i })).toBeNull();
  });
});

describe('typing right after it opens', () => {
  it('keeps what was typed before the focus timer runs, and starts empty when opened again', async () => {
    vi.useFakeTimers();
    try {
      const { rerender } = render(<MemoryRouter><CommandPalette open={false} onOpenChange={vi.fn()} /></MemoryRouter>);
      rerender(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
      const box = screen.getByRole('textbox', { name: 'Find a page or client' }) as HTMLInputElement;
      fireEvent.change(box, { target: { value: 'files due' } });
      await act(async () => { vi.runAllTimers(); });
      expect(box.value).toBe('files due');
      expect(document.activeElement).toBe(box);

      rerender(<MemoryRouter><CommandPalette open={false} onOpenChange={vi.fn()} /></MemoryRouter>);
      rerender(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
      expect((screen.getByRole('textbox', { name: 'Find a page or client' }) as HTMLInputElement).value).toBe('');
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('looking for a person', () => {
  function Where() {
    const location = useLocation();
    return <p data-testid="where">{location.pathname}{location.search}</p>;
  }

  it('says Find covers pages and clients, and opens Employees searched for the name', async () => {
    const onOpenChange = vi.fn();
    const user = userEvent.setup();
    render(
      <MemoryRouter initialEntries={['/inbox']}>
        <CommandPalette open onOpenChange={onOpenChange} />
        <Routes><Route path="*" element={<Where />} /></Routes>
      </MemoryRouter>,
    );
    await user.type(screen.getByRole('textbox', { name: 'Find a page or client' }), 'Wren Castro');
    expect(screen.getByText(/Find looks for pages and clients, not people\./)).toBeTruthy();
    await user.click(screen.getByRole('button', { name: 'Search Employees for “Wren Castro”' }));
    expect(onOpenChange).toHaveBeenCalledWith(false);
    expect(screen.getByTestId('where').textContent).toBe('/companies/1/employees?search=Wren+Castro');
  });
});

describe('Tax results in Find', () => {
  it('keeps a highlighted page selected and in place when Tax results arrive', async () => {
    access.tax = true;
    access.fields = true;
    access.configuration = true;
    access.listClients.mockResolvedValue({ items: [{ id: 11, display_name: 'Example Tax Client' }] });
    access.listReturns.mockResolvedValue({ items: [] });
    const onOpenChange = vi.fn();
    render(<MemoryRouter><CommandPalette open onOpenChange={onOpenChange} /></MemoryRouter>);
    const box = screen.getByRole('textbox', { name: 'Find a page or client' });
    fireEvent.change(box, { target: { value: 'Pay items & deductions' } });
    const page = screen.getByRole('button', { name: /^Pay items & deductions/ });
    fireEvent.mouseEnter(page);
    const taxClient = await screen.findByRole('button', { name: /^Example Tax Client/ });
    expect(page.compareDocumentPosition(taxClient) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(page.className).toContain('bg-primary-50');
    expect(taxClient.className).not.toContain('bg-primary-50');
    fireEvent.keyDown(box, { key: 'Enter' });
    expect(onOpenChange).toHaveBeenCalledWith(false);
  });

  it('adds ten Tax results after the existing twenty pages and Payroll clients', async () => {
    access.tax = true;
    access.companies = Array.from({ length: 22 }, (_, index) => ({
      id: index + 2, name: `Example Client ${index + 1}`, organization_id: 1,
    }));
    access.listClients.mockResolvedValue({
      items: Array.from({ length: 5 }, (_, index) => ({ id: index + 100, display_name: `Taxpayer ${index}` })),
    });
    access.listReturns.mockResolvedValue({
      items: Array.from({ length: 5 }, (_, index) => ({
        id: index + 100, client_display_name: `Filer ${index}`, return_type: 'individual', form_type: '1040',
      })),
    });
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    fireEvent.change(screen.getByRole('textbox', { name: 'Find a page or client' }), { target: { value: 'client' } });
    const rows = () => screen.getAllByRole('button').filter((button) => button.getAttribute('aria-label') !== 'Close search');
    const original = rows();
    expect(original).toHaveLength(20);
    expect(original.some((row) => row.textContent?.includes('Example Client'))).toBe(true);
    expect(original.some((row) => !row.textContent?.includes('Example Client'))).toBe(true);
    await screen.findByRole('button', { name: /^Filer 4/ });
    expect(rows()).toHaveLength(30);
    expect(rows().slice(0, 20)).toEqual(original);
  });

  it('offers the unmatched-search help and Employees lookup after a Tax error', async () => {
    access.tax = true;
    access.listClients.mockRejectedValue(new Error('Unavailable'));
    access.listReturns.mockResolvedValue({ items: [] });
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    fireEvent.change(screen.getByRole('textbox', { name: 'Find a page or client' }), { target: { value: 'Example Person' } });
    expect(await screen.findByText('Tax search couldn’t load.')).toBeTruthy();
    expect(screen.getByText('Nothing matches')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Search Employees for “Example Person”' })).toBeTruthy();
  });

  it('sends no tax number to Tax or to the Employees search, and says why', async () => {
    access.tax = true;
    access.listClients.mockResolvedValue({ items: [] });
    access.listReturns.mockResolvedValue({ items: [] });
    access.listClients.mockClear();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    fireEvent.change(screen.getByRole('textbox', { name: 'Find a page or client' }), { target: { value: 'Mina 123-45-6789' } });
    expect(await screen.findByText('You can’t search by tax number. Use a name, phone or letter number.')).toBeTruthy();
    expect(access.listClients).not.toHaveBeenCalled();
    expect(screen.queryByRole('button', { name: /Search Employees/ })).toBeNull();
  });

  it.each(['Mina 123-45-6789', '123456789', '12-3456789'])('keeps %s out of the Employees address for staff without Tax access too', (text) => {
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    const box = screen.getByRole('textbox', { name: 'Find a page or client' });
    fireEvent.change(box, { target: { value: 'Mina Toves' } });
    expect(screen.getByRole('button', { name: 'Search Employees for “Mina Toves”' })).toBeTruthy();
    fireEvent.change(box, { target: { value: text } });
    expect(screen.queryByRole('button', { name: /Search Employees/ })).toBeNull();
    expect(screen.getByText('You can’t search by tax number. Use a name, phone or letter number.')).toBeTruthy();
    expect(screen.queryByText('Nothing matches')).toBeNull();
  });

  it('selects the first tax result after an empty search and uses the letter form when its number is blank', async () => {
    access.tax = true;
    access.listClients.mockResolvedValue({ items: [] });
    access.listReturns.mockResolvedValue({
      items: [{ id: 71, client_display_name: 'Sample Taxpayer', return_type: 'notice', form_type: 'CP2000', tax_year: 2026, agency_name: 'IRS', notice_number: null }],
    });
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    fireEvent.change(screen.getByRole('textbox', { name: 'Find a page or client' }), { target: { value: 'CP2000' } });
    const letter = await screen.findByRole('button', { name: /Sample Taxpayer Tax letter.*2026 · CP2000 · IRS/ });
    expect(letter.className).toContain('bg-primary-50');
  });

  it('says nothing for what a letter is about until somebody has described it', async () => {
    access.tax = true;
    access.listClients.mockResolvedValue({ items: [] });
    access.listReturns.mockResolvedValue({
      items: [{ id: 72, client_display_name: 'Sample Taxpayer', return_type: 'notice', form_type: 'Letter to read', tax_year: 2026, agency_name: 'DRT', notice_number: 'A12' }],
    });
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
    fireEvent.change(screen.getByRole('textbox', { name: 'Find a page or client' }), { target: { value: 'A12' } });
    expect(await screen.findByRole('button', { name: /Sample Taxpayer Tax letter.*2026 · DRT · A12/ })).toBeTruthy();
  });

  it('does not repeat Tax requests when only the text after 100 characters changes', async () => {
    vi.useFakeTimers();
    try {
      access.tax = true;
      access.listClients.mockResolvedValue({ items: [] });
      access.listReturns.mockResolvedValue({ items: [] });
      render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
      const box = screen.getByRole('textbox', { name: 'Find a page or client' });
      const query = 'a'.repeat(100);
      fireEvent.change(box, { target: { value: query } });
      await act(async () => { await vi.advanceTimersByTimeAsync(300); });
      expect(access.listClients).toHaveBeenCalledOnce();
      fireEvent.change(box, { target: { value: `${query}b` } });
      await act(async () => { await vi.advanceTimersByTimeAsync(300); });
      expect(access.listClients).toHaveBeenCalledOnce();
      expect(access.listReturns).toHaveBeenCalledOnce();
    } finally {
      vi.useRealTimers();
    }
  });

  it('keeps the Tax-only palette in Find and uses Tax-only help after a refusal', () => {
    access.taxOnly = true;
    const onModeChange = vi.fn();
    render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} onModeChange={onModeChange} taxContext={null} /></MemoryRouter>);
    const box = screen.getByRole('textbox', { name: 'Find a page' });
    fireEvent.change(box, { target: { value: 'unknown' } });
    expect(screen.getByText('Nothing matches').parentElement?.textContent).not.toMatch(/payroll/i);
    fireEvent.keyDown(box, { key: 'k', ctrlKey: true, altKey: true });
    expect(onModeChange).not.toHaveBeenCalled();
  });

  it('offers no Tax search and sends no Tax request for staff without a grant', async () => {
    vi.useFakeTimers();
    try {
      render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
      const box = screen.getByRole('textbox', { name: 'Find a page or client' });
      fireEvent.change(box, { target: { value: '6715550100' } });
      await act(async () => { await vi.advanceTimersByTimeAsync(1_000); });
      expect(access.listClients).not.toHaveBeenCalled();
      expect(access.listReturns).not.toHaveBeenCalled();
      expect(screen.queryByText(/Tax search|Searching Tax/)).toBeNull();
      expect(box.getAttribute('placeholder')).not.toContain('letter number');
    } finally {
      vi.useRealTimers();
    }
  });

  it('debounces, cancels, and ignores old answers for the same palette', async () => {
    vi.useFakeTimers();
    access.tax = true;
    try {
      let finishOldSearch: (result: { items: Array<{ id: number; display_name: string }> }) => void = () => undefined;
      access.listClients.mockImplementationOnce(() => new Promise((resolve) => { finishOldSearch = resolve; }));
      access.listClients.mockResolvedValueOnce({ items: [] });
      access.listReturns.mockResolvedValueOnce({ items: [] }).mockResolvedValueOnce({ items: [{
        id: 71, client_display_name: 'Sample Taxpayer', return_type: 'notice', tax_year: 2026, notice_number: 'DRT-EXAMPLE-143',
      }] });
      render(<MemoryRouter><CommandPalette open onOpenChange={vi.fn()} /></MemoryRouter>);
      const box = screen.getByRole('textbox', { name: 'Find a page or client' });
      fireEvent.change(box, { target: { value: 'Sam' } });
      await act(async () => { await vi.advanceTimersByTimeAsync(200); });
      expect(access.listClients).not.toHaveBeenCalled();
      fireEvent.change(box, { target: { value: 'Sample' } });
      await act(async () => { await vi.advanceTimersByTimeAsync(250); });
      expect(access.listClients).toHaveBeenCalledTimes(1);
      expect(access.listClients).toHaveBeenCalledWith({ q: 'Sample', archived: 'all', per_page: 5 }, expect.any(AbortSignal));

      fireEvent.change(box, { target: { value: 'DRT-EXAMPLE-143' } });
      expect(access.listClients.mock.calls[0][1].aborted).toBe(true);
      await act(async () => { await vi.advanceTimersByTimeAsync(250); });
      expect(screen.getByRole('button', { name: /Sample Taxpayer.*Tax letter.*DRT-EXAMPLE-143/ })).toBeTruthy();
      await act(async () => { finishOldSearch({ items: [{ id: 34, display_name: 'Old Search Example' }] }); });
      expect(screen.queryByText('Old Search Example')).toBeNull();
      expect(screen.getByText('Tax letter')).toBeTruthy();
      fireEvent.change(box, { target: { value: '' } });
      expect(screen.queryByText('Tax letter')).toBeNull();
    } finally {
      vi.useRealTimers();
    }
  });
});
