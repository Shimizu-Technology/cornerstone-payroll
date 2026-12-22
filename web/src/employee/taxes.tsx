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

function W2Card({ form }: { form: TaxForm }): ReactElement {
  const { api, state: session } = useReadySession();
  const { hidden } = useHideAmounts();
  const linkId = session.link.id;
  const fetchPdf = useCallback(() => api.taxFormPdf(linkId, form.id), [api, linkId, form.id]);
  const { state, start } = useDownload(fetchPdf, `w-2gu-${form.taxYear}.pdf`);
  const withdrawn = form.status === 'withdrawn';
  const buttonLabel = pdfDownloadLabel('Download W-2GU (PDF)', hidden);
  return (
    <Card title={`${form.taxYear} W-2GU`} action={form.corrected && !withdrawn ? <Chip tone="warn">Corrected</Chip> : undefined}>
      <div className="space-y-4">
        {withdrawn ? (
          <div className="emp-notice-inline emp-notice-warn" role="note">
            <p className="emp-inline-icon font-bold"><TriangleAlert aria-hidden="true" className="size-5 shrink-0" />A corrected form is being prepared</p>
            <p className="text-neutral-700">We'll post it here when it's ready. The corrected form replaces the earlier one.</p>
          </div>
        ) : (
          <>
            <p className="text-neutral-700">Your {form.taxYear} Wage and Tax Statement. It shows your wages and the taxes withheld from your pay.</p>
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
        <PaperCopyLine />
      </div>
    </Card>
  );
}

function TaxFormsList(): ReactElement {
  const { state, reload } = useEmployeeData<TaxForm[]>('tax-forms', (api, linkId, signal) => api.taxForms(linkId, signal));
  if (state.status === 'loading') return <Card><SkeletonRows rows={2} label="Loading your tax forms" /></Card>;
  if (state.status === 'error') return <Card><LoadProblem kind={state.kind} onRetry={reload} what="your tax forms" /></Card>;
  const forms = [...state.data].sort((a, b) => b.taxYear - a.taxYear);
  if (forms.length === 0) {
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
  return <>{forms.map((form) => <W2Card key={form.id} form={form} />)}</>;
}

/**
 * A 1099 contractor gets no W-2GU and has no W-4. Their 1099-NEC isn't
 * delivered in the app yet (a follow-up), so this says where it will be.
 */
function ContractorTaxForms(): ReactElement {
  return (
    <Card title="1099-NEC">
      <div className="space-y-4" data-testid="contractor-tax-forms">
        <Placeholder icon={FileText} title="Your 1099-NEC will appear here after it's issued">
          <p>It shows what you were paid as a contractor for the year. No taxes are withheld from contractor payments.</p>
        </Placeholder>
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
          <ContractorTaxForms />
        </div>
      </Page>
    );
  }
  return (
    <Page title="Tax forms">
      <div className="emp-cards-grid">
        {state.info.features.taxForms ? <TaxFormsList /> : (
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
