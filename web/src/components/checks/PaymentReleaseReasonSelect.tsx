import { Select } from '@/components/ui/select';
import type { PaymentReleaseReason } from '@/types';

const OPTIONS = [
  { value: 'bookkeeping_reallocation', label: 'Money stayed with the recipient (reallocate)' },
  { value: 'payment_returned', label: 'Payment returned or never sent' },
];

export function PaymentReleaseReasonSelect({ value, onChange, paper }: {
  paper: boolean;
  value: PaymentReleaseReason | '';
  onChange: (value: PaymentReleaseReason | '') => void;
}) {
  return <Select label="What happened to the money?" value={value} onChange={(event) => onChange(event.target.value as PaymentReleaseReason)}
    placeholder="Choose a reason" options={paper ? OPTIONS.filter(({ value }) => value === "payment_returned") : OPTIONS} />;
}
