import { useId, useRef, useState } from "react";
import { AlertTriangle, CheckCircle2, FileDown, Upload } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from "@/components/ui/dialog";
import { Select } from "@/components/ui/select";
import { formatGuamDateTime } from "@/lib/utils";
import { amountLabels, registerLabels, type AmountKey, type HistoryEmployee, type HistoryPayload, type RegisterImportSummary, type RegisterImportUnmatched } from "@/services/priorProviderHistory";
import {
  ENTER_EACH_KEYS,
  addUnmatchedTo,
  blankAmountCounts,
  confirmBlankAsZero,
  employeeIds,
  leaveOutUnmatched,
  money,
  shortDate,
  unmatchedEmployees,
  unmatchedGross,
} from "./historyModel";

const ACCEPT = ".csv,.xlsx,text/csv,application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
const MAX_BYTES = 5 * 1024 * 1024;
const IMPORT_LABEL = "Import Register CSV / QuickBooks export";

/**
 * Downloads the Register CSV template, imports a filled template or a
 * QuickBooks Payroll Register into this tax year's draft, and lists what the
 * import left for the operator: unmatched employees, blank amounts (never
 * filled as zero) and the register tie-out. The server records nothing here.
 */
export function RegisterImportPanel({
  payload,
  employees,
  canImport,
  blockedReason,
  problems,
  onDownloadTemplate,
  onImport,
  onChange,
}: {
  payload: HistoryPayload;
  employees: HistoryEmployee[];
  /** Register import is on and this person may change the draft; otherwise only the review shows. */
  canImport: boolean;
  /** Why importing has to wait (such as unsaved edits); the template still downloads. */
  blockedReason?: string;
  problems: { message: string; items: string[] } | null;
  onDownloadTemplate: () => void;
  onImport: (file: File) => void;
  onChange: (next: HistoryPayload) => void;
}) {
  const inputId = useId();
  const input = useRef<HTMLInputElement>(null);
  const [pending, setPending] = useState<File | null>(null);
  const [fileProblem, setFileProblem] = useState("");
  const summary = payload.register_import;

  const choose = (file: File | undefined) => {
    if (input.current) input.current.value = "";
    if (!file) return;
    if (!/\.(csv|xlsx)$/i.test(file.name)) return setFileProblem("Choose a .csv or .xlsx file.");
    if (file.size > MAX_BYTES) return setFileProblem("Register files must be 5 MB or smaller.");
    setFileProblem("");
    if (payload.periods.length > 0) setPending(file);
    else onImport(file);
  };

  return (
    <section aria-labelledby="register-import-heading" className="space-y-3 rounded-xl border border-neutral-200 p-3 sm:p-4">
      {canImport ? (
        <>
          <div className="space-y-1">
            <h3 id="register-import-heading" className="text-base font-semibold">Import a register file</h3>
            <p className="text-sm leading-6 text-neutral-600">
              Fill in the Register CSV template, or export the Payroll Details report from QuickBooks as .csv or .xlsx (up to 5 MB and 2,000 paychecks). Importing replaces this
              draft’s pay dates for {payload.tax_year}. Nothing is recorded until you finish every step.
            </p>
          </div>
          <div className="grid gap-2 sm:flex sm:items-center">
            <Button variant="outline" className="min-h-11" onClick={onDownloadTemplate}>
              <FileDown className="mr-2 h-4 w-4" aria-hidden /> Download Register CSV template
            </Button>
            <input
              ref={input}
              id={inputId}
              type="file"
              accept={ACCEPT}
              className="peer sr-only"
              disabled={Boolean(blockedReason)}
              onChange={(event) => choose(event.target.files?.[0])}
            />
            <label
              htmlFor={inputId}
              // Styled as the primary button; the input's disabled state (blocked, busy or view only) greys it out.
              className="inline-flex min-h-11 cursor-pointer items-center justify-center gap-2 rounded-full bg-primary-700 px-4 py-2 text-center text-sm font-semibold text-white hover:bg-primary-800 peer-focus-visible:ring-2 peer-focus-visible:ring-primary-300 peer-focus-visible:ring-offset-2 peer-disabled:cursor-not-allowed peer-disabled:opacity-60"
            >
              <Upload className="h-4 w-4" aria-hidden /> {IMPORT_LABEL}
            </label>
          </div>
          {/* Reserved so feedback never moves the controls above. */}
          <div aria-live="polite" className="min-h-5 text-sm">
            {blockedReason ? <p className="text-neutral-600">{blockedReason}</p> : fileProblem ? <p className="text-danger-700">{fileProblem}</p> : null}
          </div>
          {problems && (
            <div role="alert" className="rounded-lg border border-danger-200 bg-danger-50 p-3 text-sm text-danger-800">
              <p className="font-semibold">{problems.message}</p>
              {problems.items.length > 0 && (
                <ul className="mt-1 list-disc space-y-1 pl-5">
                  {problems.items.map((item) => (
                    <li key={item} className="break-words">{item}</li>
                  ))}
                </ul>
              )}
            </div>
          )}
        </>
      ) : (
        <h3 id="register-import-heading" className="text-base font-semibold">Imported register</h3>
      )}
      {summary && <ImportReview summary={summary} payload={payload} employees={employees} onChange={onChange} />}
      <Dialog open={pending !== null} onOpenChange={(open) => !open && setPending(null)}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Replace this draft’s pay dates?</DialogTitle>
            <DialogDescription>
              Importing {pending?.name} replaces the {payload.periods.length} pay {payload.periods.length === 1 ? "date" : "dates"} in this {payload.tax_year} draft for everyone working on
              this client. The provider name and takeover date are kept; employee confirmations and both recording statements start over.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setPending(null)}>Keep the current pay dates</Button>
            <Button
              onClick={() => {
                const file = pending;
                setPending(null);
                if (file) onImport(file);
              }}
            >
              Replace and import
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </section>
  );
}

