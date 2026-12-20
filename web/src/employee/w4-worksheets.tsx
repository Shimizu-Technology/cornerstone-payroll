import { useRef, useState, type ReactElement } from 'react';
import { formatMoney } from './format';
import { EmpButton } from './ui';
import { w4AmountInCents, w4PageLayout, type W4Copy, type W4PageLayout, type W4Worksheet } from './w4-contracts';

type WorksheetValues = Record<string, string>;
type Result = Partial<Record<string, number>>;

function jobsAmounts(values: WorksheetValues): Result {
  const threeJobs = (w4AmountInCents(values['2a']) ?? 0) + (w4AmountInCents(values['2b']) ?? 0);
  const annual = values['2a'] || values['2b'] ? threeJobs : w4AmountInCents(values['1']) ?? 0;
  const payPeriods = values['3']?.match(/^\d{1,3}$/) ? Number(values['3']) : 0;
  return { '2c': threeJobs, '4': payPeriods ? Math.round(annual / payPeriods) : 0 };
}

function deductionsAmounts(values: WorksheetValues): { totals: Result; missingLine?: 'income' | 'standardDeduction' } {
  const amount = (line: string): number => w4AmountInCents(values[line]) ?? 0;
  const income = w4AmountInCents(values['8a']);
  const threshold = w4AmountInCents(values['9']);
  const line2 = amount('1a') + amount('1b') + amount('1c');
  const line4 = amount('3a') + amount('3b');
  const line7 = amount('6a') + amount('6b') + amount('6c') + amount('6d') + amount('6e');
  const line8b = income === null ? undefined : Math.max(0, income - line4);
  const line11 = w4AmountInCents(values['11']);
  const line12 = amount('12');
  const line13 = (line11 ?? 0) + line12;
  const totals = { '2': line2, '4': line4, '7': line7, '8b': line8b, '13': line13 };
  if (line7 > 0 && (income === null || (line4 <= income && threshold === null))) {
    return { totals, missingLine: 'income' };
  }

  const line10 = income === null || line4 > income ? 0 : income - line4 < (threshold ?? 0) ? line7 : Math.round(line7 * 0.94);
  if (line10 > 0 && line11 === null) return { totals: { ...totals, '10': line10 }, missingLine: 'standardDeduction' };

  const line14 = line10 > line13 ? line10 - (line11 ?? 0) : line12;
  return { totals: { ...totals, '10': line10, '14': line14, '15': line2 + line4 + amount('5') + line14 } };
}

