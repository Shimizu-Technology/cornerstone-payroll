import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { clientPayrollSubmissionsApi } from '@/services/payrollSubmissions';
import { formatDate } from '@/lib/display-date';
import { findByName, type NewHireLink } from '@/lib/newHireLink';

// One payday the new hire's hours could go on, and the New hire row already
// sent for it with this name (or maybe this name), if any.
type Offer = { ref: string; payday: string; existing: { name: string; hasHours: boolean } | null };

/**
 * After a client adds a new hire who waits for the firm's approval: ask
 * whether they already worked, and link to each payday the client may still
 * send to whose work period ends on or after the hire date. A payday that
 * already has a New hire row for the name says so instead of offering a
 * second one: "add their hours" when the row has none, "look" when it does.
 * Nothing shows when no payday fits.
 */
export function NewHireHoursNextStep({ link }: { link: NewHireLink }): ReactElement | null {
  const [offers, setOffers] = useState<Offer[]>([]);
  const { name, hireDate } = link;
  useEffect(() => {
    let live = true;
    void (async () => {
      try {
        const { data } = await clientPayrollSubmissionsApi.list();
        const open = data.filter(period => period.accepts_files !== false && period.open_for_files && (!hireDate || period.end_date >= hireDate))
          .sort((a, b) => (a.pay_date || a.end_date).localeCompare(b.pay_date || b.end_date));
        const details = await Promise.all(open.map(summary => clientPayrollSubmissionsApi.get(summary.id ? String(summary.id) : summary.ref)
          .then(response => response.data, () => null)));
        const found = details.flatMap((period): Offer[] => {
          if (!period?.allowed_actions.includes('submit')) return [];
          const sent = period.submissions.find(submission => submission.current)?.changes.filter(row => row.kind === 'new_hire') || [];
          const row = findByName(sent, name);
          return [{
            ref: period.id ? String(period.id) : period.ref,
            payday: period.pay_date ? `the ${formatDate(period.pay_date)} payday` : `the ${period.label} payday`,
            existing: row ? { name: row.name?.trim().replace(/\s+/g, ' ') || name, hasHours: Boolean((row.hours || '').trim()) } : null,
          }];
        });
        if (live) setOffers(found);
      } catch {
        // Only a hint: without the paydays, say nothing.
      }
    })();
    return () => { live = false; };
  }, [name, hireDate]);
  if (!offers.length) return null;
  const linkClass = 'inline-flex min-h-11 items-center font-semibold text-primary-800 underline';
  const action = (offer: Offer): ReactElement => {
    if (offer.existing?.hasHours) {
      return <><span>A New hire row for {offer.existing.name} is already on {offer.payday}.</span>{' '}
        <Link className={linkClass} to={`/payroll-files/${encodeURIComponent(offer.ref)}`}>Look at {offer.payday}</Link></>;
    }
    if (offer.existing) {
      return <><span>A New hire row for {offer.existing.name} is already on {offer.payday}, without hours.</span>{' '}
        <Link className={linkClass} to={`/payroll-files/${encodeURIComponent(offer.ref)}`} state={{ newHire: link }}>Add their hours for {offer.payday}</Link></>;
    }
    return <Link className={linkClass} to={`/payroll-files/${encodeURIComponent(offer.ref)}`} state={{ newHire: link }}>Send their hours for {offer.payday}</Link>;
  };
  return <div data-new-hire-hours className="rounded-lg border border-primary-100 bg-primary-50 p-3 text-sm text-primary-950">
    <p><span className="font-semibold">Did {name} already work?</span>{' '}
      {offers.length === 1 ? 'Their hours go on a New hire row.' : 'Their hours go on a New hire row for the payday they worked in:'}</p>
    {offers.length === 1
      ? <p className="mt-1">{action(offers[0])}</p>
      : <ul className="mt-1 space-y-1">{offers.map(offer => <li key={offer.ref}>{action(offer)}</li>)}</ul>}
  </div>;
}
