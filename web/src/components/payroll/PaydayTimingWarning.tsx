export const MAX_PAY_DATE_OFFSET_DAYS = 7;

export function PaydayTimingWarning({ endDate, payDate, regular }: {
  endDate: string;
  payDate: string;
  regular: boolean;
}) {
  if (!regular || !endDate || !payDate) return null;

  const days = (Date.parse(payDate) - Date.parse(endDate)) / 86_400_000;
  if (days <= MAX_PAY_DATE_OFFSET_DAYS || !Number.isFinite(days)) return null;

  return (
    <p role="status" className="rounded-lg border border-warning-200 bg-warning-50 px-3 py-2 text-sm text-warning-900">
      Payday is {days} days after the period ends. Guam generally requires regular wages within 7 days (22 GCA § 3201).
      You can save this period and record a review reason on the pay run.
    </p>
  );
}
