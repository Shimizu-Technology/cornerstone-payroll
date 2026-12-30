import { useEffect, useMemo, useRef, useState } from 'react';
import { Plus, Sparkles, Trash2 } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import {
  AGENCY_LABELS,
  BOX13_FIELDS,
  BOX13_LABELS,
  FIELD_LABELS,
  MONEY_FIELDS,
  NAME_FIELDS,
  deltaRows,
  duplicateBox12Codes,
  emptyValues,
  isValidSsnInput,
  type W2cAgency,
  type W2cValues,
} from '@/lib/w2c-corrections';
import {
  w2cCorrectionsApi,
  type UpsertW2cItemInput,
  type W2cBaselineValues,
  type W2cBatchDetail,
  type W2cEmployeeBaseline,
  type W2cEmployeeOption,
  type W2cItem,
} from '@/services/w2c-corrections';

type CorrectSsnMode = 'same' | 'on_file' | 'enter';

interface Box12Row {
  code: string;
  before: string;
  after: string;
  /** Code carried from an accepted agency baseline: its code and Before amount are fixed. */
  fromBaseline?: boolean;
}

interface W2cItemEditorProps {
  companyId: number;
  batch: W2cBatchDetail;
  item: W2cItem | null;
  employees: W2cEmployeeOption[];
  onClose: () => void;
  onSaved: (batch: W2cBatchDetail) => void;
}

function box12Rows(before: W2cValues, after: W2cValues, baselineCodes: string[] = []): Box12Row[] {
  const codes = Array.from(new Set([...Object.keys(before.box12), ...Object.keys(after.box12)])).sort();
  return codes.map((code) => ({
    code,
    before: before.box12[code] ?? '0.00',
    after: after.box12[code] ?? '0.00',
    ...(baselineCodes.includes(code) ? { fromBaseline: true } : {}),
  }));
}

function withBox(values: W2cValues, rows: Box12Row[], side: 'before' | 'after', box14b: string): W2cValues {
  const box12 = rows.reduce<Record<string, string>>((acc, row) => {
    const code = row.code.trim().toUpperCase();
    if (code) acc[code] = row[side].trim() || '0.00';
    return acc;
  }, {});
  const codes = box14b.split(',').map((code) => code.trim()).filter(Boolean);
  return { ...values, box12, box14b: codes };
}

