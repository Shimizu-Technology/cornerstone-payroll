import { useState } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { ApiError } from '@/services/api';
import {
  certifiedPayrollApi,
  type CertifiedHoursResponse,
  type HoursPayPeriod,
  type HoursWageRate,
  type LineProblem,
} from '@/services/certified-payroll';
import {
  dayLabel, formatHours, gridPayload, hoursValue, linesFromEntries, linesOn, moveWithinDay, newLineKey, periodDates, type GridLine,
} from './hours-grid';

interface Props {
  companyId: number;
  data: CertifiedHoursResponse;
  period: HoursPayPeriod;
  initialEmployeeId: number | null;
  onSaved: (result: CertifiedHoursResponse, employeeName: string) => void;
  onCancel: () => void;
}

function lineErrorsFrom(problem: unknown): LineProblem[] {
  if (!(problem instanceof ApiError) || typeof problem.data !== 'object' || problem.data === null) return [];
  const errors = (problem.data as { line_errors?: LineProblem[] }).line_errors;
  return Array.isArray(errors) ? errors : [];
}

/**
 * The weekly grid for one worker: each day of the pay period with its lines in the order they were worked. A line
 * is a project (or private work), a classification and hours, with an optional start time. A day's lines are
 * numbered in the order shown, which is the order overtime is attributed in.
 */
export function HoursEditor({ companyId, data, period, initialEmployeeId, onSaved, onCancel }: Props) {
  const [employeeId, setEmployeeId] = useState<number | null>(initialEmployeeId);
  const [lines, setLines] = useState<GridLine[]>(() => (initialEmployeeId === null ? [] : linesFromEntries(data.entries, initialEmployeeId)));
  const [problems, setProblems] = useState<Record<string, string[]>>({});
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);

  const dates = periodDates(period.start_date, period.end_date);
  const employee = data.employees.find((candidate) => candidate.id === employeeId) ?? null;
  const total = lines.reduce((sum, line) => sum + hoursValue(line.hours), 0);
  // Saving replaces every line the worker has on the period, so never save a grid that can't show them all.
  const unshown = lines.filter((line) => !dates.includes(line.work_date)).length;

  function chooseEmployee(value: string) {
    const id = value === '' ? null : Number(value);
    setEmployeeId(id);
    setLines(id === null ? [] : linesFromEntries(data.entries, id));
    setProblems({});
    setError('');
  }

  function update(key: string, change: Partial<GridLine>) {
    setLines((current) => current.map((line) => (line.key === key ? { ...line, ...change } : line)));
  }

  function addLine(date: string) {
    setLines((current) => [...current, { key: newLineKey(), sequence: null, work_date: date, project_id: '', classification_id: '', wage_rate_id: '', hours: '', start_time: '' }]);
  }

  async function save() {
    if (!employee) return;
    const { entries, keys } = gridPayload(lines, dates);
    setBusy(true);
    setError('');
    setProblems({});
    try {
      const result = await certifiedPayrollApi.saveEmployeeHours(companyId, period.id, employee.id, entries);
      onSaved(result, employee.name);
    } catch (problem) {
      const byKey: Record<string, string[]> = {};
      for (const { line, message } of lineErrorsFrom(problem)) {
        const key = keys[line - 1];
        if (key) byKey[key] = [...(byKey[key] ?? []), message];
      }
      setProblems(byKey);
      setError(problem instanceof Error && problem.message ? problem.message : 'The hours could not be saved.');
      setBusy(false);
    }
  }

  return (
    <Card>
      <CardHeader>
        <CardTitle>{employee ? `Hours for ${employee.name}` : 'Enter hours'}</CardTitle>
      </CardHeader>
      <CardContent className="space-y-4">
        {error && <Alert tone="error">{error}</Alert>}
        {unshown > 0 && (
          <Alert tone="error">
            {`${unshown} saved ${unshown === 1 ? 'line falls' : 'lines fall'} outside the days this grid can show, so it can't be saved here. Use the CSV import instead.`}
          </Alert>
        )}
        {initialEmployeeId === null && (
          <div className="max-w-md">
            <Select label="Worker" value={employeeId === null ? '' : String(employeeId)} onChange={(event) => chooseEmployee(event.target.value)}>
              <option value="">Choose a worker</option>
              {data.employees.map((option) => <option key={option.id} value={option.id}>{option.name}</option>)}
            </Select>
          </div>
        )}

        {employee && (
          <>
            <p className="text-sm text-neutral-600">
              Add a line for each project and classification worked that day, in the order the work was done. Leave the project
              blank for private or shop work. A start time is optional, but on a day with one, every line needs one.
            </p>
            <ol className="space-y-4" aria-label={`Days in this pay period for ${employee.name}`}>
              {dates.map((date) => {
                const day = linesOn(lines, date);
                const dayTotal = day.reduce((sum, line) => sum + hoursValue(line.hours), 0);
                return (
                  <li key={date} className="rounded-xl border border-neutral-200 p-3" aria-label={dayLabel(date)}>
                    <div className="flex flex-wrap items-center justify-between gap-2">
                      <h3 className="font-medium text-neutral-950">{dayLabel(date)}</h3>
                      <span className="text-sm text-neutral-600 tabular-nums">{day.length > 0 ? `${formatHours(dayTotal)} h` : 'No hours'}</span>
                    </div>
                    {day.map((line, index) => (
                      <GridRow
                        key={line.key}
                        line={line}
                        position={index + 1}
                        dayLabel={dayLabel(date)}
                        isFirst={index === 0}
                        isLast={index === day.length - 1}
                        data={data}
                        wageRates={employee?.wage_rates ?? []}
                        problems={problems[line.key] ?? []}
                        onChange={(change) => update(line.key, change)}
                        onMove={(direction) => setLines((current) => moveWithinDay(current, line.key, direction))}
                        onRemove={() => setLines((current) => current.filter((candidate) => candidate.key !== line.key))}
                      />
                    ))}
                    <Button type="button" variant="outline" className="mt-2 min-h-11" onClick={() => addLine(date)}>
                      Add line on {dayLabel(date)}
                    </Button>
                  </li>
                );
              })}
            </ol>
            <p className="text-sm font-medium text-neutral-900" role="status">Total for the pay period: {formatHours(total)} hours</p>
          </>
        )}

        <div className="flex flex-wrap gap-2">
          {employee && (
            <Button type="button" className="min-h-11" onClick={() => void save()} disabled={busy || unshown > 0}>
              {busy ? 'Saving…' : `Save hours for ${employee.name}`}
            </Button>
          )}
          <Button type="button" variant="outline" className="min-h-11" onClick={onCancel} disabled={busy}>Cancel</Button>
        </div>
      </CardContent>
    </Card>
  );
}

