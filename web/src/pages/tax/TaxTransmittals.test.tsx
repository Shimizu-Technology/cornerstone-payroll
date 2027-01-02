// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { Link, MemoryRouter, Route, Routes } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxPracticeSettings as Settings, TransmittalDetail } from '@/services/tax-practice-work';
import { TaxPracticeSettings } from './TaxPracticeSettings';
import { TaxTransmittalDetail } from './TaxTransmittalDetail';
import { TaxTransmittals } from './TaxTransmittals';

const mocks = vi.hoisted(() => ({
  api: {
    listTransmittals: vi.fn(), getTransmittal: vi.fn(), createTransmittal: vi.fn(), updateTransmittal: vi.fn(), deleteTransmittal: vi.fn(),
    transitionTransmittal: vi.fn(), downloadTransmittalPdf: vi.fn(), getSettings: vi.fn(), updateSettings: vi.fn(), listNotifications: vi.fn(),
    markNotificationRead: vi.fn(), dismissNotification: vi.fn(), createNotification: vi.fn(),
    listComplianceTemplates: vi.fn(), createComplianceTemplate: vi.fn(), updateComplianceTemplate: vi.fn(),
    publishComplianceTemplate: vi.fn(), deleteComplianceTemplate: vi.fn(),
  },
  practice: { listClients: vi.fn(), listClientReturns: vi.fn(), getClient: vi.fn() },
  printBlob: vi.fn(),
  saveBlob: vi.fn(),
}));
vi.mock('@/services/tax-practice-work', () => ({ taxWorkApi: mocks.api }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks.practice }));
vi.mock('@/lib/save-blob', () => ({ saveBlob: mocks.saveBlob }));
vi.mock('@/lib/print-blob', () => ({ printBlob: mocks.printBlob }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: true, user_id: 3, grant_id: 4, tax_role: 'admin' as const };
const client = {
  id: 12, client_type: 'business', display_name: 'Example Trading LLC', first_name: null, last_name: null, business_name: 'Example Trading LLC',
  email: null, phone: null, filing_status: null, system_kind: null, internal: false, archived: false, archived_at: null,
  created_at: '2026-12-01T00:00:00Z', updated_at: '2026-12-01T00:00:00Z',
};

const transmittal = (overrides: Partial<TransmittalDetail> = {}): TransmittalDetail => ({
  id: 9, transmittal_number: 'TR-2026-0001', status: 'draft', tax_client_id: 12, client_display_name: 'Example Trading LLC', tax_return_id: 72,
  tax_return: { id: 72, tax_year: 2026, return_type: 'business', form_type: '1120' }, transmittal_date: '2026-12-08', item_count: 1,
  items_total_cents: 0, recipient_name: 'Example Owner', sent_at: null, acknowledged_at: null, created_by: { id: 3, name: 'Example Preparer' },
  editable: true, created_at: '2026-12-08T00:00:00Z', updated_at: '2026-12-08T00:00:00Z',
  items: [{ kind: 'tax_form', title: '2026 Form 1120 (signed copy)', quantity: 1 }], notes: null, recipient_email: null, ...overrides,
});

function NextLink() {
  return <Link to="/tax/transmittals/10">Open TR-2026-0002</Link>;
}

function renderAt(path: string) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={context}>
        <Routes>
          <Route path="/tax/transmittals" element={<TaxTransmittals />} />
          <Route path="/tax/transmittals/:transmittalId" element={<TaxTransmittalDetail />} />
          <Route path="/tax/settings" element={<TaxPracticeSettings />} />
        </Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

beforeEach(() => {
  vi.resetAllMocks();
  sessionStorage.clear();
  mocks.api.listTransmittals.mockResolvedValue({ items: [transmittal()], page: 1, perPage: 50, total: 1 });
  mocks.api.getTransmittal.mockResolvedValue(transmittal());
  mocks.practice.listClients.mockResolvedValue({ items: [client], page: 1, perPage: 8, total: 1 });
  mocks.practice.listClientReturns.mockResolvedValue({ returns: [{ id: 72, tax_year: 2026, return_type: 'business', form_type: '1120' }], meta: { total: 1 } });
  mocks.practice.getClient.mockRejectedValue(new ApiError('Not Found', 404, undefined, {}));
});
afterEach(cleanup);

describe('Tax transmittals', () => {
  it('uses the letter subject without a Form prefix on the transmittal', async () => {
    mocks.api.getTransmittal.mockResolvedValue(transmittal({
      tax_return: { id: 72, tax_year: 2026, return_type: 'notice', form_type: 'Benefit statement' },
    }));
    renderAt('/tax/transmittals/9');
    expect(await screen.findByRole('link', { name: '2026 Notice response · Benefit statement' })).toBeTruthy();
  });

  it('creates a numbered draft for a client and its return, then opens it', async () => {
    mocks.api.createTransmittal.mockResolvedValue(transmittal());
    renderAt('/tax/transmittals');
    await userEvent.click(await screen.findByRole('button', { name: 'New transmittal' }));
    const dialog = screen.getByRole('dialog', { name: 'New transmittal' });
    await userEvent.click(within(dialog).getByRole('searchbox', { name: 'Client' }));
    await userEvent.click(await within(dialog).findByRole('button', { name: 'Example Trading LLC' }));
    await userEvent.selectOptions(await within(dialog).findByLabelText('Return (optional)'), '72');
    await userEvent.type(within(dialog).getByLabelText('Name'), '2026 Form 1120 (signed copy)');
    await userEvent.type(within(dialog).getByLabelText('Amount ($, optional)'), '12.5');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Create draft' }));
    await waitFor(() => expect(mocks.api.createTransmittal).toHaveBeenCalledWith(expect.objectContaining({
      tax_client_id: 12, tax_return_id: 72, items: [{ kind: 'document', title: '2026 Form 1120 (signed copy)', quantity: 1, amount_cents: 1250 }],
    })));
    expect(await screen.findByRole('heading', { name: 'TR-2026-0001' })).toBeTruthy();
    expect(screen.getByText(/Draft created/)).toBeTruthy();
    expect(sessionStorage.getItem('tax-practice:3:1:new-transmittal-draft')).toBeNull();
  });

  it('marks a draft sent, locks its editing, and downloads the PDF as a file', async () => {
    mocks.api.transitionTransmittal.mockResolvedValue({ transmittal: transmittal({ status: 'sent', editable: false, sent_at: '2026-12-08T01:00:00Z' }), previous_status: 'draft' });
    mocks.api.downloadTransmittalPdf.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'TR-2026-0001.pdf' });
    renderAt('/tax/transmittals/9');
    expect(await screen.findByRole('link', { name: '2026 Business · Form 1120' })).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Mark as sent' }));
    await userEvent.click(within(screen.getByRole('dialog', { name: 'Mark TR-2026-0001 as sent?' })).getByRole('button', { name: 'Mark as sent' }));
    await waitFor(() => expect(mocks.api.transitionTransmittal).toHaveBeenCalledWith(9, 'sent'));
    expect(await screen.findByText(/is marked sent. Its contents are now locked/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: 'Edit' })).toBeNull();
    expect(screen.getByRole('button', { name: 'Mark as acknowledged' })).toBeTruthy();

    await userEvent.click(screen.getByRole('button', { name: 'Download PDF' }));
    await waitFor(() => expect(mocks.saveBlob).toHaveBeenCalledWith(expect.any(Blob), 'TR-2026-0001.pdf'));
  });

  it('prints the transmittal PDF without a link in the page', async () => {
    mocks.api.downloadTransmittalPdf.mockResolvedValue({ blob: new Blob(['%PDF']), filename: 'TR-2026-0001.pdf' });
    renderAt('/tax/transmittals/9');
    const print = await screen.findByRole('button', { name: 'Print' });
    expect(screen.getByRole('button', { name: 'Download PDF' })).toBeTruthy();
    await userEvent.click(print);
    await waitFor(() => expect(mocks.printBlob).toHaveBeenCalledWith(expect.any(Blob)));
    expect(mocks.saveBlob).not.toHaveBeenCalled();
  });

  it('opens on Open (drafts and sent), with Acknowledged and All one tap away', async () => {
    renderAt('/tax/transmittals');
    await screen.findByRole('link', { name: 'TR-2026-0001' });
    expect(mocks.api.listTransmittals).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'open' }), expect.anything());
    expect(screen.getByRole('button', { name: 'Open' }).getAttribute('aria-pressed')).toBe('true');
    expect(screen.getByRole('group', { name: 'Which transmittals' }).className).toContain('flex-nowrap');
    await userEvent.click(screen.getByRole('button', { name: 'Acknowledged' }));
    await waitFor(() => expect(mocks.api.listTransmittals).toHaveBeenLastCalledWith(expect.objectContaining({ status: 'acknowledged' }), expect.anything()));
    await userEvent.click(screen.getByRole('button', { name: 'All' }));
    await waitFor(() => expect(mocks.api.listTransmittals).toHaveBeenLastCalledWith(expect.objectContaining({ status: undefined }), expect.anything()));
  });

  it('opens New transmittal with the client and return already chosen from ?new=1&client=&return=', async () => {
    mocks.api.listTransmittals.mockResolvedValue({ items: [], page: 1, perPage: 50, total: 0 });
    mocks.practice.getClient.mockResolvedValue({ ...client, id: 12 });
    renderAt('/tax/transmittals?new=1&client=12&return=72');
    const dialog = await screen.findByRole('dialog', { name: 'New transmittal' });
    expect(await within(dialog).findByText('Example Trading LLC')).toBeTruthy();
    await waitFor(() => expect((within(dialog).getByLabelText('Return (optional)') as HTMLSelectElement).value).toBe('72'));
    expect(mocks.practice.getClient).toHaveBeenCalledWith(12, expect.anything());
  });

  it('explains why a draft without items can’t be sent', async () => {
    mocks.api.transitionTransmittal.mockRejectedValue(new ApiError('Validation failed', 422, undefined, { code: 'invalid_status_transition', errors: ['Items must list at least one item'] }));
    renderAt('/tax/transmittals/9');
    await userEvent.click(await screen.findByRole('button', { name: 'Mark as sent' }));
    const dialog = screen.getByRole('dialog', { name: 'Mark TR-2026-0001 as sent?' });
    await userEvent.click(within(dialog).getByRole('button', { name: 'Mark as sent' }));
    expect(await within(dialog).findByText(/Add at least one item before marking it sent/)).toBeTruthy();
  });

  it('keeps Mark as sent off a draft with no items and says to add one', async () => {
    mocks.api.getTransmittal.mockResolvedValue(transmittal({ items: [], item_count: 0 }));
    renderAt('/tax/transmittals/9');
    const send = await screen.findByRole('button', { name: 'Mark as sent' }) as HTMLButtonElement;
    expect(send.disabled).toBe(true);
    expect(send.getAttribute('aria-describedby')).toBe('transmittal-send-hint');
    expect(screen.getByText('Add at least one item first.')).toBeTruthy();
    expect(screen.getByText('No items yet. Add at least one before marking it sent.')).toBeTruthy();
  });

  it('never restores another client’s saved draft when starting one for a client with no transmittals yet', async () => {
    sessionStorage.setItem('tax-practice:3:1:new-transmittal-draft', JSON.stringify({ tax_client_id: 12, client_name: 'Example Trading LLC', recipient_name: 'Other client recipient' }));
    mocks.api.listTransmittals.mockResolvedValue({ items: [], page: 1, perPage: 50, total: 0 });
    renderAt('/tax/transmittals?client=44');
    await screen.findByText(/No transmittals/i);
    await userEvent.click(screen.getByRole('button', { name: 'New transmittal' }));
    const dialog = screen.getByRole('dialog', { name: 'New transmittal' });
    expect(within(dialog).queryByText('Example Trading LLC')).toBeNull();
    expect(within(dialog).getByText('Chosen client')).toBeTruthy();
    expect((within(dialog).getByLabelText('Recipient (optional)') as HTMLInputElement).value).toBe('');
    await waitFor(() => expect(mocks.practice.listClientReturns).toHaveBeenCalledWith(44, expect.anything()));
  });

  it('clears the transmittal on screen while the next one loads', async () => {
    let finishNext: (value: TransmittalDetail) => void = () => undefined;
    mocks.api.getTransmittal
      .mockResolvedValueOnce(transmittal())
      .mockImplementationOnce(() => new Promise((resolve) => { finishNext = resolve; }));
    const view = render(
      <MemoryRouter initialEntries={['/tax/transmittals/9', '/tax/transmittals/10']} initialIndex={0}>
        <TaxPracticeContextProvider value={context}>
          <Routes>
            <Route path="/tax/transmittals/:transmittalId" element={<><TaxTransmittalDetail /><NextLink /></>} />
          </Routes>
        </TaxPracticeContextProvider>
      </MemoryRouter>,
    );
    expect(await screen.findByRole('heading', { name: 'TR-2026-0001' })).toBeTruthy();
    await userEvent.click(screen.getByRole('link', { name: 'Open TR-2026-0002' }));
    await waitFor(() => expect(mocks.api.getTransmittal).toHaveBeenLastCalledWith(10, expect.anything()));
    expect(screen.queryByRole('heading', { name: 'TR-2026-0001' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'Mark as sent' })).toBeNull();
    finishNext(transmittal({ id: 10, transmittal_number: 'TR-2026-0002' }));
    expect(await screen.findByRole('heading', { name: 'TR-2026-0002' })).toBeTruthy();
    view.unmount();
  });

  it('says transmittals aren’t available yet when the server doesn’t have them', async () => {
    mocks.api.listTransmittals.mockRejectedValue(new ApiError('Not Found', 404, undefined, {}));
    renderAt('/tax/transmittals');
    expect(await screen.findByRole('heading', { name: 'Transmittals aren’t available yet' })).toBeTruthy();
  });
});

