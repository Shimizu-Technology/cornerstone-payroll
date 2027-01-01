import { sentenceStart } from '@/lib/firmName';
import { useCallback, useState, type ReactElement, type ReactNode } from 'react';
import { Navigate } from 'react-router';
import { Download } from 'lucide-react';
import { usePayrollFirmName, useHideAmounts, useReadySession } from './contexts';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE } from './api';
import { useDownload } from './download';
import { DeliveryNotice } from './deliveryNotice';
import { focusHeadingOnNextScreen } from './focus';
import { formatMoney, longDate, pdfDownloadLabel } from './format';
import { HideAmountsToggle } from './HideAmounts';
import { Card, Chip, EmpButton, EmpButtonLink, FormMessage, LoadProblem, Page, SkeletonRows } from './ui';
import { keepFormNames } from './formNames';
import { isSessionError, useEmployeeData } from './useEmployeeData';
import type { W4Entries, W4History, W4PaperCopy, W4SignatureHistory } from './w4-contracts';
import { PaperW4 } from './w4Paper';

export const WITHHOLDING_PATH = '/taxes/withholding';
export const W4_FORM_PATH = '/taxes/withholding/form';

const moneyFields: Record<string, string> = {
  step3_children_credit: 'Step 3(a) · Qualifying children',
  step3_other_dependents_credit: 'Step 3(b) · Other dependents',
  w4_dependent_credit: 'Step 3 · Total credits',
  w4_step4a_other_income: 'Step 4(a) · Other income',
  w4_step4b_deductions: 'Step 4(b) · Deductions',
  additional_withholding: 'Step 4(c) · Extra withholding per pay period',
};

const filingLabels: Record<string, string> = {
  single: 'Single or Married filing separately',
  married_separate: 'Single or Married filing separately',
  married: 'Married filing jointly or Qualifying surviving spouse',
  head_of_household: 'Head of household',
};

export function W4Selections({ entries, ssnLast4, hideAmounts = false, addressNote }: {
  entries: W4Entries; ssnLast4?: string; hideAmounts?: boolean;
  /** Shown under the mailing address: a new one is waiting for approval. */
  addressNote?: ReactNode;
}): ReactElement {
  const rows: [string, string][] = [];
  const string = (key: string): string => typeof entries[key] === 'string' ? entries[key] : '';
  if (ssnLast4) {
    rows.push(['Name', ['first_name', 'middle_initial', 'last_name'].map(string).filter(Boolean).join(' ')]);
    rows.push(['Mailing address', ['address_line1', 'address_line2', 'city', 'state', 'zip'].map(string).filter(Boolean).join(', ')]);
    rows.push(['Social Security number', `***-**-${ssnLast4}`]);
  }
  rows.push(['Nonresident alien for tax purposes', entries.nonresident_alien ? 'Yes' : 'No']);
  if (entries.nonresident_alien && typeof entries.nra_notation === 'boolean') {
    rows.push(['Nonresident Alien noted on this form', entries.nra_notation ? 'Yes' : 'No']);
  }
  rows.push(['Exemption from withholding', entries.withholding_exempt ? 'Claimed' : 'Not claimed']);
  if (!entries.withholding_exempt) {
    rows.push(['Filing status', filingLabels[string('filing_status')] ?? 'Blank']);
    rows.push(['Multiple jobs checkbox', entries.w4_step2_multiple_jobs ? 'Checked' : 'Unchecked']);
    for (const [field, label] of Object.entries(moneyFields)) {
      const value = string(field);
      if (value || ssnLast4) rows.push([label, value ? (hideAmounts ? '$•••' : formatMoney(value) ?? 'Blank') : 'Blank']);
    }
  }
  return <dl className="divide-y divide-neutral-200">
    {rows.map(([label, value]) => <div key={label} className="py-2">
      <dt className="text-sm font-semibold text-neutral-700">{label}</dt>
      <dd className="mt-0.5 break-words">{value}{label === 'Mailing address' && addressNote}</dd>
    </div>)}
  </dl>;
}

