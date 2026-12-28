// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import { MemoryRouter } from 'react-router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { PaperW4Entry } from './PaperW4Entry';

vi.mock('@/contexts/CompanyContext', () => ({ useCompany: () => ({ activeOrganizationName: 'Tasa Bookkeeping' }) }));

function renderEntry(props: Partial<Parameters<typeof PaperW4Entry>[0]> = {}) {
  render(<MemoryRouter><PaperW4Entry companyId={7} employeeId={41} canEnter {...props} /></MemoryRouter>);
}

describe('PaperW4Entry', () => {
  afterEach(cleanup);

  it('opens the paper W-4 entry on Edit employee, scrolled to the W-4, and keeps the way back', () => {
    renderEntry({ returnTo: '/employees/41/overview' });
    const link = screen.getByRole('link', { name: 'They gave me a paper W-4' });
    expect(link.getAttribute('href')).toBe('/companies/7/employees/41/edit?paper_w4=1&return_to=%2Femployees%2F41%2Foverview#employee-tax');
    expect(screen.queryByText(/Take a photo/)).toBeNull();
  });

  it('names the person on a list row', () => {
    renderEntry({ employeeName: 'Avery Synthetic', variant: 'row' });
    expect(screen.getByRole('link', { name: 'They gave me a paper W-4 for Avery Synthetic' })).toBeTruthy();
  });

  it('tells a client who can’t type it in to upload a photo or scan for the firm to enter', () => {
    renderEntry({ canEnter: false, uploadHref: '/companies/7/employees/41/documents', employeeName: 'Avery Synthetic' });
    expect(screen.queryByRole('link', { name: /They gave me a paper W-4/ })).toBeNull();
    expect(screen.getByTestId('paper-w4-upload-hint').textContent)
      .toContain('Got a paper W-4? Take a photo or scan it and upload it; Tasa Bookkeeping enters it.');
    const upload = screen.getByRole('link', { name: 'Upload a photo or scan of Avery Synthetic’s paper W-4' });
    expect(upload.textContent).toBe('Upload it');
    expect(upload.getAttribute('href')).toBe('/companies/7/employees/41/documents');
  });

  it('shows nothing to someone who can neither enter nor upload', () => {
    renderEntry({ canEnter: false });
    expect(screen.queryByTestId('paper-w4-entry')).toBeNull();
    expect(screen.queryByTestId('paper-w4-upload-hint')).toBeNull();
  });
});
