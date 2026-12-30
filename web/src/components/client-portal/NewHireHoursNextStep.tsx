import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { clientPayrollSubmissionsApi, type ChangeRow } from '@/services/payrollSubmissions';
import { formatDate } from '@/lib/display-date';

type Offer = { ref: string; payDate: string | null; label: string };

const sameNewHire = (name: string) => (row: ChangeRow): boolean =>
  row.kind === 'new_hire' && (row.name || '').trim().toLowerCase() === name.toLowerCase();

/**
 * After a client adds a new hire who waits for the firm's approval: if a
 * payday is still open for this login to send to, ask whether the person
 * already worked and link to that payday's form on a New hire row. Nothing
 * shows when no payday takes files now, or when what was sent for it already
 * has a New hire row for this name, so the same hours are never asked twice.
 */
export function NewHireHoursNextStep({ name }: { name: string }): ReactElement | null {
  const [offer, setOffer] = useState<Offer | null>(null);
  useEffect(() => {
    let live = true;
    void (async () => {
      try {
        const { data } = await clientPayrollSubmissionsApi.list();
        const open = data.filter(period => period.accepts_files !== false && period.open_for_files)
          .sort((a, b) => (a.pay_date || a.end_date).localeCompare(b.pay_date || b.end_date)).slice(0, 3);
        for (const summary of open) {
          const { data: period } = await clientPayrollSubmissionsApi.get(summary.id ? String(summary.id) : summary.ref);
          if (!period.allowed_actions.includes('submit')) continue;
          if (period.submissions.find(sent => sent.current)?.changes.some(sameNewHire(name))) return;
          if (live) setOffer({ ref: period.id ? String(period.id) : period.ref, payDate: period.pay_date, label: period.label });
          return;
        }
      } catch {
        // Only a hint: without the paydays, say nothing.
      }
    })();
    return () => { live = false; };
  }, [name]);
  if (!offer) return null;
  const payday = offer.payDate ? `the ${formatDate(offer.payDate)} payday` : `the ${offer.label} payday`;
  return <div data-new-hire-hours className="rounded-lg border border-primary-100 bg-primary-50 p-3 text-sm text-primary-950">
    <p><span className="font-semibold">Did {name} already work?</span> Send their hours for {payday} on a New hire row.</p>
    <Link className="mt-1 inline-flex min-h-11 items-center font-semibold text-primary-800 underline"
      to={`/payroll-files/${encodeURIComponent(offer.ref)}?add=new_hire&name=${encodeURIComponent(name)}`}>Send {name}’s hours for {payday}</Link>
  </div>;
}