const extensions: Record<string, string> = { 'application/pdf': 'pdf', 'image/png': 'png', 'image/jpeg': 'jpg', 'image/webp': 'webp' };

export function W4Download({ id, receivedOn, year, paper }: { id: string; receivedOn: string; year: number | null; paper?: W4PaperCopy }): ReactElement {
  const { api, state } = useReadySession();
  const { hidden } = useHideAmounts();
  const linkId = state.link.id;
  const fetchCopy = useCallback(() => paper ? api.w4PaperDownload(linkId, id) : api.w4Pdf(linkId, id), [api, id, linkId, paper]);
  const extension = paper ? extensions[paper.content_type] ?? 'bin' : 'pdf';
  const { state: download, start } = useDownload(fetchCopy, `w-4-${paper ? 'paper' : year}-${receivedOn}.${extension}`, Boolean(paper));
  const label = paper ? `Download paper W-4 scan (${extension.toUpperCase()})` : 'Download signed W-4 (PDF)';
  return <div className="space-y-2">
    <EmpButton variant="secondary" className="emp-narrow-button" block onClick={start} disabled={download === 'working'}>
      <Download aria-hidden="true" className="size-5" />
      {download === 'working' ? 'Downloading…' : pdfDownloadLabel(label, hidden)}
    </EmpButton>
    {download === 'failed' && <FormMessage tone="bad">Couldn’t download your W-4 copy. Try again.</FormMessage>}
    {download === 'offline' && <FormMessage tone="bad">You’re offline. Connect to download your W-4 copy.</FormMessage>}
    {download === 'network' && <FormMessage tone="bad">We couldn’t reach the server. Check your connection and try again.</FormMessage>}
    {download === 'employee_app_unavailable' && <FormMessage tone="bad">{EMPLOYEE_APP_UNAVAILABLE_MESSAGE}</FormMessage>}
  </div>;
}

type History = { summary: W4History; uploads: W4PaperCopy[] };

const reviewLabels: Record<W4SignatureHistory['status'], string> = {
  pending: 'Pending review', applied: 'Applied', superseded: 'Superseded', invalid: 'Invalid',
};

