import { useCallback, useEffect, useState, type FormEvent, type ReactElement } from 'react';
import { Bell, CheckCheck, Plus, X } from 'lucide-react';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { FIELD_LABEL } from '@/components/ui/field-styles';
import { WorkspaceLoader } from '@/components/records/WorkspaceLoader';
import { CheckboxRow, FieldGroup, TaxDialog } from '@/components/tax/TaxFormParts';
import { CompliancePolicyForm, ComplianceTemplatesPanel } from '@/components/tax/TaxComplianceSettingsPanels';
import { FrontDeskTabletPanel } from '@/components/tax/FrontDeskTabletPanel';
import { TaxPanelErrorBoundary } from '@/components/tax/TaxPanelErrorBoundary';
import { useReturnDraft } from '@/components/tax/useReturnDraft';
import { useSingleFlight } from '@/components/tax/useSingleFlight';
import { transmittalProblem } from '@/components/tax/transmittals/transmittalCopy';
import {
  featureUnavailable, guamDateTime, NOTIFICATION_CHANNEL_LABELS, NOTIFICATION_KIND_LABELS, NOTIFICATION_STATUS_LABELS,
} from '@/lib/tax-practice';
import {
  taxWorkApi, type PracticeNotification, type PracticeNotificationChannel, type PracticeNotificationKind, type PracticeNotificationStatus,
  type TaxPracticeSettings as Settings, type TaxPracticeSettingsInput, type TaxSelfApprovalPolicy,
} from '@/services/tax-practice-work';

interface SettingsDraft {
  transmittal_prefix: string; firm_name: string; firm_address: string; firm_phone: string; firm_hours: string; firm_email: string; pdf_footer_text: string;
  transmittal_instructions: string; payment_instructions: string; default_tax_year: string; notify_on_transmittal_sent: boolean; notify_on_transmittal_acknowledged: boolean;
}

const fromSettings = (settings: Settings | undefined): SettingsDraft => ({
  transmittal_prefix: settings?.transmittal_prefix ?? 'TR', firm_name: settings?.firm_name ?? '', firm_address: settings?.firm_address ?? '',
  firm_phone: settings?.firm_phone ?? '', firm_hours: settings?.firm_hours ?? '', firm_email: settings?.firm_email ?? '', pdf_footer_text: settings?.pdf_footer_text ?? '',
  transmittal_instructions: settings?.transmittal_instructions ?? '', payment_instructions: settings?.payment_instructions ?? '', default_tax_year: settings?.default_tax_year ? String(settings.default_tax_year) : '',
  notify_on_transmittal_sent: settings?.notify_on_transmittal_sent ?? false,
  notify_on_transmittal_acknowledged: settings?.notify_on_transmittal_acknowledged ?? false,
});

const reviewPolicyFrom = (settings: Settings): { policy: TaxSelfApprovalPolicy } => ({ policy: settings.self_approval_policy ?? 'admins_with_reason' });

function ReviewPolicyForm({ settings, onSaved }: { settings: Settings; onSaved: (settings: Settings) => void }): ReactElement {
  const { draft, edit, settle } = useReturnDraft(settings, reviewPolicyFrom);
  const [busy, run] = useSingleFlight();
  const [message, setMessage] = useState<{ tone: 'error' | 'success'; text: string }>();

  function submit(event: FormEvent): void {
    event.preventDefault();
    void run(async () => {
      setMessage(undefined);
      try {
        const next = await taxWorkApi.updateSettings({ self_approval_policy: draft.policy });
        settle();
        onSaved(next);
        setMessage({ tone: 'success', text: 'Review setting saved.' });
      } catch (error) {
        setMessage({ tone: 'error', text: transmittalProblem(error, 'The review setting couldn’t be saved.') });
      }
    });
  }

  return (
    <form aria-labelledby="tax-review-settings-title" onSubmit={submit} className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <h2 id="tax-review-settings-title" className="text-base font-bold text-neutral-950">Return review</h2>
      <Select label="Can someone approve a return they prepared?" value={draft.policy} disabled={busy}
        onChange={(event) => { edit({ policy: event.target.value as TaxSelfApprovalPolicy }); setMessage(undefined); }}>
        <option value="nobody">No, ask another reviewer</option>
        <option value="admins_with_reason">Tax admins only, with a reason</option>
        <option value="anyone_with_reason">Tax admins and reviewers, with a reason</option>
      </Select>
      <p className="text-sm text-neutral-700">Only the assigned reviewer or a Tax admin can approve a return.</p>
      {message && <Alert tone={message.tone}>{message.text}</Alert>}
      <Button type="submit" loading={busy} disabled={draft.policy === reviewPolicyFrom(settings).policy}>Save review setting</Button>
    </form>
  );
}

