// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { SharedInboxReportPanel } from './SharedInboxReportPanel';
import type { SharedEmailReportResponse } from '@/services/staffContactHygieneApi';

const sharedEmails = vi.hoisted(() => vi.fn());
const clearSharedEmails = vi.hoisted(() => vi.fn());

vi.mock('@/services/staffContactHygieneApi', () => ({
  staffContactHygieneApi: { sharedEmails, markPlaceholderEmail: vi.fn(), unmarkPlaceholderEmail: vi.fn(), clearSharedEmails },
}));

// A marked placeholder at the selected client, some of whose matches certified payroll keeps.
// retainedCount undefined: a report from an API that doesn't count kept employees.
function placeholderReport(totalCount: number, retainedCount?: number): SharedEmailReportResponse {
  const report = reportFor(9, 'Harbor Finch Kitchen', 'front@kitchen.example');
  report.companies[0].emails[0] = {
    ...report.companies[0].emails[0],
    classification: 'placeholder', reasons: ['marked_placeholder'], total_count: totalCount, active_count: totalCount,
    clearable: true, marked_placeholder: true,
    ...(retainedCount === undefined ? {} : { retained_count: retainedCount }),
  };
  return report;
}

function clearAnswer(clearedCount: number, retainedIds: number[]) {
  return {
    data: { company_id: 9, company_name: 'Harbor Finch Kitchen', email: 'front@kitchen.example', cleared_count: clearedCount,
      active_cleared_count: clearedCount, inactive_cleared_count: 0, retained_employee_ids: retainedIds },
    message: `Cleared front@kitchen.example from ${clearedCount} employee records at Harbor Finch Kitchen.`,
  };
}

function reportFor(companyId: number, companyName: string, email: string): SharedEmailReportResponse {
  return {
    summary: { companies_affected: 1, distinct_flagged_emails: 1, total_employee_records: 2, active_employee_records: 2 },
    can_manage_placeholders: false,
    can_clear: true,
    marked_placeholders: [],
    placeholder_marks: [],
    companies: [{
      company_id: companyId, company_name: companyName, total_flagged_records: 2, active_flagged_records: 2,
      emails: [{
        email, classification: 'shared', reasons: ['shared_within_company'], total_count: 2, active_count: 2,
        inactive_count: 0, companies_count: 1, organization_total_count: 2, clearable: false, marked_placeholder: false,
        unmarkable: false,
      }],
    }],
  } as SharedEmailReportResponse;
}

afterEach(() => {
  cleanup();
  sharedEmails.mockReset();
  clearSharedEmails.mockReset();
});

