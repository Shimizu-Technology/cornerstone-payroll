import { useId, type ReactElement } from 'react';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { overtimeHint, type HoursMode } from '@/lib/payrollEntryRow';
import type { ChangeRow, ExtraHoursConfig } from '@/services/payrollSubmissions';

/** The pay or hours boxes for one every-payday entry, on the full form and where one is added later. */
export function EntryFields({ row, label, mode, config, disabled, onChange }: {
  row: ChangeRow; label: string; mode: HoursMode; config: ExtraHoursConfig; disabled?: boolean; onChange: (patch: Partial<ChangeRow>) => void;
}): ReactElement {
  const hintId = useId();
  const { workweeks } = config;
  return <>
    {row.kind === 'owner_pay' && (
      <Input label="Amount ($)" labelFor={label} inputMode="decimal" aria-required={row.required} disabled={disabled} value={row.amount || ''} onChange={e => onChange({ amount: e.target.value })} />
    )}
    {row.kind === 'extra_hours' && mode === 'split' && (
      <div className="grid gap-3 sm:grid-cols-2">
        {row.hours && row.regular_hours === undefined && row.overtime_hours === undefined && (
          <p className="text-xs text-warning-800 sm:col-span-2">You sent {row.hours} hours last time without saying how many were overtime. Enter regular and/or overtime hours.</p>
        )}
        <Input label="Regular hours" labelFor={label} inputMode="decimal" aria-required={row.required} aria-describedby={hintId} disabled={disabled} value={row.regular_hours || ''} onChange={e => onChange({ regular_hours: e.target.value })} />
        <Input label="Overtime hours" labelFor={label} inputMode="decimal" aria-describedby={hintId} disabled={disabled} value={row.overtime_hours || ''} onChange={e => onChange({ overtime_hours: e.target.value })} />
        <p id={hintId} className="text-sm text-neutral-600 sm:col-span-2">{overtimeHint(config)}</p>
      </div>
    )}
    {row.kind === 'extra_hours' && mode === 'workweek' && (
      <div className="space-y-2">
        <Input label="Hours" labelFor={label} inputMode="decimal" aria-required={row.required} disabled={disabled} value={row.hours || ''} onChange={e => onChange({ hours: e.target.value })} />
        {workweeks.length > 1 ? (
          <fieldset disabled={disabled} className="space-y-1">
            <legend className="text-xs font-medium text-neutral-700">Workweek<span className="sr-only">: {label}</span></legend>
            <div className="flex flex-wrap gap-2">
              {workweeks.map(week => (
                <Button key={week.index} type="button" size="sm" variant={row.workweek === week.index ? 'primary' : 'outline'} aria-pressed={row.workweek === week.index} disabled={disabled} onClick={() => onChange({ workweek: week.index })}>
                  Week {week.index} ({week.label})
                </Button>
              ))}
            </div>
          </fieldset>
        ) : workweeks.length === 1 ? (
          <p className="text-xs text-neutral-600">Workweek: Week 1 ({workweeks[0].label})</p>
        ) : null}
      </div>
    )}
    {row.kind === 'extra_hours' && mode === 'straight_time' && (
      <div className="space-y-1">
        <Input label="Hours" labelFor={label} inputMode="decimal" aria-required={row.required} disabled={disabled} value={row.hours || ''} onChange={e => onChange({ hours: e.target.value })} />
        <p className="text-xs text-neutral-600">1099 contractor · straight time only (no overtime).</p>
      </div>
    )}
  </>;
}
