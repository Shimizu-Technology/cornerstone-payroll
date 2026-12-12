// @vitest-environment jsdom
import { cleanup, render, screen, within } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { DEMO_SITES } from '@/website/demo-sites';
import { PublicTaxIntake } from './PublicTaxIntake';

function renderAt(path: string) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <Routes><Route path="/intake/*" element={<PublicTaxIntake />} /><Route path="/intake" element={<PublicTaxIntake />} /></Routes>
    </MemoryRouter>,
  );
}

describe('standalone public intake at a site root (#991)', () => {
  afterEach(() => {
    cleanup();
    document.getElementById('tenant-site-data')?.remove();
    vi.restoreAllMocks();
  });

  it('shows Personal Tax Intake under a plain, unindexed header without the firm’s site data, and calls no API', () => {
    const fetchMock = vi.spyOn(globalThis, 'fetch');
    renderAt('/intake');
    expect(screen.getByRole('heading', { level: 1, name: 'Personal tax intake' })).toBeTruthy();
    expect(within(screen.getByRole('banner')).getByText('Your tax office')).toBeTruthy();
    expect(screen.queryByRole('navigation')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Open menu' })).toBeNull();
    expect(document.head.querySelector('meta[name="robots"]')?.getAttribute('content')).toBe('noindex, nofollow');
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('uses the published site’s name and pages, and serves the Business Tax Inquiry', () => {
    const script = document.createElement('script');
    script.type = 'application/json';
    script.id = 'tenant-site-data';
    script.textContent = JSON.stringify(DEMO_SITES.accounting_tax_firm);
    document.body.appendChild(script);

    renderAt('/intake/business');
    expect(screen.getByRole('heading', { level: 1, name: 'Business tax inquiry' })).toBeTruthy();
    expect(screen.getAllByText('Harbor Point Tax & Accounting').length).toBeGreaterThan(0);
    expect(screen.getByText(/Please don't include Social Security numbers, EINs, or bank account numbers/)).toBeTruthy();
  });
});
