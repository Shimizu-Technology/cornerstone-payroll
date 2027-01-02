import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { Badge } from '@/components/ui/badge';
import { ActionFeedback } from '@/components/ui/action-feedback';
import { Alert } from '@/components/ui/alert';
import { useCompany } from '@/contexts/CompanyContext';
import { useOptionalAuth } from '@/contexts/AuthContext';
import { AskFirm } from '@/components/client-portal/AskFirm';
import { UnsavedPayrollChangesGuard } from '@/components/routing/UnsavedPayrollChangesGuard';
import { useFirmName } from '@/hooks/useFirmName';
import { formatGuamDateTime } from '@/lib/utils';
import {
  notificationSettingsApi,
  type NotificationDeliveryMode,
  type NotificationSettings as Settings,
  type RecentPortalAlert,
} from '@/services/portal-notifications-api';

const STATUS_LABELS: Record<RecentPortalAlert['status'], { label: string; variant: 'default' | 'success' | 'warning' | 'danger' | 'info' }> = {
  pending: { label: 'Waiting to send', variant: 'info' },
  sent: { label: 'Sent', variant: 'success' },
  failed: { label: 'Failed', variant: 'danger' },
  skipped: { label: 'Not emailed', variant: 'default' },
};

const SKIP_REASONS: Record<string, string> = {
  no_recipients: 'Nobody was set up to receive it.',
  preference_off: 'Your email setting for this was off.',
  coalesced: 'Covered by an earlier alert for the same conversation.',
  already_read: 'You opened it before the email was sent.',
  recipient_removed: 'You were removed from this client’s alert list.',
  access_revoked: 'Your access changed before it was sent.',
  resource_unavailable: 'The item is no longer available.',
  email_delivery_disabled: 'Emails were off.',
  email_not_configured: 'Email is not set up yet.',
  staging_contained: 'This is a practice copy of the app, so nothing was emailed.',
};

