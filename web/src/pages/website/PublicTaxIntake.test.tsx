// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, within } from '@testing-library/react';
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
    expect(within(screen.getByRole('banner')).getByText('Tax intake')).toBeTruthy();
    // No contact details to show: no empty Contact heading in the footer.
    expect(screen.queryByRole('heading', { name: 'Contact' })).toBeNull();
    expect(screen.queryByRole('navigation')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Open menu' })).toBeNull();
    expect(document.head.querySelector('meta[name="robots"]')?.getAttribute('content')).toBe('noindex, nofollow');
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('gives plain guidance with no dangling colon or mid-sentence capital when the API is down and the office has no phone or email', async () => {
    vi.stubGlobal('requestAnimationFrame', (callback: FrameRequestCallback) => { callback(0); return 0; });
    vi.spyOn(globalThis, 'fetch').mockRejectedValue(new TypeError('Failed to fetch'));
    renderAt('/intake');
    fireEvent.change(screen.getByLabelText(/^First name/), { target: { value: 'Dana' } });
    fireEvent.change(screen.getByLabelText(/^Last name/), { target: { value: 'Synthetic' } });
    fireEvent.change(screen.getByLabelText(/^Email/), { target: { value: 'dana@example.test' } });
    for (let step = 0; step < 3; step += 1) fireEvent.click(screen.getByRole('button', { name: /Continue/ }));
    expect(screen.getByText(/^The tax office uses these answers/)).toBeTruthy();
    fireEvent.click(screen.getByRole('checkbox', { name: /I understand how my answers are used/ }));
    fireEvent.click(screen.getByRole('button', { name: 'Send my answers' }));

    const alert = await screen.findByRole('alert');
    expect(alert.textContent).toContain('Your answers are still here, so you can try again in a moment, or contact the tax office directly.');
    expect(alert.textContent).not.toMatch(/:\s*$/);
    expect(alert.textContent).not.toContain('Your tax office');
    vi.unstubAllGlobals();
  });

  it('renders a bundled library logo on the intake entry point', () => {
    const data = DEMO_SITES.accounting_tax_firm;
    const script = document.createElement('script');
    script.type = 'application/json';
    script.id = 'tenant-site-data';
    const src = '/assets/media/abcdef1234567890.webp';
    script.textContent = JSON.stringify({
      ...data,
      site: { ...data.site, branding: { ...data.site.branding, logo_media_asset_id: 7 } },
      media: [{ id: 7, kind: 'photo', src, refs: [] }],
    });
    document.body.appendChild(script);
    renderAt('/intake');
    expect(screen.getByRole('banner').querySelector('img')?.getAttribute('src')).toBe(src);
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
