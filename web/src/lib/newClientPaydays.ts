import type { NewClientPayFrequency, NewClientPaySchedule, PaydayPreview } from '@/services/newClient';

export interface NewClientPaydaysValue {
  /** "later" is "I don't know yet": the client is saved without a pay schedule. */
  mode: 'now' | 'later';
  frequency: NewClientPayFrequency;
  first_pay_date: string;
  pay_date_offset_days: number;
}

export const EMPTY_NEW_CLIENT_PAYDAYS: NewClientPaydaysValue = {
  mode: 'now',
  frequency: 'biweekly',
  first_pay_date: '',
  pay_date_offset_days: 5,
};

/** What Save sends: nothing when they don't know yet. */
export function newClientPaySchedule(value: NewClientPaydaysValue): NewClientPaySchedule | null {
  if (value.mode === 'later') return null;
  return { frequency: value.frequency, first_pay_date: value.first_pay_date, pay_date_offset_days: value.pay_date_offset_days };
}

export type PaydayPreviewState =
  | { status: 'idle' }
  | { status: 'loading' }
  | { status: 'ready'; preview: PaydayPreview }
  | { status: 'invalid'; message: string }
  /** The preview request itself failed (offline, server trouble): the schedule may be fine. */
  | { status: 'failed'; message: string };
