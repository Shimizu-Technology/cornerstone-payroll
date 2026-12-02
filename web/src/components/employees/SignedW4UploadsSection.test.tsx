// @vitest-environment jsdom

import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { SignedFormUpload } from '@/services/signed-form-uploads';
import type { W4SummaryElection } from '@/services/w4-summary';
import { SignedW4UploadsSection } from './SignedW4UploadsSection';

const mocks = vi.hoisted(() => ({
  list: vi.fn(),
  uploadW4: vi.fn(),
  download: vi.fn(),
}));

vi.mock('@/services/signed-form-uploads', async (importOriginal) => {
  const actual = await importOriginal<typeof import('@/services/signed-form-uploads')>();
  return {
    ...actual,
    signedFormUploadsApi: {
      list: mocks.list,
      uploadW4: mocks.uploadW4,
      download: mocks.download,
    },
  };
});

const paperElection: W4SummaryElection = {
  id: 102,
  effective_on: '2026-02-01',
  in_effect_for_pay_date: true,
  used_by_payroll: false,
  status_for_pay_date: 'active',
  filing_status: 'single',
  w4_form_version: 2026,
  w4_signed_on: '2026-01-20',
  received_on: '2026-01-21',
  receipt_method: 'paper',
  w4_step2_multiple_jobs: false,
  w4_dependent_credit: 0,
  w4_step4a_other_income: 0,
  w4_step4b_deductions: 0,
  additional_withholding: 0,
  allowances: 0,
  source: 'paper',
  source_label: 'Paper W-4',
  created_at: '2026-01-21T02:00:00Z',
  entered_by_name: 'Dana Staff',
  approved_by_name: null,
  approved_at: null,
  approval_status: 'staff_recorded',
  approval_status_label: 'Entered by Cornerstone staff',
  exempt_claim: {
    claimed: false,
    exempt_year: null,
    renewal_year: null,
    renewal_due_on: null,
    renewal_status: 'none',
    notice: null,
  },
  completeness_hints: [],
};

const existingUpload: SignedFormUpload = {
  id: 501,
  form_kind: 'w4',
  employee_id: 2,
  employee_w4_election_id: 102,
  employee_i9_record_id: null,
  replaces_upload_id: null,
  replaced_by_upload_id: null,
  received_on: '2026-01-21',
  form_year: 2026,
  legibility_confirmed_at: '2026-01-21T03:00:00Z',
  original_filename: 'signed-w4-2026.pdf',
  content_type: 'application/pdf',
  byte_size: 4096,
  sha256: 'a'.repeat(64),
  scan_status: 'not_scanned',
  notes: 'Scanned at desk',
  uploaded_by_name: 'Dana Staff',
  election_effective_on: '2026-02-01',
  election_source: 'paper',
  linked_to_legacy_source: false,
  can_download: true,
  retention_guidance: 'Supplemental copy only. Keep the signed paper Form W-4.',
  created_at: '2026-01-21T03:00:00Z',
};