function tieoutText(summary: RegisterImportSummary): { ok: boolean; text: string } {
  const tieout = summary.register_tieout;
  if (tieout.source === "total_row") {
    return {
      ok: true,
      text: tieout.applied_to_pay_date
        ? "The register’s Total row matches its paychecks to the cent and is filled in as this pay date’s register totals."
        : "The register’s Total row matches its paychecks to the cent. Check each pay date’s register totals in Match registers.",
    };
  }
  if (tieout.status === "differences") {
    const count = tieout.differences?.length ?? 0;
    return { ok: false, text: `${count} register ${count === 1 ? "total doesn’t" : "totals don’t"} match the paychecks. Correct the amounts or the register totals in Match registers.` };
  }
  if (tieout.status === "entered") return { ok: true, text: "Register totals from the file are filled in. Match registers checks them against the paychecks to the cent." };
  return { ok: false, text: "The file has no register totals. Enter each pay date’s totals from the register in Match registers." };
}

function ImportReview({ summary, payload, employees, onChange }: { summary: RegisterImportSummary; payload: HistoryPayload; employees: HistoryEmployee[]; onChange: (next: HistoryPayload) => void }) {
  const [zeroField, setZeroField] = useState<AmountKey | null>(null);
  const unmatched = unmatchedEmployees(payload);
  const matched = employeeIds(payload).length;
  const blanks = blankAmountCounts(payload);
  const blankTotal = blanks.reduce((sum, entry) => sum + entry.count, 0);
  const noSsn = summary.missing_columns.includes("ssn_last4");
  const tieout = tieoutText(summary);
  const zeroCount = blanks.find((entry) => entry.field === zeroField)?.count ?? 0;
  const checklist: Array<{ ok: boolean; text: string }> = [
    unmatched.length
      ? { ok: false, text: `${unmatched.length} ${unmatched.length === 1 ? "employee doesn’t" : "employees don’t"} match anyone here. Add their paychecks to an employee or leave them out below.` }
      : { ok: true, text: `${matched === 1 ? "The employee" : `All ${matched} employees`} on the register matched this client’s roster. Confirm each one in Employees.` },
    blankTotal
      ? { ok: false, text: `${blankTotal} ${blankTotal === 1 ? "amount is" : "amounts are"} missing from the file. Nothing was filled in as zero; confirm each one below or in Match registers.` }
      : { ok: true, text: "Every amount has a value." },
    noSsn
      ? { ok: false, text: "The file has no SSN last four. Check each employee’s SSN against the register in Employees." }
      : { ok: true, text: "SSN last four came from the file and matched the roster." },
    tieout,
  ];
  return (
    <div className="space-y-3 rounded-lg border border-neutral-200 bg-neutral-50 p-3">
      <div className="min-w-0">
        <p className="break-words font-semibold">
          Imported {summary.format_label}: {summary.filename}
        </p>
        <p className="text-sm text-neutral-600">
          {summary.period_count} pay {summary.period_count === 1 ? "date" : "dates"} · {summary.paycheck_count} paychecks · {formatGuamDateTime(summary.imported_at, { second: undefined })} by{" "}
          {summary.imported_by_name}
        </p>
      </div>
      <ul className="space-y-2" aria-label="Import review">
        {checklist.map((item) => (
          <li key={item.text} className="flex items-start gap-2 text-sm">
            {item.ok ? <CheckCircle2 className="mt-0.5 h-4 w-4 shrink-0 text-success-700" aria-hidden /> : <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-warning-700" aria-hidden />}
            <span className="min-w-0">{item.text}</span>
          </li>
        ))}
      </ul>
      {unmatched.length > 0 && (
        <ul className="space-y-2" aria-label="Unmatched employees">
          {unmatched.map((entry) => (
            <UnmatchedRow key={entry.source_key} entry={entry} payload={payload} employees={employees} onChange={onChange} />
          ))}
        </ul>
      )}
      {blanks.length > 0 && (
        <div className="space-y-2">
          <p className="text-sm font-semibold">Missing amounts</p>
          <ul className="divide-y divide-neutral-200 rounded-lg border border-neutral-200 bg-white">
            {blanks.map(({ field, count }) => (
              <li key={field} className="grid gap-2 px-3 py-2 text-sm sm:grid-cols-[minmax(0,1fr)_auto] sm:items-center">
                <span className="min-w-0">
                  <span className="font-medium">{amountLabels[field]}</span> — blank on {count} {count === 1 ? "paycheck" : "paychecks"}
                  {ENTER_EACH_KEYS.includes(field) && <span className="block text-xs text-neutral-600">Enter each paycheck’s amount from the register in Match registers.</span>}
                </span>
                {!ENTER_EACH_KEYS.includes(field) && (
                  <Button variant="outline" size="sm" className="min-h-11 sm:min-h-9" onClick={() => setZeroField(field)}>
                    Confirm 0.00 on {count === 1 ? "it" : `all ${count}`}…
                  </Button>
                )}
              </li>
            ))}
          </ul>
        </div>
      )}
      {summary.register_tieout.status === "differences" && (summary.register_tieout.differences?.length ?? 0) > 0 && (
        <ul className="list-disc space-y-1 pl-5 text-sm text-danger-800" aria-label="Register differences">
          {summary.register_tieout.differences?.map((difference) => (
            <li key={`${difference.pay_date}-${difference.field}`}>
              {shortDate(difference.pay_date)}: register {registerLabels[difference.field as keyof typeof registerLabels]?.toLowerCase() ?? difference.field} {money(difference.register)}, paychecks {money(difference.paychecks)}
            </li>
          ))}
        </ul>
      )}
      {summary.review_warnings.length > 0 && (
        <details className="text-sm">
          <summary className="flex min-h-11 cursor-pointer items-center font-medium sm:min-h-0">
            {summary.review_warnings.length} {summary.review_warnings.length === 1 ? "note" : "notes"} from the import
          </summary>
          <ul className="mt-1 list-disc space-y-1 pl-5 text-neutral-700">
            {summary.review_warnings.map((warning) => (
              <li key={warning} className="break-words">{warning}</li>
            ))}
          </ul>
        </details>
      )}
      <ZeroConfirmDialog
        field={zeroField}
        count={zeroCount}
        onClose={() => setZeroField(null)}
        onConfirm={(field) => {
          onChange(confirmBlankAsZero(payload, field));
          setZeroField(null);
        }}
      />
    </div>
  );
}

function UnmatchedRow({ entry, payload, employees, onChange }: { entry: RegisterImportUnmatched; payload: HistoryPayload; employees: HistoryEmployee[]; onChange: (next: HistoryPayload) => void }) {
  // One roster candidate is suggested; the operator still has to add it.
  const [employeeId, setEmployeeId] = useState(entry.candidate_employee_ids.length === 1 ? String(entry.candidate_employee_ids[0]) : "");
  const [problem, setProblem] = useState("");
  const [leaving, setLeaving] = useState(false);
  const count = entry.rows.length;
  const add = () => {
    const employee = employees.find((candidate) => String(candidate.id) === employeeId);
    if (!employee) return setProblem("Choose the employee these paychecks belong to.");
    const result = addUnmatchedTo(payload, entry.source_key, employee);
    if ("error" in result) return setProblem(result.error);
    setProblem("");
    onChange(result.payload);
  };
  return (
    <li className="space-y-2 rounded-lg border border-warning-200 bg-white p-3">
      <div className="min-w-0 text-sm">
        <p className="break-words font-semibold">
          {entry.source_name}
          {entry.ssn_last4 ? ` · SSN ending ${entry.ssn_last4}` : ""}
        </p>
        <p className="text-neutral-600">
          {entry.reason}. {count} {count === 1 ? "paycheck" : "paychecks"} · {money(unmatchedGross(entry))} gross
        </p>
      </div>
      <div className="grid gap-2 sm:grid-cols-[minmax(0,1fr)_auto_auto] sm:items-end">
        <Select label={`Employee for ${entry.source_name}`} value={employeeId} onChange={(event) => setEmployeeId(event.target.value)} placeholder="Choose an employee">
          {employees.map((employee) => (
            <option key={employee.id} value={employee.id}>
              {employee.name}
              {employee.ssn_last_four ? ` · SSN ending ${employee.ssn_last_four}` : ""}
            </option>
          ))}
        </Select>
        <Button variant="outline" onClick={add}>
          Add {count === 1 ? "paycheck" : "paychecks"}
        </Button>
        <Button variant="ghost" onClick={() => setLeaving(true)}>
          Leave out…
        </Button>
      </div>
      <p aria-live="polite" className="min-h-5 text-sm text-danger-700">{problem}</p>
      <Dialog open={leaving} onOpenChange={setLeaving}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Leave out {entry.source_name}?</DialogTitle>
            <DialogDescription>
              Their {count} {count === 1 ? "paycheck" : "paychecks"} ({money(unmatchedGross(entry))} gross) won’t be part of this history. Register totals that include them will no longer match.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" onClick={() => setLeaving(false)}>Keep them</Button>
            <Button
              variant="danger"
              onClick={() => {
                setLeaving(false);
                onChange(leaveOutUnmatched(payload, entry.source_key));
              }}
            >
              Leave out
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </li>
  );
}

function ZeroConfirmDialog({ field, count, onClose, onConfirm }: { field: AmountKey | null; count: number; onClose: () => void; onConfirm: (field: AmountKey) => void }) {
  const [checked, setChecked] = useState(false);
  const close = () => {
    setChecked(false);
    onClose();
  };
  return (
    <Dialog open={field !== null} onOpenChange={(open) => !open && close()}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>Confirm {field ? amountLabels[field].toLowerCase() : ""} is 0.00?</DialogTitle>
          <DialogDescription>The file didn’t give this amount. It’s set to 0.00 only on the {count} {count === 1 ? "paycheck" : "paychecks"} where it’s blank; amounts already entered stay as they are.</DialogDescription>
        </DialogHeader>
        <label className="flex items-start gap-3 text-sm leading-6">
          <input type="checkbox" className="mt-1.5 h-4 w-4 shrink-0" checked={checked} onChange={(event) => setChecked(event.target.checked)} />
          I checked the provider’s register: {field ? amountLabels[field] : ""} is 0.00 on {count === 1 ? "this paycheck" : `these ${count} paychecks`}.
        </label>
        <DialogFooter>
          <Button variant="outline" onClick={close}>Cancel</Button>
          <Button
            disabled={!checked || !field}
            onClick={() => {
              if (!field) return;
              setChecked(false);
              onConfirm(field);
            }}
          >
            Confirm 0.00
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  );
}
