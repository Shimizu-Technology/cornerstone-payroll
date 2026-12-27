import { useCallback, type ReactElement } from 'react';
import { Download, FileText, TriangleAlert } from 'lucide-react';
import type { TaxForm } from './contracts';
import { useHideAmounts, useReadySession } from './contexts';
import { DeliveryConsentSection } from './consent';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE } from './api';
import { useDownload } from './download';
import { focusHeadingOnNextScreen } from './focus';
import { pdfDownloadLabel } from './format';
import { Card, Chip, EmpButton, EmpButtonLink, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { useEmployeeData } from './useEmployeeData';
import { WITHHOLDING_PATH } from './withholding';
import { ContractorPaperLine, TaxFormDue, W2PaperLine } from './taxFormTiming';
import { PaperW4 } from './w4Paper';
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

function TaxFormCard({ form }: { form: TaxForm }): ReactElement {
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
        {form.kind === 'w2gu' ? <W2PaperLine /> : <ContractorPaperLine />}
      </div>
    </Card>
  );
}

function W2Placeholder(): ReactElement {
  return (
    <Card title="W-2GU">
      <div className="space-y-4">
        <Placeholder icon={FileText} title="Your W-2GU will be posted here when it's ready">
          <p>Your Wage and Tax Statement for the year. It shows your wages and the taxes withheld from your pay.</p>
        </Placeholder>
        <TaxFormDue kind="w2gu" />
        <W2PaperLine />
      </div>
    </Card>
  );
}

/**
 * A 1099 contractor's form before it's issued: where their 1099-NEC
 * (Copy B) will appear once staff post it.
 */
function ContractorPlaceholder({ inApp = true }: { inApp?: boolean }): ReactElement {
  return (
    <Card title="1099-NEC">
      <div className="space-y-4" data-testid="contractor-tax-forms">
        <Placeholder icon={FileText} title={inApp ? "Your 1099-NEC will be posted here when it's ready" : 'Your 1099-NEC comes on paper'}>
          <p>It shows what you were paid as a contractor for the year, and any tax withheld.</p>
        </Placeholder>
        <TaxFormDue kind="form_1099_nec" />
        <ContractorPaperLine />
      </div>
    </Card>
  );
}

/**
 * The worker's posted forms, newest year first. An employee's W-2GU or a
 * contractor's 1099-NEC keeps its placeholder until one is posted; a
 * worker reclassified mid-year also sees the other form they were given.
 */
function TaxFormsList({ contractor }: { contractor: boolean }): ReactElement {
  // Fetched on every visit, so a copy withdrawn since the last one shows as withdrawn.
  const { state, reload } = useEmployeeData<TaxForm[]>('tax-forms', (api, linkId, signal) => api.taxForms(linkId, signal),
    { refreshOnEntry: true });
  if (state.status === 'loading') return <Card><SkeletonRows rows={2} label="Loading your tax forms" /></Card>;
  if (state.status === 'error') return <Card><LoadProblem kind={state.kind} onRetry={reload} what="your tax forms" /></Card>;
  // Newest year first; within a year, the W-2GU before the 1099-NEC, as the server lists them.
  const forms = [...state.data].sort((a, b) => b.taxYear - a.taxYear || b.kind.localeCompare(a.kind));
  const ownKind = contractor ? 'form_1099_nec' : 'w2gu';
  const placeholder = forms.some((form) => form.kind === ownKind) ? null : contractor ? <ContractorPlaceholder /> : <W2Placeholder />;
  return <>{placeholder}{forms.map((form) => <TaxFormCard key={form.id} form={form} />)}</>;
}

/**
 * The W-4 card for employees. With online signing on, the button changes it;
 * otherwise the W-4 on file (when shown here) and a paper W-4 with who to give it to.
 */
function W4Card(): ReactElement {
  const { state, readOnly } = useReadySession();
  const { withholding, w4Drafts } = state.info.features;
  const canSign = w4Drafts === true && !readOnly;
  return (
    <Card title="Tax taken from your pay (W-4)">
      <div className="space-y-4">
        {withholding && (
          <EmpButtonLink to={WITHHOLDING_PATH} variant={canSign ? 'primary' : 'secondary'} onClick={focusHeadingOnNextScreen}>
            {canSign ? 'Change your W-4' : 'See your W-4'}
          </EmpButtonLink>
        )}
        {!canSign && !readOnly && <PaperW4 />}
        {!withholding && readOnly && <p className="text-neutral-700">Your W-4 isn't shown in this app.</p>}
      </div>
    </Card>
  );
}

export function TaxesTab(): ReactElement {
  const { state } = useReadySession();
  if (state.info.workerType === '1099') {
    return (
      <Page title="Tax forms">
        <div className="emp-cards-grid">
          <W9RequestCard />
          {state.info.features.taxForms ? <TaxFormsList contractor /> : <ContractorPlaceholder inApp={false} />}
        </div>
      </Page>
    );
  }
  return (
    <Page title="Tax forms">
      <div className="emp-cards-grid">
        {state.info.features.taxForms ? <TaxFormsList contractor={false} /> : (
          <Card title="W-2GU">
            <div className="space-y-4">
              <Placeholder icon={FileText} title="Your W-2GU comes on paper">
                <p>Your Wage and Tax Statement for the year. Tax forms aren't posted in this app.</p>
              </Placeholder>
              <TaxFormDue kind="w2gu" />
              <W2PaperLine />
            </div>
          </Card>
        )}
        <W4Card />
        {state.info.features.deliveryConsent && (
          <DeliveryConsentSection kinds={['w2gu']} />
        )}
      </div>
    </Page>
  );
}