function SettingsForm({ settings, onSaved }: { settings: Settings; onSaved: (settings: Settings) => void }): ReactElement {
  const source = useCallback(fromSettings, []);
  const { draft, edit, settle } = useReturnDraft(settings, source);
  const [failure, setFailure] = useState<string>();
  const [saved, setSaved] = useState(false);
  const [busy, run] = useSingleFlight();

  function submit(event: FormEvent): void {
    event.preventDefault();
    const prefix = draft.transmittal_prefix.trim().toUpperCase();
    if (!/^[A-Z][A-Z0-9]{0,9}$/.test(prefix)) return setFailure('The number prefix must be 1 to 10 capital letters or digits, starting with a letter.');
    if (draft.firm_email.trim() && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(draft.firm_email.trim())) return setFailure('The firm email doesn’t look right.');
    const year = draft.default_tax_year.trim() === '' ? null : Number(draft.default_tax_year);
    if (year !== null && !(Number.isInteger(year) && year >= 1990 && year <= 2100)) return setFailure('The default tax year must be from 1990 to 2100.');
    const input: TaxPracticeSettingsInput = {
      transmittal_prefix: prefix, firm_name: draft.firm_name.trim() || null, firm_address: draft.firm_address.trim() || null,
      firm_phone: draft.firm_phone.trim() || null, firm_hours: draft.firm_hours.trim() || null, firm_email: draft.firm_email.trim() || null, pdf_footer_text: draft.pdf_footer_text.trim() || null,
      transmittal_instructions: draft.transmittal_instructions.trim() || null, payment_instructions: draft.payment_instructions.trim() || null, default_tax_year: year,
      notify_on_transmittal_sent: draft.notify_on_transmittal_sent, notify_on_transmittal_acknowledged: draft.notify_on_transmittal_acknowledged,
    };
    void run(async () => {
      setFailure(undefined);
      setSaved(false);
      try {
        const next = await taxWorkApi.updateSettings(input);
        settle();
        onSaved(next);
        setSaved(true);
      } catch (error) {
        setFailure(transmittalProblem(error, 'The settings couldn’t be saved.'));
      }
    });
  }

  return (
    <form noValidate onSubmit={submit} aria-labelledby="tax-settings-title" className="space-y-5 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <h2 id="tax-settings-title" className="text-base font-bold text-neutral-950">Transmittals, PDFs and bills</h2>
      {failure && <Alert tone="error">{failure}</Alert>}
      <FieldGroup title="Numbering">
        <div className="grid gap-3 sm:grid-cols-2">
          <Input label="Number prefix" maxLength={10} autoComplete="off" value={draft.transmittal_prefix} onChange={(event) => edit({ transmittal_prefix: event.target.value.toUpperCase() })} helperText={`New transmittals are numbered ${draft.transmittal_prefix.trim().toUpperCase() || 'TR'}-YYYY-NNNN. Existing numbers never change.`} />
          <Input label="Default tax year (optional)" type="number" inputMode="numeric" min={1990} max={2100} value={draft.default_tax_year} onChange={(event) => edit({ default_tax_year: event.target.value })} />
        </div>
      </FieldGroup>
      <FieldGroup title="Firm details on Tax PDFs and client emails">
        <p className="text-sm text-neutral-600">Blank fields fall back to your organization’s name{settings.firm_display_name ? ` (${settings.firm_display_name})` : ''}.</p>
        <div className="grid gap-3 sm:grid-cols-2">
          <Input label="Firm name" maxLength={200} value={draft.firm_name} onChange={(event) => edit({ firm_name: event.target.value })} />
          <Input label="Phone" maxLength={40} value={draft.firm_phone} onChange={(event) => edit({ firm_phone: event.target.value })} />
          <Input label="Email" type="email" maxLength={320} value={draft.firm_email} onChange={(event) => edit({ firm_email: event.target.value })} />
          <Input label="Office hours" maxLength={200} value={draft.firm_hours} placeholder="Mon–Fri, 8am to 5pm" onChange={(event) => edit({ firm_hours: event.target.value })} helperText="Client emails show the phone and hours when the client has no portal." />
        </div>
        <div className="space-y-1.5">
          <label htmlFor="tax-settings-address" className={FIELD_LABEL}>Address</label>
          <Textarea id="tax-settings-address" rows={2} maxLength={500} value={draft.firm_address} onChange={(event) => edit({ firm_address: event.target.value })} />
        </div>
        <Input label="Footer line" maxLength={300} value={draft.pdf_footer_text} onChange={(event) => edit({ pdf_footer_text: event.target.value })} helperText="Printed at the bottom of every transmittal PDF." />
        <div className="space-y-1.5">
          <label htmlFor="tax-settings-instructions" className={FIELD_LABEL}>Instructions printed on transmittals (optional)</label>
          <Textarea id="tax-settings-instructions" rows={3} maxLength={2000} value={draft.transmittal_instructions} onChange={(event) => edit({ transmittal_instructions: event.target.value })} />
        </div>
      </FieldGroup>
      <FieldGroup title="How clients pay you">
        <div className="space-y-1.5">
          <label htmlFor="tax-settings-payment" className={FIELD_LABEL}>Shown on every bill in the client portal</label>
          <Textarea
            id="tax-settings-payment" rows={4} maxLength={1000} aria-describedby="tax-settings-payment-help" value={draft.payment_instructions}
            placeholder={'Pay by cash or check at our office.\nMake checks payable to Example Tax Services.\n123 Example Street, Monday to Friday, 8am to 5pm.'}
            onChange={(event) => edit({ payment_instructions: event.target.value })}
          />
          <p id="tax-settings-payment-help" className="text-xs text-neutral-600">Say who checks are payable to, where your office is and when it’s open. Clients can’t pay online here, so don’t put card or bank account numbers.</p>
        </div>
      </FieldGroup>
      <FieldGroup title="Notifications">
        <CheckboxRow label="Add a notification when a transmittal is marked sent" checked={draft.notify_on_transmittal_sent} onChange={(value) => edit({ notify_on_transmittal_sent: value })} />
        <CheckboxRow label="Add a notification when a transmittal is acknowledged" checked={draft.notify_on_transmittal_acknowledged} onChange={(value) => edit({ notify_on_transmittal_acknowledged: value })} />
      </FieldGroup>
      <div className="flex flex-col-reverse gap-3 sm:flex-row sm:items-center sm:justify-end">
        <p role="status" className="min-h-5 text-sm text-success-700">{saved ? 'Settings saved.' : ''}</p>
        <Button type="submit" loading={busy}>Save settings</Button>
      </div>
    </form>
  );
}

