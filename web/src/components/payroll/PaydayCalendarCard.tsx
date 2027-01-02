import { useEffect, useState } from 'react';
import { CalendarDays } from 'lucide-react';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { formatDate } from '@/lib/display-date';
import { payScheduleSettingsApi, type PaydayYearCalendar } from '@/services/api';

const statusLabels: Record<string, string> = {
  shifted: 'Moved',
  needs_decision: 'Needs a decision',
  kept: 'Kept on a closed day',
  calendar_unavailable: 'Check by hand',
  // The same words Coming paydays uses for a date someone chose.
  recorded: 'Set by hand',
};

// The year's paydays after the company's weekend and holiday rule: each moved
// date with its reason, the count per year, and the 27th-check flag.
export function PaydayCalendarCard({ companyId, rule }: {
  companyId: number;
  rule?: { rule_label: string; calendar: string } | null;
}) {
  const thisYear = new Date().getFullYear();
  // This year, until its last months, when next year's paydays are what people plan.
  const [year, setYear] = useState(new Date().getMonth() >= 9 ? thisYear + 1 : thisYear);
  const [calendar, setCalendar] = useState<PaydayYearCalendar | null>(null);
  const [message, setMessage] = useState<string | null>(null);

  useEffect(() => {
    let current = true;
    setMessage(null);
    payScheduleSettingsApi.paydayCalendar(year)
      .then((response) => {
        if (!current) return;
        setCalendar(response.payday_calendar);
        if (!response.payday_calendar) setMessage(response.reason ?? 'No automatic pay schedule is set up.');
      })
      .catch((error: unknown) => {
        if (!current) return;
        setCalendar(null);
        setMessage(error instanceof Error ? error.message : 'Pay dates could not be loaded.');
      });
    return () => { current = false; };
  }, [year, companyId]);

  // Only paydays the rule moved or flagged, and saved periods paid on another day.
  const moved = calendar?.pay_dates.filter((row) => (
    row.status === 'recorded' ? row.pay_on !== row.scheduled_on : row.status !== 'on_schedule'
  )) ?? [];

  return (
    <Card>
      <CardHeader>
        <div className="flex items-center gap-3"><CalendarDays className="h-5 w-5 text-primary-700" /><CardTitle>Paydays on weekends and bank holidays</CardTitle></div>
        <CardDescription>
          {rule ? <>Rule: {rule.rule_label}. Bank closures: {rule.calendar === 'fed_only' ? 'Federal Reserve holidays only' : 'Federal Reserve and Guam holidays'}. </> : null}
          Payrolls already made keep their dates.
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        <div className="max-w-[10rem] space-y-2">
          <Label htmlFor="payday-calendar-year">Year</Label>
          <Select id="payday-calendar-year" value={String(year)} onChange={(event) => setYear(Number(event.target.value))}>
            {[thisYear, thisYear + 1, thisYear + 2].map((option) => <option key={option} value={option}>{option}</option>)}
          </Select>
        </div>
        {message && <p className="text-sm text-neutral-600">{message}</p>}
        {calendar && (
          <>
            <p className="text-sm text-neutral-800">
              {calendar.count} pay dates in {calendar.year}{calendar.expected_count ? ` (usually ${calendar.expected_count})` : ''}.
            </p>
            {calendar.flags.map((flag) => (
              <div key={flag.code} role="status" className="rounded-lg border border-warning-200 bg-warning-50 px-3 py-2 text-sm text-warning-900">
                <p className="font-medium">{flag.message}</p>
                {flag.salary_choice && <p className="mt-1">{flag.salary_choice}</p>}
              </div>
            ))}
            {moved.length === 0 && !calendar.pay_dates.some((row) => row.closure) ? (
              <p className="text-sm text-neutral-600">No paydays in {calendar.year} fall on a weekend or bank holiday.</p>
            ) : moved.length === 0 ? (
              <p className="text-sm text-neutral-600">Every {calendar.year} payday on a weekend or bank holiday is already saved on its scheduled date.</p>
            ) : (
              <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200" aria-label={`Paydays the rule affects in ${calendar.year}`}>
                {moved.map((row) => (
                  <li key={row.scheduled_on} className="space-y-1 px-3 py-2 text-sm">
                    <p className="font-medium text-neutral-950">
                      {formatDate(row.scheduled_on, { includeWeekday: true })}
                      {row.pay_on !== row.scheduled_on && <> → {formatDate(row.pay_on, { includeWeekday: true })}</>}
                      <span className="ml-2 text-xs font-semibold text-neutral-600">{statusLabels[row.status] ?? row.status}</span>
                    </p>
                    {row.reason && <p className="break-words text-neutral-600">{row.reason}</p>}
                  </li>
                ))}
              </ul>
            )}
          </>
        )}
      </CardContent>
    </Card>
  );
}
