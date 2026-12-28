import { useId } from 'react';
import type { BankStopPaymentAnswer } from '@/types';

interface StopPaymentQuestionProps {
  checkNumber: string;
  value: BankStopPaymentAnswer | '';
  onChange: (answer: BankStopPaymentAnswer) => void;
  disabled?: boolean;
}

export function StopPaymentQuestion({ checkNumber, value, onChange, disabled }: StopPaymentQuestionProps) {
  const name = useId();
  return (
    <fieldset className="space-y-1.5 text-sm" disabled={disabled}>
      <legend className="mb-1 font-medium text-neutral-900">Have you asked the bank to stop payment on check #{checkNumber}?</legend>
      <label className="flex min-h-11 items-center gap-3 rounded-lg border border-neutral-200 px-3 py-2">
        <input type="radio" name={name} checked={value === 'requested'} onChange={() => onChange('requested')} />
        Yes
      </label>
      <label className="flex min-h-11 items-center gap-3 rounded-lg border border-neutral-200 px-3 py-2">
        <input type="radio" name={name} checked={value === 'destroyed_or_never_left'} onChange={() => onChange('destroyed_or_never_left')} />
        No, because the check was destroyed or never left the office
      </label>
    </fieldset>
  );
}