const STATUS_VARIANT: Record<PracticeNotificationStatus, 'default' | 'info' | 'success' | 'danger' | 'warning'> = {
  pending: 'warning', sent: 'info', failed: 'danger', read: 'success', dismissed: 'default', skipped: 'default',
};

function NotificationDialog({ open, onClose, onCreated }: { open: boolean; onClose: () => void; onCreated: (item: PracticeNotification) => void }): ReactElement {
  const [subject, setSubject] = useState('');
  const [body, setBody] = useState('');
  const [kind, setKind] = useState<PracticeNotificationKind>('reminder');
  const [channel, setChannel] = useState<Exclude<PracticeNotificationChannel, 'email'>>('in_app');
  const [failure, setFailure] = useState<string>();
  const [busy, run] = useSingleFlight();

  useEffect(() => { if (open) setFailure(undefined); }, [open]);

  function submit(event: FormEvent): void {
    event.preventDefault();
    if (!subject.trim()) return setFailure('Add a short subject.');
    void run(async () => {
      setFailure(undefined);
      try {
        onCreated(await taxWorkApi.createNotification({ subject: subject.trim(), body_preview: body.trim() || null, kind, channel, status: 'pending' }));
        setSubject('');
        setBody('');
      } catch (error) {
        setFailure(transmittalProblem(error, 'The notification couldn’t be added.'));
      }
    });
  }

  return (
    <TaxDialog
      open={open}
      onOpenChange={(next) => { if (!next) onClose(); }}
      busy={busy}
      title="Add a notification"
      description="A note for your Tax team. Nothing is emailed from here. Keep taxpayer names and numbers out of the subject."
      footer={<>
        <Button type="button" variant="ghost" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button type="submit" form="tax-notification-form" loading={busy}>Add notification</Button>
      </>}
    >
      <form id="tax-notification-form" noValidate onSubmit={submit} className="space-y-4">
        {failure && <Alert tone="error">{failure}</Alert>}
        <Input label="Subject" maxLength={200} value={subject} onChange={(event) => setSubject(event.target.value)} />
        <div className="space-y-1.5">
          <label htmlFor="tax-notification-body" className={FIELD_LABEL}>Details (optional)</label>
          <Textarea id="tax-notification-body" rows={3} maxLength={2000} value={body} onChange={(event) => setBody(event.target.value)} />
        </div>
        <div className="grid gap-3 sm:grid-cols-2">
          <Select label="Kind" value={kind} onChange={(event) => setKind(event.target.value as PracticeNotificationKind)}>
            {(['reminder', 'general', 'document_request', 'return_update'] as PracticeNotificationKind[]).map((value) => <option key={value} value={value}>{NOTIFICATION_KIND_LABELS[value]}</option>)}
          </Select>
          <Select label="Where" value={channel} onChange={(event) => setChannel(event.target.value as 'in_app' | 'manual')}>
            <option value="in_app">{NOTIFICATION_CHANNEL_LABELS.in_app}</option>
            <option value="manual">{NOTIFICATION_CHANNEL_LABELS.manual}</option>
          </Select>
        </div>
      </form>
    </TaxDialog>
  );
}

