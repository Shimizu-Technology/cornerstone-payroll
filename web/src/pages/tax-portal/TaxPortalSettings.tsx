import { useEffect, useState, type ReactElement } from 'react';
import { Alert } from '@/components/ui/alert';
import { Button } from '@/components/ui/button';
import { LoadingRegion, Skeleton } from '@/components/ui/skeleton';
import { useActingLink } from '@/components/tax-portal/TaxPortalSession';
import { ViewOnlyNotice } from '@/components/tax-portal/ViewOnlyNotice';
import { isViewOnlyLink, taxPortalApi, type TaxPortalNotificationPreference, type TaxPortalPreferences } from '@/services/tax-portal';

const OPTIONS: Record<TaxPortalNotificationPreference, { label: string; detail: string }> = {
  email: { label: 'Email me', detail: 'Get an email when your return moves forward or we need something from you.' },
  action_needed: {
    label: 'Only when I need to do something',
    detail: 'Get an email when we need something from you, or your return is ready to sign or pick up.',
  },
  none: { label: 'Don’t email me', detail: 'Look here yourself. Our office may still contact you directly.' },
};

/** Your own email updates for this profile. They're yours alone: a spouse or representative sets their own. */
export function TaxPortalSettings(): ReactElement {
  const link = useActingLink();
  const [preferences, setPreferences] = useState<TaxPortalPreferences>();
  const [choice, setChoice] = useState<TaxPortalNotificationPreference>('email');
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<{ tone: 'success' | 'error'; text: string }>();

  useEffect(() => {
    const controller = new AbortController();
    setFailed(false);
    setPreferences(undefined);
    taxPortalApi.preferences(link.id, controller.signal)
      .then((value) => {
        if (controller.signal.aborted) return;
        setPreferences(value);
        setChoice(value.notification_preference);
      })
      .catch(() => { if (!controller.signal.aborted) setFailed(true); });
    return () => controller.abort();
  }, [link.id, attempt]);

  const save = async () => {
    if (!preferences || busy) return;
    setBusy(true);
    setMessage(undefined);
    try {
      const saved = await taxPortalApi.updatePreferences(link.id, choice);
      setPreferences(saved);
      setChoice(saved.notification_preference);
      setMessage({ tone: 'success', text: 'Saved.' });
    } catch {
      setMessage({ tone: 'error', text: 'Your choice couldn’t be saved. Nothing was changed; try again.' });
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="space-y-6">
      <div>
        <h1 className="font-display text-2xl font-extrabold text-neutral-950 sm:text-3xl">Settings</h1>
        <p className="mt-1 text-sm leading-6 text-neutral-600">Choose how you hear about this profile. This setting is only for you.</p>
      </div>
      {failed ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>Your settings couldn’t be loaded.</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !preferences ? (
        <LoadingRegion label="Loading your settings"><Skeleton className="h-32 w-full" /></LoadingRegion>
      ) : (
        <section aria-labelledby="portal-email-title" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-5">
          <h2 id="portal-email-title" className="text-lg font-bold text-neutral-950">Email updates</h2>
          {preferences.emails_on_hold && <Alert tone="warning">Emails aren’t on yet. Please check here or call us.{preferences.editable && ' Your choice below is kept for when they start.'}</Alert>}
          {!preferences.editable || isViewOnlyLink(link) ? (
            <>
              <ViewOnlyNotice />
              <p className="text-sm text-neutral-800">Current choice: <span className="font-semibold">{OPTIONS[preferences.notification_preference].label}</span></p>
            </>
          ) : (
            <>
              <fieldset className="space-y-2">
                <legend className="sr-only">Email updates</legend>
                {preferences.options.map((option) => (
                  <label key={option} className="flex min-h-11 cursor-pointer items-start gap-3 rounded-xl border border-neutral-200 p-3 has-[:checked]:border-primary-300 has-[:checked]:bg-primary-50/60">
                    <input type="radio" name="portal-email-updates" value={option} checked={choice === option} onChange={() => setChoice(option)} className="mt-1 h-5 w-5 shrink-0" />
                    <span>
                      <span className="block font-semibold text-neutral-950">{OPTIONS[option].label}</span>
                      <span className="block text-sm text-neutral-600">{OPTIONS[option].detail}</span>
                    </span>
                  </label>
                ))}
              </fieldset>
              {message && <Alert tone={message.tone}>{message.text}</Alert>}
              <Button type="button" loading={busy} disabled={choice === preferences.notification_preference} onClick={() => { void save(); }}>Save</Button>
            </>
          )}
        </section>
      )}
    </div>
  );
}
