import { describe, expect, it } from 'vitest';
import { describeTaxAuditAction } from './tax-audit-copy';

describe('describeTaxAuditAction', () => {
  it('reads known Tax actions in plain words', () => {
    expect(describeTaxAuditAction('api/v1/tax_practice/clients#index')).toBe('Viewed client list');
    expect(describeTaxAuditAction('api/v1/tax_practice/tax_returns#transition')).toBe('Updated return stage');
    expect(describeTaxAuditAction('api/v1/tax_practice/tax_return_documents#create')).toBe('Uploaded document');
    expect(describeTaxAuditAction('api/v1/admin/tax_staff_access_grants#update')).toBe('Changed staff access');
    expect(describeTaxAuditAction('api/v1/tax_practice/operation_tasks#complete')).toBe('Completed a checklist step');
  });

  it('reads asking a client for a document in plain words', () => {
    expect(describeTaxAuditAction('api/v1/tax_practice/tax_document_requests#create')).toBe('Asked the client for a document');
    expect(describeTaxAuditAction('api/v1/tax_practice/tax_document_requests#ask_again')).toBe('Asked the client again for a document');
    expect(describeTaxAuditAction('api/v1/tax_portal/document_requests#received')).toBe('Client sent a document they were asked for');
    expect(describeTaxAuditAction('tax_document_requests#file_refused')).toBe('A client’s file didn’t pass the virus check, so it’s needed again');
  });

  it('falls back to a short sentence for anything new, never the raw path', () => {
    expect(describeTaxAuditAction('api/v1/tax_practice/engagement_letters#index')).toBe('Viewed engagement letters');
    expect(describeTaxAuditAction('api/v1/tax_practice/engagement_letters#send_reminder')).toBe('Engagement letters: send reminder');
    expect(describeTaxAuditAction('')).toBe('Tax Practice activity');
    expect(typeof describeTaxAuditAction('api/v1/tax_practice/clients#toString')).toBe('string');
    expect(typeof describeTaxAuditAction('api/v1/tax_practice/constructor#valueOf')).toBe('string');
  });
});
