import { useCallback, type ReactElement } from 'react';
import { Download, FileText, Mail, MapPin, TriangleAlert } from 'lucide-react';
import { Link } from 'react-router';
import { askManager } from './brand';
import type { TaxForm } from './contracts';
import { useBrand, useHideAmounts, useReadySession } from './contexts';
import { DeliveryConsentSection } from './consent';
import { EMPLOYEE_APP_UNAVAILABLE_MESSAGE } from './api';
import { useDownload } from './download';
import { focusHeadingOnNextScreen } from './focus';
import { pdfDownloadLabel } from './format';
import { Card, Chip, EmpButton, EmpButtonLink, LoadProblem, Page, Placeholder, SkeletonRows } from './ui';
import { useEmployeeData } from './useEmployeeData';
import { WITHHOLDING_PATH } from './withholding';

/**
 * How the paper copy reaches the employee, in plain words (§8a). Former
 * employees always get theirs by mail, at the last address on file.
 */
function PaperCopyLine(): ReactElement {
  const { state, isFormer } = useReadySession();
  const brand = useBrand();
  const delivery = isFormer ? 'mailed_last' : state.info.w2Delivery;
  if (delivery === 'mailed_last') {
    return (
      <p className="emp-inline-icon"><Mail aria-hidden="true" className="size-5 shrink-0" />Your paper copy is mailed to your last address on file.</p>
    );
  }
  if (delivery === 'mailed') {
    return (
      <p className="emp-inline-icon">
        <Mail aria-hidden="true" className="size-5 shrink-0" />
        <span>Your paper copy is mailed to your home address. <Link to="/my-info" className="emp-link-inline" onClick={focusHeadingOnNextScreen}>Check your address</Link></span>
      </p>
    );
  }
  if (delivery === 'handed_out') {
    return <p className="emp-inline-icon"><MapPin aria-hidden="true" className="size-5 shrink-0" />Your paper copy is handed out at work.</p>;
  }
  return <p className="text-neutral-700">You'll also get a paper copy. {askManager(brand, 'To find out how, ask your manager')}</p>;
}

/** The paper line under a contractor's 1099-NEC: paper still goes out. A contractor has no manager. */
function ContractorPaperLine(): ReactElement {
  const brand = useBrand();
  return <p className="text-neutral-700">You'll also get a paper copy. {askManager(brand, 'To find out how, ask your manager', true)}</p>;
}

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
        {form.kind === 'w2gu' ? <PaperCopyLine /> : <ContractorPaperLine />}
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
        <PaperCopyLine />
      </div>
    </Card>
  );
}

/**
 * A 1099 contractor's form before it's issued: where their 1099-NEC
 * (Copy B) will appear once staff post it.
 */
function ContractorPlaceholder(): ReactElement {
  return (
    <Card title="1099-NEC">
      <div className="space-y-4" data-testid="contractor-tax-forms">
        <Placeholder icon={FileText} title="Your 1099-NEC will appear here after it's issued">
          <p>It shows what you were paid as a contractor for the year, and any tax withheld.</p>
        </Placeholder>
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

export function TaxesTab(): ReactElement {
  const { state } = useReadySession();
  if (state.info.workerType === '1099') {
    return (
      <Page title="Tax forms">
        <div className="emp-cards-grid">
          {state.info.features.taxForms ? <TaxFormsList contractor /> : <ContractorPlaceholder />}
        </div>
      </Page>
    );
  }
  return (
    <Page title="Tax forms">
      <div className="emp-cards-grid">
        {state.info.features.taxForms ? <TaxFormsList contractor={false} /> : (
          <Card>
            <Placeholder icon={FileText} title="Your tax forms will show here">
              <p>Your W-2GU will be here when it's ready. You'll still get a paper copy, the same way as other years.</p>
            </Placeholder>
          </Card>
        )}
        {state.info.features.withholding && <Card title="Withholding (W-4)">
          <EmpButtonLink to={WITHHOLDING_PATH} variant="secondary" onClick={focusHeadingOnNextScreen}>View withholding and W-4 copies</EmpButtonLink>
        </Card>}
        {state.info.features.deliveryConsent && (
          <DeliveryConsentSection kinds={['w2gu']} />
        )}
      </div>
    </Page>
  );
}
