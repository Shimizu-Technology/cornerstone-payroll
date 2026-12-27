import { useEffect, useState, type ReactElement } from 'react';
import { Link } from 'react-router';
import { CheckCircle2, Circle } from 'lucide-react';
import { Card, CardContent, CardHeader } from '@/components/ui/card';
import { payScheduleSettingsPath } from '@/lib/pay-period-readiness';
import { newEmployeePath } from '@/lib/routes';
import { payScheduleSettingsApi, type CompanyPayScheduleSetting } from '@/services/api';

interface ClientSetupChecklistProps {
  companyId: number;
  companyName?: string | null;
  employeeCount: number;
  /** Set up checklist is for a client that hasn't run a payroll here yet. */
  hasPayroll: boolean;
}

/** A schedule with automatic paydays that someone confirmed, in effect now or starting later. */
export function paydaysSet(schedule?: CompanyPayScheduleSetting | null): boolean {
  return !!schedule && schedule.confirmation_status === 'confirmed' && schedule.period_rule !== 'manual' && schedule.pay_date_rule !== 'manual';
}

/**
 * What a new client still needs before its first payroll, on its Client
 * overview: paydays (skipped with "I don't know yet" in the New client form)
 * and a first employee. Hidden once both are done or a payroll exists.
 */
export function ClientSetupChecklist({ companyId, companyName, employeeCount, hasPayroll }: ClientSetupChecklistProps): ReactElement | null {
  const [paydays, setPaydays] = useState<{ companyId: number; set: boolean } | null>(null);

  useEffect(() => {
    if (hasPayroll) return undefined;
    const controller = new AbortController();
    payScheduleSettingsApi.get(undefined, { signal: controller.signal })
      .then((response) => {
        const settings = response.pay_schedule_settings;
        setPaydays({ companyId, set: paydaysSet(settings.pay_schedule) || paydaysSet(settings.upcoming_pay_schedule) });
      })
      .catch(() => { if (!controller.signal.aborted) setPaydays(null); });
    return () => controller.abort();
  }, [companyId, hasPayroll]);

  if (hasPayroll || !paydays || paydays.companyId !== companyId) return null;
  const items = [
    { key: 'paydays', label: 'Paydays and first pay date', done: paydays.set, href: payScheduleSettingsPath(companyId), action: 'Set up paydays' },
    { key: 'employees', label: 'First employee', done: employeeCount > 0, href: newEmployeePath(companyId), action: 'Add an employee' },
  ];
  if (items.every((item) => item.done)) return null;

  return (
    <Card aria-labelledby="client-setup-heading">
      <CardHeader>
        <h2 id="client-setup-heading" className="font-display text-lg font-bold text-neutral-950">
          Finish setting up {companyName || 'this client'}
        </h2>
      </CardHeader>
      <CardContent>
        <ul className="divide-y divide-neutral-100">
          {items.map((item) => (
            <li key={item.key} className="flex flex-col gap-2 py-3 sm:flex-row sm:items-center sm:justify-between">
              <span className="flex items-center gap-3 text-sm">
                {item.done
                  ? <CheckCircle2 className="h-5 w-5 shrink-0 text-success-700" aria-hidden="true" />
                  : <Circle className="h-5 w-5 shrink-0 text-neutral-400" aria-hidden="true" />}
                <span className="font-semibold text-neutral-950">{item.label}</span>
                <span className={item.done ? 'text-success-700' : 'text-warning-800'}>{item.done ? 'Done' : 'Still to do'}</span>
              </span>
              {!item.done && (
                <Link to={item.href} className="inline-flex min-h-11 items-center text-sm font-semibold text-primary-700 underline underline-offset-2">
                  {item.action}
                </Link>
              )}
            </li>
          ))}
        </ul>
      </CardContent>
    </Card>
  );
}
