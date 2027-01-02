// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { brandFrom } from './brand';
import { BrandContext, EmployeeSessionContext, type EmployeeSessionValue } from './contexts';
import type { HelpContact } from './contracts';
import { SomethingLooksWrong } from './payProblem';

const { useEmployeeData, contractor } = vi.hoisted(() => ({ useEmployeeData: vi.fn(), contractor: { value: false } }));
vi.mock('./useEmployeeData', () => ({ useEmployeeData }));
vi.mock('./contexts', async (importOriginal) => ({
  ...await importOriginal<typeof import('./contexts')>(),
  useIsContractor: () => contractor.value,
}));

const ANA: HelpContact = { name: 'Ana Example', role: 'Office manager', phone: '6715550123', email: 'office@harborfinch.example', textOk: true };
const branded = brandFrom({ name: 'Harbor Finch Kitchen', logo_url: null, primary_color: '#214f44', accent_color: null, main_phone: '6715550100' });

function show(contacts: HelpContact[], brand = branded, readOnly = false): void {
  useEmployeeData.mockReturnValue({ state: { status: 'ready', data: contacts }, reload: vi.fn() });
  render(
    <EmployeeSessionContext.Provider value={{ readOnly } as EmployeeSessionValue}>
      <BrandContext.Provider value={brand}><SomethingLooksWrong payDate="2026-12-31" /></BrandContext.Provider>
    </EmployeeSessionContext.Provider>,
  );
}

beforeEach(() => { contractor.value = false; });
afterEach(() => { cleanup(); vi.clearAllMocks(); });

describe('Something looks wrong? on a pay stub', () => {
  it('prints the contact\'s name, role, phone and email as text, with Call, Text and Email links', () => {
    show([ANA]);
    const section = screen.getByTestId('stub-something-wrong');
    expect(within(section).getByRole('heading', { name: 'Something looks wrong?' })).toBeTruthy();
    expect(within(section).getByText('Ana Example')).toBeTruthy();
    expect(within(section).getByText('Office manager')).toBeTruthy();
    expect(within(section).getByTestId('contact-phone').textContent).toBe('(671) 555-0123');
    expect(within(section).getByTestId('contact-email').textContent).toBe('office@harborfinch.example');
    expect(within(section).getByRole('link', { name: /^Call Ana Example/ }).getAttribute('href')).toBe('tel:6715550123');
    const call = within(section).getByRole('link', { name: /^Call Ana Example/ });
    const copy = within(section).getByRole('button', { name: 'Copy number for Ana Example' });
    expect(call.compareDocumentPosition(copy) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    expect(within(section).getByRole('link', { name: /^Text Ana Example/ }).getAttribute('href')).toMatch(/^sms:6715550123\?&body=/);
    expect(within(section).getByRole('link', { name: /^Email Ana Example/ }).getAttribute('href')).toMatch(/^mailto:office@harborfinch\.example\?/);
  });

  it('says what to have ready: the payday and what looks wrong', () => {
    show([ANA]);
    expect(screen.getByText(/Have these ready: the payday \(Dec 31, 2026\), and what looks wrong, like missing hours or a wrong amount\./)).toBeTruthy();
  });

  it('copies the displayed phone number without saying anything was sent', async () => {
    const user = userEvent.setup();
    show([ANA]);
    const section = screen.getByTestId('stub-something-wrong');
    await user.click(within(section).getByRole('button', { name: 'Copy number for Ana Example' }));
    expect(await navigator.clipboard.readText()).toBe('(671) 555-0123');
    expect(within(section).getByRole('status').textContent).toBe('Number copied.');
    expect(section.textContent).not.toMatch(/\bsent\b|\bsend\b|message/i);
  });

  it('keeps the number visible in a view-only session', () => {
    show([ANA], branded, true);
    const section = screen.getByTestId('stub-something-wrong');
    expect(within(section).getByTestId('contact-phone').textContent).toBe('(671) 555-0123');
    expect(within(section).queryAllByRole('button')).toHaveLength(0);
  });

  it('with no contact set up, uses Help\'s fallback and the main line, printed, never Cornerstone', () => {
    show([]);
    const section = screen.getByTestId('stub-something-wrong');
    expect(within(section).getByText('Ask your manager at Harbor Finch Kitchen.')).toBeTruthy();
    expect(within(section).getByTestId('main-line-text').textContent).toBe("Harbor Finch Kitchen's main line: (671) 555-0100");
    expect(section.textContent).not.toMatch(/Cornerstone/);
  });

  it('without branding or a main line, names no company at all', () => {
    show([], brandFrom(null));
    const section = screen.getByTestId('stub-something-wrong');
    expect(section.textContent).toContain('Ask your manager.');
    expect(section.textContent).not.toMatch(/Cornerstone/);
    expect(within(section).queryAllByRole('link')).toHaveLength(0);
  });

  it.each([[true, 'payment'], [false, 'pay']])('starts the text and the email with which payment it is (contractor: %s)', (isContractor, word) => {
    contractor.value = isContractor;
    show([ANA]);
    const section = screen.getByTestId('stub-something-wrong');
    const hrefOf = (name: RegExp): string => within(section).getByRole('link', { name }).getAttribute('href') ?? '';
    const words = `Hi, something looks wrong with my ${word} dated Dec 31, 2026 from Harbor Finch Kitchen. What looks wrong: `;
    expect(decodeURIComponent(hrefOf(/^Text Ana/).split('body=')[1])).toBe(words);
    const email = new URL(hrefOf(/^Email Ana/));
    expect(email.searchParams.get('subject')).toBe(`Question about my Dec 31, 2026 ${isContractor ? 'payment' : 'pay stub'}`);
    expect(email.searchParams.get('body')).toBe(words);
    // A shared inbox may get this: no amounts.
    expect(decodeURIComponent(hrefOf(/^Email Ana/))).not.toContain('$');
  });

  it('a contractor reads about their invoice, not hours or a manager', () => {
    contractor.value = true;
    show([]);
    const section = screen.getByTestId('stub-something-wrong');
    expect(section.textContent).toContain('an amount that doesn’t match your invoice');
    expect(section.textContent).not.toMatch(/hours|manager/i);
  });
});
