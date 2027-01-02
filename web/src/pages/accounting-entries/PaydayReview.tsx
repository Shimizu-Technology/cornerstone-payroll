import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { ArrowLeft } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import type { BooksApi, BooksEntry, EntrySummary, PaydayDetail, PaydayRun, SetupItem } from '@/services/books';
import { AccountSetup } from './AccountSetup';
import { EntryChecks, EntryTable, SignedRecord } from './EntryRecord';
import {
  entryKey, entryName, errorMessage, field, findNextEntry, money, panel, signerDate, target, useBooksLoad, useBooksSave, voidNotices, withRunType,
  type NextEntry,
} from './review';

/** What to work on next, looked up once something here is signed. */
function useNextEntry(api: BooksApi, data: PaydayDetail | null, enabled: boolean) {
  const [found, setFound] = useState<{ data: PaydayDetail; next: NextEntry | null } | null>(null);
  useEffect(() => {
    if (!enabled || !data) return;
    const controller = new AbortController();
    findNextEntry(api, data, controller.signal).then((next) => {
      if (!controller.signal.aborted) setFound({ data, next });
    }, () => { /* The list of paydays still shows what's left. */ });
    return () => controller.abort();
  }, [api, data, enabled]);
  return found && found.data === data ? found.next : null;
}

export function PaydayReview({ api, selection, signer, support, readOnly, open, openExport, onBack }: {
  api: BooksApi;
  selection: { payday: PaydayRun; focus?: string };
  signer: string;
  support: boolean;
  readOnly: boolean;
  open: (payday: PaydayRun, focus?: string) => void;
  openExport?: () => void;
  onBack: () => void;
}) {
  const { payday, focus } = selection;
  const { id } = payday;
  const load = useCallback((signal: AbortSignal) => api.payday(id, signal), [api, id]);
  const { data, error, loading, reload } = useBooksLoad(load, 'Could not open this payday. Try again.');
  const hasData = Boolean(data);
  const paydayHeading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    if (!hasData) return;
    const focused = focus ? document.getElementById(focus) : paydayHeading.current;
    focused?.focus();
  }, [hasData, focus]);

  const canSign = !support && data?.can_sign === true;
  const signedKeys = data?.summaries.filter((item) => item.status === 'signed').map(entryKey) ?? [];
  const next = useNextEntry(api, data, canSign && signedKeys.length > 0);
  const [justSigned, setJustSigned] = useState<string>();
  const offerOn = [justSigned, focus].find((key) => key && signedKeys.includes(key)) ?? signedKeys[0];
  const openNext = next && (() => {
    if (next.payday.id === id) document.getElementById(entryKey(next.entry))?.focus();
    else open(next.payday, entryKey(next.entry));
  });
  return <div className="space-y-4">
    <Button variant="ghost" className={target} onClick={onBack}><ArrowLeft aria-hidden className="size-4" /> Back to paydays</Button>
    {loading && <p role="status" className="text-gray-600">{data ? 'Checking the latest entry…' : 'Loading the payday…'}</p>}
    {error && <div className={panel}><p role="alert">{error}</p>
      <Button className={`${target} mt-2`} variant="secondary" onClick={() => void reload()}>Try again</Button></div>}
    {data && <>
      <h2 ref={paydayHeading} tabIndex={-1} className="text-xl font-semibold">
        {withRunType(`${formatDate(payday.pay_date)} payday`, payday)}
      </h2>
      <VoidNotices summaries={data.summaries} />
      {!support && !canSign && <p className="rounded-md bg-blue-50 p-3 text-sm text-blue-950">
        You’re using Sign in as. You can edit accounts here. Exit Sign in as to sign or withdraw an entry.
      </p>}
      {data.refused_reason && <div className={panel}>
        <h3 className="font-semibold">Can’t be booked yet</h3>
        <p className="mt-2 break-words">{data.refused_reason}</p>
        <p className="mt-1 text-sm text-gray-600">Open the payday in Payroll to check its saved details.</p>
      </div>}
      {!data.entries.length && !data.refused_reason && <p className={panel}>There’s no entry for this payday. Go back and choose another payday.</p>}
      {data.entries.map((entry, index) => <EntryReview key={entryKey(entry)} entry={entry} summary={data.summaries[index]}
        items={data.account_setup[index].items} data={data} api={api} signer={signer} canSign={canSign} readOnly={readOnly}
        payday={payday} next={offerOn === entryKey(entry) ? next : null} openNext={openNext} openExport={openExport}
        onSigned={() => setJustSigned(entryKey(entry))}
        refreshing={loading || Boolean(error)} reload={reload} />)}
      {data.withdrawn.length > 0 && <section className={panel}>
        <h3 className="mb-2 text-lg font-semibold">Earlier versions</h3>
        {data.withdrawn.map((copy) => <SignedRecord key={copy.id} copy={copy} />)}
      </section>}
    </>}
  </div>;
}

