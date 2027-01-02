import { useEffect, useState, type ReactElement } from 'react';
import { useLocation } from 'react-router';
import { EmployeeRetirementElectionPanel } from '@/components/employees/EmployeeRetirementElectionPanel';
import { EmployeeRetirementYearPanel } from '@/components/employees/EmployeeRetirementYearPanel';
import { retirementAnswer } from '@/lib/retirement-answer';
import type { Employee } from '@/types';

const SECTIONS = ['#retirement-plan', '#retirement-year-evidence'];

interface RetirementSetupProps {
  employee: Employee;
  initialYear?: number;
  onSaved: () => Promise<void>;
}

/** Retirement, answered in one line. Someone with no plan keeps the long part closed until it's wanted. */
export function RetirementSetup({ employee, initialYear, onSaved }: RetirementSetupProps): ReactElement {
  const { hash } = useLocation();
  const answer = retirementAnswer(employee);
  const linked = SECTIONS.includes(hash);
  const [open, setOpen] = useState(answer.inPlan || linked);

  // A payroll problem can link straight to either part.
  useEffect(() => {
    if (!linked) return;
    setOpen(true);
    const target = document.getElementById(hash.slice(1));
    for (let parent = target?.parentElement; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) parent.open = true;
    target?.scrollIntoView?.({ block: 'start' });
    target?.focus({ preventScroll: true });
  }, [hash, linked]);

  return (
    <details className="group/retirement rounded-2xl border border-neutral-200 bg-white" open={open} onToggle={(event) => setOpen(event.currentTarget.open)}>
      <summary className="flex min-h-14 cursor-pointer list-none flex-wrap items-center justify-between gap-x-4 px-4 py-3 focus-visible:outline-2 focus-visible:outline-primary-700 sm:px-6 [&::-webkit-details-marker]:hidden">
        <span><span className="block font-semibold text-neutral-950">Retirement</span><span className="block text-sm text-neutral-600">{answer.text}</span></span>
        <span className="text-sm font-semibold text-primary-700 underline underline-offset-2">{open ? 'Close' : answer.inPlan ? 'Show' : 'Show or set up'}</span>
      </summary>
      <div className="space-y-6 border-t border-neutral-200 p-4 sm:p-6">
        <nav aria-label="Retirement setup steps" className="text-sm leading-6">
          <p className="text-neutral-600">What comes out of each paycheck is first. The yearly checks after it confirm the records used for yearly limits.</p>
          <div className="mt-2 flex flex-wrap gap-x-6 gap-y-2">
            <a className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-2" href="#retirement-plan">1 · Each paycheck</a>
            <a className="inline-flex min-h-11 items-center font-semibold text-primary-700 underline underline-offset-2" href="#retirement-year-evidence">2 · Yearly checks</a>
          </div>
        </nav>
        <EmployeeRetirementElectionPanel employee={employee} onSaved={onSaved} />
        <EmployeeRetirementYearPanel key={`${employee.id}:${initialYear || 'current'}`} employee={employee} initialYear={initialYear} />
      </div>
    </details>
  );
}
