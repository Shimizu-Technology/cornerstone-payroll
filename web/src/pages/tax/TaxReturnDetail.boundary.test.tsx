// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import type { TaxReturnDetail as TaxReturnRecord } from '@/services/tax-practice';
import { TaxReturnDetail } from './TaxReturnDetail';

const mocks = vi.hoisted(() => ({
  api: { getReturn: vi.fn(), listWorkflowStages: vi.fn(), listStaffMembers: vi.fn(), listReturns: vi.fn() },
}));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ user: { id: 3, role: 'org_admin', organization_modules: [], capabilities: [] } }) }));
vi.mock('@/components/tax/TaxReturnHistory', () => ({
  TaxReturnHistory: () => { throw new Error('Unexpected history answer'); },
}));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'employee' as const };

beforeEach(() => {
  vi.resetAllMocks();
  vi.spyOn(console, 'error').mockImplementation(() => undefined);
  mocks.api.getReturn.mockResolvedValue({
    id: 71, tax_client_id: 5, client_display_name: 'Sample Taxpayer', tax_year: 2026, return_type: 'individual', form_type: '1040',
    jurisdiction: 'guam', priority: 'normal', due_on: '2027-04-15', stage: null, assigned_to: null, reviewed_by: null,
    income_sources: [], events: [], updated_at: '2026-12-02T00:00:00Z',
  } as unknown as TaxReturnRecord);
  mocks.api.listWorkflowStages.mockResolvedValue([]);
  mocks.api.listStaffMembers.mockResolvedValue([]);
});
afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

describe('Return page panel errors', () => {
  it('keeps the page, team strip and tabs when one panel fails, with a way to try again', async () => {
    render(
      <MemoryRouter initialEntries={['/tax/returns/71/history']}>
        <TaxPracticeContextProvider value={context}>
          <Routes><Route path="/tax/returns/:returnId/:tab?" element={<TaxReturnDetail />} /></Routes>
        </TaxPracticeContextProvider>
      </MemoryRouter>,
    );
    expect(await screen.findByText('This section ran into a problem. Nothing was lost.')).toBeTruthy();
    expect(screen.getByRole('navigation', { name: 'Return sections' })).toBeTruthy();
    expect(screen.getByTestId('return-team-strip')).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Try again' })).toBeTruthy();
  });
});
