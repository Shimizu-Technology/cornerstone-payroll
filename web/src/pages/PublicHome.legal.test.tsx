// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';

const authState = { isAuthenticated: false, isLoading: false };

vi.mock('@/contexts/AuthContext', () => ({
  useAuth: () => authState,
}));

afterEach(() => {
  cleanup();
  authState.isAuthenticated = false;
  authState.isLoading = false;
});

describe('PublicHome', () => {
  it('links to the privacy policy and terms from the home page', async () => {
    const { PublicHome } = await import('./PublicHome');
    render(<MemoryRouter><PublicHome /></MemoryRouter>);

    const legalNav = screen.getByRole('navigation', { name: 'Legal' });
    expect(within(legalNav).getByRole('link', { name: 'Privacy Policy' }).getAttribute('href')).toBe('/privacy');
    expect(within(legalNav).getByRole('link', { name: 'Terms of Service' }).getAttribute('href')).toBe('/terms');
  });

  it('switches header and hero actions across signed-out, loading, and authenticated states', async () => {
    const { PublicHome } = await import('./PublicHome');

    const { rerender } = render(<MemoryRouter><PublicHome /></MemoryRouter>);
    expect(screen.getByRole('link', { name: 'Sign In' }).getAttribute('href')).toBe('/login');
    expect(screen.getByRole('link', { name: 'Sign in to the portal' }).getAttribute('href')).toBe('/login');

    authState.isLoading = true;
    rerender(<MemoryRouter><PublicHome /></MemoryRouter>);
    expect(screen.getByText('Checking access')).toBeTruthy();

    authState.isLoading = false;
    authState.isAuthenticated = true;
    rerender(<MemoryRouter><PublicHome /></MemoryRouter>);
    const openLinks = screen.getAllByRole('link', { name: 'Open App' });
    expect(openLinks.length).toBeGreaterThanOrEqual(2);
    for (const link of openLinks) {
      expect(link.getAttribute('href')).toBe('/app');
    }
  });

  it('switches client portal workflow tabs and labels demo screenshots as fictional', async () => {
    const { PublicHome } = await import('./PublicHome');
    render(<MemoryRouter><PublicHome /></MemoryRouter>);

    const tablist = screen.getByRole('tablist', { name: 'Client portal workflows' });
    const filesTab = within(tablist).getByRole('tab', { name: /Send hours & files/i });
    const approveTab = within(tablist).getByRole('tab', { name: /Review & approve/i });
    const employeesTab = within(tablist).getByRole('tab', { name: /Employees & Pay setup/i });

    expect(filesTab.getAttribute('aria-selected')).toBe('true');
    expect(screen.getByRole('tabpanel').textContent).toContain('Revel POS report');

    fireEvent.click(approveTab);
    expect(approveTab.getAttribute('aria-selected')).toBe('true');
    expect(screen.getByRole('tabpanel').textContent).toContain('Check the numbers and approve payroll in one place.');

    fireEvent.keyDown(approveTab, { key: 'ArrowRight' });
    expect(employeesTab.getAttribute('aria-selected')).toBe('true');
    expect(screen.getByRole('tabpanel').textContent).toContain('Pay setup checklist');

    const demoLabels = screen.getAllByText('Demo data · all names fictional');
    expect(demoLabels.length).toBeGreaterThanOrEqual(3);
  });

  it('uses verified shimizu-technology.com addresses and avoids unbacked product claims', async () => {
    const { PublicHome } = await import('./PublicHome');
    const { container } = render(<MemoryRouter><PublicHome /></MemoryRouter>);

    expect(screen.getByRole('link', { name: 'hello@shimizu-technology.com' }).getAttribute('href')).toBe(
      'mailto:hello@shimizu-technology.com',
    );
    expect(screen.getByRole('link', { name: 'support@shimizu-technology.com' }).getAttribute('href')).toBe(
      'mailto:support@shimizu-technology.com',
    );
    expect(screen.getByRole('link', { name: 'cornerstone-accounting.tax' }).getAttribute('href')).toBe(
      'https://cornerstone-accounting.tax',
    );
    expect(screen.getByRole('link', { name: '671-482-8671' }).getAttribute('href')).toBe('tel:6714828671');
    expect(screen.getByRole('link', { name: '671-483-0219' }).getAttribute('href')).toBe('tel:6714830219');

    const text = container.textContent ?? '';
    expect(text).toContain('Federal Form 941');
    expect(text).toContain('W-2GU');
    expect(text).toContain('Form 500');
    expect(text).toContain('1099s');
    expect(text).not.toMatch(/shimizutechnology\.com/i);
    expect(text).not.toMatch(/shimizutechnology@gmail\.com/i);
    expect(text).not.toMatch(/941-GU/i);
    expect(text).not.toMatch(/time clock|direct deposit|\bACH\b|benefits admin|electronic-only W-2/i);
  });
});
