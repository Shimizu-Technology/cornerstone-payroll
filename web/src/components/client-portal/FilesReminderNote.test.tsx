// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { FilesReminderNote } from './FilesReminderNote';
import { claimOfferedDraft, readDraft } from './messageDrafts';
import { useLocation } from 'react-router';

const company = vi.hoisted(() => ({ viewOnly: false }));
vi.mock('@/hooks/useClientViewOnly', () => ({ useClientViewOnly: () => company.viewOnly }));
vi.mock('@/hooks/useMessageFirmBlock', () => ({ useMessageFirmBlock: () => null }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 2, activeOrganizationName: 'Tasa Bookkeeping' }) }));
vi.mock('@/contexts/AuthContext', () => ({ useOptionalAuth: () => ({ user: { id: 6 } }) }));
afterEach(() => { cleanup(); company.viewOnly = false; sessionStorage.clear(); });

function Messages() {
  claimOfferedDraft(useLocation().state);
  return <p>{readDraft('6:2:new').body}</p>;
}
function show(email: Parameters<typeof FilesReminderNote>[0]['email'], hasDueDate = true): HTMLElement | null {
  render(<MemoryRouter><Routes><Route path="/" element={<FilesReminderNote email={email} hasDueDate={hasDueDate} />} /><Route path="/messages" element={<Messages />} /></Routes></MemoryRouter>);
  return screen.queryByTestId('files-reminder');
}

it.each([[1, 'the day'], [3, '3 days']])('says when they’re emailed (%s before), and asks the firm for a change', (days, words) => {
  expect(show({ on: true, days_before_due: days })?.textContent).toContain(`Tasa Bookkeeping emails you ${words} before files are due, if they aren’t in yet.`);
  fireEvent.click(screen.getByRole('button', { name: 'Ask to change this' }));
  expect(screen.getByText(new RegExp(`You email me ${words} before our payroll files are due. Please change that to:`))).toBeTruthy();
});

it('promises no email yet while no pay period has a due date', () => {
  expect(show({ on: true, days_before_due: 1 }, false)?.textContent).toContain('Tasa Bookkeeping emails you the day before files are due, once the pay date is set.');
});

it('says they’re off, with a ready request to turn them on', () => {
  expect(show({ on: false, days_before_due: null })?.textContent).toContain('Reminder emails before files are due are off for you.');
  fireEvent.click(screen.getByRole('button', { name: 'Ask for a reminder email' }));
  expect(screen.getByText(/Please email me the day before our payroll files are due\./)).toBeTruthy();
});

it('tells a view-only person why they get none, and claims nothing before the server answers', () => {
  company.viewOnly = true;
  expect(show({ on: false, days_before_due: null })?.textContent).toBe('Reminder emails about files go only to people who can send them.');
  cleanup();
  expect(show(undefined)).toBeNull();
});