/** One line for each kind of void that isn't done. Its button goes to the first one. */
function VoidNotices({ summaries }: { summaries: EntrySummary[] }) {
  const notices = voidNotices(summaries);
  if (!notices.length) return null;
  return <ul aria-label="Voids to look at" className="space-y-3 rounded-md bg-amber-50 p-3 text-sm text-amber-950">
    {notices.map(({ text, button, entry }) => <li key={button} className="flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
      <p className="min-w-0 break-words">{text}</p>
      <Button variant="secondary" className={target} onClick={() => document.getElementById(entryKey(entry))?.focus()}>{button}</Button>
    </li>)}
  </ul>;
}

function EntryReview({ entry, summary, items, data, api, signer, canSign, readOnly, payday,
  next, openNext, openExport, onSigned, refreshing, reload }: {
  entry: BooksEntry;
  summary: EntrySummary;
  items: SetupItem[];
  data: PaydayDetail;
  api: BooksApi;
  signer: string;
  canSign: boolean;
  readOnly: boolean;
  payday: PaydayRun;
  next: NextEntry | null;
  openNext: (() => void) | null;
  openExport?: () => void;
  onSigned: () => void;
  refreshing: boolean;
  reload: () => Promise<void>;
}) {
  const [dialog, setDialog] = useState<'sign' | 'withdraw' | null>(null);
  const [reason, setReason] = useState('');
  const [acknowledgeExported, setAcknowledgeExported] = useState(false);
  const [notice, setNotice] = useState<{ text: string; error?: boolean }>();
  const nextStep = useRef<HTMLHeadingElement>(null);
  const chooseHeading = useRef<HTMLHeadingElement>(null);
  const pendingFocusIdRef = useRef<string | null>(null);
  const { saving, run } = useBooksSave();
  const isVoid = entry.kind !== 'payday';
  const signed = entry.signed;
  const shown = summary.status === 'signed' && signed ? signed : entry;
  const isImported = signed?.export_status === 'imported';
  const hasBeenInFile = Boolean(signed && ((signed.export_count ?? 0) > 0 || (signed.export_status && signed.export_status !== 'not_exported')));
  const reversingEntry = !isVoid
    ? (data.entries.find((item, idx) => item.kind !== 'payday' && data.summaries[idx]?.status !== 'signed')
      ?? data.entries.find((item) => item.kind !== 'payday'))
    : undefined;

  const confirm = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    const action = dialog;
    if (!action) return;
    void run(async () => {
      setNotice(undefined);
      try {
        if (action === 'sign') {
          const result = await api.sign(data.pay_period_id, entry);
          if (result.status === 'signed') {
            setNotice({ text: 'Entry signed.' });
            onSigned();
          }
        } else if (signed) {
          await api.withdraw(signed.id, reason.trim(), {
            seenToken: signed.seen_token ?? null,
            acknowledgeImported: isImported && acknowledgeExported,
            acknowledgeExported: !isImported && hasBeenInFile && acknowledgeExported,
          });
          setNotice({ text: 'Signature withdrawn. The signed copy is in Earlier versions.' });
        }
      } catch (error) {
        const body = error instanceof ApiError ? error.data : null;
        const text = body && typeof body === 'object' && 'error' in body && typeof body.error === 'string'
          ? body.error : errorMessage(error, 'Could not save the entry. Check it again before trying.');
        setNotice({ text, error: true });
      }
      setDialog(null);
      await reload();
    });
  };

  const step = nextStepText(summary, items.length, canSign, readOnly, signed?.event?.type === 'exported');
  const exportBadge = signedExportText(signed);
  const journalLabel = signed?.journal_number ?? 'from this entry';

  return <article className="space-y-4" aria-labelledby={`title-${entryKey(entry)}`}>
    <h3 id={entryKey(entry)} tabIndex={-1} className="sr-only">{entryName(summary)} for {formatDate(entry.date)}</h3>
    <div className="rounded-xl border border-primary-200 bg-primary-50 p-4 sm:p-6">
      {isVoid && <div className="mb-3 space-y-1">
        <p id={`title-${entryKey(entry)}`} className="break-words text-lg font-semibold">{entryName(summary)} · {formatDate(entry.date)}</p>
        {entry.date.slice(0, 4) !== payday.pay_date.slice(0, 4) && <p className="text-sm text-gray-800">
          This void is dated {formatDate(entry.date)}, in a different year from its {formatDate(payday.pay_date)} payday.
        </p>}
      </div>}
      {!isVoid && <span id={`title-${entryKey(entry)}`} className="sr-only">Payday entry</span>}
      <h3 ref={nextStep} tabIndex={-1} className="text-sm font-semibold text-primary-900">Next step</h3>
      <div className="mt-1 flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
        <div className="min-w-0">
          <p className="break-words text-lg font-semibold text-gray-950">{step.text}</p>
          {exportBadge && <p className="mt-0.5 text-sm text-gray-700">{exportBadge}</p>}
        </div>
        {step.action === 'choose' && <Button className={target} onClick={() => chooseHeading.current?.focus()}>Choose accounts</Button>}
        {step.action === 'sign' && <Button className={target} disabled={refreshing} onClick={() => setDialog('sign')}>Sign entry</Button>}
        <div className="flex flex-wrap items-center gap-2 empty:hidden">
          {next && openNext && <Button className={target} wrap onClick={openNext}>Next: {nextName(next)}</Button>}
          {summary.status === 'signed' && canSign && openExport && !isImported && (
            <Button variant="secondary" className={target} onClick={openExport}>QuickBooks file</Button>
          )}
          {step.action === 'withdraw' && <Button variant={summary.status === 'signed' ? 'ghost' : 'secondary'} className={target} disabled={refreshing} onClick={() => {
            setReason('');
            setAcknowledgeExported(false);
            setDialog('withdraw');
          }}>Withdraw signature</Button>}
        </div>
      </div>
      {summary.status === 'payroll_changed' && hasBeenInFile && (
        <div className="mt-3 space-y-2 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
          <p>
            {isImported
              ? `QuickBooks still has journal ${journalLabel}. Withdrawing or replacing it here does not change QuickBooks.`
              : signed?.export_status === 'refused'
                ? `Journal ${journalLabel} was downloaded in a QuickBooks file (marked refused). Check QuickBooks before withdrawing or replacing it here.`
                : signed?.export_status === 'never_arrived'
                  ? `A file was started by ${signed.latest_export?.by ?? 'someone'} on ${signed.latest_export ? signerDate(signed.latest_export.at) : 'an earlier date'}. ${signed.latest_export?.import_status_updated_by ?? 'Someone'} said it never arrived. Check QuickBooks before withdrawing or replacing it here.`
                  : `Journal ${journalLabel} was downloaded in a QuickBooks file and nobody has said whether it was imported. Check QuickBooks before withdrawing or replacing it here.`}
          </p>
          {reversingEntry && (
            <Button variant="secondary" className={target} onClick={() => document.getElementById(entryKey(reversingEntry))?.focus()}>
              Go to reversing entry
            </Button>
          )}
        </div>
      )}
      {notice && <p className={`mt-3 break-words text-sm ${notice.error ? 'text-red-800' : 'text-green-900'}`}
        role={notice.error ? 'alert' : 'status'}>{notice.text}</p>}
    </div>
    {items.length > 0 && !signed && !readOnly && <AccountSetup api={api} items={items} heading={chooseHeading} onReload={reload} onSaved={async () => {
      setNotice({ text: 'Accounts saved.' });
      await reload();
      nextStep.current?.focus({ preventScroll: true });
    }} />}
    <section className={`${panel} space-y-3`}>
      <h3 className="text-lg font-semibold">{shown === signed ? 'The signed entry' : 'The entry'}</h3>
      {shown.accounts ? <EntryTable accounts={shown.accounts} debit_cents={shown.debit_cents} credit_cents={shown.credit_cents} />
        : <p className="text-gray-700">Payday details are unavailable. The signed copy is below.</p>}
      {signed && shown !== signed && <SignedRecord copy={signed} />}
    </section>
    {entry.accounts && <EntryChecks data={data} loans={entry.loans} payday={!isVoid} />}
    <Dialog
      open={dialog !== null}
      onOpenChange={(open) => { if (!saving && !open) setDialog(null); }}
      dismissOnEscape={!saving}
      returnFocusRef={nextStep}
      onAfterClose={() => {
        const targetId = pendingFocusIdRef.current;
        if (!targetId) return;
        pendingFocusIdRef.current = null;
        document.getElementById(targetId)?.focus();
      }}
    >
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{dialog === 'withdraw' ? 'Withdraw this signature?' : 'Sign this entry?'}</DialogTitle>
          <DialogDescription>{dialog === 'withdraw' ? 'The signed copy will stay under Earlier versions.'
            : `${withRunType(`${formatDate(payday.pay_date)} payday`, payday)} · ${isVoid ? `${entryName(summary)}, ${formatDate(entry.date)} · ` : ''}${money(entry.debit_cents ?? 0)} · Signing as ${signer}`}</DialogDescription>
        </DialogHeader>
        <form className="mt-4 space-y-3" onSubmit={confirm}>
          {dialog === 'withdraw' && hasBeenInFile && (
            <div className="space-y-2 rounded-lg bg-amber-50 p-3 text-sm text-amber-950">
              {isImported ? (
                <p>
                  QuickBooks still has journal {journalLabel}. Withdrawing this signature here does not remove it from QuickBooks.
                </p>
              ) : signed?.export_status === 'refused' ? (
                <p>
                  Journal {journalLabel} was downloaded in a QuickBooks file (marked refused). Check QuickBooks before withdrawing this signature here.
                </p>
              ) : signed?.export_status === 'never_arrived' ? (
                <p>
                  A file was started by {signed.latest_export?.by ?? 'someone'} on {signed.latest_export ? signerDate(signed.latest_export.at) : 'an earlier date'}. {signed.latest_export?.import_status_updated_by ?? 'Someone'} said it never arrived. Check QuickBooks before withdrawing this signature here.
                </p>
              ) : (
                <p>
                  Journal {journalLabel} was downloaded in a QuickBooks file and nobody has said whether it was imported. Check QuickBooks before withdrawing this signature here.
                </p>
              )}
              {reversingEntry && (
                <div className="space-y-2">
                  <p>You can sign and download the reversing entry below to reverse this in QuickBooks.</p>
                  <Button
                    type="button"
                    variant="secondary"
                    className={target}
                    onClick={() => {
                      pendingFocusIdRef.current = entryKey(reversingEntry);
                      setDialog(null);
                    }}
                  >
                    Go to reversing entry
                  </Button>
                </div>
              )}
              <label className="flex min-h-11 cursor-pointer items-center gap-2 font-medium">
                <input
                  type="checkbox"
                  checked={acknowledgeExported}
                  onChange={(event) => setAcknowledgeExported(event.target.checked)}
                  className="size-5 shrink-0 rounded border-amber-700"
                />
                <span>
                  {isImported
                    ? `I understand QuickBooks still has journal ${journalLabel}`
                    : `I checked whether journal ${journalLabel} was imported into QuickBooks`}
                </span>
              </label>
            </div>
          )}
          {dialog === 'withdraw' && <label className="grid gap-1 text-sm font-medium">Reason for withdrawing
            <textarea className={field} required maxLength={500} value={reason} onChange={(event) => setReason(event.target.value)} />
          </label>}
          <DialogFooter className="gap-2">
            <Button variant="secondary" type="button" className={target} disabled={saving} onClick={() => setDialog(null)}>Cancel</Button>
            <Button type="submit" className={target} loading={saving}
              disabled={dialog === 'withdraw' && (!reason.trim() || (hasBeenInFile && !acknowledgeExported))}>
              {dialog === 'withdraw' ? 'Withdraw signature' : 'Confirm and sign'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  </article>;
}

