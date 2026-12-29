import type { CompanyListItem } from '@/services/api';
import { canWriteCompany } from '@/lib/company-write-access';
import { hasPortalSubmittableAdapter } from '@/lib/importSources';

/** Where the setting lives: Payroll file formats in Edit Client. */
export function payrollFileFormatsPath(companyId: number): string {
  return `/settings/clients?edit=${companyId}#payroll-file-formats`;
}

/** The "What this client can do" part of How this client runs. */
export const CLIENT_CAN_DO_ID = 'client-can-do';
export const CLIENT_PORTAL_MODULE = 'company.portals_and_hr';
export const FILE_FORMATS_EDITOR = 'A firm admin, a manager, or someone with Client management access can change Payroll file formats.';

export function canChangePayrollFileFormats(company: CompanyListItem | null | undefined, supportSession: boolean, hasConfiguration: boolean): boolean {
  return Boolean(company && !supportSession && canWriteCompany(company, 'manage_client_configuration') &&
    (company.client_capabilities?.includes('manage_client_configuration') ?? hasConfiguration));
}

/** What to tell someone who can't change Payroll file formats here. Nothing on a read-only workspace: nobody can. */
export function payrollFileFormatsNote(company: CompanyListItem | null | undefined, supportSession: boolean): string | undefined {
  if (!canWriteCompany(company)) return undefined;
  return supportSession ? 'Exit Sign in as to change Payroll file formats.' : FILE_FORMATS_EDITOR;
}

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
export function clientFileSending(company?: Pick<CompanyListItem, 'client_portal_enabled' | 'client_view_only' | 'portal_payroll_files_enabled' | 'payroll_intake_adapters' | 'payroll_intake_primary_portal_source' | 'payroll_intake_source_types'> | null, planAllowsPortal = true): ClientFileSending {
  if (!planAllowsPortal) {
    return { on: false, missing: ['The company’s plan doesn’t include the client portal.'] };
  }
  if (company?.client_portal_enabled === false) {
    return { on: false, missing: ['The client portal is off.'] };
  }
  if (company?.client_view_only) {
    return { on: false, missing: ['Only a client manager with a portal login can send files.'] };
  }
  const sendable = (company?.payroll_intake_adapters ?? []).filter(adapter => adapter.portal?.submittable);
  if (hasPortalSubmittableAdapter(company)) {
    const primary = sendable.find(adapter => adapter.key === company?.payroll_intake_primary_portal_source) ?? sendable[0];
    return { on: true, format: primary?.label, missing: [] };
  }
  if (!sendable.length) {
    return { on: false, missing: ['Turn on a file format the client can send. Formats marked “staff only” don’t count.'] };
  }
  return { on: false, missing: [`Choose which format the client sends (${sendable.map(adapter => adapter.label).join(', ')}) as the Primary portal format.`] };
}