export function NotificationSettings(): ReactElement {
  const navigate = useNavigate();
  const { switchCompany } = useCompany();
  const auth = useOptionalAuth();
  const isClient = auth?.isClient === true;
  // A view-only login can't ask for a reminder for anyone.
  const showReminder = isClient && auth?.isClientViewer !== true;
  const firm = useFirmName();
  const [settings, setSettings] = useState<Settings | null>(null);
  const [modes, setModes] = useState<Record<string, NotificationDeliveryMode>>({});
  const [loadError, setLoadError] = useState<string | null>(null);
  const [saveError, setSaveError] = useState<string | null>(null);
  const [saved, setSaved] = useState(false);
  const [saving, setSaving] = useState(false);
  // Only the newest load may apply. Saving or leaving the page invalidates
  // older loads, so a stale response can never replace saved choices.
  const loadGenerationRef = useRef(0);
  const mountedRef = useRef(false);

  useEffect(() => {
    mountedRef.current = true;
    return () => { mountedRef.current = false; };
  }, []);

  const apply = (data: Settings): void => {
    setSettings(data);
    setModes(Object.fromEntries(data.categories.map((category) => [category.key, category.delivery_mode])));
  };

  const load = useCallback(async (): Promise<void> => {
    const generation = ++loadGenerationRef.current;
    const isCurrent = (): boolean => mountedRef.current && generation === loadGenerationRef.current;
    setLoadError(null);
    try {
      const response = await notificationSettingsApi.get();
      if (isCurrent()) apply(response.data);
    } catch (caught) {
      if (isCurrent()) setLoadError(caught instanceof Error ? caught.message : 'Could not load notification settings.');
    }
  }, []);

  useEffect(() => {
    void load();
    return () => { loadGenerationRef.current += 1; };
  }, [load]);

  const dirty = Boolean(settings?.categories.some((category) => modes[category.key] !== category.delivery_mode));

  const save = async (): Promise<void> => {
    loadGenerationRef.current += 1;
    setSaving(true);
    setSaveError(null);
    setSaved(false);
    try {
      const response = await notificationSettingsApi.update(modes);
      if (!mountedRef.current) return;
      apply(response.data);
      setSaved(true);
    } catch (caught) {
      if (mountedRef.current) setSaveError(caught instanceof Error ? caught.message : 'Could not save notification settings.');
    } finally {
      if (mountedRef.current) setSaving(false);
    }
  };

  const openClient = (companyId: number): void => {
    if (switchCompany(companyId)) navigate(`/settings/clients?edit=${companyId}#portal-alert-recipients`);
  };

  return (
    <div>
      {/* "Ask" and any other way out ask first when choices aren't saved. */}
      <UnsavedPayrollChangesGuard dirty={dirty} message="You haven’t saved your email choices. Leave without saving them?" />
      <Header organizationWide={!isClient} title="Notifications" description={isClient ? `Choose which emails you get from ${firm}.` : 'Choose which emails you get about your clients.'} mobileSticky={false} />
      <div className="mx-auto max-w-4xl space-y-6 p-4 sm:p-6 lg:p-8">
        {loadError && (
          <div className="space-y-3">
            <ActionFeedback tone="error" message={`Your email choices didn’t load. ${loadError}`} />
            <Button variant="outline" onClick={() => void load()}>Retry</Button>
          </div>
        )}
        {!settings && !loadError && <p className="text-sm text-neutral-500">Loading your email choices…</p>}

        {settings && (
          <>
            {!settings.email_delivery_enabled && (
              <Alert tone="warning">
                <p className="font-semibold">Emails are off right now, so none of these are being sent.</p>
                <p className="mt-1">
                  {isClient
                    ? <>Only {firm} can get them turned on. Until then, look for new messages and payrolls here in the app. What you choose below is kept for when emails are on.</>
                    : <>They’re off for everyone, clients included, until the people who run this app turn them on. What you choose below is kept for then.</>}
                </p>
              </Alert>
            )}

            <Card>
              <CardHeader>
                <CardTitle>When to email you</CardTitle>
                <CardDescription>
                  Emails never show pay, names or messages, only a link to sign in. The morning email comes at{' '}
                  {settings.digest_time_label.replace(/Chamorro Time$/i, 'Guam time')}.
                </CardDescription>
              </CardHeader>
              <CardContent className="space-y-4">
                <ul className="divide-y divide-neutral-100">
                  {settings.categories.map((category) => (
                    <li key={category.key} className="flex flex-col gap-2 py-3 first:pt-0 sm:flex-row sm:items-center sm:justify-between sm:gap-6">
                      <div className="min-w-0">
                        <label htmlFor={`notification-${category.key}`} className="text-sm font-semibold text-neutral-900">{category.label}</label>
                        <p className="text-xs leading-5 text-neutral-600">{category.description}</p>
                      </div>
                      <div className="sm:shrink-0">
                        <Select
                          id={`notification-${category.key}`}
                          className="pr-9 sm:w-64"
                          value={modes[category.key]}
                          disabled={saving}
                          onChange={(event) => { setSaved(false); setModes((current) => ({ ...current, [category.key]: event.target.value as NotificationDeliveryMode })); }}
                        >
                          <option value="immediate">Right away{category.default_mode === 'immediate' ? ' (recommended)' : ''}</option>
                          <option value="digest">One email each morning{category.default_mode === 'digest' ? ' (recommended)' : ''}</option>
                          <option value="off">Don’t email me</option>
                        </Select>
                      </div>
                    </li>
                  ))}
                </ul>
                {saved && <ActionFeedback tone="success" message="Email choices saved." />}
              </CardContent>
            </Card>

            {showReminder && (
              // Payroll reminders are the firm's setting, and this page can't read who is on them.
              <Card>
                <CardHeader>
                  <CardTitle>Reminder before files are due</CardTitle>
                  <CardDescription>
                    Only {firm} can set up a reminder email before your payroll files are due. This page can’t show whether one is on for you, so ask {firm} to turn one on or check.
                  </CardDescription>
                </CardHeader>
                <CardContent>
                  <AskFirm question="Want a reminder before files are due?" subject="Reminder before payroll files are due"
                    body="Can you send me a reminder email before our payroll files are due? If one is already on for me, please let me know." />
                </CardContent>
              </Card>
            )}

            {settings.administration && (
              <Card>
                <CardHeader>
                  <CardTitle>Clients with no account team</CardTitle>
                  <CardDescription>Client activity from the last 30 days that nobody on staff was told about.</CardDescription>
                </CardHeader>
                <CardContent>
                  {settings.administration.clients_without_recipients.length === 0
                    ? <p className="text-sm text-neutral-600">Every client with recent activity has an account team.</p>
                    : (
                      <ul className="divide-y divide-neutral-100">
                        {settings.administration.clients_without_recipients.map((client) => (
                          <li key={client.company_id} className="flex flex-col gap-2 py-3 first:pt-0 sm:flex-row sm:items-center sm:justify-between">
                            <div className="min-w-0">
                              <p className="break-words text-sm font-semibold text-neutral-900">{client.company_name || 'Client'}</p>
                              <p className="text-xs text-neutral-600">
                                {client.event_count} {client.event_count === 1 ? 'item' : 'items'} with nobody notified · latest {formatGuamDateTime(client.last_occurred_at)}
                              </p>
                            </div>
                            <Button variant="outline" onClick={() => openClient(client.company_id)}>Assign account team</Button>
                          </li>
                        ))}
                      </ul>
                    )}
                </CardContent>
              </Card>
            )}

            <details className="rounded-2xl border border-neutral-200 bg-white">
              <summary className="flex min-h-11 cursor-pointer items-center px-4 py-3 text-sm font-semibold text-neutral-900 sm:px-6">
                Recent alerts and what happened to each email
              </summary>
              <div className="px-4 pb-4 sm:px-6">
                {settings.recent_alerts.length === 0
                  ? <p className="text-sm text-neutral-600">No alerts yet.</p>
                  : (
                    <ul className="divide-y divide-neutral-100">
                      {settings.recent_alerts.map((alert) => {
                        const status = STATUS_LABELS[alert.status];
                        return (
                          <li key={alert.id} className="flex flex-col gap-1.5 py-3 first:pt-0 sm:flex-row sm:items-start sm:justify-between sm:gap-4">
                            <div className="min-w-0">
                              <p className="text-sm font-semibold text-neutral-900">{alert.label}</p>
                              <p className="break-words text-xs text-neutral-600">
                                {[alert.company_name, formatGuamDateTime(alert.occurred_at)].filter(Boolean).join(' · ')}
                              </p>
                              {alert.status === 'skipped' && alert.skip_reason && (
                                <p className="text-xs text-neutral-600">{SKIP_REASONS[alert.skip_reason] || 'Not emailed.'}</p>
                              )}
                              {alert.status === 'pending' && (
                                <p className="text-xs text-neutral-600">
                                  {alert.delivery_mode === 'digest' ? 'In the next morning email' : 'Sending shortly'} · after {formatGuamDateTime(alert.deliver_after)}
                                </p>
                              )}
                            </div>
                            <Badge variant={status.variant} className="w-fit shrink-0">{status.label}</Badge>
                          </li>
                        );
                      })}
                    </ul>
                  )}
              </div>
            </details>
          </>
        )}
      </div>
      {settings && (dirty || saving || saveError) && (
        <div className="sticky bottom-(--app-sticky-bottom) z-20 border-t border-neutral-200 bg-white px-4 py-3 pb-[max(0.75rem,env(safe-area-inset-bottom))] sm:px-6">
          <div className="mx-auto flex max-w-4xl flex-wrap items-center justify-between gap-3">
            {dirty && <p className="text-sm font-medium text-neutral-700">Not saved yet</p>}
            <Button onClick={() => void save()} disabled={!dirty || saving} loading={saving} loadingLabel="Saving…">Save changes</Button>
          </div>
          {saveError && <ActionFeedback tone="error" message={saveError} />}
        </div>
      )}
    </div>
  );
}
