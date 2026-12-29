import type { CompanyListItem } from '@/services/api';

/** Where the setting lives: Payroll file formats in Edit Client. */
export function payrollFileFormatsPath(companyId: number): string {
  return `/settings/clients?edit=${companyId}#payroll-file-formats`;
}

/** The "What this client can do" part of How this client runs. */
export const CLIENT_CAN_DO_ID = 'client-can-do';

export type ClientFileSending = {
  on: boolean;
  /** The format the client sends, when it's on. */
  format?: string;
  /** What is still missing, in plain words, when it's off. */
  missing: string[];
};

/**
 * Can this client send payroll files here? The server decides
 * (Company#portal_payroll_files_enabled?): a format the client can send is
 * turned on in Payroll file formats and chosen as the Primary portal format.
 * This only explains that answer; it changes nothing.
 */
export function clientFileSending(company?: Pick<CompanyListItem, 'portal_payroll_files_enabled' | 'payroll_intake_adapters' | 'payroll_intake_primary_portal_source'> | null): ClientFileSending {
  const sendable = (company?.payroll_intake_adapters ?? []).filter(adapter => adapter.portal?.submittable);
  if (company?.portal_payroll_files_enabled) {
    const primary = sendable.find(adapter => adapter.key === company.payroll_intake_primary_portal_source) ?? sendable[0];
    return { on: true, format: primary?.label, missing: [] };
  }
  if (!sendable.length) {
    return { on: false, missing: ['Turn on a file format the client can send. Formats marked “staff only” don’t count.'] };
  }
  return { on: false, missing: [`Choose which format the client sends (${sendable.map(adapter => adapter.label).join(', ')}) as the Primary portal format.`] };
}