function escapeRegExp(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

export function IrsText({ text, nra, pages = w4PageLayout(undefined) }: { text: string; nra: boolean; pages?: W4PageLayout }): ReactElement {
  const pageLinks = Object.keys(pages.links).sort((a, b) => b.length - a.length).map(escapeRegExp);
  const parts = text.split(new RegExp(`(${[...pageLinks, 'www\\.irs\\.gov/W4App', 'Notice 1392'].join('|')})`, 'g'));
  return <>{parts.map((part, index) => {
    const target = pages.links[part];
    if (target) return <a key={index} className="emp-link-inline" href={`#${target}`} onClick={(event) => {
      const summary = document.getElementById(target);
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

function IrsParagraphs({ paragraphs, nra, pages }: { paragraphs: string[]; nra: boolean; pages: W4PageLayout }): ReactElement {
  return <div className="space-y-3">{paragraphs.map((text) => <p key={text}><IrsText text={text} nra={nra} pages={pages} /></p>)}</div>;
}

// The 2027 Credits Worksheet, shown as the IRS prints it. The employee works it
// out and enters line 16 as the Step 3 total.
function ReferenceWorksheet({ form, nra, pages }: { form: W4Worksheet; nra: boolean; pages: W4PageLayout }): ReactElement {
  return <section className="space-y-4" aria-label={form.title}>
    <h3 className="font-bold">{form.title}</h3>
    <IrsParagraphs paragraphs={form.instructions} nra={nra} pages={pages} />
    <ol className="space-y-3">{form.lines.map(({ line, text }) => <li key={line} className="whitespace-pre-line border-t border-neutral-200 pt-3">
      {line}. <IrsText text={text} nra={nra} pages={pages} />
    </li>)}</ol>
  </section>;
}

function Worksheet({ form, kind, nra, pages, disabled, onUse }: {
  form: W4Worksheet; kind: 'jobs' | 'deductions'; nra: boolean; pages: W4PageLayout; disabled: boolean; onUse?: (value: string) => void;
}): ReactElement {
  const [values, setValues] = useState<WorksheetValues>({});
  const [applied, setApplied] = useState(false);
  const inputs = useRef<HTMLFieldSetElement>(null);
  const jobs = kind === 'jobs';
  const { totals, missingLine } = jobs ? { totals: jobsAmounts(values), missingLine: undefined } : deductionsAmounts(values);
  const result = totals[jobs ? '4' : '15'];
  const period = jobs ? /^[1-9][0-9]{0,2}$/.test(values['3'] ?? '') : true;

  return (
    <section className="space-y-4" aria-label={form.title}>
      <h3 className="font-bold">{form.title}</h3>
      <IrsParagraphs paragraphs={form.instructions} nra={nra} pages={pages} />
      <fieldset disabled={disabled} ref={inputs} className="space-y-4">
        <legend className="sr-only">{form.title} entries</legend>
        {form.lines.map(({ line, text, input }) => {
          const id = `w4-${kind}-${line}`;
          const total = totals[line];
          return <div key={line} className="space-y-2 border-t border-neutral-200 pt-3">
            {input ? <>
              <label className="block whitespace-pre-line font-semibold" htmlFor={id}>{line}. <IrsText text={text} nra={nra} pages={pages} /></label>
              <input id={id} className="emp-input" value={values[line] ?? ''} inputMode={jobs && line === '3' ? 'numeric' : 'decimal'}
                autoComplete="off" maxLength={11} pattern={jobs && line === '3' ? '[1-9][0-9]{0,2}' : '[0-9]{1,8}(\\.[0-9]{1,2})?'}
                onChange={(event) => {
                  setValues({ ...values, [line]: event.target.value });
                  setApplied(false);
                }} />
              {line === '11' && missingLine === 'standardDeduction' && <p role="status">Enter the standard deduction on line 11.</p>}
            </> : <>
              <p id={id} className="whitespace-pre-line">{line}. <IrsText text={text} nra={nra} pages={pages} /></p>
              {total !== undefined && <output className="block font-semibold" aria-labelledby={id}>{formatMoney(String(total / 100))}</output>}
              {line === '10' && missingLine === 'income' && <p role="status">Enter your total income on line 8a and the amount for your filing status on line 9.</p>}
            </>}
          </div>;
        })}
        {onUse && <EmpButton variant="secondary" disabled={result === undefined || !period || !Object.values(values).some(Boolean)} onClick={() => {
          if (result === undefined) return;
          const invalid = inputs.current?.querySelector<HTMLInputElement>('input:invalid');
          if (invalid) { invalid.reportValidity(); return; }
          onUse((result / 100).toFixed(2));
          setApplied(true);
        }}>Use amount in Step 4({jobs ? 'c' : 'b'})</EmpButton>}
        {applied && result !== undefined && <p role="status">Step 4({jobs ? 'c' : 'b'}) is now {formatMoney(String(result / 100))}.</p>}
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
        <th scope="row" className="py-2 font-normal">{lowerRanges[index]}</th>
        <td className="pl-2">{value === null ? 'Pending IRS amount' : formatMoney(String(value))}</td>
      </tr>)}</tbody>
    </table>
  </div>;
}

export function W4References({ copy, year, active, nra, disabled, onUseJobs, onUseDeductions }: {
  copy: W4Copy; year?: number; active: 'filing' | 'jobs' | 'credits' | 'adjustments' | 'exempt'; nra: boolean; disabled: boolean;
  onUseJobs: (value: string) => void; onUseDeductions: (value: string) => void;
}): ReactElement {
  const pages = w4PageLayout(year);
  // Each reference has an in-screen anchor. Instructions stay in the reading
  // order, and the worksheet for the current step starts expanded.
  return <div className="space-y-3" data-ph-no-autocapture>
    <details open hidden={active === 'jobs' || active === 'adjustments'} className="w4-reference">
      <summary id={pages.instructions.id}>{pages.instructions.label}</summary>
      <IrsParagraphs paragraphs={copy.instructions} nra={nra} pages={pages} />
    </details>
    <details open hidden={active !== 'jobs'} className="w4-reference">
      <summary id={pages.jobs.id}>{pages.jobs.label}</summary>
      <Worksheet form={copy.jobs_worksheet} kind="jobs" nra={nra} pages={pages} disabled={disabled || active !== 'jobs'}
        onUse={active === 'jobs' ? onUseJobs : undefined} />
    </details>
    {pages.credits && copy.credits_worksheet && <details open hidden={active !== 'credits'} className="w4-reference">
      <summary id={pages.credits.id}>{pages.credits.label}</summary>
      <ReferenceWorksheet form={copy.credits_worksheet} nra={nra} pages={pages} />
    </details>}
    <details open hidden={active !== 'adjustments'} className="w4-reference">
      <summary id={pages.deductions.id}>{pages.deductions.label}</summary>
      <Worksheet form={copy.deductions_worksheet} kind="deductions" nra={nra} pages={pages} disabled={disabled || active !== 'adjustments'}
        onUse={active === 'adjustments' ? onUseDeductions : undefined} />
      <IrsParagraphs paragraphs={copy.privacy} nra={nra} pages={pages} />
    </details>
    <details open hidden={active !== 'jobs'} className="w4-reference">
      <summary id={pages.tables.id}>{pages.tables.label}</summary>
      <WageTables tables={copy.tables} />
    </details>
  </div>;
}