describe('Tax Practice settings', () => {
  const settings: Settings = {
    transmittal_prefix: 'TR', firm_name: null, firm_address: null, firm_phone: null, firm_hours: null, firm_email: null, pdf_footer_text: null,
    transmittal_instructions: null, payment_instructions: null, default_tax_year: null, notify_on_transmittal_sent: false, notify_on_transmittal_acknowledged: false,
    hosting_region_policy: 'us_only', expected_storage_region: 'us-west-2', expected_backup_region: 'us-west-2',
    expected_scan_region: 'us-west-2', expected_database_region: 'aws-us-west-2', default_consent_expiry_days: 365,
    return_retention_years: 7, archive_retention_years: 7, consent_retention_years: 7, audit_log_retention_years: 7,
    intake_unconverted_retention_days: 90, intake_rejected_retention_days: 30, public_intake_abandon_hours: 48,
    backup_object_lock_days: 30, infected_file_policy: 'delete_immediately', contractor_notice_version: null,
    contractor_notice_acknowledged_at: null,
    runtime_regions: {
      policy: 'us_only', demo_exempt: true, status: 'exempt_demo', passed: true, mismatches: [],
      components: {
        storage: { env_var: 'TAX_STORAGE_REGION', actual: 'us-west-2', expected: 'us-west-2', classification: 'us', matches_expected: true },
        backup: { env_var: 'TAX_BACKUP_S3_REGION', actual: 'us-west-2', expected: 'us-west-2', classification: 'us', matches_expected: true },
        scan: { env_var: 'UPLOAD_SCAN_REGION', actual: 'us-west-2', expected: 'us-west-2', classification: 'us', matches_expected: true },
        database: { env_var: 'TAX_DATABASE_REGION', actual: null, expected: 'aws-us-west-2', classification: 'unset', matches_expected: null },
        compute: { env_var: 'RENDER_REGION', actual: null, expected: null, classification: 'unset', matches_expected: null },
      },
    },
    firm_display_name: 'Example Firm', saved: false, number_format: 'TR-YYYY-NNNN', updated_at: null,
  };

  const builtinTemplate = {
    id: null, source: 'builtin_default' as const, template_key: 'payroll_entity_link' as const, consent_kind: 'use' as const,
    version: '2026.12.1', status: 'active' as const, title: 'Consent to Use of Tax Return Information — Payroll & Tax Account Linking',
    body_text: 'Federal law requires this consent form be provided to you.',
    body_sha256: 'a'.repeat(64), default_expiry_days: 365, change_note: null, supersedes_id: null,
    effective_at: null, superseded_at: null, created_by_id: null, published_by_id: null, created_at: null, updated_at: null,
  };

  beforeEach(() => {
    mocks.api.getSettings.mockResolvedValue(settings);
    mocks.api.listNotifications.mockResolvedValue({ items: [], page: 1, perPage: 50, total: 0 });
    mocks.api.listComplianceTemplates.mockResolvedValue({
      effective_templates: [builtinTemplate],
      templates: [],
      template_keys: ['payroll_entity_link'],
    });
  });

  it('refuses a bad prefix before sending, then saves the firm’s numbering and PDF details', async () => {
    mocks.api.updateSettings.mockResolvedValue({ ...settings, transmittal_prefix: 'CT', saved: true, number_format: 'CT-YYYY-NNNN' });
    renderAt('/tax/settings');
    const prefix = await screen.findByLabelText('Number prefix');
    await userEvent.clear(prefix);
    await userEvent.type(prefix, '9X');
    await userEvent.click(screen.getByRole('button', { name: 'Save settings' }));
    expect(screen.getByText(/must be 1 to 10 capital letters or digits, starting with a letter/)).toBeTruthy();
    expect(mocks.api.updateSettings).not.toHaveBeenCalled();
    await userEvent.clear(prefix);
    await userEvent.type(prefix, 'ct');
    expect(screen.getByText(/New transmittals are numbered CT-YYYY-NNNN/)).toBeTruthy();
    await userEvent.click(screen.getByRole('checkbox', { name: /marked sent/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Save settings' }));
    await waitFor(() => expect(mocks.api.updateSettings).toHaveBeenCalledWith(expect.objectContaining({ transmittal_prefix: 'CT', notify_on_transmittal_sent: true })));
    expect(await screen.findByText('Settings saved.')).toBeTruthy();
  });

  it('saves compliance retention/region settings and creates/publishes a compliance template draft with linter feedback', async () => {
    mocks.api.updateSettings.mockResolvedValue({ ...settings, return_retention_years: 8, saved: true });
    const draft = { ...builtinTemplate, id: 55, source: 'organization' as const, version: '2026.12.2', status: 'draft' as const };
    mocks.api.createComplianceTemplate.mockResolvedValue(draft);
    mocks.api.listComplianceTemplates
      .mockResolvedValueOnce({ effective_templates: [builtinTemplate], templates: [], template_keys: ['payroll_entity_link'] })
      .mockResolvedValueOnce({ effective_templates: [builtinTemplate], templates: [draft], template_keys: ['payroll_entity_link'] })
      .mockResolvedValueOnce({
        effective_templates: [{ ...draft, status: 'active' as const, change_note: 'Counsel update' }],
        templates: [{ ...draft, status: 'active' as const, change_note: 'Counsel update' }],
        template_keys: ['payroll_entity_link'],
      });
    mocks.api.publishComplianceTemplate
      .mockRejectedValueOnce(new ApiError('Validation failed', 422, undefined, {
        code: 'tax_compliance_template_invalid',
        errors: ['Body text must include the verbatim Rev. Proc. 2013-14 §5.04(1)(d) TIGTA notice'],
      }))
      .mockResolvedValueOnce({ ...draft, status: 'active' as const, change_note: 'Counsel update' });

    renderAt('/tax/settings');
    const retentionInput = await screen.findByLabelText('Return retention (years)');
    await userEvent.clear(retentionInput);
    await userEvent.type(retentionInput, '8');
    await userEvent.click(screen.getByRole('button', { name: 'Save compliance settings' }));
    await waitFor(() => expect(mocks.api.updateSettings).toHaveBeenCalledWith(expect.objectContaining({ return_retention_years: 8 })));
    expect(await screen.findByText('Compliance settings saved.')).toBeTruthy();

    await userEvent.click(await screen.findByRole('button', { name: 'New draft version' }));
    const createDialog = screen.getByRole('dialog', { name: 'Create compliance template draft' });
    await userEvent.click(within(createDialog).getByRole('button', { name: 'Create draft' }));
    await waitFor(() => expect(mocks.api.createComplianceTemplate).toHaveBeenCalledWith(expect.objectContaining({
      template_key: 'payroll_entity_link',
      version: '2026.12.2',
    })));

    await userEvent.click(await screen.findByRole('button', { name: 'Publish' }));
    const publishDialog = screen.getByRole('dialog', { name: 'Publish version 2026.12.2?' });
    await userEvent.type(within(publishDialog).getByLabelText('Change note'), 'Counsel update');
    await userEvent.click(within(publishDialog).getByRole('button', { name: 'Publish version' }));
    expect(await within(publishDialog).findByText(/TIGTA notice/)).toBeTruthy();

    await userEvent.click(within(publishDialog).getByRole('button', { name: 'Publish version' }));
    expect(await screen.findByText('Version 2026.12.2 is now active.')).toBeTruthy();
  });
});
