import { useCallback, type ReactElement } from 'react';
import { Download, FileText, TriangleAlert } from 'lucide-react';
import type { TaxForm, TaxFormBox, TaxFormKind } from './contracts';
import { useHideAmounts, useReadySession } from './contexts';
import { DeliveryConsentSection } from './consent';
import { PayStubDeliveryChoice } from './paperless';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE } from './api';
import { useDownload } from './download';
import { focusHeadingOnNextScreen } from './focus';
import { formatMoney, pdfDownloadLabel } from './format';
import { Amount, HideAmountsToggle } from './HideAmounts';
import { Card, Chip, EmpButton, EmpButtonLink, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { useEmployeeData, type EmployeeData } from './useEmployeeData';
import { W4_FORM_PATH, WITHHOLDING_PATH } from './withholding';
import { ContractorPaperLine, TaxFormDue, W2PaperLine } from './taxFormTiming';
import { useDeliveryConsents, type DeliveryConsents } from './deliveryConsents';
import { useWhoToTell } from './helpContacts';
import { PaperW4Steps } from './w4Paper';
import { W9RequestCard } from './w9Card';

const FORM_TEXT = {
  w2gu: {
    name: 'W-2GU',
    file: 'w-2gu',
    about: (year: number) => `Your ${year} Wage and Tax Statement. It shows your wages and the taxes withheld from your pay.`,
    corrected: "We'll post it here when it's ready. The corrected form replaces the earlier one.",
  },
  // A withdrawn 1099-NEC isn't reposted in the app: the corrected form
  // goes out on paper.
  form_1099_nec: {
    name: '1099-NEC',
    file: '1099-nec',
    about: (year: number) => `Your ${year} Form 1099-NEC. It shows what you were paid as a contractor.`,
    corrected: "Your corrected 1099-NEC will be sent to you on paper. It replaces the earlier one.",
  },
} as const;

// The main boxes, named as the form names them, so a phone shows them
// without opening a PDF too small to read.
const AMOUNT_ROWS: Record<TaxFormKind, [TaxFormBox, string][]> = {
  w2gu: [
    ['box1', 'Wages (Box 1)'],
    ['box2', 'Guam income tax withheld (Box 2)'],
    ['box3', 'Social Security wages (Box 3)'],
    ['box4', 'Social Security tax withheld (Box 4)'],
    ['box5', 'Medicare wages (Box 5)'],
    ['box6', 'Medicare tax withheld (Box 6)'],
  ],
  form_1099_nec: [
    ['box1', 'What you were paid (Box 1)'],
    ['box4', 'Federal income tax withheld (Box 4)'],
  ],
};

/** The amounts printed on the posted copy, as the server read them from that copy's PDF. */
function FormAmounts({ form, name }: { form: TaxForm; name: string }): ReactElement | null {
  const amounts = form.amounts;
  if (!amounts) return null;
  return (
    <div className="space-y-2">
      <dl className="emp-totals" aria-label={`Amounts on your ${form.taxYear} ${name}`}>
        {AMOUNT_ROWS[form.kind].map(([box, label]) => {
          const amount = amounts[box];
          return amount ? <div key={box}><dt>{label}</dt><dd><Amount>{formatMoney(amount)}</Amount></dd></div> : null;
        })}
      </dl>
      <p className="emp-hint">As printed on your {name}. Download it to see every box.</p>
    </div>
  );
}

/** Loaded once for the page: the paperless answers, and who to name. */
interface PaperProps { consents: DeliveryConsents; who: string }

function TaxFormCard({ form, consents, who }: { form: TaxForm } & PaperProps): ReactElement {
  const { api, state: session } = useReadySession();
  const { hidden } = useHideAmounts();
  const linkId = session.link.id;
  const text = FORM_TEXT[form.kind];
  const fetchPdf = useCallback(() => api.taxFormPdf(linkId, form.id), [api, linkId, form.id]);
  const { state, start } = useDownload(fetchPdf, `${text.file}-${form.taxYear}${form.corrected ? '-corrected' : ''}.pdf`);
  const withdrawn = form.status === 'withdrawn';
  const buttonLabel = pdfDownloadLabel(`Download ${text.name} (PDF)`, hidden);
  return (
    <Card title={`${form.taxYear} ${text.name}`} action={form.corrected && !withdrawn ? <Chip tone="warn">Corrected</Chip> : undefined}>
      <div className="space-y-4">
        {withdrawn ? (
          <div className="emp-notice-inline emp-notice-warn" role="note">
            <p className="emp-inline-icon font-bold"><TriangleAlert aria-hidden="true" className="size-5 shrink-0" />A corrected form is being prepared</p>
            <p className="text-neutral-700">{text.corrected}</p>
          </div>
        ) : (
          <>
            <p className="text-neutral-700">{text.about(form.taxYear)}</p>
            <FormAmounts form={form} name={text.name} />
            <EmpButton block variant="secondary" className="emp-narrow-button" onClick={start} disabled={state === 'working'} aria-busy={state === 'working'}>
              <Download aria-hidden="true" className="size-6" />
              {state === 'working' ? 'Downloading…' : buttonLabel}
            </EmpButton>
            {state === 'failed' && <p className="emp-field-error" role="alert">Couldn't download the form. Try again.</p>}
            {state === 'offline' && <p className="emp-field-error" role="alert">You're offline. Connect to download the form.</p>}
            {state === 'network' && <p className="emp-field-error" role="alert">We couldn't reach the server. Check your Wi-Fi or signal.</p>}
            {state === 'employee_app_unavailable' && <p className="emp-field-error" role="alert">{EMPLOYEE_APP_UNAVAILABLE_MESSAGE}</p>}
          </>
        )}
        {form.kind === 'w2gu' ? <W2PaperLine consents={consents} who={who} /> : <ContractorPaperLine who={who} />}
      </div>
    </Card>
  );
}

/** The W-2GU still coming for `year`, the one the server says this worker is due. */
function W2Placeholder({ year, consents, who }: { year: number } & PaperProps): ReactElement {
  return (
    <Card title={`${year} W-2GU`}>
      <div className="space-y-4">
        <Placeholder icon={FileText} title={`Your ${year} W-2GU will be posted here when it's ready`}>
          <p>Your Wage and Tax Statement for the year. It shows your wages and the taxes withheld from your pay.</p>
        </Placeholder>
        <TaxFormDue kind="w2gu" />
        <W2PaperLine consents={consents} who={who} />
      </div>
    </Card>
  );
}

/** The same for a 1099 contractor: where their 1099-NEC (Copy B) will appear once staff post it. */
function ContractorPlaceholder({ year, who }: { year: number; who: string }): ReactElement {
  return (
    <Card title={`${year} 1099-NEC`}>
      <div className="space-y-4" data-testid="contractor-tax-forms">
        <Placeholder icon={FileText} title={`Your ${year} 1099-NEC will be posted here when it's ready`}>
          <p>It shows what you were paid as a contractor for the year, and any tax withheld.</p>
        </Placeholder>
        <TaxFormDue kind="form_1099_nec" />
        <ContractorPaperLine who={who} />
      </div>
    </Card>
  );
}

/** Nothing posted and nothing coming that the server knows of: says when a form would show, and promises none. */
function NoTaxForms({ contractor }: { contractor: boolean }): ReactElement {
  return (
    <Card title={contractor ? '1099-NEC' : 'W-2GU'}>
      <div data-testid="no-tax-forms">
        <Placeholder icon={FileText} title="No tax forms here yet">
          <p>{contractor
            ? 'Not every contractor gets a 1099-NEC. If you get one for a year, it goes here after that year ends.'
            : 'If you were paid as an employee during a year, your W-2GU for it goes here after that year ends.'}</p>
        </Placeholder>
      </div>
    </Card>
  );
}

/** With tax forms off in the app, a contractor's 1099-NEC comes on paper only. */
function ContractorPaperOnly({ who }: { who: string }): ReactElement {
  const { state } = useReadySession();
  const due = state.info.taxFormsDue;
  return (
    <Card title="1099-NEC">
      <div className="space-y-4" data-testid="contractor-tax-forms">
        <Placeholder icon={FileText} title={due ? 'Your 1099-NEC comes on paper' : 'A 1099-NEC comes on paper'}>
          <p>It shows what you were paid as a contractor for the year, and any tax withheld.{due ? '' : ' Not every contractor gets one.'}</p>
        </Placeholder>
        <TaxFormDue kind="form_1099_nec" />
        <p className="text-neutral-700" data-testid="nec-paper-line">To find out how it reaches you, ask {who}.</p>
      </div>
    </Card>
  );
}

/**
 * The worker's posted forms, newest year first, with the next one above them
 * until it's posted. The server names that year only for a worker who will get
 * a form for it, so nothing is promised without it. A worker reclassified
 * mid-year also sees the other form they were given.
 */
function TaxFormsList({ contractor, forms: { state, reload }, consents, who }: { contractor: boolean; forms: EmployeeData<TaxForm[]> } & PaperProps): ReactElement {
  const { state: session } = useReadySession();
  if (state.status === 'loading') return <Card><SkeletonRows rows={2} label="Loading your tax forms" /></Card>;
  if (state.status === 'error') return <Card><LoadProblem kind={state.kind} onRetry={reload} what="your tax forms" /></Card>;
  // Newest year first; within a year, the W-2GU before the 1099-NEC, as the server lists them.
  const forms = [...state.data].sort((a, b) => b.taxYear - a.taxYear || b.kind.localeCompare(a.kind));
  const ownKind = contractor ? 'form_1099_nec' : 'w2gu';
  const year = session.info.taxFormsDue?.taxYear;
  const coming = year !== undefined && !forms.some((form) => form.kind === ownKind && form.taxYear === year) ? year : null;
  return (
    <>
      {coming !== null && (contractor ? <ContractorPlaceholder year={coming} who={who} /> : <W2Placeholder year={coming} consents={consents} who={who} />)}
      {coming === null && forms.length === 0 && <NoTaxForms contractor={contractor} />}
      {forms.map((form) => <TaxFormCard key={form.id} form={form} consents={consents} who={who} />)}
    </>
  );
}

/**
 * The W-4 card for employees. With online signing on, the button changes it;
 * otherwise the W-4 on file (when shown here) and a paper W-4 with who to give it to.
 */
function W4Card({ who }: { who: string }): ReactElement {
  const { state, readOnly } = useReadySession();
  const { withholding, w4Drafts } = state.info.features;
  const canSign = w4Drafts === true && !readOnly;
  return (
    <Card title="Tax taken from your pay (W-4)">
      <div className="space-y-4">
        {/* Looking is its own way in, so nobody has to tap "Change" just to read it (wave 6 retest). */}
        {withholding && (
          <div className="flex flex-col gap-4">
            <EmpButtonLink to={WITHHOLDING_PATH} variant="secondary" onClick={focusHeadingOnNextScreen}>
              See what your W-4 says now
            </EmpButtonLink>
            {canSign && (
              // Straight to the form, as Home's W-4 card does; it sends anyone who can't sign yet back to the W-4 page.
              <EmpButtonLink to={W4_FORM_PATH} onClick={focusHeadingOnNextScreen}>
                Change your W-4
              </EmpButtonLink>
            )}
          </div>
        )}
        {!canSign && !readOnly && <PaperW4Steps who={who} />}
        {!withholding && readOnly && <p className="text-neutral-700">Your W-4 isn't shown in this app.</p>}
      </div>
    </Card>
  );
}

export function TaxesTab(): ReactElement {
  const { state, readOnly, isFormer } = useReadySession();
  const { features, w2Delivery, taxFormsDue } = state.info;
  const contractor = state.info.workerType === '1099';
  // Fetched on every visit, so a copy withdrawn since the last one shows as withdrawn.
  const forms = useEmployeeData<TaxForm[]>(features.taxForms ? 'tax-forms' : null, (api, linkId, signal) => api.taxForms(linkId, signal), { refreshOnEntry: true });
  const posted = (kind: TaxForm['kind']): boolean => forms.state.status === 'ready' && forms.state.data.some((form) => form.kind === kind);
  // A contractor sees no paperless W-2GU cards here, only the paper line on a W-2GU from when they were an employee.
  const consents = useDeliveryConsents({ enabled: features.deliveryConsent && (!contractor || posted('w2gu')) });
  // Ask who to name only when a line on this page names someone.
  const namesSomeone = contractor || posted('form_1099_nec') || (!readOnly && features.w4Drafts !== true)
    || (!isFormer && (w2Delivery === 'mailed' ? !features.profileRequests : w2Delivery !== 'handed_out'));
  const who = useWhoToTell({ enabled: namesSomeone });
  // Amounts on a posted form follow the same Show amounts switch as pay stubs.
  const amountsToggle = forms.state.status === 'ready' && forms.state.data.some((form) => form.amounts) ? <HideAmountsToggle /> : undefined;
  if (contractor) {
    return (
      <Page title="Tax forms" actions={amountsToggle}>
        <div className="emp-cards-grid">
          <W9RequestCard who={who} />
          {features.taxForms ? <TaxFormsList contractor forms={forms} consents={consents} who={who} /> : <ContractorPaperOnly who={who} />}
        </div>
      </Page>
    );
  }
  return (
    <Page title="Tax forms" actions={amountsToggle}>
      <div className="emp-cards-grid">
        {features.taxForms ? <TaxFormsList contractor={false} forms={forms} consents={consents} who={who} /> : (
          <Card title="W-2GU">
            <div className="space-y-4">
              <Placeholder icon={FileText} title={taxFormsDue ? 'Your W-2GU comes on paper' : 'A W-2GU comes on paper'}>
                <p>{taxFormsDue ? 'Your Wage and Tax Statement for the year.' : 'You get one, a Wage and Tax Statement, for each year you were paid as an employee.'} Tax forms aren't posted in this app.</p>
              </Placeholder>
              <TaxFormDue kind="w2gu" />
              <W2PaperLine consents={consents} who={who} only />
            </div>
          </Card>
        )}
        <W4Card who={who} />
        {features.deliveryConsent && (
          <DeliveryConsentSection kinds={['w2gu']} loaded={consents} />
        )}
        {/* People looked here for the pay stub choice too. */}
        <PayStubDeliveryChoice card loaded={consents} />
      </div>
    </Page>
  );
}
