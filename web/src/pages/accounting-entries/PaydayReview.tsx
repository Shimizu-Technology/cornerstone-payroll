import { useCallback, useEffect, useRef, useState, type FormEvent } from 'react';
import { ArrowLeft } from 'lucide-react';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogDescription, DialogFooter, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { formatDate } from '@/lib/display-date';
import { ApiError } from '@/services/api';
import type { BooksApi, BooksEntry, EntrySummary, Payday, PaydayDetail, SetupItem } from '@/services/books';
import { AccountSetup } from './AccountSetup';
import { EntryChecks, EntryTable, SignedRecord } from './EntryRecord';
import { entryKey, entryName, errorMessage, field, money, panel, signerDate, target, useBooksLoad, useBooksSave } from './review';

export function PaydayReview({ api, selection, signer, support, readOnly, onBack }: {
  api: BooksApi;
  selection: { payday: Payday; focus?: string };
  signer: string;
  support: boolean;
  readOnly: boolean;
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
  return <div className="space-y-4">
    <Button variant="ghost" className={target} onClick={onBack}><ArrowLeft aria-hidden className="size-4" /> Back to paydays</Button>
    {loading && <p role="status" className="text-gray-600">{data ? 'Checking the latest entry…' : 'Loading the payday…'}</p>}
    {error && <div className={panel}><p role="alert">{error}</p>
      <Button className={`${target} mt-2`} variant="secondary" onClick={() => void reload()}>Try again</Button></div>}
    {data && <>
      <h2 ref={paydayHeading} tabIndex={-1} className="text-xl font-semibold">
        {formatDate(payday.pay_date)} payday
      </h2>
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
        paydayDate={payday.pay_date} refreshing={loading || Boolean(error)} reload={reload} />)}
      {data.withdrawn.length > 0 && <section className={panel}>
        <h3 className="mb-2 text-lg font-semibold">Earlier versions</h3>
        {data.withdrawn.map((copy) => <SignedRecord key={copy.id} copy={copy} />)}
      </section>}
    </>}
  </div>;
}

function EntryReview({ entry, summary, items, data, api, signer, canSign, readOnly, paydayDate, refreshing, reload }: {
  entry: BooksEntry;
  summary: EntrySummary;
  items: SetupItem[];
  data: PaydayDetail;
  api: BooksApi;
  signer: string;
  canSign: boolean;
  readOnly: boolean;
  paydayDate: string;
  refreshing: boolean;
  reload: () => Promise<void>;
}) {
  const [dialog, setDialog] = useState<'sign' | 'withdraw' | null>(null);
  const [reason, setReason] = useState('');
  const [notice, setNotice] = useState<{ text: string; error?: boolean }>();
  const nextStep = useRef<HTMLHeadingElement>(null);
  const chooseHeading = useRef<HTMLHeadingElement>(null);
  const { saving, run } = useBooksSave();
  const payday = entry.kind === 'payday';
  const signed = entry.signed;
  const shown = summary.status === 'signed' && signed ? signed : entry;

  const confirm = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    const action = dialog;
    if (!action) return;
    void run(async () => {
      setNotice(undefined);
      try {
        if (action === 'sign') {
          const result = await api.sign(data.pay_period_id, entry);
          if (result.status === 'signed') setNotice({ text: 'Entry signed.' });
        } else if (signed) {
          await api.withdraw(signed.id, reason.trim());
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

  const next = nextStepText(summary, items.length, canSign, readOnly, signed?.event?.type === 'exported');
  return <article className="space-y-4" aria-labelledby={`title-${entryKey(entry)}`}>
    <h3 id={entryKey(entry)} tabIndex={-1} className="sr-only">{entryName(entry)} for {formatDate(entry.date)}</h3>
    <div className="rounded-xl border border-primary-200 bg-primary-50 p-4 sm:p-6">
      {!payday && <p id={`title-${entryKey(entry)}`} className="mb-3 text-lg font-semibold">Void entry · {formatDate(entry.date)}</p>}
      {payday && <span id={`title-${entryKey(entry)}`} className="sr-only">Payday entry</span>}
      <h3 ref={nextStep} tabIndex={-1} className="text-sm font-semibold text-primary-900">Next step</h3>
      <div className="mt-1 flex flex-wrap items-center justify-between gap-x-4 gap-y-2">
        <p className="min-w-0 break-words text-lg font-semibold text-gray-950">{next.text}</p>
        {next.action === 'choose' && <Button className={target} onClick={() => chooseHeading.current?.focus()}>Choose accounts</Button>}
        {next.action === 'sign' && <Button className={target} disabled={refreshing} onClick={() => setDialog('sign')}>Sign entry</Button>}
        {next.action === 'withdraw' && <Button variant="secondary" className={target} disabled={refreshing} onClick={() => {
          setReason('');
          setDialog('withdraw');
        }}>Withdraw signature</Button>}
      </div>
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
      {shown.lines ? <EntryTable lines={shown.lines} debit_cents={shown.debit_cents} credit_cents={shown.credit_cents} />
        : <p className="text-gray-700">Payday details are unavailable. The signed copy is below.</p>}
      {signed && shown !== signed && <SignedRecord copy={signed} />}
    </section>
    {entry.lines && <EntryChecks data={data} loans={entry.loans} payday={payday} />}
    <Dialog open={dialog !== null} onOpenChange={(open) => { if (!saving && !open) setDialog(null); }}
      dismissOnEscape={!saving} returnFocusRef={nextStep}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{dialog === 'withdraw' ? 'Withdraw this signature?' : 'Sign this entry?'}</DialogTitle>
          <DialogDescription>{dialog === 'withdraw' ? 'The signed copy will stay under Earlier versions.'
            : `${formatDate(paydayDate)} payday · ${!payday ? `Void on ${formatDate(entry.date)} · ` : ''}${money(entry.debit_cents ?? 0)} · Signing as ${signer}`}</DialogDescription>
        </DialogHeader>
        <form className="mt-4" onSubmit={confirm}>
          {dialog === 'withdraw' && <label className="grid gap-1 text-sm font-medium">Reason for withdrawing
            <textarea className={field} required maxLength={500} value={reason} onChange={(event) => setReason(event.target.value)} />
          </label>}
          <DialogFooter className="gap-2">
            <Button variant="secondary" type="button" className={target} disabled={saving} onClick={() => setDialog(null)}>Cancel</Button>
            <Button type="submit" className={target} loading={saving} disabled={dialog === 'withdraw' && !reason.trim()}>
              {dialog === 'withdraw' ? 'Withdraw signature' : 'Confirm and sign'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  </article>;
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
