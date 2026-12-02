import { useRef, useState, type ReactElement } from 'react';
import { formatMoney } from './format';
import { EmpButton } from './ui';
import type { W4Copy, W4Worksheet } from './w4-contracts';

type WorksheetValues = Record<string, string>;
type Result = Record<string, number>;

const toCents = (value = ''): number => /^\d{1,8}(?:\.\d{1,2})?$/.test(value) ? Math.round(Number(value) * 100) : 0;

function jobsAmounts(values: WorksheetValues): Result {
  const threeJobs = toCents(values['2a']) + toCents(values['2b']);
  const annual = values['2a'] || values['2b'] ? threeJobs : toCents(values['1']);
  const payPeriods = values['3']?.match(/^\d{1,3}$/) ? Number(values['3']) : 0;
  return { '2c': threeJobs, '4': payPeriods ? Math.round(annual / payPeriods) : 0 };
}

function deductionsAmounts(values: WorksheetValues): Result {
  const amount = (line: string): number => toCents(values[line]);
  const income = amount('8a');
  const line2 = amount('1a') + amount('1b') + amount('1c');
  const line4 = amount('3a') + amount('3b');
  const line7 = amount('6a') + amount('6b') + amount('6c') + amount('6d') + amount('6e');
  const line8b = Math.max(0, income - line4);
  const line10 = line4 > income ? 0 : line8b < amount('9') ? line7 : Math.round(line7 * 0.94);
  const line13 = amount('11') + amount('12');
  const line14 = line10 > line13 ? line10 - amount('11') : amount('12');
  return { '2': line2, '4': line4, '7': line7, '8b': line8b, '10': line10, '13': line13, '14': line14, '15': line2 + line4 + amount('5') + line14 };
}

export function IrsText({ text, nra }: { text: string; nra: boolean }): ReactElement {
  const parts = text.split(/(page [2-5]|www\.irs\.gov\/W4App|Notice 1392)/g);
  return <>{parts.map((part, index) => {
    const page = /^page ([2-5])$/.exec(part)?.[1];
    if (page) return <a key={index} className="emp-link-inline" href={`#w4-irs-page-${page}`} onClick={(event) => {
      const summary = document.getElementById(`w4-irs-page-${page}`);
      if (summary?.parentElement instanceof HTMLDetailsElement) {
        event.preventDefault();
        summary.parentElement.hidden = false;
        summary.parentElement.open = true;
        summary.focus();
        summary.scrollIntoView({ block: 'start' });
      }
    }}>{part}</a>;
    if (part === 'Notice 1392') return <a key={index} className="emp-link-inline" href="https://www.irs.gov/pub/irs-pdf/n1392.pdf" target="_blank" rel="noreferrer">{part}</a>;
    if (part === 'www.irs.gov/W4App' && !nra) return <a key={index} className="emp-link-inline" href="https://www.irs.gov/W4App" target="_blank" rel="noreferrer">{part}</a>;
    return part;
  })}</>;
}

function IrsParagraphs({ paragraphs, nra }: { paragraphs: string[]; nra: boolean }): ReactElement {
  return <div className="space-y-3">{paragraphs.map((text) => <p key={text}><IrsText text={text} nra={nra} /></p>)}</div>;
}

function Worksheet({ form, kind, nra, disabled, onUse }: {
  form: W4Worksheet; kind: 'jobs' | 'deductions'; nra: boolean; disabled: boolean; onUse?: (value: string) => void;
}): ReactElement {
  const [values, setValues] = useState<WorksheetValues>({});
  const [applied, setApplied] = useState(false);
  const inputs = useRef<HTMLFieldSetElement>(null);
  const jobs = kind === 'jobs';
  const totals = jobs ? jobsAmounts(values) : deductionsAmounts(values);
  const result = totals[jobs ? '4' : '15'];
  const period = jobs ? /^[1-9][0-9]{0,2}$/.test(values['3'] ?? '') : true;

  return (
    <section className="space-y-4" aria-label={form.title}>
      <h3 className="font-bold">{form.title}</h3>
      <IrsParagraphs paragraphs={form.instructions} nra={nra} />
      <fieldset disabled={disabled} ref={inputs} className="space-y-4">
        <legend className="sr-only">{form.title} entries</legend>
        {form.lines.map(({ line, text, input }) => {
          const id = `w4-${kind}-${line}`;
          return <div key={line} className="space-y-2 border-t border-neutral-200 pt-3">
            {input ? <>
              <label className="block whitespace-pre-line font-semibold" htmlFor={id}>{line}. {text}</label>
              <input id={id} className="emp-input" value={values[line] ?? ''} inputMode={jobs && line === '3' ? 'numeric' : 'decimal'}
                autoComplete="off" maxLength={11} pattern={jobs && line === '3' ? '[1-9][0-9]{0,2}' : '[0-9]{1,8}(\\.[0-9]{1,2})?'}
                onChange={(event) => {
                  setValues({ ...values, [line]: event.target.value });
                  setApplied(false);
                }} />
            </> : <>
              <p id={id} className="whitespace-pre-line">{line}. <IrsText text={text} nra={nra} /></p>
              {line in totals && <output className="block font-semibold" aria-labelledby={id}>{formatMoney(String(totals[line] / 100))}</output>}
            </>}
          </div>;
        })}
        {onUse && <EmpButton variant="secondary" disabled={!period || !Object.values(values).some(Boolean)} onClick={() => {
          const invalid = inputs.current?.querySelector<HTMLInputElement>('input:invalid');
          if (invalid) { invalid.reportValidity(); return; }
          onUse((result / 100).toFixed(2));
          setApplied(true);
        }}>Use amount in Step 4({jobs ? 'c' : 'b'})</EmpButton>}
        {applied && <p role="status">Added {formatMoney(String(result / 100))} to Step 4({jobs ? 'c' : 'b'}).</p>}
      </fieldset>
    </section>
  );
}

