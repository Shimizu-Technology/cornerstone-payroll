// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { W4Selections, WithholdingScreen } from './withholding';

const { useReadySession, useEmployeeData } = vi.hoisted(() => ({
  useReadySession: vi.fn(), useEmployeeData: vi.fn(),
}));

vi.mock('./contexts', async (importOriginal) => ({
  ...await importOriginal<typeof import('./contexts')>(),
  useReadySession,
  useHideAmounts: () => ({ hidden: false }),
}));

vi.mock('./useEmployeeData', () => ({ useEmployeeData }));

afterEach(cleanup);

it('shows the Social Security number with only its last four digits visible', () => {
  render(<W4Selections entries={{}} ssnLast4="1234" />);
  expect(screen.getByText('***-**-1234', { exact: true })).toBeTruthy();
});

it.each([
  { w4Drafts: false, canSign: true, showAction: false },
  { w4Drafts: true, canSign: false, showAction: false },
  { w4Drafts: true, canSign: true, showAction: true },
])('uses both current gates for the employee W-4 entry ($w4Drafts, $canSign)', ({ w4Drafts, canSign, showAction }) => {
  useReadySession.mockReturnValue({ state: { info: { features: { withholding: true, w4Drafts } }, link: { id: '42', companyName: 'Example Company' } } });
  useEmployeeData.mockReturnValue({ state: { status: 'ready', data: {
    summary: { can_sign: canSign, has_draft: canSign, signatures: [], election: null }, uploads: [],
  } } });
  render(<MemoryRouter><WithholdingScreen /></MemoryRouter>);
  expect(screen.getByRole('heading', { name: 'Withholding (W-4)' })).toBeTruthy();
  expect(Boolean(screen.queryByRole('link', { name: 'Resume W-4 draft' }))).toBe(showAction);
  expect(Boolean(screen.queryByRole('button', { name: 'Discard draft' }))).toBe(w4Drafts && canSign);
});