function signedExportText(signed: BooksEntry['signed']) {
  if (!signed || !signed.export_status || signed.export_status === 'not_exported') return null;
  const num = signed.journal_number ? ` (${signed.journal_number})` : '';
  switch (signed.export_status) {
    case 'imported': return `Imported into QuickBooks${num}`;
    case 'refused': return `QuickBooks refused${num} — retry in QuickBooks file`;
    case 'never_arrived': return `Marked never arrived${num}`;
    case 'downloaded': return `In a QuickBooks file${num}`;
  }
}

function nextName({ payday, entry }: NextEntry) {
  return entry.kind === 'payday' ? withRunType(`${formatDate(payday.pay_date)} payday`, payday) : `${entryName(entry)}, ${formatDate(entry.date)}`;
}

function nextStepText(summary: EntrySummary, count: number, canSign: boolean, readOnly: boolean, closed: boolean): {
  text: string;
  action?: 'choose' | 'sign' | 'withdraw';
} {
  switch (summary.status) {
    case 'signed': return {
      text: summary.signed_at ? `Signed by ${summary.signed_by} on ${signerDate(summary.signed_at)}` : 'Signed',
      action: canSign && !closed ? 'withdraw' : undefined,
    };
    case 'payroll_changed': return {
      text: canSign && !closed ? 'Payroll changed after this was signed. Withdraw it and sign the new one.' : 'Payroll changed after this was signed.',
      action: canSign && !closed ? 'withdraw' : undefined,
    };
    case 'needs_accounts': return readOnly ? { text: 'This entry needs accounts.' }
      : { text: `Choose ${count} ${count === 1 ? 'account' : 'accounts'}`, action: 'choose' };
    case 'ready': return { text: canSign ? 'Check it, then sign' : 'Ready to sign', action: canSign ? 'sign' : undefined };
    case 'refused': return { text: summary.reason ?? 'Can’t be booked yet' };
  }
}
