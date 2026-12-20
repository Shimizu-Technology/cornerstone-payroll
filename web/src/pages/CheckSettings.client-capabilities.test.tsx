// @vitest-environment jsdom
import { MemoryRouter, useNavigate } from 'react-router';
import { act, cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { CompanyListItem } from '@/services/api';
import { CheckSettingsPage } from './CheckSettings';
const mocks = vi.hoisted(() => ({
  company: null as CompanyListItem | null, id: 1,
  get: vi.fn(), update: vi.fn(), layout: vi.fn(), profiles: vi.fn(), next: vi.fn(), select: vi.fn(), create: vi.fn(),
}));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { role: 'accountant' }, hasCapability: () => false }) }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompany: mocks.company, activeCompanyId: mocks.id }) }));
vi.mock('@/components/layout/Header', () => ({ Header: () => null }));
vi.mock('@/components/documents/PdfPreview', () => ({ PdfPreview: () => null }));
vi.mock('@/components/checks/CheckLayoutEditor', () => ({ CheckLayoutEditor: () => null }));
vi.mock('@/services/api', () => ({
  checksApi: { getSettings: mocks.get, updateSettings: mocks.update, getLayout: mocks.layout, updateNextCheckNumber: mocks.next },
  printerProfilesApi: { list: mocks.profiles, selectForMe: mocks.select, create: mocks.create },
}));
const BANK_LABEL = 'Bank Name (printed on check face)';
const settings = { check_stock_type: 'top_check', check_offset_x: 0, check_offset_y: 0, bank_name: 'Synthetic bank', bank_address: '', check_layout_config: {}, next_check_number: 1001 };
beforeEach(() => {
  vi.clearAllMocks(); mocks.id = 1;
  mocks.company = { id: 1, client_capabilities: ['manage_client_check_settings'] } as CompanyListItem;
  mocks.get.mockResolvedValue({ check_settings: settings }); mocks.update.mockResolvedValue({ check_settings: settings });
  mocks.layout.mockResolvedValue({ check_layout: null }); mocks.profiles.mockResolvedValue({ printer_profiles: [], selections: [] });
});
afterEach(cleanup);
/** The in-app confirmation for a next-number change: what it asks, then Set to (or Cancel). */
async function answerNextNumber(user: ReturnType<typeof userEvent.setup>, choice: 'confirm' | 'cancel' = 'confirm') {
  const dialog = await screen.findByRole('dialog', { name: 'Change the next check number?' });
  const question = dialog.textContent ?? '';
  await user.click(choice === 'confirm' ? within(dialog).getByRole('button', { name: /^Set to \d+$/ }) : within(dialog).getByRole('button', { name: 'Cancel' }));
  return question;
}
describe('selected client check controls', () => {
  it('prefills an editable historical check suggestion for the selected client without saving it automatically', async () => {
    const user = userEvent.setup();
    mocks.next.mockResolvedValue({ check_settings: { ...settings, next_check_number: 709 } });
    render(<MemoryRouter initialEntries={['/check-settings?company_id=1&suggested_next=708']}><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    expect(number.value).toBe('708');
    expect(mocks.next).not.toHaveBeenCalled();
    await user.clear(number);
    await user.type(number, '709');
    await user.click(screen.getByRole('button', { name: 'Save Client Check Settings' }));
    await screen.findByText('Client check settings saved. Select a printer profile to keep calibration with your printer.');
    expect(number.value).toBe('709');
    expect(mocks.next).not.toHaveBeenCalled();
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    expect(mocks.next).not.toHaveBeenCalled();
    await answerNextNumber(user);
    expect(mocks.next).toHaveBeenCalledWith(709, 1001);
  });
  it('preserves an edited next number when a printer profile refreshes settings', async () => {
    const user = userEvent.setup();
    const profile = { id: 9, name: 'Example printer', check_stock_type: 'top_check', check_offset_x: 0, check_offset_y: 0, check_layout_config: {}, lock_version: 0 };
    mocks.profiles.mockResolvedValue({ printer_profiles: [profile], selections: [] });
    mocks.select.mockResolvedValue({});
    mocks.get.mockResolvedValueOnce({ check_settings: settings }).mockResolvedValue({ check_settings: { ...settings, active_printer_profile_id: 9, active_printer_profile_name: profile.name } });
    render(<MemoryRouter initialEntries={['/check-settings?company_id=1&suggested_next=708']}><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await user.clear(number);
    await user.type(number, '712');
    await user.click(screen.getByRole('button', { name: 'Use This Profile' }));
    await screen.findByText(/is now your selected printer profile/);
    expect(mocks.select).toHaveBeenCalledWith('top_check', 9);
    expect(number.value).toBe('712');
    expect(mocks.next).not.toHaveBeenCalled();
  });
  it('applies a new suggestion that arrives while the page stays open without reloading over unsaved edits', async () => {
    const user = userEvent.setup();
    function Navigation() {
      const navigate = useNavigate();
      return <>
        <button type="button" onClick={() => navigate('/check-settings?company_id=1&suggested_next=715')}>Newer suggestion</button>
        <button type="button" onClick={() => navigate('/check-settings')}>Without suggestion</button>
      </>;
    }
    render(<MemoryRouter initialEntries={['/check-settings?company_id=1&suggested_next=708']}><CheckSettingsPage /><Navigation /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    expect(number.value).toBe('708');
    const bank = screen.getByLabelText(BANK_LABEL) as HTMLInputElement;
    await user.clear(bank);
    await user.type(bank, 'Unsaved bank');
    await user.click(screen.getByRole('button', { name: 'Newer suggestion' }));
    await vi.waitFor(() => expect(number.value).toBe('715'));
    await user.click(screen.getByRole('button', { name: 'Without suggestion' }));
    expect(number.value).toBe('715');
    expect(bank.value).toBe('Unsaved bank');
    // The settings were loaded once; a suggestion change never refetches them.
    expect(mocks.get).toHaveBeenCalledOnce();
    expect(mocks.next).not.toHaveBeenCalled();
  });
  it('ignores a check suggestion addressed to another client', async () => {
    render(<MemoryRouter initialEntries={['/check-settings?company_id=2&suggested_next=708']}><CheckSettingsPage /></MemoryRouter>);
    expect((await screen.findByLabelText('Next Check Number') as HTMLInputElement).value).toBe('1001');
  });

  it('allows a delegated accountant to save client check settings without granting printer-library management', async () => {
    const user = userEvent.setup();
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    await user.click(await screen.findByRole('button', { name: 'Save Client Check Settings' }));
    await screen.findByText('Client check settings saved. Select a printer profile to keep calibration with your printer.');
    expect(mocks.update).toHaveBeenCalledOnce();
    expect(screen.queryByRole('button', { name: 'Edit details' })).toBeNull();
  });
  it('removes client controls immediately on client switch and fails closed until the new client grants access', async () => {
    const view = render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    await screen.findByRole('button', { name: 'Save Client Check Settings' });
    mocks.id = 2;
    view.rerender(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    expect(screen.queryByRole('button', { name: 'Save Client Check Settings' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Update Next Number' })).toBeNull();
    mocks.company = { id: 2 } as CompanyListItem;
    view.rerender(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    expect(screen.queryByRole('button', { name: 'Save Client Check Settings' })).toBeNull();
    expect(mocks.update).not.toHaveBeenCalled();
  });
  it.each<Partial<CompanyListItem>>([
    { test_workspace: true, workspace_can_write: true, workspace_write_permissions: { payroll_operations: true, manage_client_check_settings: false } },
    { test_workspace: true, workspace_can_write: true, workspace_write_permissions: { payroll_operations: true } },
    { test_workspace_expired: true }, { test_workspace_sealed_at: '2026-10-01T00:00:00Z' },
  ])('retains workspace write restrictions despite a client grant: %j', async restrictions => {
    mocks.company = { ...mocks.company!, ...restrictions };
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    await screen.findByRole('button', { name: 'Save Calibration as New Profile' });
    expect(screen.queryByRole('button', { name: 'Save Client Check Settings' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Update Next Number' })).toBeNull();
  });
  it('tells staff to start another package before selecting all checks for a reprint', async () => {
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const step = (await screen.findByText(/If you need another copy/)).closest('li')!;
    expect(step.textContent).toBe('If you need another copy, open Print checks, choose Create another package, then Select all checks, and save the new package.');
  });

  it('names the pay run tab the way the pay run does at every size: Checks & payments, or Checks on a phone', async () => {
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const open = (await screen.findByText(/Open the pay run and go to its/)).closest('li')!;
    // Named as the pay run shows it at every size: "Checks" on a phone.
    expect(open.textContent).toBe('Open the pay run and go to its Checks & payments tab (Checks on a phone).');
    const issued = screen.getByText(/After each check is handed over/).closest('li')!;
    expect(issued.textContent).toBe('After each check is handed over, choose Record Issued for it on the pay run\'s Checks & payments tab (Checks on a phone).');
    expect(document.body.textContent).not.toMatch(/Checks tab|Checks section/);
  });

  describe('saving a new printer when the answer is lost', () => {
    const saved = { id: 31, name: 'Office HP', check_stock_type: 'top_check', check_offset_x: 0, check_offset_y: 0, check_layout_config: {}, lock_version: 0 };
    // jsdom has no scrolling; the form scrolls itself into view when it opens.
    beforeEach(() => { Element.prototype.scrollIntoView = vi.fn(); });
    const saveNewPrinter = async () => {
      const user = userEvent.setup();
      render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
      await user.click(await screen.findByRole('button', { name: '+ Save Current as Profile' }));
      await user.type(screen.getByPlaceholderText('e.g., Office HP LaserJet'), 'Office HP');
      await user.click(screen.getByRole('button', { name: 'Save Profile' }));
    };

    it.each([[0], [504], [undefined]])('reads the list and shows a printer that was saved, without saving it again (status %s)', async (status) => {
      mocks.profiles.mockResolvedValueOnce({ printer_profiles: [], selections: [] }).mockResolvedValue({ printer_profiles: [saved], selections: [] });
      mocks.create.mockRejectedValue(Object.assign(new Error('No answer'), status === undefined ? {} : { status }));
      await saveNewPrinter();

      expect(await screen.findByText('We didn\'t get an answer, but “Office HP” is saved in Your printers. Choose Use This Profile on it to start using it.')).toBeTruthy();
      expect(mocks.create).toHaveBeenCalledOnce();
      expect(mocks.select).not.toHaveBeenCalled();
    });

    it('says plainly when an unanswered save did not land, and keeps the name to save again', async () => {
      mocks.profiles.mockResolvedValue({ printer_profiles: [], selections: [] });
      mocks.create.mockRejectedValue(Object.assign(new Error('Gateway timeout'), { status: 504 }));
      await saveNewPrinter();

      expect(await screen.findByText('We didn\'t get an answer, and “Office HP” isn\'t in Your printers, so it wasn\'t saved. Check your connection, then save it again.')).toBeTruthy();
      expect((screen.getByPlaceholderText('e.g., Office HP LaserJet') as HTMLInputElement).value).toBe('Office HP');
      expect(mocks.create).toHaveBeenCalledOnce();
    });

    it('says a printer was saved when only choosing it failed, so nobody saves it twice', async () => {
      mocks.profiles.mockResolvedValueOnce({ printer_profiles: [], selections: [] }).mockResolvedValue({ printer_profiles: [saved], selections: [] });
      mocks.create.mockResolvedValue({ printer_profile: saved });
      mocks.select.mockRejectedValue(new Error('Selection unavailable'));
      await saveNewPrinter();

      expect(await screen.findByText('Saved “Office HP”, but couldn\'t select it for you (Selection unavailable). Choose Use This Profile on it in Your printers.')).toBeTruthy();
      expect(screen.queryByPlaceholderText('e.g., Office HP LaserJet')).toBeNull();
    });

    it('does not call a same-name printer with a different calibration saved', async () => {
      mocks.profiles.mockResolvedValueOnce({ printer_profiles: [], selections: [] }).mockResolvedValue({ printer_profiles: [{ ...saved, check_offset_x: 0.25 }], selections: [] });
      mocks.create.mockRejectedValue(Object.assign(new Error('No answer'), { status: 0 }));
      await saveNewPrinter();

      expect(await screen.findByText(/A printer with this name already exists; check its settings\./)).toBeTruthy();
      expect(screen.queryByText(/is saved in Your printers/)).toBeNull();
      expect((screen.getByPlaceholderText('e.g., Office HP LaserJet') as HTMLInputElement).value).toBe('Office HP');
      expect(mocks.create).toHaveBeenCalledOnce();
    });

    it('shows a refusal as it is, without reading the list for it', async () => {
      mocks.create.mockRejectedValue(Object.assign(new Error('Name has already been taken'), { status: 422 }));
      await saveNewPrinter();

      expect(await screen.findByText('Name has already been taken')).toBeTruthy();
      expect(mocks.profiles).toHaveBeenCalledOnce();
    });

    it('rejects invalid offset input before sending a request and leaves Save Profile enabled', async () => {
      const user = userEvent.setup();
      mocks.profiles.mockResolvedValue({ printer_profiles: [saved], selections: [] });
      render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
      const xInput = await screen.findByLabelText('X Offset (inches)');
      await user.clear(xInput);
      await user.type(xInput, 'not-a-number');
      await user.click(screen.getByRole('button', { name: '+ Save Current as Profile' }));
      await user.type(screen.getByPlaceholderText('e.g., Office HP LaserJet'), 'Office HP');
      const saveButton = screen.getByRole('button', { name: 'Save Profile' }) as HTMLButtonElement;
      await user.click(saveButton);

      expect(await screen.findByText('X and Y offsets must be numbers.')).toBeTruthy();
      expect(mocks.create).not.toHaveBeenCalled();
      expect(mocks.profiles).toHaveBeenCalledOnce();
      expect(saveButton.disabled).toBe(false);
    });

    it('rounds calibration offsets with decimal half-away-from-zero when checking an unanswered save', async () => {
      const user = userEvent.setup();
      // 0.1235 rounds to 0.124 in Postgres numeric(5,3), so it must NOT match an existing 0.123 profile.
      mocks.profiles
        .mockResolvedValueOnce({ printer_profiles: [], selections: [] })
        .mockResolvedValue({ printer_profiles: [{ ...saved, check_offset_x: 0.123 }], selections: [] });
      mocks.create.mockRejectedValue(Object.assign(new Error('No answer'), { status: 0 }));
      render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
      const xInput = await screen.findByLabelText('X Offset (inches)');
      await user.clear(xInput);
      await user.type(xInput, '0.1235');
      await user.click(screen.getByRole('button', { name: '+ Save Current as Profile' }));
      await user.type(screen.getByPlaceholderText('e.g., Office HP LaserJet'), 'Office HP');
      await user.click(screen.getByRole('button', { name: 'Save Profile' }));

      expect(await screen.findByText(/A printer with this name already exists; check its settings\./)).toBeTruthy();
      expect(screen.queryByText(/is saved in Your printers/)).toBeNull();
    });

    it('matches a saved profile when decimal rounding and negative-zero normalization agree', async () => {
      const user = userEvent.setup();
      // 0.1235 -> 0.124 and -0.0001 -> 0.000 (never -0.000).
      mocks.profiles
        .mockResolvedValueOnce({ printer_profiles: [], selections: [] })
        .mockResolvedValue({ printer_profiles: [{ ...saved, check_offset_x: 0.124, check_offset_y: 0 }], selections: [] });
      mocks.create.mockRejectedValue(Object.assign(new Error('No answer'), { status: 0 }));
      render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
      const xInput = await screen.findByLabelText('X Offset (inches)');
      const yInput = screen.getByLabelText('Y Offset (inches)');
      await user.clear(xInput);
      await user.type(xInput, '0.1235');
      await user.clear(yInput);
      await user.type(yInput, '-0.0001');
      await user.click(screen.getByRole('button', { name: '+ Save Current as Profile' }));
      await user.type(screen.getByPlaceholderText('e.g., Office HP LaserJet'), 'Office HP');
      await user.click(screen.getByRole('button', { name: 'Save Profile' }));

      expect(await screen.findByText('We didn\'t get an answer, but “Office HP” is saved in Your printers. Choose Use This Profile on it to start using it.')).toBeTruthy();
    });
  });
});
describe('#1340 cold-user polish', () => {
  it('offers Back to pay period when Print checks sent a safe return path', async () => {
    render(<MemoryRouter initialEntries={[`/check-settings?return_to=${encodeURIComponent('/companies/7/pay-runs/9?tab=checks')}`]}><CheckSettingsPage /></MemoryRouter>);
    const back = await screen.findByRole('link', { name: 'Back to pay period' });
    expect(back.getAttribute('href')).toBe('/companies/7/pay-runs/9?tab=checks');
  });

  it.each(['https://evil.example/phish', '//evil.example/phish', '/\\evil.example', 'javascript:alert(1)', '/..//evil.example', '/check-settings', '/check-settings/', '/check-settings?company_id=1', '/check-settings#top'])('ignores an unsafe or self return path (%s)', async (returnTo) => {
    render(<MemoryRouter initialEntries={[`/check-settings?return_to=${encodeURIComponent(returnTo)}`]}><CheckSettingsPage /></MemoryRouter>);
    await screen.findByText('Your printer for this stock');
    expect(screen.queryByRole('link', { name: 'Back to pay period' })).toBeNull();
  });

  it('has no Back link when opened on its own', async () => {
    render(<MemoryRouter initialEntries={['/check-settings']}><CheckSettingsPage /></MemoryRouter>);
    await screen.findByText('Your printer for this stock');
    expect(screen.queryByRole('link', { name: 'Back to pay period' })).toBeNull();
  });

  it('labels a saved printer note as a note and names the paper in plain words with readable contrast', async () => {
    const profile = { id: 9, name: 'Example printer', description: 'Load paper face down', check_stock_type: 'top_check', check_offset_x: 0, check_offset_y: 0, check_layout_config: {}, lock_version: 0 };
    mocks.profiles.mockResolvedValue({ printer_profiles: [profile], selections: [] });
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const note = await screen.findByText('Load paper face down', { exact: false });
    expect(note.textContent).toBe('Note: Load paper face down');
    const stockLine = screen.getByText(/Stock: Top-of-page check/);
    expect(stockLine.className).toContain('text-gray-600');
    expect(stockLine.className).not.toContain('text-gray-400');
  });
});
describe('setting the next check number', () => {
  const raised = { ...settings, next_check_number: 5005 };

  it('explains that it can move forward or be set back down, above every used number', async () => {
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    await screen.findByLabelText('Next Check Number');
    expect(screen.getByText(/You can move it forward, or set it back down if it was moved too far by mistake\./).textContent)
      .toContain('It must stay higher than every check number this client has already issued, used, voided, or retired.');
  });

  it('sets the number back down from 5005 to 1041 and says so in plain words', async () => {
    const user = userEvent.setup();
    const confirm = vi.spyOn(window, 'confirm');
    mocks.get.mockResolvedValue({ check_settings: raised });
    mocks.next.mockResolvedValue({ check_settings: { ...settings, next_check_number: 1041 }, next_check_number_before: 5005, next_check_number_after: 1041 });
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await vi.waitFor(() => expect(number.value).toBe('5005'));
    await user.clear(number);
    await user.type(number, '1041');
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));

    expect(await answerNextNumber(user)).toContain('Set the next check number back down from 5005 to 1041? Future checks will start at 1041.');
    // The app's own dialog, never the browser's.
    expect(confirm).not.toHaveBeenCalled();
    expect(mocks.next).toHaveBeenCalledWith(1041, 5005);
    const done = await screen.findByText('Next check number changed from 5005 to 1041.');
    expect(done.getAttribute('role')).toBe('status');
    expect(number.value).toBe('1041');
  });

  it('says a number is too low before asking to confirm it, when it is at or below a used or retired number', async () => {
    const user = userEvent.setup();
    // 3001 was voided: the highest in use is lower, but the server's floor counts it.
    mocks.get.mockResolvedValue({ check_settings: { ...raised, next_check_number_source: {
      highest_used_check_number: '3000', highest_blocked_check_number: '3001', highest_used_description: null, highest_used_link: null, last_change: null,
    } } });
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await vi.waitFor(() => expect(number.value).toBe('5005'));
    for (const tooLow of ['3001', '1041']) {
      await user.clear(number);
      await user.type(number, tooLow);
      await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
      expect((await screen.findByRole('alert')).textContent)
        .toBe('Next check number must be higher than the highest issued, used, or retired check number (3001). Enter 3002 or higher.');
      // No confirmation is asked, and nothing is sent.
      expect(screen.queryByRole('dialog', { name: 'Change the next check number?' })).toBeNull();
      expect(mocks.next).not.toHaveBeenCalled();
      expect(number.value).toBe(tooLow);
    }

    // Just above it, the confirmation asks as before.
    await user.clear(number);
    await user.type(number, '3002');
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    expect(await screen.findByRole('dialog', { name: 'Change the next check number?' })).toBeTruthy();
  });

  it('shows why the server would not set it that low, and keeps the number', async () => {
    const user = userEvent.setup();
    mocks.get.mockResolvedValue({ check_settings: raised });
    mocks.next.mockRejectedValue(new Error('Next check number must be higher than the highest issued, used, or retired check number (3001). Enter 3002 or higher.'));
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await vi.waitFor(() => expect(number.value).toBe('5005'));
    await user.clear(number);
    await user.type(number, '1041');
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    await answerNextNumber(user);

    expect((await screen.findByRole('alert')).textContent)
      .toBe('Next check number must be higher than the highest issued, used, or retired check number (3001). Enter 3002 or higher.');
    expect(screen.getByText('5005', { selector: 'span' })).toBeTruthy();
  });

  it('says plainly when the number moved forward', async () => {
    const user = userEvent.setup();
    mocks.next.mockResolvedValue({ check_settings: { ...settings, next_check_number: 1050 }, next_check_number_before: 1001, next_check_number_after: 1050 });
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await user.clear(number);
    await user.type(number, '1050');
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    expect(await answerNextNumber(user)).toContain('Set the next check number to 1050? Future checks will start at 1050.');
    expect(await screen.findByText('Next check number changed from 1001 to 1050.')).toBeTruthy();
  });

  it.each([
    ['0', 'The next check number must be greater than 0.'],
    ['', 'Enter the next check number.'],
    ['-5', 'The next check number must be greater than 0.'],
    ['1041.5', 'Use a whole number for the next check number, like 1041, with no decimals.'],
    ['abc', 'Use digits only for the next check number, like 1041, with no letters or symbols.'],
    ['1041abc', 'Use digits only for the next check number, like 1041, with no letters or symbols.'],
    ['10000000', 'The next check number cannot be more than 9,999,999.'],
  ])('keeps %j exactly as typed and says what is wrong, without saving', async (typed, message) => {
    const user = userEvent.setup();
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await vi.waitFor(() => expect(number.value).toBe('1001'));
    await user.clear(number);
    if (typed) await user.type(number, typed);
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));

    expect((await screen.findByRole('alert')).textContent).toBe(message);
    expect(number.value).toBe(typed);
    expect(number.getAttribute('aria-invalid')).toBe('true');
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(mocks.next).not.toHaveBeenCalled();
  });

  it('saves nothing when someone else changed the number first, and shows the number they saved', async () => {
    const user = userEvent.setup();
    const message = "Someone changed this client's next check number to 1200 while you were working. Nothing was saved. Review the number, then update it again.";
    mocks.next.mockRejectedValueOnce(Object.assign(new Error(message), {
      status: 409, data: { code: 'next_check_number_changed', error: message, current_next_check_number: 1200 },
    }));
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await vi.waitFor(() => expect(number.value).toBe('1001'));
    await user.clear(number);
    await user.type(number, '1100');
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    await answerNextNumber(user);

    expect((await screen.findByRole('alert')).textContent).toBe(message);
    expect(mocks.next).toHaveBeenCalledWith(1100, 1001);
    expect(screen.getByText('1200', { selector: 'span' })).toBeTruthy();
    expect(number.value).toBe('1100');

    // The next try starts from the number now saved, and says it moves it down. Cancel saves nothing.
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    expect(await answerNextNumber(user, 'cancel')).toContain('Set the next check number back down from 1200 to 1100? Future checks will start at 1100.');
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(mocks.next).toHaveBeenCalledOnce();
    await vi.waitFor(() => expect(document.activeElement).toBe(screen.getByRole('button', { name: 'Update Next Number' })));
  });

  it('sends one change when Set to is pressed twice before the dialog closes', async () => {
    const user = userEvent.setup();
    mocks.next.mockResolvedValue({ check_settings: { ...settings, next_check_number: 1070 }, next_check_number_before: 1001, next_check_number_after: 1070 });
    render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await vi.waitFor(() => expect(number.value).toBe('1001'));
    await user.clear(number);
    await user.type(number, '1070');
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    const set = within(await screen.findByRole('dialog', { name: 'Change the next check number?' })).getByRole('button', { name: 'Set to 1070' });
    act(() => { set.click(); set.click(); });
    expect(await screen.findByText('Next check number changed from 1001 to 1070.')).toBeTruthy();
    expect(mocks.next).toHaveBeenCalledOnce();
  });

  it('closes the confirmation, saving nothing, when access to the client ends while it is open', async () => {
    const user = userEvent.setup();
    const view = render(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    const number = await screen.findByLabelText('Next Check Number') as HTMLInputElement;
    await vi.waitFor(() => expect(number.value).toBe('1001'));
    await user.clear(number);
    await user.type(number, '1060');
    await user.click(screen.getByRole('button', { name: 'Update Next Number' }));
    await screen.findByRole('dialog', { name: 'Change the next check number?' });
    mocks.company = { id: 1 } as CompanyListItem;
    view.rerender(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    await vi.waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());
    // Access coming back doesn't bring the old question back.
    mocks.company = { id: 1, client_capabilities: ['manage_client_check_settings'] } as CompanyListItem;
    view.rerender(<MemoryRouter><CheckSettingsPage /></MemoryRouter>);
    await screen.findByRole('button', { name: 'Update Next Number' });
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(mocks.next).not.toHaveBeenCalled();
  });
});
