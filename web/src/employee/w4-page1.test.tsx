// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { W4FormScreen } from './w4-form';
import type { W4DraftState } from './w4-contracts';

const { useReadySession, useEmployeeData } = vi.hoisted(() => ({ useReadySession: vi.fn(), useEmployeeData: vi.fn() }));
vi.mock('./contexts', async (importOriginal) => ({
  ...await importOriginal<typeof import('./contexts')>(),
  useReadySession,
  useEmployeeAuth: () => ({ stepUp: vi.fn() }),
}));
vi.mock('./useEmployeeData', async (importOriginal) => ({ ...await importOriginal<typeof import('./useEmployeeData')>(), useEmployeeData }));

afterEach(() => { cleanup(); vi.clearAllMocks(); });

const draftState: W4DraftState = {
  legal_name: 'Example Worker', ssn_on_file: true, suggested_entries: {}, draft: null,
  editions: [{ year: 2027, source_url: 'https://www.irs.gov/pub/irs-pdf/fw4.pdf', text: {} as W4DraftState['editions'][number]['text'] }],
};

it('page 1 says why the Social Security number is asked, and explains nonresident alien, Notice 1392 and Form 8233 plainly', async () => {
  useReadySession.mockReturnValue({
    api: { w4Draft: vi.fn().mockResolvedValue(draftState) },
    state: { link: { id: 'link-1', companyName: 'Harbor Finch Kitchen' }, info: { workerType: 'w2', features: { withholding: true, w4Drafts: true } } },
    readOnly: false, memory: new Map(), reportError: vi.fn(),
  });
  useEmployeeData.mockReturnValue({ state: { status: 'ready', data: [{ name: 'Ana Example', role: null, phone: '6715550123', email: null, textOk: false }] }, reload: vi.fn() });
  render(<MemoryRouter><W4FormScreen /></MemoryRouter>);

  expect(await screen.findByText(/Why we ask: Form W-4 needs it, and we check it matches the number Harbor Finch Kitchen has on file, so only you can sign your W-4\./)).toBeTruthy();
  const help = screen.getByTestId('w4-nra-help');
  expect(help.textContent).toContain('Answer No if you’re a U.S. citizen or have a green card.');
  expect(help.textContent).toContain('substantial presence test');
  expect(help.textContent).toContain('Notice 1392 is the IRS’s extra set of W-4 instructions for nonresident aliens.');
  expect(help.textContent).toContain('If a tax treaty says some or all of your pay isn’t taxed, don’t use this W-4. Fill out paper Form 8233 instead and give it to Ana Example.');
  expect(screen.getByRole('link', { name: 'Notice 1392' }).getAttribute('href')).toBe('https://www.irs.gov/pub/irs-pdf/n1392.pdf');
  expect(screen.getByRole('link', { name: 'Form 8233' }).getAttribute('href')).toBe('https://www.irs.gov/pub/irs-pdf/f8233.pdf');
  // What is coming, in the form's own order, before the first page.
  const before = screen.getByTestId('w4-before');
  expect(before.textContent).toContain('It takes about 10 minutes.');
  const coming = Array.from(before.querySelectorAll('li'), (row) => row.textContent);
  expect(coming).toHaveLength(7);
  // Page 1 asks about being a nonresident alien too, and no tax choice is nudged either way.
  expect(coming[0]).toBe('Your name, mailing address and Social Security number, and whether you’re a nonresident alien for tax purposes');
  expect(coming[5]).toBe('Whether you claim exemption from withholding. The page gives the form’s conditions.');
  expect(before.textContent).not.toMatch(/most people|skip/i);
  // Page 1 has no official instructions under it; pages 2 to 6 do.
  expect(before.textContent).toContain('Pages 2 to 6 have the official instructions under the questions.');
  expect(screen.queryByText('The official instructions for this step are below.')).toBeNull();
  expect(before.compareDocumentPosition(help) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
  // The question itself is the IRS's, unchanged.
  expect(screen.getByText('Are you a nonresident alien for tax purposes?')).toBeTruthy();
});
