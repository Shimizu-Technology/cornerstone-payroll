import api from '@/services/api';

export type WithholdingLetterKind = 'lock_in' | 'modification' | 'release';
export type WithholdingGrid = {
  result: 'more' | 'ambiguous';
  points: [wages: string, candidate: string, floor: string][];
};

export interface WithholdingLetterInput {
  agency: 'irs' | 'drt';
  letter_type: WithholdingLetterKind;
  letter_date: string;
  received_on: string;
  begin_on: string;
  filing_status: string;
  reference: string;
  copy_owner?: 'client' | 'cornerstone';
  corrects_letter_id?: number;
  adjustments: Record<string, string | boolean>;
}

export interface WithholdingLetter extends Omit<WithholdingLetterInput, 'begin_on' | 'adjustments'> {
  id: number;
  begin_on: string | null;
  effective_on: string;
  adjustments: WithholdingLetterInput['adjustments'] | null;
  comparison_grid: WithholdingGrid | null;
  outcome: 'election_appended' | 'current_w4_kept';
  warning: string | null;
}

const path = (employeeId: number) => `/admin/employees/${employeeId}/withholding_letters`;

export const withholdingLettersApi = {
  get: (companyId: number, employeeId: number, signal: AbortSignal, on?: string) =>
    api.get<{ data: { locked: boolean; letters: WithholdingLetter[] } }>(path(employeeId), { on }, { companyId, signal }),
  rehireStatus: (companyId: number, employeeId: number, date: string, signal: AbortSignal, client: boolean) =>
    api.get<{ data: { locked: boolean } }>(client ? `/client/employees/${employeeId}/withholding_status` : path(employeeId),
      { on: date, status_only: 'true' }, { companyId, signal }),
  create: (companyId: number, employeeId: number, letter: WithholdingLetterInput) =>
    api.post<{ data: WithholdingLetter }>(path(employeeId), { letter }, { companyId }),
};
