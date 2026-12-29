import { describe, expect, it } from 'vitest';
import { clientFileSending, payrollFileFormatsPath } from './clientFileSending';
import type { PayrollIntakeDescriptor } from '@/services/api';

const workbook = { key: 'cornerstone_workbook', label: 'Cornerstone payroll workbook', portal: { submittable: true } } as unknown as PayrollIntakeDescriptor;
const staffOnly = { key: 'spike_email', label: 'Spike hours', portal: { submittable: false } } as unknown as PayrollIntakeDescriptor;

describe('clientFileSending', () => {
  it('is on with the client’s format when the server says so', () => {
    expect(clientFileSending({ portal_payroll_files_enabled: true, payroll_intake_adapters: [staffOnly, workbook], payroll_intake_primary_portal_source: 'cornerstone_workbook' }))
      .toEqual({ on: true, format: 'Cornerstone payroll workbook', missing: [] });
  });

  it('says to turn on a format the client can send when only staff formats are on', () => {
    expect(clientFileSending({ portal_payroll_files_enabled: false, payroll_intake_adapters: [staffOnly], payroll_intake_primary_portal_source: null }).missing)
      .toEqual(['Turn on a file format the client can send. Formats marked “staff only” don’t count.']);
  });

  it('says to choose the primary portal format when a sendable format is on but not chosen', () => {
    expect(clientFileSending({ portal_payroll_files_enabled: false, payroll_intake_adapters: [workbook], payroll_intake_primary_portal_source: null }).missing)
      .toEqual(['Choose which format the client sends (Cornerstone payroll workbook) as the Primary portal format.']);
  });

  it('links to Payroll file formats in Edit Client', () => {
    expect(payrollFileFormatsPath(7)).toBe('/settings/clients?edit=7#payroll-file-formats');
  });
});
