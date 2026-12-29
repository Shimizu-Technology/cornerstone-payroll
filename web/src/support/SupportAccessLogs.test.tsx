// @vitest-environment jsdom

import { cleanup, render as rtlRender, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import type { ReactNode } from 'react';
import { afterEach, expect, it, vi } from 'vitest';
import { SupportAccessLogs } from './SupportAccessLogs';

const api = vi.hoisted(() => ({ get: vi.fn() }));
const auth = vi.hoisted(() => ({ isClientViewer: false }));
vi.mock('@/services/api', () => ({ default: api }));
vi.mock('@/contexts/AuthContext', () => ({ useAuth: () => ({ isClientViewer: auth.isClientViewer }) }));
const company = vi.hoisted(() => ({ current: { id: 3, name: 'Example Bakery' } as Record<string, unknown> }));
const support = vi.hoisted(() => ({ on: false }));
vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeCompanyId: 3, activeCompany: company.current, activeOrganizationName: 'Example Payroll Firm' }) }));
const portals = vi.hoisted(() => ({ on: true }));
vi.mock('@/hooks/useEntitlements', () => ({ useEntitlements: () => ({ permitsCompanyModule: (moduleKey: string) => portals.on || moduleKey !== 'company.portals_and_hr' }) }));
vi.mock('@/lib/support-session', async (importOriginal) => ({ ...(await importOriginal<object>()), useSupportSession: () => support.on }));
vi.mock('@/components/layout/Header', () => ({
  Header: ({ title, description }: { title: string; description?: ReactNode }) => <header><h1>{title}</h1><p>{description}</p></header>,
}));

const render = (ui: ReactNode) => rtlRender(<MemoryRouter>{ui}</MemoryRouter>);

afterEach(() => { cleanup(); vi.resetAllMocks(); auth.isClientViewer = false; support.on = false; portals.on = true; company.current = { id: 3, name: 'Example Bakery' }; });

it('tells a view-only person to ask their company’s manager, since they can’t send messages', async () => {
  auth.isClientViewer = true;
  api.get.mockResolvedValue({ events: [] });
  render(<SupportAccessLogs />);

  expect(screen.getByText('When Example Payroll Firm opens your portal to help you, each visit is listed here. This page doesn\'t add anyone. To give a coworker access, ask your company’s manager to contact Example Payroll Firm.')).toBeTruthy();
  expect(screen.queryByText(/in Messages/)).toBeNull();
  expect(screen.queryByRole('link', { name: 'Give a coworker access' })).toBeNull();
  await screen.findByText("Example Payroll Firm hasn't opened your portal yet.");
});

it('explains what the page is for when nobody has opened the portal', async () => {
  api.get.mockResolvedValue({ events: [] });
  render(<SupportAccessLogs />);

  expect(screen.getByRole('heading', { name: 'Visits from Example Payroll Firm' })).toBeTruthy();
  expect(screen.getByText('When Example Payroll Firm opens your portal to help you, each visit is listed here. This page doesn\'t add anyone.')).toBeTruthy();
  expect(screen.getByRole('link', { name: 'Give a coworker access' }).getAttribute('href')).toBe('/give-coworker-access');
  expect(screen.queryByText('Example Bakery')).toBeNull();
  expect(await screen.findByText("Example Payroll Firm hasn't opened your portal yet.")).toBeTruthy();
  expect(screen.getByText(/appears here with who opened it and when\. These visits are view-only/)).toBeTruthy();
});

it('lists each visit', async () => {
  api.get.mockResolvedValue({ events: [{ id: '1', description: 'Sample Staff viewed as Sample Manager', viewed_at: '2026-11-20T01:00:00Z' }] });
  render(<SupportAccessLogs />);

  expect(await screen.findByText('Sample Staff viewed as Sample Manager')).toBeTruthy();
  expect(screen.queryByText(/hasn't opened your portal/)).toBeNull();
});

it('links Give a coworker access only where coworkerAccessBlock allows it', async () => {
  api.get.mockResolvedValue({ events: [] });
  company.current = { id: 3, name: 'Example Bakery', practice_portal: true };
  render(<SupportAccessLogs />);
  expect(screen.getByText(/This page doesn't add anyone\. To give a coworker access, contact Example Payroll Firm\./)).toBeTruthy();
  expect(screen.queryByRole('link', { name: 'Give a coworker access' })).toBeNull();
  await screen.findByText("Example Payroll Firm hasn't opened your portal yet.");
  cleanup();

  company.current = { id: 3, name: 'Example Bakery' };
  support.on = true;
  render(<SupportAccessLogs />);
  expect(screen.queryByRole('link', { name: 'Give a coworker access' })).toBeNull();
  await screen.findByText("Example Payroll Firm hasn't opened your portal yet.");  cleanup();

  // The plan has no client portal messages: no link, and who to contact instead.
  support.on = false;
  portals.on = false;
  render(<SupportAccessLogs />);
  expect(screen.queryByRole('link', { name: 'Give a coworker access' })).toBeNull();
  expect(screen.getByText(/To give a coworker access, contact Example Payroll Firm\./)).toBeTruthy();
  await screen.findByText("Example Payroll Firm hasn't opened your portal yet.");
});