describe('SignedW4UploadsSection', () => {
  beforeEach(() => {
    mocks.list.mockReset();
    mocks.uploadW4.mockReset();
    mocks.download.mockReset();
  });

  afterEach(() => {
    cleanup();
  });

  it('requires legibility confirmation, shows paper-stays-the-record notice, and uploads a valid signed W-4 copy', async () => {
    mocks.list.mockResolvedValue({
      data: [],
      meta: {
        can_upload: true,
        can_download: true,
        paper_retention_notice: 'Supplemental copy only.',
      },
    });
    mocks.uploadW4.mockResolvedValue({ data: existingUpload });

    render(
      <SignedW4UploadsSection
        companyId={1}
        employeeId={2}
        audience="admin"
        guamToday="2026-06-15"
        elections={[paperElection]}
      />,
    );

    await screen.findByText(/No signed paper W-4 scan has been uploaded yet/i);
    expect(screen.getByText(/The employer must keep the original signed paper Form W-4/i)).toBeTruthy();

    const submitButton = screen.getByRole('button', { name: /Upload signed copy/i });
    expect((submitButton as HTMLButtonElement).disabled).toBe(true);

    const fileInput = screen.getByLabelText(/Signed W-4 scan or PDF/i);
    const pdfFile = new File(['%PDF-1.4 sample'], 'signed-w4-2026.pdf', { type: 'application/pdf' });
    fireEvent.change(fileInput, { target: { files: [pdfFile] } });

    // Still disabled until legibility confirmation is checked
    expect((submitButton as HTMLButtonElement).disabled).toBe(true);

    const checkbox = screen.getByRole('checkbox', { name: /complete and legible/i });
    fireEvent.click(checkbox);
    expect((submitButton as HTMLButtonElement).disabled).toBe(false);

    fireEvent.click(submitButton);

    await waitFor(() => {
      expect(mocks.uploadW4).toHaveBeenCalledWith(
        expect.objectContaining({
          employeeId: 2,
          audience: 'admin',
          companyId: 1,
          file: pdfFile,
          legibilityConfirmed: true,
          employeeW4ElectionId: 102,
          receivedOn: '2026-01-21',
        }),
      );
    });

    await screen.findByText(/Uploaded signed-w4-2026\.pdf/i);
    expect(screen.getByText('signed-w4-2026.pdf')).toBeTruthy();
  });

  const legacyElection: W4SummaryElection = {
    ...paperElection,
    id: 103,
    effective_on: '2025-03-01',
    received_on: null,
    receipt_method: null,
    source: 'client_direct',
    source_label: 'Client manager entry',
  };

  const uploadMeta = { can_upload: true, can_download: true, paper_retention_notice: 'Supplemental copy only.' };

  function renderSection(elections: W4SummaryElection[]) {
    return render(
      <SignedW4UploadsSection
        companyId={1}
        employeeId={2}
        audience="admin"
        guamToday="2026-06-15"
        elections={elections}
      />,
    );
  }

  function attachFileAndConfirm() {
    fireEvent.change(screen.getByLabelText(/Signed W-4 scan or PDF/i), {
      target: { files: [new File(['%PDF-1.4 sample'], 'legacy.pdf', { type: 'application/pdf' })] },
    });
    fireEvent.click(screen.getByRole('checkbox', { name: /complete and legible/i }));
  }

  it('lists W-4s entered without a paper scan in the picker, says how each was entered, and uploads to one', async () => {
    mocks.list.mockResolvedValue({ data: [], meta: uploadMeta });
    mocks.uploadW4.mockResolvedValue({ data: { ...existingUpload, employee_w4_election_id: 103, linked_to_legacy_source: true } });

    const notEmployeeFurnished: W4SummaryElection[] = (
      ['default_withholding', 'legacy_profile', 'quickbooks_history', 'system_exempt_lapse', 'agency_lock_in', 'agency_release'] as const
    ).map((source, index) => ({ ...paperElection, id: 200 + index, source, source_label: `Not furnished ${source}` }));

    renderSection([paperElection, legacyElection, ...notEmployeeFurnished]);

    const picker = await screen.findByLabelText(/Linked W-4 election/i);
    const labels = Array.from((picker as HTMLSelectElement).options).map((option) => option.textContent ?? '');
    expect(labels).toHaveLength(2);
    expect(labels[0]).not.toMatch(/without a paper scan/i);
    expect(labels[1]).toMatch(/Client manager entry/);
    expect(labels[1]).toMatch(/Entered without a paper scan \(client change\)/);
    expect(labels.join(' ')).not.toMatch(/before paper entry/i);

    fireEvent.change(picker, { target: { value: '103' } });
    expect(screen.getByText(/Entered without a paper scan \(client change\)\. The scan is attached/)).toBeTruthy();

    attachFileAndConfirm();
    fireEvent.change(screen.getByLabelText(/Date signed form received/i), { target: { value: '2026-02-10' } });
    fireEvent.click(screen.getByRole('button', { name: /Upload signed copy/i }));

    await waitFor(() => {
      expect(mocks.uploadW4).toHaveBeenCalledWith(
        expect.objectContaining({ employeeW4ElectionId: 103, receivedOn: '2026-02-10' }),
      );
    });
    await screen.findByText(/Uploaded signed-w4-2026\.pdf/i);
  });

  it.each<[W4SummaryElection['source'], string]>([
    ['staff', 'staff edit'],
    ['client_approved', 'client change'],
    ['employee_creation', 'new hire'],
  ])('words a %s election as entered without a paper scan (%s)', async (source, how) => {
    mocks.list.mockResolvedValue({ data: [], meta: uploadMeta });
    renderSection([{ ...legacyElection, source }]);

    const picker = await screen.findByLabelText(/Linked W-4 election/i);
    const label = (picker as HTMLSelectElement).options[0].textContent ?? '';
    expect(label).toContain(`Entered without a paper scan (${how})`);
  });

  it('leaves the receipt date blank for an election with no recorded date and does not submit until it is entered', async () => {
    mocks.list.mockResolvedValue({ data: [], meta: uploadMeta });
    mocks.uploadW4.mockResolvedValue({ data: existingUpload });

    renderSection([paperElection, legacyElection]);

    const dateInput = (await screen.findByLabelText(/Date signed form received/i)) as HTMLInputElement;
    expect(dateInput.value).toBe('2026-01-21');
    expect(screen.queryByText(/No receipt date is recorded/i)).toBeNull();

    fireEvent.change(screen.getByLabelText(/Linked W-4 election/i), { target: { value: '103' } });
    expect(dateInput.value).toBe('');
    expect(screen.getByText(/No receipt date is recorded for this W-4/i)).toBeTruthy();

    attachFileAndConfirm();
    fireEvent.click(screen.getByRole('button', { name: /Upload signed copy/i }));
    expect(mocks.uploadW4).not.toHaveBeenCalled();

    fireEvent.change(dateInput, { target: { value: '2026-02-10' } });
    fireEvent.click(screen.getByRole('button', { name: /Upload signed copy/i }));
    await waitFor(() => {
      expect(mocks.uploadW4).toHaveBeenCalledWith(expect.objectContaining({ receivedOn: '2026-02-10' }));
    });

    fireEvent.change(screen.getByLabelText(/Linked W-4 election/i), { target: { value: '102' } });
    expect(dateInput.value).toBe('2026-01-21');
  });

  it('starts blank when the first election has no recorded receipt date', async () => {
    mocks.list.mockResolvedValue({ data: [], meta: uploadMeta });

    renderSection([legacyElection, paperElection]);

    const dateInput = (await screen.findByLabelText(/Date signed form received/i)) as HTMLInputElement;
    expect(dateInput.value).toBe('');
    expect(screen.getByText(/No receipt date is recorded for this W-4/i)).toBeTruthy();

    attachFileAndConfirm();
    fireEvent.click(screen.getByRole('button', { name: /Upload signed copy/i }));
    expect(mocks.uploadW4).not.toHaveBeenCalled();
  });

  it('marks an uploaded scan of a W-4 that was entered without a paper scan', async () => {
    mocks.list.mockResolvedValue({
      data: [{ ...existingUpload, election_source: 'staff', linked_to_legacy_source: true }],
      meta: { can_upload: false, can_download: true, paper_retention_notice: 'Supplemental copy only.' },
    });

    renderSection([paperElection]);

    await screen.findByText('signed-w4-2026.pdf');
    expect(screen.getByText('Entered without a paper scan (staff edit)')).toBeTruthy();
  });

  it('rejects unsupported file types client-side and surfaces server errors', async () => {
    mocks.list.mockResolvedValue({
      data: [],
      meta: { can_upload: true, can_download: true, paper_retention_notice: 'Supplemental copy only.' },
    });

    render(
      <SignedW4UploadsSection
        companyId={1}
        employeeId={2}
        audience="admin"
        guamToday="2026-06-15"
        elections={[paperElection]}
      />,
    );

    await screen.findByLabelText(/Signed W-4 scan or PDF/i);
    const badFile = new File(['hello'], 'notes.docx', {
      type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    });
    fireEvent.change(screen.getByLabelText(/Signed W-4 scan or PDF/i), { target: { files: [badFile] } });

    expect(screen.getByRole('alert').textContent).toContain('PDF, PNG, JPEG, or WebP');
  });

  it('hides upload and download controls for view-only client users while showing metadata', async () => {
    mocks.list.mockResolvedValue({
      data: [{ ...existingUpload, can_download: false, notes: null }],
      meta: { can_upload: false, can_download: false, paper_retention_notice: 'Supplemental copy only.' },
    });

    render(
      <SignedW4UploadsSection
        companyId={1}
        employeeId={2}
        audience="client"
        guamToday="2026-06-15"
        elections={[paperElection]}
      />,
    );

    await screen.findByText('signed-w4-2026.pdf');
    expect(screen.getByText(/View-only access shows upload metadata only/i)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Download/i })).toBeNull();
    expect(screen.queryByRole('button', { name: /Upload signed copy/i })).toBeNull();
  });

  it('downloads an uploaded scan via authenticated blob endpoint', async () => {
    mocks.list.mockResolvedValue({
      data: [existingUpload],
      meta: { can_upload: true, can_download: true, paper_retention_notice: 'Supplemental copy only.' },
    });
    mocks.download.mockResolvedValue({
      blob: new Blob(['%PDF-1.4 bytes'], { type: 'application/pdf' }),
      filename: 'signed-w4-2026.pdf',
    });

    const createObjectURL = vi.spyOn(URL, 'createObjectURL').mockReturnValue('blob:test-signed-w4');
    const revokeObjectURL = vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
    const anchorClick = vi.spyOn(HTMLAnchorElement.prototype, 'click').mockImplementation(() => {});

    try {
      render(
        <SignedW4UploadsSection
          companyId={1}
          employeeId={2}
          audience="admin"
          guamToday="2026-06-15"
          elections={[paperElection]}
        />,
      );

      const downloadButton = await screen.findByRole('button', { name: /Download signed-w4-2026\.pdf/i });
      fireEvent.click(downloadButton);

      await waitFor(() => {
        expect(mocks.download).toHaveBeenCalledWith({
          employeeId: 2,
          uploadId: 501,
          audience: 'admin',
          companyId: 1,
        });
      });
      expect(createObjectURL).toHaveBeenCalledTimes(1);
      expect(anchorClick).toHaveBeenCalledTimes(1);
      expect(revokeObjectURL).toHaveBeenCalledWith('blob:test-signed-w4');
    } finally {
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
      anchorClick.mockRestore();
    }
  });
});
