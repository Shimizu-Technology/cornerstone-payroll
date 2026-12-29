import { describe, expect, it } from 'vitest';
import { clientFileSending, payrollFileFormatsNote, payrollFileFormatsPath } from './clientFileSending';
import type { CompanyListItem, PayrollIntakeDescriptor } from '@/services/api';

const workbook = { key: 'cornerstone_workbook', label: 'Cornerstone payroll workbook', portal: { submittable: true } } as unknown as PayrollIntakeDescriptor;
const staffOnly = { key: 'spike_email', label: 'Spike hours', portal: { submittable: false } } as unknown as PayrollIntakeDescriptor;

describe('clientFileSending', () => {
  it.each([
    { portal: false, plan: true, viewer: false, reason: 'The client portal is off.' },
    { portal: true, plan: false, viewer: false, reason: 'The company’s plan doesn’t include the client portal.' },
    { portal: true, plan: true, viewer: true, reason: 'Only a client manager with a portal login can send files.' },
  ])('is off when $reason even with a format set up', ({ portal, plan, viewer, reason }) => {
    expect(clientFileSending({ client_portal_enabled: portal, client_view_only: viewer, portal_payroll_files_enabled: true }, plan))
      .toEqual({ on: false, missing: [reason] });
  });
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

  it('says who can change the formats, to exit Sign in as first, and nothing where nobody can', () => {
    const client = { id: 7, workspace_write_permissions: { payroll_operations: true, manage_client_configuration: false } } as unknown as CompanyListItem;
    expect(payrollFileFormatsNote(client, false)).toBe('A firm admin, a manager, or someone with Client management access can change Payroll file formats.');
    expect(payrollFileFormatsNote(client, true)).toBe('Exit Sign in as to change Payroll file formats.');
    expect(payrollFileFormatsNote({ ...client, test_workspace: true, test_workspace_expired: true }, false)).toBeUndefined();
  });

  it('links to Payroll file formats in Edit Client', () => {
    expect(payrollFileFormatsPath(7)).toBe('/settings/clients?edit=7#payroll-file-formats');
  });
});
