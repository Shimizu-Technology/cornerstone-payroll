import api, { type CompanyDetail, type CompanyFormData } from './api';

/** How many clients the firm has against its plan, as the server counts them. */
export interface ClientCapacity {
  count: number;
  limit: number | null;
  unlimited: boolean;
  remaining: number | null;
  at_limit: boolean;
  can_raise_limit: boolean;
  /** "Your firm has 9 of 10 clients. You can add 1 more." */
  message: string;
  /** Who raises the limit, only at the limit. */
  next_step: string | null;
}

export type NewClientPayFrequency = 'weekly' | 'biweekly' | 'semimonthly';

export interface NewClientPaySchedule {
  frequency: NewClientPayFrequency;
  first_pay_date: string;
  pay_date_offset_days: number;
}

export interface PreviewPayday {
  period_start: string;
  period_end: string;
  pay_date: string;
  scheduled_on: string;
  moved: boolean;
  needs_decision: boolean;
  /** A year the bank holiday calendar doesn't cover: the reason says to check the date by hand. */
  calendar_unavailable?: boolean;
  reason: string | null;
}

/** What the server saved with the client: its schedule and first paydays. */
export interface SavedPaySchedule {
  frequency: string;
  first_period_start: string;
  paydays: PreviewPayday[];
}

export interface PaydayPreview {
  summary: string;
  first_period_start: string;
  paydays: PreviewPayday[];
}

export const newClientApi = {
  capacity: () => api.get<{ client_capacity: ClientCapacity }>('/admin/companies/new_client'),
  paydayPreview: (paySchedule: NewClientPaySchedule, options?: { signal?: AbortSignal }) =>
    api.post<{ payday_preview: PaydayPreview }>('/admin/companies/payday_preview', { pay_schedule: paySchedule }, options),
  /**
   * The client and its paydays are saved together or not at all. The same
   * request key (one per New client form) answers a repeat with the first client.
   */
  create: (company: CompanyFormData, paySchedule: NewClientPaySchedule | null, requestKey: string) =>
    api.post<{ company: CompanyDetail; pay_schedule: SavedPaySchedule | null; repeated?: boolean }>(
      '/admin/companies',
      paySchedule ? { company, pay_schedule: paySchedule, request_key: requestKey } : { company, request_key: requestKey },
    ),
};

/** The capacity the server sent with a "client limit reached" refusal, if any. */
export function capacityFromRefusal(data: unknown): ClientCapacity | null {
  if (!data || typeof data !== 'object') return null;
  const body = data as { code?: unknown; client_capacity?: unknown };
  if (body.code !== 'client_limit_reached' || !body.client_capacity || typeof body.client_capacity !== 'object') return null;
  return body.client_capacity as ClientCapacity;
}

/** A fresh key for one New client form. */
export function newClientRequestKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') return crypto.randomUUID();
  return `nc-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 12)}`;
}
