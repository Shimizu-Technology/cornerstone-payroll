import { useCallback, useEffect, useRef, useState, type ReactElement } from 'react';
import { useNavigate } from 'react-router';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Select } from '@/components/ui/select';
import { Badge } from '@/components/ui/badge';
import { ActionFeedback } from '@/components/ui/action-feedback';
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
  email_delivery_disabled: 'Email delivery is off for now.',
  email_not_configured: 'Email is not set up yet.',
  staging_contained: 'Held in the staging environment.',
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
      <UnsavedPayrollChangesGuard dirty={dirty} message="You haven’t saved your notification choices. Leave without saving them?" />
      <Header organizationWide title="Notifications" description="Choose when you get emails about portal activity." mobileSticky={false} />
      <div className="mx-auto max-w-4xl space-y-6 p-4 sm:p-6 lg:p-8">
        {loadError && (
          <div className="space-y-3">
            <ActionFeedback tone="error" message={`Notification settings unavailable. ${loadError}`} />
            <Button variant="outline" onClick={() => void load()}>Retry</Button>
          </div>
        )}
        {!settings && !loadError && <p className="text-sm text-neutral-500">Loading notification settings…</p>}

        {settings && (
          <>
            {!settings.email_delivery_enabled && (
              <p className="rounded-lg border border-blue-200 bg-blue-50 px-3 py-2 text-sm leading-6 text-blue-900">
                Email delivery is off for now. Your choices are saved and alerts are recorded, but no email is sent until email sending is turned on for the app.
              </p>
            )}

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

            <Card>
              <CardHeader>
                <CardTitle>Email alerts</CardTitle>
                <CardDescription>
                  Emails never include pay amounts, employee names, messages or file details, only a link to sign in.
                  Daily digests arrive at {settings.digest_time_label.replace(/Chamorro Time$/i, 'Guam time')}. Unread counts in the app stay on either way.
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
                          <option value="immediate">Immediately{category.default_mode === 'immediate' ? ' (recommended)' : ''}</option>
                          <option value="digest">Daily digest{category.default_mode === 'digest' ? ' (recommended)' : ''}</option>
                          <option value="off">Off</option>
                        </Select>
                      </div>
                    </li>
                  ))}
                </ul>
                {saved && <ActionFeedback tone="success" message="Notification settings saved." />}
              </CardContent>
            </Card>

            {settings.administration && (
              <Card>
                <CardHeader>
                  <CardTitle>Clients with no account team</CardTitle>
                  <CardDescription>Portal work from the last 30 days that nobody on staff was assigned to hear about.</CardDescription>
                </CardHeader>
                <CardContent>
                  {settings.administration.clients_without_recipients.length === 0
                    ? <p className="text-sm text-neutral-600">Every client with recent portal activity has an account team.</p>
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

            <Card>
              <CardHeader>
                <CardTitle>Recent alerts</CardTitle>
                <CardDescription>Your last {settings.recent_alerts.length || 20} portal alerts and what happened to each email.</CardDescription>
              </CardHeader>
              <CardContent>
                {settings.recent_alerts.length === 0
                  ? <p className="text-sm text-neutral-600">No portal alerts yet.</p>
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
                                  {alert.delivery_mode === 'digest' ? 'In the next daily digest' : 'Sending shortly'} · after {formatGuamDateTime(alert.deliver_after)}
                                </p>
                              )}
                            </div>
                            <Badge variant={status.variant}>{status.label}</Badge>
                          </li>
                        );
                      })}
                    </ul>
                  )}
              </CardContent>
            </Card>
          </>
        )}
      </div>
      {settings && (
        <div className={`border-t border-neutral-200 bg-white px-4 py-3 sm:px-6 ${dirty ? 'sticky bottom-(--app-sticky-bottom) z-20 pb-[max(0.75rem,env(safe-area-inset-bottom))]' : ''}`}>
          <div className="mx-auto flex max-w-4xl flex-wrap items-center justify-between gap-3">
            {dirty && <p className="text-sm font-medium text-neutral-700">Unsaved notification settings</p>}
            <Button onClick={() => void save()} disabled={!dirty || saving} loading={saving} loadingLabel="Saving…">Save settings</Button>
          </div>
          {saveError && <ActionFeedback tone="error" message={saveError} />}
        </div>
      )}
    </div>
  );
}
