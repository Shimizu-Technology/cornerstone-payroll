// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeSettings } from './TaxPracticeSettings';

const mocks = vi.hoisted(() => ({
  api: { getSettings: vi.fn(), updateSettings: vi.fn(), listNotifications: vi.fn(), createNotification: vi.fn(), markNotificationRead: vi.fn(), dismissNotification: vi.fn(), createFrontDeskCode: vi.fn() },
}));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.api }));
vi.mock('@/components/tax/TaxComplianceSettingsPanels', () => ({
  CompliancePolicyForm: () => <section><h2>Compliance policy</h2></section>,
  ComplianceTemplatesPanel: () => { throw new Error('Broken templates panel'); },
}));

beforeEach(() => {
  vi.resetAllMocks();
  mocks.api.getSettings.mockResolvedValue({
    saved: true, transmittal_prefix: 'TR', firm_name: 'Example Firm', firm_address: null, firm_phone: null, firm_email: null,
    pdf_footer_text: null, transmittal_instructions: null, payment_instructions: null, default_tax_year: 2026,
    notify_on_transmittal_sent: false, notify_on_transmittal_acknowledged: false,
  });
  mocks.api.listNotifications.mockResolvedValue({ items: [], page: 1, perPage: 50, total: 0 });
});
afterEach(cleanup);

describe('Tax Practice settings', () => {
  it('keeps the other sections usable when one section fails to draw', async () => {
    const consoleError = vi.spyOn(console, 'error').mockImplementation(() => undefined);
    try {
      render(<TaxPracticeSettings />);
      expect(await screen.findByRole('heading', { name: 'Transmittals, PDFs and bills' })).toBeTruthy();
      expect(screen.getByRole('heading', { name: 'Compliance policy' })).toBeTruthy();
      expect(screen.getByRole('heading', { name: /Notifications/ })).toBeTruthy();
      expect(screen.getAllByRole('heading', { name: 'This section ran into a problem. Nothing was lost.' })).toHaveLength(1);
    } finally {
      consoleError.mockRestore();
    }
  });

  it('makes a front-desk tablet code and shows it once, with its expiry and a copy button (#1531)', async () => {
    mocks.api.createFrontDeskCode.mockResolvedValue({ code: 'tablet-code--sig', expires_at: '2027-12-22T00:00:00Z' });
    render(<TaxPracticeSettings />);

    expect(await screen.findByRole('heading', { name: 'Front-desk tablet' })).toBeTruthy();
    expect(screen.getByText(/public limit of 30 forms an hour/)).toBeTruthy();
    fireEvent.click(screen.getByRole('button', { name: 'Make a tablet code' }));

    expect(((await screen.findByLabelText('Tablet code')) as HTMLInputElement).value).toBe('tablet-code--sig');
    expect(screen.getByText(/won’t be shown again, and it works until Dec 22, 2027/)).toBeTruthy();
    expect(screen.getByRole('button', { name: 'Copy code' })).toBeTruthy();
    expect(mocks.api.createFrontDeskCode).toHaveBeenCalledTimes(1);
  });

  it('says so when the code can’t be made', async () => {
    mocks.api.createFrontDeskCode.mockRejectedValue(new Error('offline'));
    render(<TaxPracticeSettings />);

    fireEvent.click(await screen.findByRole('button', { name: 'Make a tablet code' }));
    expect(await screen.findByRole('alert')).toBeTruthy();
    expect(screen.queryByLabelText('Tablet code')).toBeNull();
  });
});