function W4HistoryCards(): ReactElement {
  const { api, state: session, readOnly, reportError } = useReadySession();
  const firm = usePayrollFirmName();
  const { hidden } = useHideAmounts();
  const [discard, setDiscard] = useState<'idle' | 'confirm' | 'working' | 'failed' | 'done'>('idle');
  const { state, reload, update } = useEmployeeData<History>('w4-history', async (api, linkId, signal) => {
    const summary = await api.w4History(linkId, signal);
    return { summary, uploads: summary.paper_copies ? await api.w4PaperCopies(linkId, signal) : [] };
  });
  if (state.status === 'loading') return <Card><SkeletonRows rows={2} label="Loading your W-4 history" /></Card>;
  if (state.status === 'error') return <Card><LoadProblem kind={state.kind} onRetry={reload} what="your W-4 history" /></Card>;

  const { summary, uploads } = state.data;
  const signingOpen = !readOnly && session.info.features.w4Drafts === true;
  const election = summary.election;
  const copies = [
    ...summary.signatures.map((row) => ({ ...row, key: `signed-${row.id}`, paper: undefined, review: row })),
    ...uploads.map((paper) => ({ ...paper, year: paper.form_year, key: `paper-${paper.id}`, paper, review: undefined })),
  ].sort((first, second) => second.received_on.localeCompare(first.received_on));

  async function discardDraft(): Promise<void> {
    setDiscard('working');
    try {
      await api.discardW4Draft(session.link.id);
      update({ summary: { ...summary, has_draft: false }, uploads });
      setDiscard('done');
    } catch (error) {
      if (isSessionError(error)) reportError(error);
      setDiscard('failed');
    }
  }

  return <>
    <Card title="Current withholding" action={election && !election.withholding_exempt &&
      Object.keys(moneyFields).some((field) => Boolean(election[field])) ? <HideAmountsToggle /> : undefined}>
      <div className="space-y-3">
        {summary.locked_by_tax_agency && <p className="font-semibold">Locked by tax agency</p>}
        {election ? <>
          <p>In effect since {longDate(election.effective_on)}.</p>
          {election.default_withholding && <p>Your employer is using default withholding.</p>}
          {election.nonresident_alien && <p>{sentenceStart(firm)} figures your withholding by hand.</p>}
          <W4Selections entries={election} hideAmounts={hidden} />
        </> : <p>Your current withholding hasn’t been posted here yet.</p>}
        {signingOpen && summary.can_sign && discard !== 'working' && <EmpButtonLink to={W4_FORM_PATH} onClick={focusHeadingOnNextScreen} block>
          {summary.has_draft ? 'Resume W-4 draft' : election && !election.default_withholding ? 'Change my W-4' : 'Complete my W-4'}
        </EmpButtonLink>}
        {signingOpen && summary.has_draft && (discard === 'confirm' || discard === 'working' || discard === 'failed'
          ? <div className="space-y-2">
            <p>Discard your saved <span className="emp-nowrap">W-4</span> draft?</p>
            {discard === 'failed' && <FormMessage tone="bad">Couldn’t discard your draft. Try again.</FormMessage>}
            <div className="flex flex-wrap gap-2">
              <EmpButton variant="secondary" disabled={discard === 'working'} onClick={() => void discardDraft()}>
                {discard === 'working' ? 'Discarding…' : 'Yes, discard draft'}
              </EmpButton>
              <EmpButton variant="quiet" disabled={discard === 'working'} onClick={() => setDiscard('idle')}>Keep draft</EmpButton>
            </div>
          </div>
          : <EmpButton variant="quiet" onClick={() => setDiscard('confirm')}>Discard draft</EmpButton>)}
        {discard === 'done' && <FormMessage tone="good">Draft discarded.</FormMessage>}
        {!readOnly && (signingOpen
          ? <p className="text-neutral-700">You can give your employer a paper Form <span className="emp-nowrap">W-4</span>.</p>
          : <PaperW4 />)}
      </div>
    </Card>
    <Card title="W-4 history">
      {copies.length === 0 ? <p>You don’t have any <span className="emp-nowrap">W-4</span> copies here yet.</p> : <ul className="divide-y divide-neutral-200">
        {copies.map((copy) => <li key={copy.key} className="space-y-2 py-3 first:pt-0">
          <div className="flex flex-wrap items-center gap-2">
            <h3 className="font-bold">{keepFormNames(copy.year ? `${copy.year} W-4` : 'W-4')} · {copy.paper ? 'Paper scan' : 'Electronically signed'}</h3>
            {copy.paper?.replaced_by_upload_id && <Chip tone="neutral">Replaced scan</Chip>}
            {copy.review && <Chip tone={copy.review.status === 'invalid' ? 'bad' : 'neutral'}>{reviewLabels[copy.review.status]}</Chip>}
          </div>
          <p className="text-neutral-700">Received {longDate(copy.received_on)}</p>
          {copy.review?.status === 'invalid' && <p>
            We couldn’t use the <span className="emp-nowrap">W-4</span> you signed on {longDate(copy.received_on)}: {copy.review.rejection_reason}. Your withholding hasn’t changed.
            {!readOnly && keepFormNames(' Please sign a new one or give your manager a paper W-4.')}
          </p>}
          <W4Download id={copy.id} receivedOn={copy.received_on} year={copy.year} paper={copy.paper} />
        </li>)}
      </ul>}
    </Card>
  </>;
}

export function WithholdingScreen(): ReactElement {
  const { state } = useReadySession();
  if (!state.info.features.withholding) return <Navigate to="/taxes" replace />;
  return <Page title="Withholding (W-4)" before={<>
    <EmpButtonLink to="/taxes" variant="quiet" onClick={focusHeadingOnNextScreen}>Back to Tax forms</EmpButtonLink>
    <DeliveryNotice />
  </>}>
    <p className="emp-lead">{state.link.companyName}</p>
    <div className="emp-cards-grid"><W4HistoryCards /></div>
  </Page>;
}