describe('SharedInboxReportPanel', () => {
  it('asks for the selected company and reloads when the selection changes', async () => {
    let answerFirst: (report: SharedEmailReportResponse) => void = () => {};
    sharedEmails
      .mockImplementationOnce(() => new Promise<SharedEmailReportResponse>((resolve) => { answerFirst = resolve; }))
      .mockResolvedValueOnce(reportFor(9, 'Harbor Finch Kitchen', 'front@kitchen.example'));

    const { rerender } = render(<SharedInboxReportPanel activeCompanyId={1} />);
    expect(sharedEmails).toHaveBeenLastCalledWith(1);

    rerender(<SharedInboxReportPanel activeCompanyId={9} />);
    expect(sharedEmails).toHaveBeenLastCalledWith(9);
    expect((await screen.findAllByText('front@kitchen.example')).length).toBeGreaterThan(0);

    // The earlier company's answer arrives late and is dropped.
    answerFirst(reportFor(1, 'Live Grill', 'office@live.example'));
    await waitFor(() => expect(screen.queryByText('office@live.example')).toBeNull());
    expect(screen.queryByText('Live Grill')).toBeNull();
    expect(sharedEmails).toHaveBeenCalledTimes(2);
  });

  it('leaves employees kept for certified payroll out of the clear, and stops offering it when only they are left', async () => {
    sharedEmails
      .mockResolvedValueOnce(placeholderReport(3, 1))
      // A report without a kept count falls back to the clear's answer and doesn't offer the clear again.
      .mockResolvedValueOnce(placeholderReport(1));
    clearSharedEmails.mockResolvedValueOnce(clearAnswer(2, [ 41 ]));

    render(<SharedInboxReportPanel activeCompanyId={9} />);
    expect(await screen.findByText(/kept for certified payroll retention/)).toBeTruthy();

    fireEvent.click(screen.getByRole('button', { name: /Clear to blank/ }));
    expect(await screen.findByText(/on certified payroll that must be kept/)).toBeTruthy();
    fireEvent.click(screen.getByRole('checkbox'));
    fireEvent.click(screen.getByRole('button', { name: 'Clear 2 records' }));

    await waitFor(() => expect(clearSharedEmails).toHaveBeenCalledWith({ company_id: 9, email: 'front@kitchen.example' }, 9));
    await waitFor(() => expect(sharedEmails).toHaveBeenCalledTimes(2));
    expect(await screen.findByText(/kept for certified payroll retention/)).toBeTruthy();
    expect(screen.queryByRole('button', { name: /Clear to blank/ })).toBeNull();
  });

  it("takes the report's fresh count of 0 over the last clear's answer, and offers the clear again", async () => {
    sharedEmails
      .mockResolvedValueOnce(placeholderReport(2, 1))
      // The kept worker was released (or got a real address) and another record has the address again.
      .mockResolvedValueOnce(placeholderReport(1, 0));
    clearSharedEmails.mockResolvedValueOnce(clearAnswer(1, [ 41 ]));

    render(<SharedInboxReportPanel activeCompanyId={9} />);
    fireEvent.click(await screen.findByRole('button', { name: /Clear to blank/ }));
    fireEvent.click(screen.getByRole('checkbox'));
    fireEvent.click(screen.getByRole('button', { name: 'Clear 1 record' }));

    await waitFor(() => expect(sharedEmails).toHaveBeenCalledTimes(2));
    expect(await screen.findByRole('button', { name: /Clear to blank/ })).toBeTruthy();
    expect(screen.queryByText(/kept for certified payroll retention/)).toBeNull();
  });

  it('offers to close shared-inbox links when only kept employees have the address, and clears no email', async () => {
    sharedEmails.mockResolvedValue(placeholderReport(1, 1));
    clearSharedEmails.mockResolvedValueOnce(clearAnswer(0, [ 41 ]));

    render(<SharedInboxReportPanel activeCompanyId={9} />);
    fireEvent.click(await screen.findByRole('button', { name: /Close shared-inbox links/ }));
    expect(screen.queryByRole('button', { name: /Clear to blank/ })).toBeNull();
    expect(await screen.findByText(/No email changes/)).toBeTruthy();
    fireEvent.click(screen.getByRole('checkbox'));
    fireEvent.click(screen.getByRole('button', { name: 'Close links' }));

    await waitFor(() => expect(clearSharedEmails).toHaveBeenCalledWith(
      { company_id: 9, email: 'front@kitchen.example', close_links_only: true }, 9,
    ));
  });

  it('says it could not close links when the close-only request fails without a message', async () => {
    sharedEmails.mockResolvedValue(placeholderReport(1, 1));
    clearSharedEmails.mockRejectedValueOnce('network');

    render(<SharedInboxReportPanel activeCompanyId={9} />);
    fireEvent.click(await screen.findByRole('button', { name: /Close shared-inbox links/ }));
    fireEvent.click(screen.getByRole('checkbox'));
    fireEvent.click(screen.getByRole('button', { name: 'Close links' }));

    expect(await screen.findByText('Could not close links for this email address.')).toBeTruthy();
  });

  it('offers neither action for an address with no records left', async () => {
    sharedEmails.mockResolvedValue(placeholderReport(0, 0));

    render(<SharedInboxReportPanel activeCompanyId={9} />);
    expect((await screen.findAllByText('front@kitchen.example')).length).toBeGreaterThan(0);
    expect(screen.queryByRole('button', { name: /Close shared-inbox links/ })).toBeNull();
    expect(screen.queryByRole('button', { name: /Clear to blank/ })).toBeNull();
  });
});
