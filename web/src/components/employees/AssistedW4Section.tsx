import { isReverificationCancelledError } from '@clerk/react/errors';
import { useCallback, useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { Download, FileCheck2, ShieldAlert, UserCheck } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { useAuth } from '@/contexts/AuthContext';
import { stopAnalyticsForAssistedW4 } from '@/lib/analytics';
import { formatDate } from '@/lib/display-date';
import { saveBlob } from '@/lib/save-blob';
import { useOptionalStepUpRequest } from '@/lib/useOptionalStepUpRequest';
import { stepUpErrorMessage } from '@/lib/useStepUpRequest';
import { ApiError } from '@/services/api';
import {
  clearPendingLaunchGrant,
  isClientW4PdfAccessDenied,
  setPendingLaunchGrant,
  w4AssistedApi,
  type AssistedW4Audience,
  type AssistedW4CopiesResponse,
  type AssistedW4Eligibility,
  type AssistedW4LaunchPayload,
  type AssistedW4LaunchResult,
} from '@/services/w4-assisted';

interface AssistedW4SectionProps {
  companyId: number;
  employeeId: number;
  employeeName: string;
  employeeActive: boolean;
  audience: AssistedW4Audience;
  w4AssistedSigningEnabled: boolean;
  w4DigitalEnabled: boolean;
  readOnly?: boolean;
}

const DEFAULT_ERROR = 'The request could not be completed.';
const SIGNING_MODE_LABELS: Record<string, string> = {
  self_service: 'Self-service',
  assisted_in_person: 'Assisted in person',
  paper: 'Paper',
};
const REVIEW_STATUS_LABELS: Record<string, string> = {
  pending: 'Pending review',
  approved: 'Applied',
  rejected: 'Invalid',
  superseded: 'Superseded',
};

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : DEFAULT_ERROR;
}

