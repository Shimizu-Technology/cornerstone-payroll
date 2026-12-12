// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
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

  it('uses contact-style prospect CTAs with only the masked employee app phone image', async () => {
    const { PublicHome } = await import('./PublicHome');
    const { container } = render(<MemoryRouter><PublicHome /></MemoryRouter>);

    expect(screen.getByRole('link', { name: 'Ask about payroll for your business' }).getAttribute('href')).toBe(
      '#contact',
    );
    expect(screen.getByRole('link', { name: 'Payroll service inquiries' }).getAttribute('href')).toBe(
      'https://cornerstone-accounting.tax',
    );
    expect(screen.getByRole('link', { name: 'Platform questions' }).getAttribute('href')).toBe(
      'mailto:hello@shimizu-technology.com',
    );

    const images = container.querySelectorAll('img');
    expect(images.length).toBe(1);

    const clientPortalSection = container.querySelector('#client-portal');
    expect(clientPortalSection).not.toBeNull();
    expect(clientPortalSection!.querySelectorAll('img').length).toBe(0);

    const employeeSection = container.querySelector('#employee-app');
    expect(employeeSection).not.toBeNull();
    const employeeImages = employeeSection!.querySelectorAll('img');
    expect(employeeImages.length).toBe(1);

    const phoneImg = employeeImages[0];
    expect(phoneImg.getAttribute('loading')).toBe('lazy');
    expect(phoneImg.getAttribute('width')).toBe('640');
    expect(phoneImg.getAttribute('height')).toBe('1336');
    expect(phoneImg.getAttribute('alt')).toContain('Demo data · all names fictional');

    expect(within(employeeSection as HTMLElement).getByText('Demo data · all names fictional')).toBeTruthy();
    expect(
      within(employeeSection as HTMLElement).getByText(
        /Employees see their pay on their phone, amounts hidden until tapped/i,
      ),
    ).toBeTruthy();

    expect(screen.queryByRole('tablist')).toBeNull();
    expect(screen.queryByText(/See how it works/i)).toBeNull();

    const text = container.textContent ?? '';
    expect(text).toContain('Employees do not sign in on this page.');
    expect(text).toContain(
      'Two-step sign-in is required for every account. After you sign in, you also enter a verification code.',
    );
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
    expect(text).not.toMatch(/rolling out/i);
    expect(text).not.toMatch(/shimizutechnology\.com/i);
    expect(text).not.toMatch(/shimizutechnology@gmail\.com/i);
    expect(text).not.toMatch(/941-GU/i);
    expect(text).not.toMatch(/time clock|direct deposit|\bACH\b|benefits admin|electronic-only W-2/i);
  });
});
