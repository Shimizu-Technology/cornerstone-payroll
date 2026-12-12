import type {
  CertifiedPayrollProjectStatus,
  ContractorRole,
  ExcessCashFringeOtTreatment,
  SubmissionChannel,
  WeightedOtFloorMode,
} from '@/services/certified-payroll';

export const projectStatusLabels: Record<CertifiedPayrollProjectStatus, string> = {
  active: 'Active',
  completed: 'Completed',
  archived: 'Archived',
};

export const projectStatusVariants: Record<CertifiedPayrollProjectStatus, 'success' | 'info' | 'outline'> = {
  active: 'success',
  completed: 'info',
  archived: 'outline',
};

export const contractorRoleLabels: Record<ContractorRole, string> = {
  prime: 'Prime contractor',
  subcontractor: 'Subcontractor',
};

export const weightedOtFloorLabels: Record<WeightedOtFloorMode, string> = {
  per_classification_wd_floor: 'Never below each trade’s wage-determination rate (recommended)',
  weekly_weighted_only: 'Weekly weighted average only',
};

export const excessCashLabels: Record<ExcessCashFringeOtTreatment, string> = {
  include_full_cash_rate: 'Pay overtime on the full cash rate (recommended)',
  exclude_up_to_wd_fringe: 'Leave out cash paid in lieu of fringes, up to the wage-determination fringe',
};

export const submissionChannelLabels: Record<SubmissionChannel, string> = {
  wh347_pdf: 'WH-347 PDF',
  lcptracker_csv: 'LCPtracker file',
  emars_csv: 'eMars file',
  custom_csv: 'Custom CSV',
  both_pdf_and_portal: 'WH-347 PDF and portal file',
  govguam_invoice_certification: 'GovGuam invoice certification',
};

export function boolLabel(value: boolean): string {
  return value ? 'Yes' : 'No';
}
