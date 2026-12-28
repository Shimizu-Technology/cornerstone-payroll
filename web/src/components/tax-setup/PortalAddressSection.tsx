import { useEffect, useId, useState, type FormEvent, type ReactElement } from 'react';
import { Globe, Lock } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { controlClassName, FIELD_LABEL } from '@/components/ui/field-styles';
import { useSupportSession } from '@/lib/support-session';
import { portalHostFor, portalHostLabelProblem } from '@/lib/tax-portal-host';
import { ApiError } from '@/services/api';
import { taxPracticeAdminApi, type PortalHostStatus } from '@/services/tax-practice-admin';

/**
 * The firm's tax portal address, <name>.portal.<platform domain> (#990). It
 * can be set and previewed until the client portal is first turned on; after
 * that it's permanent, because clients' links and bookmarks rely on it.
 */
export function PortalAddressSection({ organizationId, clientPortalActive, onSaved }: {
  organizationId: number;
  /** The client portal switch's state: turning it on reloads this, so the address locks at once. */
  clientPortalActive: boolean;
  onSaved?: (message: string) => void;
}): ReactElement {
  const inputId = useId();
  const [status, setStatus] = useState<PortalHostStatus>();
  const [loadError, setLoadError] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [label, setLabel] = useState('');
  const [touched, setTouched] = useState(false);
  const [busy, setBusy] = useState(false);
  const [problem, setProblem] = useState<string>();
  // The Tax switches above say why; the address is only shown here.
  const supportSession = useSupportSession();

  useEffect(() => {
    const controller = new AbortController();
    setLoadError(undefined);
    taxPracticeAdminApi.portalHost(organizationId, controller.signal)
      .then((next) => {
        if (controller.signal.aborted) return;
        setStatus(next);
        setLabel(next.portal_host_label ?? '');
      })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        setLoadError(error instanceof ApiError && (error.status === 403 || error.status === 404)
          ? 'The portal address isn’t available to your login for this organization.'
          : 'The portal address couldn’t be loaded.');
      });
    return () => controller.abort();
  }, [organizationId, clientPortalActive, attempt]);

  if (loadError) {
    return (
      <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <span>{loadError}</span>
        <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
      </Alert>
    );
  }
  if (!status) return <p role="status" className="text-sm text-neutral-600">Loading the portal address…</p>;

  const base = status.portal_base_domain;
  const trimmed = label.trim().toLowerCase();
  const labelProblem = portalHostLabelProblem(trimmed);
  const preview = portalHostFor(trimmed, base);
  const unchanged = trimmed === (status.portal_host_label ?? '');

  const save = async (event: FormEvent) => {
    event.preventDefault();
    setTouched(true);
    if (busy || labelProblem || unchanged) return;
    setBusy(true);
    setProblem(undefined);
    try {
      const next = await taxPracticeAdminApi.updatePortalHost(organizationId, trimmed);
      setStatus(next);
      setLabel(next.portal_host_label ?? '');
      setTouched(false);
      onSaved?.(`Portal address saved: ${next.portal_host ?? trimmed}.`);
    } catch (error) {
      const code = error instanceof ApiError && error.data && typeof error.data === 'object' ? (error.data as { code?: unknown }).code : undefined;
      if (code === 'portal_host_label_locked') {
        setProblem('The tax portal has been turned on, so its address can’t change anymore.');
        setAttempt((value) => value + 1);
      } else if (error instanceof ApiError && /taken/i.test(error.message)) {
        setProblem('Another firm already uses that name. Choose another.');
      } else {
        setProblem(`${error instanceof ApiError && error.message ? error.message : 'The address couldn’t be saved.'} Nothing was changed.`);
      }
    } finally {
      setBusy(false);
    }
  };

  return (
    <section aria-labelledby={`${inputId}-title`} className="mt-4 space-y-3 rounded-xl border border-neutral-200 bg-neutral-50/60 p-3 sm:p-4">
      <h4 id={`${inputId}-title`} className="flex items-center gap-2 text-sm font-bold text-neutral-950">
        <Globe aria-hidden="true" className="h-4 w-4" />Portal address
      </h4>
      {status.locked ? (
        <div className="space-y-1">
          <p className="break-words text-base font-semibold text-neutral-950 [overflow-wrap:anywhere]">{status.portal_host ?? status.portal_host_label}</p>
          <p className="flex items-start gap-2 text-sm text-neutral-700">
            <Lock aria-hidden="true" className="mt-0.5 h-4 w-4 shrink-0" />
            This address is permanent because the tax portal has been turned on. Your clients’ links rely on it.
          </p>
        </div>
      ) : !base ? (
        <Alert tone="info">The platform’s portal web address isn’t set up yet, so a portal address can’t be chosen. A platform administrator sets it up.</Alert>
      ) : supportSession ? (
        <p className="break-words text-base font-semibold text-neutral-950 [overflow-wrap:anywhere]">
          {status.portal_host ?? 'No portal address chosen yet'}
        </p>
      ) : (
        <form noValidate onSubmit={(event) => { void save(event); }} className="space-y-3">
          {!status.portal_host_label && (
            <Alert tone="warning">Choose a portal address before turning on the tax portal. Your clients sign in there.</Alert>
          )}
          <div className="space-y-1.5">
            <label htmlFor={inputId} className={FIELD_LABEL}>Web address name</label>
            <div className="flex min-w-0 flex-col gap-1 sm:flex-row sm:items-center">
              <input
                id={inputId}
                value={label}
                maxLength={63}
                autoCapitalize="none"
                autoCorrect="off"
                spellCheck={false}
                aria-invalid={touched && labelProblem ? 'true' : 'false'}
                aria-describedby={`${inputId}-preview`}
                onChange={(event) => { setLabel(event.target.value.toLowerCase()); setProblem(undefined); }}
                onBlur={() => setTouched(true)}
                className={controlClassName('sm:max-w-56', { invalid: touched && Boolean(labelProblem) })}
              />
              <span className="break-all text-sm text-neutral-700">.portal.{base}</span>
            </div>
            <p id={`${inputId}-preview`} className="break-words text-sm text-neutral-700 [overflow-wrap:anywhere]">
              {touched && labelProblem
                ? <span className="text-danger-700">{labelProblem}</span>
                : preview ? <>Clients will sign in at <span className="font-semibold text-neutral-950">{preview}</span></> : 'Use lowercase letters, numbers and hyphens.'}
            </p>
          </div>
          <p className="text-sm text-neutral-600">You can change it until the tax portal is turned on. After that it’s permanent.</p>
          {problem && <Alert tone="error">{problem}</Alert>}
          <Button type="submit" variant="outline" loading={busy} disabled={unchanged}>Save address</Button>
        </form>
      )}
    </section>
  );
}
