// @vitest-environment jsdom

import { cleanup, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { MemoryRouter, Route, Routes, useLocation } from 'react-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { TaxPracticeContextProvider } from '@/components/tax/TaxPracticeContext';
import { ApiError } from '@/services/api';
import type { TaxImportSummary } from '@/services/tax-practice';
import { TaxClientImport } from './TaxClientImport';

const mocks = vi.hoisted(() => ({ previewImport: vi.fn(), runImport: vi.fn() }));
vi.mock('@/services/tax-practice', () => ({ taxPracticeApi: mocks }));

const context = { organization_id: 1, organization_name: 'Example Firm', demo: false, user_id: 3, grant_id: 4, tax_role: 'admin' as const };

const summary: TaxImportSummary = {
  import_mode: 'onboarding', total_rows: 3, valid_rows: 2, invalid_rows: 1, dry_run: true,
  rows: [
    { row_number: 2, status: 'valid', display_name: 'Sample Taxpayer', errors: [] },
    { row_number: 3, status: 'invalid', display_name: 'Example Trading LLC', errors: ['Duplicate of existing tax client #12 (same email)'] },
    { row_number: 4, status: 'valid', display_name: 'Second Sample', errors: [] },
  ],
};

function Where() {
  const location = useLocation();
  return <p data-testid="where">{location.search}</p>;
}

function renderImport(path = '/tax/import', demo = false) {
  return render(
    <MemoryRouter initialEntries={[path]}>
      <TaxPracticeContextProvider value={{ ...context, demo }}>
        <Routes><Route path="/tax/import" element={<><TaxClientImport /><Where /></>} /></Routes>
      </TaxPracticeContextProvider>
    </MemoryRouter>,
  );
}

const csv = () => new File(['first_name,last_name\nSample,Taxpayer\n'], 'clients.csv', { type: 'text/csv' });

beforeEach(() => {
  vi.resetAllMocks();
  mocks.previewImport.mockResolvedValue(summary);
});
afterEach(cleanup);

describe('Client CSV import', () => {
  it('checks the file first, shows per-row problems, and imports only after the user chooses to skip them', async () => {
    mocks.runImport.mockResolvedValue({ ...summary, dry_run: false, created_count: 2, created_ids: [21, 22] });
    renderImport();
    expect(screen.getByRole('button', { name: 'Check the file' }).hasAttribute('disabled')).toBe(true);
    await userEvent.upload(screen.getByLabelText('Choose a CSV file'), csv());
    expect(screen.getByText('clients.csv')).toBeTruthy();
    await userEvent.click(screen.getByRole('button', { name: 'Check the file' }));
    expect(mocks.previewImport).toHaveBeenCalledWith(expect.any(File), 'onboarding');
    expect(mocks.runImport).not.toHaveBeenCalled();

    const table = await screen.findByRole('table', { name: 'Rows in the file' });
    expect(within(table).getByText('Duplicate of existing tax client #12 (same email)')).toBeTruthy();
    expect(within(table).queryByText('Sample Taxpayer')).toBeNull();
    await userEvent.click(screen.getByRole('checkbox', { name: 'Show only rows that need fixes' }));
    expect(within(table).getByText('Sample Taxpayer')).toBeTruthy();

    const add = screen.getByRole('button', { name: 'Add 2 clients' });
    expect(add.hasAttribute('disabled')).toBe(true);
    await userEvent.click(screen.getByRole('checkbox', { name: /Skip the 1 row that needs fixes/ }));
    await userEvent.click(add);
    expect(mocks.runImport).toHaveBeenCalledWith(expect.any(File), 'onboarding', true);
    expect(await screen.findByRole('heading', { name: '2 clients added' })).toBeTruthy();
    expect(screen.getByText(/1 row was skipped/)).toBeTruthy();
  });

  it('explains a refused file in plain words', async () => {
    mocks.previewImport.mockRejectedValue(new ApiError('Unknown CSV columns: ssn', 422, undefined, { code: 'csv_headers_unknown', error: 'Unknown CSV columns: ssn' }));
    renderImport();
    await userEvent.upload(screen.getByLabelText('Choose a CSV file'), csv());
    await userEvent.click(screen.getByRole('button', { name: 'Check the file' }));
    expect(await screen.findByText('Unknown CSV columns: ssn. Rename or remove those columns to match the template.')).toBeTruthy();
  });

  it.each([
    ['csv_empty', 'The CSV file is empty', 'The file is empty. Add your clients to the spreadsheet, save it as CSV, and choose it again.'],
    ['csv_no_rows', 'The CSV file has no client rows', 'The file has column names but no clients. Add one client per row below the column names, then choose it again.'],
    ['csv_missing', 'Attach a CSV file as file', 'No file reached us. Choose the CSV file again, then check it.'],
    ['csv_malformed', 'The CSV file couldn\'t be read near line 4', 'The CSV file couldn\'t be read near line 4. A quote mark or comma is probably out of place. Open it in your spreadsheet, save it as “CSV UTF-8”, and choose it again.'],
    ['some_new_code', 'The CSV file has a problem we can name', 'The CSV file has a problem we can name'],
  ])('explains the %s refusal in plain words', async (code, server, expected) => {
    mocks.previewImport.mockRejectedValue(new ApiError(server, 422, undefined, { code, error: server }));
    renderImport();
    await userEvent.upload(screen.getByLabelText('Choose a CSV file'), csv());
    await userEvent.click(screen.getByRole('button', { name: 'Check the file' }));
    expect(await screen.findByText(expected)).toBeTruthy();
  });

  it('refuses a non-CSV file before sending it', async () => {
    renderImport();
    await userEvent.upload(screen.getByLabelText('Choose a CSV file'), new File(['x'], 'clients.xlsx'), { applyAccept: false });
    expect(screen.getByRole('alert').textContent).toContain('Choose a .csv file');
    expect(screen.getByRole('button', { name: 'Check the file' }).hasAttribute('disabled')).toBe(true);
  });

  it('keeps the chosen list type in the URL and blocks moving real records into a demo', async () => {
    renderImport('/tax/import?mode=live_migration', true);
    expect((screen.getByRole('radio', { name: /Move clients from another system/ }) as HTMLInputElement).disabled).toBe(true);
    expect((screen.getByRole('radio', { name: /Add my client list/ }) as HTMLInputElement).checked).toBe(true);
    await userEvent.click(screen.getByRole('radio', { name: /Sample or practice list/ }));
    await waitFor(() => expect(screen.getByTestId('where').textContent).toBe('?mode=sample_onboarding'));
  });

  it('shows the new results when rows change between the check and the import', async () => {
    mocks.previewImport.mockResolvedValue({ ...summary, valid_rows: 3, invalid_rows: 0, rows: summary.rows.map((row) => ({ ...row, status: 'valid', errors: [] })) });
    mocks.runImport.mockRejectedValue(new ApiError('Fix the invalid rows', 422, undefined, { ...summary, dry_run: false, code: 'csv_rows_invalid' }));
    renderImport();
    await userEvent.upload(screen.getByLabelText('Choose a CSV file'), csv());
    await userEvent.click(screen.getByRole('button', { name: 'Check the file' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Add 3 clients' }));
    expect(await screen.findByText(/Some rows changed since the check, so nothing was imported/)).toBeTruthy();
    expect(screen.getAllByText('Duplicate of existing tax client #12 (same email)').length).toBeGreaterThan(0);
  });
});