export function W2cItemEditor({ companyId, batch, item, employees, onClose, onSaved }: W2cItemEditorProps) {
  const [employeeId, setEmployeeId] = useState(item ? String(item.employee_id) : '');
  const [before, setBefore] = useState<W2cValues>(item?.before_values ?? emptyValues());
  const [after, setAfter] = useState<W2cValues>(item?.after_values ?? emptyValues());
  const [rows, setRows] = useState<Box12Row[]>(() => box12Rows(item?.before_values ?? emptyValues(), item?.after_values ?? emptyValues()));
  const [box14bBefore, setBox14bBefore] = useState((item?.before_values.box14b ?? []).join(', '));
  const [box14bAfter, setBox14bAfter] = useState((item?.after_values.box14b ?? []).join(', '));
  const [beforeSsn, setBeforeSsn] = useState('');
  const [correctSsnMode, setCorrectSsnMode] = useState<CorrectSsnMode>(item?.ssn_changed ? 'enter' : 'same');
  const [afterSsn, setAfterSsn] = useState('');
  const [reason, setReason] = useState(item?.correction_reason ?? '');
  const [baselineAgency, setBaselineAgency] = useState<W2cAgency | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [baselines, setBaselines] = useState<W2cEmployeeBaseline['baselines'] | null>(null);
  const [baselineLoading, setBaselineLoading] = useState(false);
  // Bumped on every employee change so a late suggestion or baseline
  // response for the previous employee is ignored.
  const generation = useRef(0);

  const fallbackItemEmployee: W2cEmployeeOption | null = item && String(item.employee_id) === employeeId
    ? {
        id: item.employee_id,
        name: item.employee_name ?? `Employee #${item.employee_id}`,
        ssn_masked: null,
        active: true,
        employment_type: null,
      }
    : null;
  const employee = employees.find((option) => String(option.id) === employeeId) ?? fallbackItemEmployee;
  const selectableEmployees = fallbackItemEmployee && !employees.some((option) => option.id === fallbackItemEmployee.id)
    ? [fallbackItemEmployee, ...employees]
    : employees;
  const fullBefore = useMemo(() => withBox(before, rows, 'before', box14bBefore), [before, rows, box14bBefore]);
  const fullAfter = useMemo(() => withBox(after, rows, 'after', box14bAfter), [after, rows, box14bAfter]);
  const preview = useMemo(() => deltaRows(fullBefore, fullAfter), [fullBefore, fullAfter]);
  const nameChanges = preview.filter((row) => NAME_FIELDS.some((field) => field === row.key));
  const originalSsn = beforeSsn.replace(/[\s-]/g, '');
  const enteredSsn = afterSsn.replace(/[\s-]/g, '');
  const originalSsnMask = baselineAgency
    ? baselines?.[baselineAgency]?.ssn_masked
    : isValidSsnInput(beforeSsn) ? `XXX-XX-${originalSsn.slice(-4)}` : item?.before_ssn_masked;
  const correctedSsnMask = correctSsnMode === 'on_file' ? employee?.ssn_masked
    : correctSsnMode === 'enter' && isValidSsnInput(afterSsn)
      ? (originalSsn === enteredSsn && !baselineAgency ? null : `XXX-XX-${enteredSsn.slice(-4)}`)
      : correctSsnMode === 'enter' && !afterSsn && item?.ssn_changed ? item.after_ssn_masked : null;
  // Matching last-four digits may still be two different numbers; only saving can tell.
  const ssnUnconfirmed = Boolean(correctedSsnMask) && originalSsnMask === correctedSsnMask;
  const correctionCount = preview.length + (correctedSsnMask && !ssnUnconfirmed ? 1 : 0);
  const invalidMoney = preview.some((row) => row.invalid);
  const duplicateCodes = useMemo(() => duplicateBox12Codes(rows.map((row) => row.code)), [rows]);

  // Previously Reported from accepted history, exactly as the API will store it.
  const applyBaseline = (agency: W2cAgency, baseline: W2cBaselineValues, { fillCorrect = false } = {}) => {
    const correct = fillCorrect ? baseline.values : null;
    setBaselineAgency(agency);
    setBefore(baseline.values);
    setBox14bBefore(baseline.values.box14b.join(', '));
    if (correct) {
      setAfter(correct);
      setBox14bAfter(correct.box14b.join(', '));
    }
    setRows((current) => box12Rows(baseline.values, correct ?? withBox(after, current, 'after', box14bAfter), Object.keys(baseline.values.box12)));
  };

  useEffect(() => {
    const id = Number(employeeId);
    const current = generation.current;
    setBaselines(null);
    if (!id) {
      setBaselineLoading(false);
      return;
    }
    setBaselineLoading(true);
    w2cCorrectionsApi.employeeBaseline(companyId, batch.id, id)
      .then(({ data }) => {
        if (generation.current !== current) return;
        setBaselines(data.baselines);
        if (item) return;
        const preferred = (['drt', 'ssa'] as W2cAgency[]).find((agency) => batch.target_agencies.includes(agency) && data.baselines[agency]);
        if (preferred) {
          applyBaseline(preferred, data.baselines[preferred]!, { fillCorrect: true });
          setNotice(`Previously Reported was filled from accepted ${AGENCY_LABELS[preferred]} W-2c history.`);
        }
      })
      .catch(() => {
        if (generation.current !== current) return;
        setBaselines({});
        setError('Could not load accepted W-2c history for this employee. Close and try again.');
      })
      .finally(() => {
        if (generation.current === current) setBaselineLoading(false);
      });
    // applyBaseline reads the latest form state; only an employee change reloads.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [employeeId, companyId, batch.id]);

  const changeEmployee = (value: string) => {
    generation.current += 1;
    setEmployeeId(value);
    const selected = employees.find((option) => String(option.id) === value);
    const base = emptyValues();
    if (selected) {
      base.first_name = selected.first_name ?? '';
      base.middle_name = selected.middle_name ?? '';
      base.last_name = selected.last_name ?? '';
    }
    setBefore(base);
    setAfter({ ...base, box12: {}, box13: { ...base.box13 }, box14b: [] });
    setRows([]);
    setBox14bBefore('');
    setBox14bAfter('');
    setBeforeSsn('');
    setCorrectSsnMode('same');
    setAfterSsn('');
    setReason('');
    setBaselineAgency(null);
    setNotice(null);
    setError(null);
  };

  const setField = (side: 'before' | 'after', field: keyof W2cValues, value: string) => {
    const update = side === 'before' ? setBefore : setAfter;
    update((current) => ({ ...current, [field]: value }));
  };

  const toggleBox13 = (side: 'before' | 'after', field: (typeof BOX13_FIELDS)[number]) => {
    const update = side === 'before' ? setBefore : setAfter;
    update((current) => ({ ...current, box13: { ...current.box13, [field]: !current.box13[field] } }));
  };

  const suggest = async () => {
    if (!employee) return;
    const current = generation.current;
    setBusy('suggest');
    setError(null);
    try {
      const { data } = await w2cCorrectionsApi.suggestions(companyId, batch.id, employee.id);
      if (generation.current !== current) return;
      setAfter(data.after_values);
      // Codes from the accepted agency baseline keep their fixed code and Before amount.
      setRows((current) => box12Rows(
        withBox(before, current, 'before', box14bBefore),
        data.after_values,
        current.filter((row) => row.fromBaseline).map((row) => row.code.trim().toUpperCase()),
      ));
      setBox14bAfter(data.after_values.box14b.join(', '));
      setNotice('Correct Information was filled from committed payroll. Previously Reported was not changed. Review every value before saving.');
    } catch (failure) {
      if (generation.current === current) setError(failure instanceof Error ? failure.message : 'Could not suggest values from payroll.');
    } finally {
      setBusy(null);
    }
  };

  const save = async (event: React.FormEvent) => {
    event.preventDefault();
    setError(null);
    if (!employee) {
      setError('Choose the employee this correction is for.');
      return;
    }
    if (baselineLoading) return;
    const usingBaseline = baselineAgency !== null;
    if (!usingBaseline && !item && !isValidSsnInput(beforeSsn)) {
      setError('Enter the 9-digit SSN that was previously reported.');
      return;
    }
    if (beforeSsn && !isValidSsnInput(beforeSsn)) {
      setError('Previously Reported SSN must be 9 digits.');
      return;
    }
    if (correctSsnMode === 'enter' && afterSsn && !isValidSsnInput(afterSsn)) {
      setError('Correct SSN must be 9 digits.');
      return;
    }
    if (correctSsnMode === 'enter' && !afterSsn && !item?.ssn_changed) {
      setError('Enter the correct SSN, or choose "Same as previously reported".');
      return;
    }
    if (invalidMoney) {
      setError('Fix the highlighted amounts. Use dollars and cents, for example 1250.00.');
      return;
    }
    if (duplicateCodes.length > 0) {
      setError(`Box 12 code ${duplicateCodes.join(', ')} is listed more than once. Combine the amounts into one row.`);
      return;
    }

    const input: UpsertW2cItemInput = {
      lock_version: batch.lock_version,
      employee_id: employee.id,
      after_values: fullAfter,
      correction_reason: reason,
    };
    if (usingBaseline) {
      input.use_cumulative_baseline = baselineAgency;
      // The API refuses the save (409) if accepted history changed since this baseline loaded.
      const fingerprint = baselines?.[baselineAgency]?.baseline_fingerprint;
      if (fingerprint) input.expected_baseline_fingerprint = fingerprint;
    } else {
      input.before_values = fullBefore;
      if (beforeSsn) input.before_ssn = beforeSsn;
    }
    if (correctSsnMode === 'on_file') input.use_employee_ssn_for_after = true;
    if (correctSsnMode === 'same') input.clear_after_ssn = true;
    if (correctSsnMode === 'enter' && afterSsn) input.after_ssn = afterSsn;

    setBusy('save');
    try {
      const response = await w2cCorrectionsApi.upsertItem(companyId, batch.id, input);
      setBeforeSsn('');
      setAfterSsn('');
      onSaved(response.data);
    } catch (failure) {
      setError(failure instanceof Error ? failure.message : 'Could not save this correction.');
    } finally {
      setBusy(null);
    }
  };

  const renderMoneyRow = (field: (typeof MONEY_FIELDS)[number]) => {
    const row = preview.find((entry) => entry.key === field);
    return (
      <tr key={field} className="border-t border-neutral-100">
        <th scope="row" className="py-2 pr-3 text-left text-sm font-medium text-neutral-800">{FIELD_LABELS[field]}</th>
        <td className="py-2 pr-2">
          <Input
            aria-label={`${FIELD_LABELS[field]} previously reported`}
            inputMode="decimal"
            value={before[field]}
            onChange={(event) => setField('before', field, event.target.value)}
            disabled={baselineAgency !== null}
            aria-invalid={row?.invalid || undefined}
          />
        </td>
        <td className="py-2 pr-2">
          <Input
            aria-label={`${FIELD_LABELS[field]} correct information`}
            inputMode="decimal"
            value={after[field]}
            onChange={(event) => setField('after', field, event.target.value)}
            aria-invalid={row?.invalid || undefined}
          />
        </td>
        <td className="py-2 text-right text-sm tabular-nums text-neutral-800" data-testid={`difference-${field}`}>
          {row?.invalid ? <span className="text-danger-700">Check amount</span> : row?.difference ?? '—'}
        </td>
      </tr>
    );
  };

  return (
    <Dialog open onOpenChange={(next) => { if (!next) onClose(); }}>
      <DialogContent className="w-full max-w-5xl">
        <DialogHeader>
          <DialogTitle>{item ? `Edit correction for ${item.employee_name ?? 'employee'}` : 'Add employee correction'}</DialogTitle>
          <DialogDescription>
            Previously Reported is what the agency has on file now. Correct Information is what the W-2c should say. Only changed boxes print on the W-2c.
          </DialogDescription>
        </DialogHeader>

        <form onSubmit={(event) => void save(event)} className="mt-4 space-y-5">
          {error && <Alert tone="error">{error}</Alert>}
          {notice && <Alert tone="info">{notice}</Alert>}

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <div>
              <Label htmlFor="w2c-employee">Employee</Label>
              <Select id="w2c-employee" value={employeeId} onChange={(event) => changeEmployee(event.target.value)} disabled={Boolean(item)}>
                <option value="">Choose an employee</option>
                {selectableEmployees.map((option) => (
                  <option key={option.id} value={option.id}>
                    {option.name}{option.ssn_masked ? ` (${option.ssn_masked})` : ''}
                  </option>
                ))}
              </Select>
            </div>
            <div className="flex items-end">
              <Button type="button" variant="outline" onClick={() => void suggest()} disabled={!employee || busy !== null} loading={busy === 'suggest'}>
                <Sparkles className="mr-2 h-4 w-4" aria-hidden="true" />
                Suggest Correct values from payroll
              </Button>
            </div>
          </div>
          <p className="-mt-3 text-xs text-neutral-600">The suggestion fills Correct Information only. It never changes Previously Reported.</p>

          <fieldset className="rounded-xl border border-neutral-200 p-4">
            <legend className="px-1 text-sm font-semibold text-neutral-900">Previously Reported source</legend>
            <div className="flex flex-wrap gap-4 text-sm">
              <label className="inline-flex items-center gap-2">
                <input type="radio" name="w2c-baseline" checked={baselineAgency === null} onChange={() => setBaselineAgency(null)} />
                Enter from the original filing
              </label>
              {batch.target_agencies.map((agency) => {
                const baseline = baselines?.[agency] ?? null;
                return (
                  <label key={agency} className="inline-flex items-center gap-2">
                    <input
                      type="radio"
                      name="w2c-baseline"
                      checked={baselineAgency === agency}
                      disabled={!baseline}
                      onChange={() => { if (baseline) applyBaseline(agency, baseline); }}
                    />
                    Use accepted {AGENCY_LABELS[agency]} W-2c history{baselines && !baseline ? ' (none yet)' : ''}
                  </label>
                );
              })}
            </div>
            {baselineLoading && <p role="status" className="mt-2 text-xs text-neutral-600">Loading accepted W-2c history…</p>}
            {baselineAgency && baselines?.[baselineAgency] && (
              <p className="mt-2 text-xs text-neutral-600" data-testid="w2c-baseline-source">
                Previously Reported values and SSN ({baselines[baselineAgency]!.ssn_masked ?? 'masked'}) come from accepted {AGENCY_LABELS[baselineAgency]} corrections.
              </p>
            )}
          </fieldset>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <div>
              <Label htmlFor="w2c-before-ssn">Previously Reported SSN</Label>
              <Input
                id="w2c-before-ssn"
                autoComplete="off"
                inputMode="numeric"
                value={beforeSsn}
                onChange={(event) => setBeforeSsn(event.target.value)}
                placeholder={baselineAgency && baselines?.[baselineAgency]?.ssn_masked
                  ? `From accepted history: ${baselines[baselineAgency]!.ssn_masked}`
                  : item?.before_ssn_masked ? `Saved ${item.before_ssn_masked}. Leave blank to keep.` : '9 digits'}
                disabled={baselineAgency !== null}
              />
            </div>
            <div>
              <Label htmlFor="w2c-ssn-mode">Correct SSN</Label>
              <Select id="w2c-ssn-mode" value={correctSsnMode} onChange={(event) => setCorrectSsnMode(event.target.value as CorrectSsnMode)}>
                <option value="same">Same as previously reported</option>
                <option value="on_file" disabled={!employee?.ssn_masked}>
                  Use SSN on file{employee?.ssn_masked ? ` (${employee.ssn_masked})` : ''}
                </option>
                <option value="enter">Enter a corrected SSN</option>
              </Select>
              {correctSsnMode === 'enter' && (
                <Input
                  className="mt-2"
                  aria-label="Correct SSN"
                  autoComplete="off"
                  inputMode="numeric"
                  value={afterSsn}
                  onChange={(event) => setAfterSsn(event.target.value)}
                  placeholder={item?.ssn_changed && item.after_ssn_masked ? `Saved ${item.after_ssn_masked}. Leave blank to keep.` : '9 digits'}
                />
              )}
            </div>
          </div>

          <p className="text-xs text-neutral-600">
            Names pre-fill from the employee&apos;s current profile. If correcting a name, update Previously Reported to match the original W-2.
          </p>

          <div className="overflow-x-auto">
            <table className="w-full min-w-[640px]">
              <thead>
                <tr className="text-left text-xs font-semibold uppercase tracking-wide text-neutral-600">
                  <th scope="col" className="pb-2">Item</th>
                  <th scope="col" className="pb-2">Previously Reported</th>
                  <th scope="col" className="pb-2">Correct Information</th>
                  <th scope="col" className="pb-2 text-right">Difference</th>
                </tr>
              </thead>
              <tbody>
                {NAME_FIELDS.map((field) => (
                  <tr key={field} className="border-t border-neutral-100">
                    <th scope="row" className="py-2 pr-3 text-left text-sm font-medium text-neutral-800">{FIELD_LABELS[field]}</th>
                    <td className="py-2 pr-2">
                      <Input aria-label={`${FIELD_LABELS[field]} previously reported`} value={before[field]} onChange={(event) => setField('before', field, event.target.value)} disabled={baselineAgency !== null} />
                    </td>
                    <td className="py-2 pr-2">
                      <Input aria-label={`${FIELD_LABELS[field]} correct information`} value={after[field]} onChange={(event) => setField('after', field, event.target.value)} />
                    </td>
                    <td className="py-2 text-right text-sm text-neutral-600">{before[field].trim() !== after[field].trim() ? 'Changed' : '—'}</td>
                  </tr>
                ))}
                {MONEY_FIELDS.map(renderMoneyRow)}
                {rows.map((row, index) => {
                  const previewRow = preview.find((entry) => entry.key === `box12:${row.code.trim().toUpperCase()}`);
                  // A code the agency already holds stays on the Before side; clearing it means Correct $0.00.
                  const locked = Boolean(row.fromBaseline) && baselineAgency !== null;
                  return (
                    <tr key={index} className="border-t border-neutral-100">
                      <th scope="row" className="py-2 pr-3 text-left">
                        <div className="flex items-center gap-2">
                          <span className="text-sm font-medium text-neutral-800">Box 12</span>
                          <Input
                            aria-label="Box 12 code"
                            className="w-20"
                            value={row.code}
                            readOnly={locked}
                            onChange={(event) => {
                              if (locked) return;
                              setRows((current) => current.map((entry, i) => (i === index ? { ...entry, code: event.target.value.toUpperCase() } : entry)));
                            }}
                          />
                          {locked ? (
                            <Button
                              type="button"
                              variant="ghost"
                              size="sm"
                              onClick={() => setRows((current) => current.map((entry, i) => (i === index ? { ...entry, after: '0.00' } : entry)))}
                            >
                              Set Correct to $0.00
                            </Button>
                          ) : (
                            <Button type="button" variant="ghost" size="sm" aria-label={`Remove Box 12 code ${row.code}`} onClick={() => setRows((current) => current.filter((_, i) => i !== index))}>
                              <Trash2 className="h-4 w-4" aria-hidden="true" />
                            </Button>
                          )}
                        </div>
                      </th>
                      <td className="py-2 pr-2">
                        <Input aria-label={`Box 12 ${row.code} previously reported`} inputMode="decimal" value={row.before} disabled={baselineAgency !== null}
                          onChange={(event) => setRows((current) => current.map((entry, i) => (i === index ? { ...entry, before: event.target.value } : entry)))} />
                      </td>
                      <td className="py-2 pr-2">
                        <Input aria-label={`Box 12 ${row.code} correct information`} inputMode="decimal" value={row.after}
                          onChange={(event) => setRows((current) => current.map((entry, i) => (i === index ? { ...entry, after: event.target.value } : entry)))} />
                      </td>
                      <td className="py-2 text-right text-sm tabular-nums text-neutral-800" data-testid={`difference-box12-${row.code.trim().toUpperCase()}`}>
                        {previewRow?.invalid ? 'Check amount' : previewRow?.difference ?? '—'}
                      </td>
                    </tr>
                  );
                })}
                <tr className="border-t border-neutral-100">
                  <td colSpan={4} className="py-2">
                    {duplicateCodes.length > 0 && (
                      <p role="alert" className="mb-2 text-sm text-danger-700" data-testid="w2c-box12-duplicates">
                        Box 12 code {duplicateCodes.join(', ')} is listed more than once. Combine the amounts into one row.
                      </p>
                    )}
                    <Button type="button" variant="ghost" size="sm" onClick={() => setRows((current) => [...current, { code: '', before: '0.00', after: '0.00' }])}>
                      <Plus className="mr-1 h-4 w-4" aria-hidden="true" />
                      Add Box 12 code
                    </Button>
                  </td>
                </tr>
                {BOX13_FIELDS.map((field) => (
                  <tr key={field} className="border-t border-neutral-100">
                    <th scope="row" className="py-2 pr-3 text-left text-sm font-medium text-neutral-800">Box 13 {BOX13_LABELS[field].toLowerCase()}</th>
                    <td className="py-2 pr-2">
                      <input type="checkbox" aria-label={`Box 13 ${BOX13_LABELS[field]} previously reported`} checked={before.box13[field]} onChange={() => toggleBox13('before', field)} disabled={baselineAgency !== null} />
                    </td>
                    <td className="py-2 pr-2">
                      <input type="checkbox" aria-label={`Box 13 ${BOX13_LABELS[field]} correct information`} checked={after.box13[field]} onChange={() => toggleBox13('after', field)} />
                    </td>
                    <td className="py-2 text-right text-sm text-neutral-600">{before.box13[field] !== after.box13[field] ? 'Changed' : '—'}</td>
                  </tr>
                ))}
                <tr className="border-t border-neutral-100">
                  <th scope="row" className="py-2 pr-3 text-left text-sm font-medium text-neutral-800">{FIELD_LABELS.box14b}</th>
                  <td className="py-2 pr-2">
                    <Input aria-label="Box 14b previously reported" placeholder="e.g. 101, 205" value={box14bBefore} onChange={(event) => setBox14bBefore(event.target.value)} disabled={baselineAgency !== null} />
                  </td>
                  <td className="py-2 pr-2">
                    <Input aria-label="Box 14b correct information" placeholder="e.g. 101, 205" value={box14bAfter} onChange={(event) => setBox14bAfter(event.target.value)} />
                  </td>
                  <td className="py-2 text-right text-sm text-neutral-600">{preview.some((entry) => entry.key === 'box14b') ? 'Changed' : '—'}</td>
                </tr>
              </tbody>
            </table>
          </div>

          <div>
            <Label htmlFor="w2c-reason">Why this employee's W-2 needs correcting</Label>
            <Textarea id="w2c-reason" rows={2} value={reason} onChange={(event) => setReason(event.target.value)} />
          </div>

          <div className="text-sm text-neutral-700" aria-live="polite">
            <p data-testid="w2c-change-count">
              {correctionCount > 0
                ? `${correctionCount} item${correctionCount === 1 ? '' : 's'} will print as corrections.`
                : !ssnUnconfirmed && 'No changes yet.'}
              {ssnUnconfirmed && `${correctionCount > 0 ? ' ' : ''}The SSN prints only if the full numbers differ.`}
            </p>
            {(nameChanges.length > 0 || correctedSsnMask) && <ul className="mt-1 list-disc pl-5">
              {nameChanges.map((row) => <li key={row.key}>{row.label}: {row.before} → {row.after}</li>)}
              {correctedSsnMask && <li>
                SSN: {originalSsnMask || 'Previously reported'} → {correctedSsnMask}{correctSsnMode === 'on_file' ? ' on file' : ''}
                {ssnUnconfirmed && ' (the full numbers are compared when you save)'}
              </li>}
            </ul>}
          </div>

          <DialogFooter>
            <Button type="button" variant="secondary" onClick={onClose} disabled={busy !== null}>Cancel</Button>
            <Button type="submit" loading={busy === 'save'} disabled={busy !== null || baselineLoading || duplicateCodes.length > 0}>Save correction</Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