export function AssistedW4Section({
  companyId,
  employeeId,
  employeeName,
  employeeActive,
  audience,
  w4AssistedSigningEnabled,
  w4DigitalEnabled,
  readOnly = false,
}: AssistedW4SectionProps): ReactElement | null {
  const navigate = useNavigate();
  const { signOut } = useAuth();

  const [eligibility, setEligibility] = useState<AssistedW4Eligibility | null>(null);
  const [eligibilityLoading, setEligibilityLoading] = useState(false);
  const [eligibilityError, setEligibilityError] = useState('');

  const [formYear, setFormYear] = useState<number>(2026);
  const [idType, setIdType] = useState('');
  const [attestationConfirmed, setAttestationConfirmed] = useState(false);
  const [launching, setLaunching] = useState(false);
  const [launchError, setLaunchError] = useState('');

  const [copiesData, setCopiesData] = useState<AssistedW4CopiesResponse | null>(null);
  const [copiesLoading, setCopiesLoading] = useState(false);
  const [copiesError, setCopiesError] = useState('');
  const [clientCopyDenied, setClientCopyDenied] = useState(false);

  const [selectedSignatureId, setSelectedSignatureId] = useState<string>('');
  const [copyIdType, setCopyIdType] = useState('');
  const [copyIdChecked, setCopyIdChecked] = useState(false);
  const [issuingCopy, setIssuingCopy] = useState(false);
  const [copyActionError, setCopyActionError] = useState('');
  const [copyActionNotice, setCopyActionNotice] = useState('');

  const assistedEnabled = w4DigitalEnabled && w4AssistedSigningEnabled;
  const showLaunchCard = assistedEnabled && employeeActive;
  const showCopiesCard = assistedEnabled;

  const launchWithStepUp = useOptionalStepUpRequest(
    (token: string, payload: AssistedW4LaunchPayload) =>
      w4AssistedApi.launchWithToken(token, audience, companyId, employeeId, payload),
    { notifyMfaRequired: false },
  );

  const loadEligibility = useCallback(async (signal?: AbortSignal) => {
    if (!showLaunchCard) return;
    setEligibilityLoading(true);
    setEligibilityError('');
    try {
      const { data } = await w4AssistedApi.eligibility(audience, companyId, employeeId, signal);
      if (signal?.aborted) return;
      if (!data || !Array.isArray(data.offered_years) || !Array.isArray(data.id_types)) {
        setEligibility(null);
        return;
      }
      setEligibility(data);
      if (data.offered_years.length > 0) {
        setFormYear((current) => (data.offered_years.includes(current) ? current : data.offered_years[0]));
      }
    } catch (error) {
      if (!signal?.aborted) {
        setEligibilityError(errorMessage(error));
      }
    } finally {
      if (!signal?.aborted) setEligibilityLoading(false);
    }
  }, [audience, companyId, employeeId, showLaunchCard]);

  const loadCopies = useCallback(async (signal?: AbortSignal) => {
    if (!showCopiesCard) return;
    setCopiesLoading(true);
    setCopiesError('');
    setClientCopyDenied(false);
    try {
      const { data } = await w4AssistedApi.copies(audience, companyId, employeeId, signal);
      if (signal?.aborted) return;
      if (!data || !Array.isArray(data.copies) || !Array.isArray(data.id_types)) {
        setCopiesData(null);
        return;
      }
      setCopiesData(data);
      setSelectedSignatureId((current) => {
        const keyOf = (item: AssistedW4CopiesResponse['copies'][number]) =>
          `${item.copy_kind ?? 'electronic'}:${item.id}`;
        if (current && data.copies.some((item) => keyOf(item) === current)) return current;
        return data.copies[0] ? keyOf(data.copies[0]) : '';
      });
    } catch (error) {
      if (signal?.aborted) return;
      if (isClientW4PdfAccessDenied(error)) {
        setClientCopyDenied(true);
      } else if (error instanceof ApiError && error.status === 404) {
        setCopiesData(null);
      } else {
        setCopiesError(errorMessage(error));
      }
    } finally {
      if (!signal?.aborted) setCopiesLoading(false);
    }
  }, [audience, companyId, employeeId, showCopiesCard]);

  useEffect(() => {
    const controller = new AbortController();
    void loadEligibility(controller.signal);
    void loadCopies(controller.signal);
    return () => controller.abort();
  }, [loadEligibility, loadCopies]);

  if (!showLaunchCard && !showCopiesCard) return null;

  async function handleLaunch(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (launching || readOnly || !eligibility?.eligible) return;
    if (!idType) {
      setLaunchError('Choose the type of government photo ID you checked.');
      return;
    }
    if (!attestationConfirmed) {
      setLaunchError('Confirm the in-person photo ID check attestation before handing over the device.');
      return;
    }

    setLaunching(true);
    setLaunchError('');
    let issuedGrant: string | null = null;
    try {
      const response = await launchWithStepUp({
        form_year: formYear,
        assisted_id_type: idType,
        attestation_confirmed: true,
      });
      const parsed = await response.json().catch(() => null) as { data?: AssistedW4LaunchResult; error?: string } | null;
      if (!response.ok || !parsed?.data?.launch_grant) {
        throw new ApiError(stepUpErrorMessage(parsed, 'Could not start assisted W-4 signing.'), response.status, undefined, parsed);
      }
      issuedGrant = parsed.data.launch_grant;

      // Confirmed manager sign-out before opening the isolated employee screen.
      // onSignedOut hands off to /assisted-w4 before React clears the user so
      // ProtectedRoute never hijacks the navigation to /login.
      let handedOff = false;
      await signOut({
        deferAccountClear: true,
        onSignedOut: () => {
          if (issuedGrant) {
            stopAnalyticsForAssistedW4();
            setPendingLaunchGrant(issuedGrant);
            handedOff = true;
            navigate('/assisted-w4', { replace: true });
          }
        },
      });
      if (!handedOff && issuedGrant) {
        stopAnalyticsForAssistedW4();
        setPendingLaunchGrant(issuedGrant);
        navigate('/assisted-w4', { replace: true });
      }
    } catch (error) {
      clearPendingLaunchGrant();
      if (issuedGrant) {
        await w4AssistedApi.abortGrant(issuedGrant, 'signout_failed').catch(() => {});
        setLaunchError('Could not sign you out of Payroll. Assisted W-4 signing was cancelled and no employee screen was opened.');
      } else if (isReverificationCancelledError(error)) {
        setLaunchError('Identity confirmation was cancelled. Nothing was changed.');
      } else {
        setLaunchError(errorMessage(error));
      }
    } finally {
      setLaunching(false);
    }
  }

  async function handleIssueCopy(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (issuingCopy || readOnly || !selectedSignatureId) return;
    if (!copyIdType) {
      setCopyActionError('Choose the type of government photo ID you checked.');
      return;
    }
    if (!copyIdChecked) {
      setCopyActionError('Confirm you checked the worker’s government photo ID in person.');
      return;
    }

    setIssuingCopy(true);
    setCopyActionError('');
    setCopyActionNotice('');
    try {
      const [kind, rawId] = selectedSignatureId.includes(':')
        ? selectedSignatureId.split(':')
        : ['electronic', selectedSignatureId];
      const numericId = Number(rawId);
      const download = await w4AssistedApi.issueInPersonCopy(audience, companyId, employeeId, {
        ...(kind === 'paper' ? { election_id: numericId } : { signature_id: numericId }),
        assisted_id_type: copyIdType,
        id_checked_confirmed: true,
      });
      saveBlob(download.blob, download.filename || 'form-w4-masked.pdf');
      setCopyIdChecked(false);
      setCopyActionNotice('Masked Form W-4 copy downloaded and recorded in the audit log.');
    } catch (error) {
      setCopyActionError(errorMessage(error));
    } finally {
      setIssuingCopy(false);
    }
  }

  return (
    <div className="space-y-6">
      {showLaunchCard && (
        <Card>
          <CardHeader className="flex-row items-start justify-between gap-4">
            <div>
              <CardTitle>In-person assisted Form W-4 signing</CardTitle>
              <p className="mt-1.5 text-sm text-neutral-600">
                Let an employee without an account complete and sign Form W-4 on this device after an in-person photo ID check.
              </p>
            </div>
            <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-primary-50 text-primary-700" aria-hidden="true">
              <UserCheck className="h-5 w-5" />
            </span>
          </CardHeader>
          <CardContent className="space-y-4">
            {eligibilityLoading && <p role="status" className="text-sm text-neutral-600">Checking eligibility…</p>}
            {eligibilityError && <Alert tone="error" role="alert">{eligibilityError}</Alert>}
            {readOnly && (
              <Alert tone="info">Assisted W-4 signing is disabled in read-only or Support View sessions.</Alert>
            )}
            {eligibility && !eligibility.eligible && (
              <Alert tone="warning" role="status">
                <ul className="list-disc space-y-1 pl-4 text-sm">
                  {eligibility.reasons.map((reason) => <li key={reason}>{reason}</li>)}
                </ul>
              </Alert>
            )}
            {eligibility?.eligible && !readOnly && (
              <form className="space-y-4" onSubmit={(event) => void handleLaunch(event)} autoComplete="off">
                {eligibility.has_open_session && (
                  <Alert tone="warning">
                    An assisted signing session is already open for this employee. Starting a new one replaces it.
                  </Alert>
                )}
                <div className="rounded-xl border border-amber-200 bg-amber-50 p-3.5 text-sm text-amber-950">
                  <div className="flex items-start gap-2.5">
                    <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0 text-amber-700" aria-hidden="true" />
                    <p>
                      Starting assisted signing signs you out of Payroll on this device and opens a locked screen for the employee only. You will need to sign back in after they finish.
                    </p>
                  </div>
                </div>

                {eligibility.offered_years.length > 1 && (
                  <div>
                    <label htmlFor="assisted-w4-year" className="block text-sm font-medium text-neutral-800">
                      Form W-4 year
                    </label>
                    <select
                      id="assisted-w4-year"
                      className="mt-1.5 block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3 text-sm text-neutral-900"
                      value={formYear}
                      disabled={launching}
                      onChange={(event) => setFormYear(Number(event.target.value))}
                    >
                      {eligibility.offered_years.map((year) => (
                        <option key={year} value={year}>{year} Form W-4</option>
                      ))}
                    </select>
                  </div>
                )}

                <div>
                  <label htmlFor="assisted-w4-id-type" className="block text-sm font-medium text-neutral-800">
                    Government photo ID checked
                  </label>
                  <select
                    id="assisted-w4-id-type"
                    required
                    className="mt-1.5 block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3 text-sm text-neutral-900"
                    value={idType}
                    disabled={launching}
                    onChange={(event) => setIdType(event.target.value)}
                  >
                    <option value="">Select photo ID type…</option>
                    {eligibility.id_types.map((option) => (
                      <option key={option.value} value={option.value}>{option.label}</option>
                    ))}
                  </select>
                  <p className="mt-1 text-xs text-neutral-600">
                    No ID photo or ID number is collected or stored.
                  </p>
                </div>

                <label className="flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-900">
                  <input
                    type="checkbox"
                    className="mt-1 h-4 w-4 shrink-0"
                    checked={attestationConfirmed}
                    disabled={launching}
                    onChange={(event) => setAttestationConfirmed(event.target.checked)}
                  />
                  <span>
                    I verified this person in front of me against their government photo ID and matched the name to the worker record for <strong>{employeeName}</strong>.
                  </span>
                </label>

                {launchError && <Alert tone="error" role="alert">{launchError}</Alert>}

                <div className="flex flex-wrap items-center gap-3">
                  <Button
                    type="submit"
                    disabled={launching || !idType || !attestationConfirmed}
                    className="min-h-11"
                  >
                    {launching ? 'Locking device…' : 'Lock device and hand to employee'}
                  </Button>
                </div>
              </form>
            )}
          </CardContent>
        </Card>
      )}

      {showCopiesCard && (clientCopyDenied || copiesLoading || copiesError || (copiesData && copiesData.copies.length > 0)) && (
        <Card>
          <CardHeader className="flex-row items-start justify-between gap-4">
            <div>
              <CardTitle>In-person masked Form W-4 copy</CardTitle>
              <p className="mt-1.5 text-sm text-neutral-600">
                Print or provide a masked PDF copy of an electronically signed Form W-4 after checking the worker’s government photo ID in person (works for active and former workers without accounts).
              </p>
            </div>
            <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-neutral-100 text-neutral-700" aria-hidden="true">
              <FileCheck2 className="h-5 w-5" />
            </span>
          </CardHeader>
          <CardContent className="space-y-4">
            {copiesLoading && <p role="status" className="text-sm text-neutral-600">Loading signed W-4 copies…</p>}
            {copiesError && <Alert tone="error" role="alert">{copiesError}</Alert>}
            {clientCopyDenied && (
              <Alert tone="info" role="status">
                Client manager W-4 PDF access is off for this company. Ask Cornerstone staff to fulfill this worker’s in-person copy request directly.
              </Alert>
            )}
            {copiesData && copiesData.copies.length > 0 && (
              <>
                <div className="flex flex-wrap gap-2">
                  {copiesData.copies.map((copy) => (
                    <Badge key={`${copy.copy_kind ?? 'electronic'}:${copy.id}`} variant={copy.status === 'approved' ? 'success' : 'default'}>
                      {copy.form_year} W-4 · {formatDate(copy.received_on)} · {SIGNING_MODE_LABELS[copy.signing_mode] || copy.signing_mode} ({REVIEW_STATUS_LABELS[copy.status] || copy.status})
                    </Badge>
                  ))}
                </div>
                {!readOnly && (
                  <form className="space-y-4" onSubmit={(event) => void handleIssueCopy(event)} autoComplete="off">
                    {copiesData.copies.length > 1 && (
                      <div>
                        <label htmlFor="in-person-copy-signature" className="block text-sm font-medium text-neutral-800">
                          Form W-4 copy
                        </label>
                        <select
                          id="in-person-copy-signature"
                          className="mt-1.5 block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3 text-sm text-neutral-900"
                          value={selectedSignatureId}
                          disabled={issuingCopy}
                          onChange={(event) => setSelectedSignatureId(event.target.value)}
                        >
                          {copiesData.copies.map((copy) => {
                            const key = `${copy.copy_kind ?? 'electronic'}:${copy.id}`;
                            return (
                              <option key={key} value={key}>
                                {copy.form_year} Form W-4 — received {formatDate(copy.received_on)} ({SIGNING_MODE_LABELS[copy.signing_mode] || copy.signing_mode})
                              </option>
                            );
                          })}
                        </select>
                      </div>
                    )}

                    <div>
                      <label htmlFor="in-person-copy-id-type" className="block text-sm font-medium text-neutral-800">
                        Government photo ID checked
                      </label>
                      <select
                        id="in-person-copy-id-type"
                        required
                        className="mt-1.5 block min-h-11 w-full rounded-xl border border-neutral-300 bg-white px-3 text-sm text-neutral-900"
                        value={copyIdType}
                        disabled={issuingCopy}
                        onChange={(event) => setCopyIdType(event.target.value)}
                      >
                        <option value="">Select photo ID type…</option>
                        {copiesData.id_types.map((option) => (
                          <option key={option.value} value={option.value}>{option.label}</option>
                        ))}
                      </select>
                    </div>

                    <label className="flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 bg-neutral-50 p-3 text-sm text-neutral-900">
                      <input
                        type="checkbox"
                        className="mt-1 h-4 w-4 shrink-0"
                        checked={copyIdChecked}
                        disabled={issuingCopy}
                        onChange={(event) => setCopyIdChecked(event.target.checked)}
                      />
                      <span>
                        I checked <strong>{employeeName}</strong>’s government photo ID in person before issuing this masked W-4 copy.
                      </span>
                    </label>

                    {copyActionError && <Alert tone="error" role="alert">{copyActionError}</Alert>}
                    {copyActionNotice && <Alert tone="success" role="status">{copyActionNotice}</Alert>}

                    <Button
                      type="submit"
                      variant="outline"
                      disabled={issuingCopy || !copyIdType || !copyIdChecked}
                      className="min-h-11 gap-2"
                    >
                      <Download className="h-4 w-4" aria-hidden="true" />
                      {issuingCopy ? 'Downloading masked copy…' : 'Issue masked W-4 copy (PDF)'}
                    </Button>
                  </form>
                )}
              </>
            )}
          </CardContent>
        </Card>
      )}
    </div>
  );
}