function NotificationsPanel({ onUnavailable }: { onUnavailable: () => void }): ReactElement {
  const [status, setStatus] = useState<PracticeNotificationStatus | ''>('');
  const [items, setItems] = useState<PracticeNotification[]>();
  const [total, setTotal] = useState(0);
  const [failure, setFailure] = useState<string>();
  const [problem, setProblem] = useState<string>();
  const [attempt, setAttempt] = useState(0);
  const [adding, setAdding] = useState(false);
  const [busy, run] = useSingleFlight();

  useEffect(() => {
    const controller = new AbortController();
    setFailure(undefined);
    taxWorkApi.listNotifications({ status: status || undefined, per_page: 50 }, controller.signal)
      .then((page) => { if (!controller.signal.aborted) { setItems(page.items); setTotal(page.total); } })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) return onUnavailable();
        setFailure(transmittalProblem(error, 'Notifications couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [status, attempt, onUnavailable]);

  function change(item: PracticeNotification, action: 'read' | 'dismiss'): void {
    void run(async () => {
      setProblem(undefined);
      try {
        const saved = action === 'read' ? await taxWorkApi.markNotificationRead(item.id) : await taxWorkApi.dismissNotification(item.id);
        setItems((current) => current?.map((entry) => (entry.id === saved.id ? saved : entry)));
      } catch (error) {
        setProblem(transmittalProblem(error));
      }
    });
  }

  return (
    <section aria-labelledby="tax-notifications-title" className="space-y-4 rounded-2xl border border-neutral-200 bg-white p-4 sm:p-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <h2 id="tax-notifications-title" className="flex items-center gap-2 text-base font-bold text-neutral-950"><Bell aria-hidden="true" className="h-4 w-4" />Notifications</h2>
          <p className="mt-1 text-sm text-neutral-600">Transmittal updates and notes for your Tax team. Times are Guam (ChST).</p>
        </div>
        <div className="flex flex-col gap-2 sm:flex-row sm:items-end">
          <div className="sm:w-44">
            <Select label="Status" value={status} onChange={(event) => setStatus(event.target.value as PracticeNotificationStatus | '')}>
              <option value="">Any status</option>
              {(Object.keys(NOTIFICATION_STATUS_LABELS) as PracticeNotificationStatus[]).map((value) => <option key={value} value={value}>{NOTIFICATION_STATUS_LABELS[value]}</option>)}
            </Select>
          </div>
          <Button type="button" variant="outline" onClick={() => setAdding(true)}><Plus aria-hidden="true" className="mr-2 h-4 w-4" />Add a notification</Button>
        </div>
      </div>
      <div aria-live="polite">{problem && <Alert tone="error">{problem}</Alert>}</div>
      {failure ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{failure}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !items ? (
        <WorkspaceLoader label="Loading notifications" />
      ) : items.length === 0 ? (
        <p className="rounded-xl border border-dashed border-neutral-300 px-4 py-6 text-center text-sm text-neutral-600">No notifications{status ? ' with this status' : ''}.</p>
      ) : (
        <>
          <ul aria-label="Notifications" className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
            {items.map((item) => (
              <li key={item.id} className="flex flex-col gap-2 px-3 py-3 sm:flex-row sm:items-start sm:justify-between">
                <div className="min-w-0 space-y-1">
                  <p className="break-words font-semibold text-neutral-950">{item.subject}</p>
                  {item.body_preview && <p className="break-words text-sm text-neutral-600">{item.body_preview}</p>}
                  <p className="flex flex-wrap items-center gap-1.5 text-xs text-neutral-600">
                    <Badge variant={STATUS_VARIANT[item.status]}>{NOTIFICATION_STATUS_LABELS[item.status]}</Badge>
                    <span>{NOTIFICATION_KIND_LABELS[item.kind]}</span>
                    <span>· {NOTIFICATION_CHANNEL_LABELS[item.channel]}</span>
                    <span>· {guamDateTime(item.created_at)}</span>
                  </p>
                  {item.failure_reason && <p className="text-sm text-danger-700">{item.failure_reason}</p>}
                </div>
                <div className="flex shrink-0 gap-2">
                  {['pending', 'sent'].includes(item.status) && (
                    <Button type="button" variant="outline" disabled={busy} onClick={() => change(item, 'read')}><CheckCheck aria-hidden="true" className="mr-2 h-4 w-4" />Mark read</Button>
                  )}
                  {item.status !== 'dismissed' && item.status !== 'skipped' && (
                    <Button type="button" variant="ghost" disabled={busy} onClick={() => change(item, 'dismiss')}><X aria-hidden="true" className="mr-2 h-4 w-4" />Dismiss</Button>
                  )}
                </div>
              </li>
            ))}
          </ul>
          {total > items.length && <p className="text-sm text-neutral-600">Showing the newest {items.length} of {total}.</p>}
        </>
      )}
      <NotificationDialog open={adding} onClose={() => setAdding(false)} onCreated={(item) => { setAdding(false); setItems((current) => [item, ...(current ?? [])]); setTotal((value) => value + 1); }} />
    </section>
  );
}

/** Tax Practice settings and notifications, for Tax admins (the route checks the role first). */
export function TaxPracticeSettings(): ReactElement {
  const [settings, setSettings] = useState<Settings>();
  const [failure, setFailure] = useState<string>();
  const [unavailable, setUnavailable] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const markUnavailable = useCallback(() => setUnavailable(true), []);

  useEffect(() => {
    const controller = new AbortController();
    setFailure(undefined);
    taxWorkApi.getSettings(controller.signal)
      .then((next) => { if (!controller.signal.aborted) setSettings(next); })
      .catch((error: unknown) => {
        if (controller.signal.aborted) return;
        if (featureUnavailable(error)) return setUnavailable(true);
        setFailure(transmittalProblem(error, 'The settings couldn’t be loaded.'));
      });
    return () => controller.abort();
  }, [attempt]);

  return (
    <div className="mx-auto max-w-4xl space-y-5">
      <div>
        <h1 className="font-display text-[1.65rem] font-extrabold leading-tight tracking-tight text-neutral-950 sm:text-3xl">Tax Practice settings</h1>
        <p className="mt-1.5 max-w-2xl text-sm leading-6 text-neutral-600">How transmittals are numbered and what your Tax PDFs show. Only Tax admins see this page.</p>
      </div>
      {unavailable ? (
        <section className="rounded-2xl border border-neutral-200 bg-white p-5 sm:p-8">
          <h2 className="text-lg font-bold text-neutral-950">Tax Practice settings aren’t available yet</h2>
          <p className="mt-2 text-sm leading-6 text-neutral-700">This part of Tax Practice is still being switched on for your organization. Nothing is lost; check back after the next update.</p>
        </section>
      ) : failure ? (
        <Alert tone="error" className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <span>{failure}</span>
          <Button type="button" variant="outline" onClick={() => setAttempt((value) => value + 1)}>Try again</Button>
        </Alert>
      ) : !settings ? (
        <WorkspaceLoader label="Loading settings" />
      ) : (
        <>
          {!settings.saved && <Alert tone="info">These are the starting settings. Save them to keep your own.</Alert>}
          {/* Each section fails on its own, so one broken section never hides the others. */}
          <TaxPanelErrorBoundary><ReviewPolicyForm settings={settings} onSaved={setSettings} /></TaxPanelErrorBoundary>
          <TaxPanelErrorBoundary><SettingsForm settings={settings} onSaved={setSettings} /></TaxPanelErrorBoundary>
          <TaxPanelErrorBoundary><CompliancePolicyForm settings={settings} onSaved={setSettings} /></TaxPanelErrorBoundary>
          <TaxPanelErrorBoundary><ComplianceTemplatesPanel onUnavailable={markUnavailable} /></TaxPanelErrorBoundary>
          <TaxPanelErrorBoundary><FrontDeskTabletPanel /></TaxPanelErrorBoundary>
          <TaxPanelErrorBoundary><NotificationsPanel onUnavailable={markUnavailable} /></TaxPanelErrorBoundary>
        </>
      )}
    </div>
  );
}
