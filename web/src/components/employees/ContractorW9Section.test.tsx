// @vitest-environment jsdom
import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, expect, it, vi } from 'vitest';
import { contractorW9Api } from '@/services/w9-digital';
import { ContractorW9Section } from './ContractorW9Section';

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
});

it('shows the plain-language review status in contractor W-9 history', async () => {
  vi.spyOn(contractorW9Api, 'get').mockResolvedValue({ data: {
    employee_id: 1,
    w9_on_file: false,
    recipient_email_default: null,
    paper_uploads_enabled: false,
    can_invite: false,
    ceremony_gate_blocked: false,
    can_upload_paper: false,
    can_download_paper: false,
    paper_retention_notice: '',
    invites: [],
    submissions: [{
      id: 1,
      source: 'contractor_esigned',
      form_revision: '2024-03',
      received_on: '2026-12-03',
      tin_type: 'applied_for',
      masked_tin: null,
      backup_withholding_item2_struck: false,
      applied_for: true,
      signed_form_upload_id: null,
      original_filename: null,
      review_request_id: 2,
      review_status: 'applied_for_pending_tin',
      tin_follow_up_due_on: '2027-02-01',
      created_at: '2026-12-03T00:00:00Z',
    }],
  } });

  render(<MemoryRouter><ContractorW9Section companyId={1} employeeId={1} audience="staff" /></MemoryRouter>);

  expect(await screen.findByText('Applied For — TIN pending')).toBeTruthy();
});