const lowerRanges = [
  '$0 - 9,999', '$10,000 - 19,999', '$20,000 - 29,999', '$30,000 - 39,999', '$40,000 - 49,999', '$50,000 - 59,999',
  '$60,000 - 69,999', '$70,000 - 79,999', '$80,000 - 89,999', '$90,000 - 99,999', '$100,000 - 109,999', '$110,000 - 120,000',
];

function WageTables({ tables }: { tables: W4Copy['tables'] }): ReactElement {
  const [tableIndex, setTableIndex] = useState(0);
  const [rowIndex, setRowIndex] = useState(0);
  const table = tables[tableIndex];
  const row = table.rows[rowIndex];

  return <div className="space-y-3">
    <label htmlFor="w4-worksheet-table" className="block font-semibold">Filing status for the table</label>
    <select id="w4-worksheet-table" className="emp-input" value={tableIndex} onChange={(event) => {
      setTableIndex(Number(event.target.value));
      setRowIndex(0);
    }}>{tables.map((item, index) => <option key={item.title} value={index}>{item.title}</option>)}</select>
    <label htmlFor="w4-worksheet-row" className="block font-semibold">Higher Paying Job Annual Taxable Wage &amp; Salary</label>
    <select id="w4-worksheet-row" className="emp-input" value={rowIndex} onChange={(event) => setRowIndex(Number(event.target.value))}>
      {table.rows.map((range, index) => <option key={range.range} value={index}>{range.range}</option>)}
    </select>
    <table className="w-full table-fixed text-left">
      <caption className="pb-2 text-left font-semibold">{table.title} ({row.range})</caption>
      <thead><tr><th scope="col">Lower Paying Job Annual Taxable Wage &amp; Salary</th><th scope="col" className="pl-2">Amount</th></tr></thead>
      <tbody>{row.values.map((value, index) => <tr key={lowerRanges[index]} className="border-t border-neutral-200">
        <th scope="row" className="py-2 font-normal">{lowerRanges[index]}</th><td className="pl-2">{formatMoney(String(value))}</td>
      </tr>)}</tbody>
    </table>
  </div>;
}

export function W4References({ copy, active, nra, disabled, onUseJobs, onUseDeductions }: {
  copy: W4Copy; active: 'filing' | 'jobs' | 'credits' | 'adjustments' | 'exempt'; nra: boolean; disabled: boolean;
  onUseJobs: (value: string) => void; onUseDeductions: (value: string) => void;
}): ReactElement {
  // Each reference has an in-screen anchor. Instructions stay in the reading
  // order, and the worksheet for the current step starts expanded.
  return <div className="space-y-3" data-ph-no-autocapture>
    <details open hidden={active === 'jobs' || active === 'adjustments'} className="w4-reference">
      <summary id="w4-irs-page-2">Form W-4 instructions (page 2)</summary>
      <IrsParagraphs paragraphs={copy.instructions} nra={nra} />
    </details>
    <details open hidden={active !== 'jobs'} className="w4-reference">
      <summary id="w4-irs-page-3">Multiple Jobs Worksheet (page 3)</summary>
      <Worksheet form={copy.jobs_worksheet} kind="jobs" nra={nra} disabled={disabled || active !== 'jobs'}
        onUse={active === 'jobs' ? onUseJobs : undefined} />
    </details>
    <details open hidden={active !== 'adjustments'} className="w4-reference">
      <summary id="w4-irs-page-4">Deductions Worksheet and privacy notice (page 4)</summary>
      <Worksheet form={copy.deductions_worksheet} kind="deductions" nra={nra} disabled={disabled || active !== 'adjustments'}
        onUse={active === 'adjustments' ? onUseDeductions : undefined} />
      <IrsParagraphs paragraphs={copy.privacy} nra={nra} />
    </details>
    <details open hidden={active !== 'jobs'} className="w4-reference">
      <summary id="w4-irs-page-5">Multiple Jobs Worksheet tables (page 5)</summary>
      <WageTables tables={copy.tables} />
    </details>
  </div>;
}
