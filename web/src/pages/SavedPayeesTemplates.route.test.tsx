// @vitest-environment jsdom
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { CapabilityRoute } from '@/components/routing/CapabilityRoute';
import { SavedPayeesTemplates } from './SavedPayeesTemplates';

const mocks = vi.hoisted(() => ({
  companyLoading: false,
  hasCompany: true,
  payeesList: vi.fn(),
  templatesList: vi.fn(),
}));

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => ({ isLoading: false, user: { id: 4, role: 'accountant' }, hasCapability: (capability: string) => capability === 'payroll_operations' }),
}));
vi.mock('@/contexts/CompanyContext', () => ({
  useCompany: () => ({
    activeCompany: mocks.hasCompany ? { id: 6, name: 'Example Client', client_capabilities: [] } : null,
    activeCompanyId: mocks.hasCompany ? 6 : null,
    loading: mocks.companyLoading,
  }),
}));
vi.mock('@/services/check-payees', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/services/check-payees')>()),
  checkPayeesApi: { list: mocks.payeesList },
  checkPaymentTemplatesApi: { list: mocks.templatesList },
}));
vi.mock('@/components/layout/Header', () => ({ Header: ({ title }: { title: string }) => <h1>{title}</h1> }));

const ROUTE_ELEMENT = '<CapabilityRoute capability="payroll_operations" requireCompany><SavedPayeesTemplates /></CapabilityRoute>';

function renderRoute() {
  return render(
    <MemoryRouter initialEntries={['/checks-payments/saved-payees']}>
      <Routes>
        <Route path="/checks-payments/saved-payees" element={<CapabilityRoute capability="payroll_operations" requireCompany><SavedPayeesTemplates /></CapabilityRoute>} />
        <Route path="/app" element={<p>Redirected to dashboard</p>} />
      </Routes>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.clearAllMocks();
  mocks.companyLoading = false;
  mocks.hasCompany = true;
  mocks.payeesList.mockReturnValue(new Promise(() => {}));
  mocks.templatesList.mockReturnValue(new Promise(() => {}));
});
afterEach(cleanup);

describe('/checks-payments/saved-payees route', () => {
  it('requires a confirmed client in App.tsx, as the catch-up route does', () => {
    const appSource = readFileSync(path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'App.tsx'), 'utf8');
    const routeLine = appSource.split('\n').find((line) => line.includes('<Route path="checks-payments/saved-payees"'));
    expect(routeLine).toBeDefined();
    expect(routeLine).toContain(ROUTE_ELEMENT);
  });

  it('shows the no-client state, not the page, when company discovery failed with no stored client', () => {
    mocks.hasCompany = false;
    renderRoute();
    expect(screen.getByText('Redirected to dashboard')).toBeTruthy();
    expect(screen.queryByRole('heading', { name: 'Saved payees & templates' })).toBeNull();
    // No request goes out, so the server never falls back to a default client.
    expect(mocks.payeesList).not.toHaveBeenCalled();
    expect(mocks.templatesList).not.toHaveBeenCalled();
  });

  it('waits for company discovery before mounting the page', () => {
    mocks.companyLoading = true;
    renderRoute();
    expect(screen.getByText('Loading workspace')).toBeTruthy();
    expect(mocks.payeesList).not.toHaveBeenCalled();
  });

  it('opens the page once a client is confirmed', () => {
    renderRoute();
    expect(screen.getByRole('heading', { name: 'Saved payees & templates' })).toBeTruthy();
    expect(mocks.payeesList).toHaveBeenCalledTimes(1);
  });
});
