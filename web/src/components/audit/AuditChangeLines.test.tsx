// @vitest-environment jsdom

import { cleanup, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it } from 'vitest';
import type { AuditLogEntry } from '@/services/api';
import { auditOrigin } from '@/lib/audit-display';
import { AuditChangeLines } from './AuditChangeLines';

const log = (overrides: Partial<AuditLogEntry>): AuditLogEntry => ({ user_id: 4, ip_address: null, metadata: {}, ...overrides } as AuditLogEntry);
const line = (label: string, before: string | null, after: string | null, hidden = false) => ({ label, before, after, hidden });

describe('AuditChangeLines', () => {
  afterEach(cleanup);

  it('says old and new values, what was added or removed, and names a private field without its value', () => {
    render(<AuditChangeLines log={log({ changes: { notes: ['Recalculated: 12 paychecks'], groups: [
      { record: 'Employee Ada Example', event: 'Changed', changes: [line('Pay rate', '15.00', '16.00'), line('Social Security number', null, null, true)] },
      { record: 'Check Sample Vendor', event: 'Removed', changes: [line('Amount', '100.00', null)] },
      { record: 'Department', event: 'Added', changes: [line('Name', null, 'Kitchen')] },
    ] } })} />);

    const items = screen.getAllByRole('listitem').map((item) => item.textContent);
    expect(items).toEqual(['Pay rate: 15.0016.00', 'Social Security number changed', 'Amount: was 100.00', 'Name: Kitchen']);
    expect(screen.getByRole('img', { name: 'changed to' })).toBeTruthy();
    expect(screen.getByText('Changed Employee Ada Example')).toBeTruthy();
    expect(screen.getByText('Recalculated: 12 paychecks')).toBeTruthy();
  });

  it('shows the first few in a list row and counts the rest', () => {
    const changes = ['A', 'B', 'C'].map((label) => line(label, '1', '2'));
    render(<AuditChangeLines limit={4} log={log({ changes: { notes: [], groups: [
      { record: 'First', event: 'Changed', changes }, { record: 'Second', event: 'Changed', changes },
    ] } })} />);

    expect(screen.getAllByRole('listitem')).toHaveLength(4);
    expect(screen.getByText('and 2 more')).toBeTruthy();
  });

  it('shows nothing for an entry without changes', () => {
    const { container } = render(<AuditChangeLines log={log({ changes: { groups: [], notes: [] } })} />);
    expect(container.textContent).toBe('');
  });
});

describe('auditOrigin', () => {
  it('says the address, who started background work, or that none was kept', () => {
    expect(auditOrigin(log({ ip_address: '192.0.2.1' }))).toBe('IP 192.0.2.1');
    expect(auditOrigin(log({ ip_address: '192.0.2.1', written_from: 'Background work started by Ada Example' }))).toBe('Background work started by Ada Example · IP 192.0.2.1');
    expect(auditOrigin(log({ written_from: 'Run by an operator, not from the app' }))).toBe('Run by an operator, not from the app');
    expect(auditOrigin(log({ user_id: null, written_from: 'Automatic' }))).toBe('Automatic');
    expect(auditOrigin(log({}))).toBe('Origin not recorded');
    // An employee, tablet or operator entry from before addresses were kept.
    expect(auditOrigin(log({ user_id: null }))).toBe('Origin not recorded');
  });
});