interface RowProps {
  line: GridLine;
  position: number;
  dayLabel: string;
  isFirst: boolean;
  isLast: boolean;
  data: CertifiedHoursResponse;
  wageRates: HoursWageRate[];
  problems: string[];
  onChange: (change: Partial<GridLine>) => void;
  onMove: (direction: -1 | 1) => void;
  onRemove: () => void;
}

function GridRow({ line, position, dayLabel: day, isFirst, isLast, data, wageRates, problems, onChange, onMove, onRemove }: RowProps) {
  const name = `${day} line ${position}`;
  return (
    <div className="mt-3 space-y-2 border-t border-neutral-100 pt-3" role="group" aria-label={name}>
      <div className="grid gap-2 sm:grid-cols-[minmax(0,2fr)_minmax(0,2fr)_6rem_7rem]">
        <Select label="Project" aria-label={`${name} project`} value={line.project_id} onChange={(event) => onChange({ project_id: event.target.value })}>
          <option value="">Private or shop work</option>
          {data.projects.map((project) => <option key={project.id} value={project.id}>{project.code} · {project.name}</option>)}
        </Select>
        <Select label="Classification" aria-label={`${name} classification`} value={line.classification_id}
          onChange={(event) => onChange({ classification_id: event.target.value })}>
          <option value="">{line.project_id === '' ? 'None' : 'Choose one'}</option>
          {data.classifications.map((classification) => <option key={classification.id} value={classification.id}>{classification.name}</option>)}
        </Select>
        <Input label="Hours" aria-label={`${name} hours`} inputMode="decimal" value={line.hours} onChange={(event) => onChange({ hours: event.target.value })} />
        <Input label="Start (optional)" aria-label={`${name} start time`} type="time" value={line.start_time}
          onChange={(event) => onChange({ start_time: event.target.value })} />
      </div>
      {wageRates.length > 1 && (
        <Select label="Pay rate" aria-label={`${name} pay rate`} value={line.wage_rate_id} onChange={(event) => onChange({ wage_rate_id: event.target.value })}>
          <option value="">Choose a pay rate</option>
          {wageRates.map((rate) => (
            <option key={rate.id} value={rate.id}>{rate.label}{rate.rate ? ` · ${rate.rate}` : ''}{rate.active ? '' : ' (inactive)'}</option>
          ))}
        </Select>
      )}
      <div className="flex flex-wrap gap-2">
        <Button type="button" variant="outline" className="min-h-11" disabled={isFirst} onClick={() => onMove(-1)} aria-label={`Move ${name} earlier`}>Earlier</Button>
        <Button type="button" variant="outline" className="min-h-11" disabled={isLast} onClick={() => onMove(1)} aria-label={`Move ${name} later`}>Later</Button>
        <Button type="button" variant="outline" className="min-h-11" onClick={onRemove} aria-label={`Remove ${name}`}>Remove</Button>
      </div>
      {problems.map((text) => <p key={text} className="text-sm text-danger-700">{text.charAt(0).toUpperCase() + text.slice(1)}</p>)}
    </div>
  );
}
