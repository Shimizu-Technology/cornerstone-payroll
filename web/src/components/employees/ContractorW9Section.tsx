import { sentenceStart, useFirmName } from '@/hooks/useFirmName';
import { useCallback, useEffect, useRef, useState } from 'react';
import { Link } from 'react-router';
import { Download, FileUp, Send } from 'lucide-react';
import { useFeedback } from '@/components/ui/action-feedback';
import { Alert } from '@/components/ui/alert';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { formatDate } from '@/lib/display-date';
import { formatGuamDate } from '@/lib/utils';
import { w9ReviewsPath } from '@/lib/routes';
import { saveBlob } from '@/lib/save-blob';
import {
  inviteDeliveryBadgeVariant,
  inviteDeliveryLabel,
  inviteStatusBadgeVariant,
  inviteStatusLabels,
  statusLabels,
} from '@/lib/w9-status-labels';
import { useScanDownload } from '@/lib/useStepUpDownload';
import {
  SIGNED_FORM_ACCEPT,
  validateSignedFormFileClientSide,
} from '@/services/signed-form-uploads';
import { contractorW9Api, type ContractorW9Overview } from '@/services/w9-digital';
import { W9IntakePanel } from './W9IntakePanel';

interface ContractorW9SectionProps {
  companyId: number;
  employeeId: number;
  audience: 'staff' | 'client';
  readOnly?: boolean;
  defaultEmail?: string | null;
  /** Called after Engage or Close intake, so the page can reload the worker. */
  onEmployeeChanged?: () => void;
  /** Says whether the signed-copy upload form is on screen, so the page only points to it when it is. */
  onUploadFormShown?: (shown: boolean) => void;
}

const msg = (err: unknown) => (err instanceof Error ? err.message : 'The request could not be completed.');

export function ContractorW9Section({
  companyId,
  employeeId,
  audience,
  readOnly = false,
  defaultEmail,
  onEmployeeChanged,
  onUploadFormShown,
}: ContractorW9SectionProps) {
  const scans = useScanDownload(audience, companyId);
  const { notify } = useFeedback();
  const firm = useFirmName();
  const [overview, setOverview] = useState<ContractorW9Overview>();
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState('');

  const recipientEmail = overview?.recipient_email_default ?? defaultEmail ?? '';
  const [bindingConfirmed, setBindingConfirmed] = useState(false);
  const [inviting, setInviting] = useState(false);
  const [inviteMessage, setInviteMessage] = useState('');
  const [inviteError, setInviteError] = useState('');

  const [file, setFile] = useState<File | null>(null);
  const [receivedOn, setReceivedOn] = useState('');
  const [notes, setNotes] = useState('');
  const [legible, setLegible] = useState(false);
  const [uploading, setUploading] = useState(false);
  const [uploadMessage, setUploadMessage] = useState('');
  const [uploadError, setUploadError] = useState('');
  const [downloadingId, setDownloadingId] = useState<number | null>(null);
  const fileRef = useRef<HTMLInputElement | null>(null);

  // Sending, uploading and Engage each reload. Only the newest load may write,
  // so a slow earlier answer can't put back what has changed since.
  const latestLoadRef = useRef(0);
  const load = useCallback((signal?: AbortSignal) => {
    const requestId = ++latestLoadRef.current;
    const stale = () => signal?.aborted || requestId !== latestLoadRef.current;
    setLoading(true);
    setLoadError('');
    return contractorW9Api.get(companyId, employeeId, audience, signal)
      .then(({ data }) => {
        if (!stale()) setOverview(data);
      })
      .catch((err: unknown) => {
        if (!stale()) setLoadError(msg(err));
      })
      .finally(() => {
        if (!stale()) setLoading(false);
      });
  }, [companyId, employeeId, audience]);

  useEffect(() => {
    const controller = new AbortController();
    void load(controller.signal);
    return () => controller.abort();
  }, [load]);

  const uploadFormShown = Boolean(overview?.paper_uploads_enabled && !readOnly && !overview.read_only_reason && overview.can_upload_paper);
  useEffect(() => {
    onUploadFormShown?.(uploadFormShown);
    return () => onUploadFormShown?.(false);
  }, [onUploadFormShown, uploadFormShown]);

  async function handleInvite() {
    setInviting(true);
    setInviteError('');
    setInviteMessage('');
    try {
      const { data } = await contractorW9Api.sendInvite(companyId, employeeId, audience, {
        recipient_email: recipientEmail,
        email_binding_confirmed: bindingConfirmed,
      });
      setBindingConfirmed(false);
      if (data.delivery_status === 'bounced' || data.delivery_status === 'complained') {
        setInviteError(
          data.delivery_status === 'complained'
            ? `The W-9 email to ${data.masked_email} was marked as spam. Update the contractor's email address before resending.`
            : `The W-9 email to ${data.masked_email} bounced. Update the contractor's email address before resending.`,
        );
      } else if (data.delivery_status === 'failed') {
        setInviteError(`Digital W-9 request created for ${data.masked_email}, but the email could not be sent right now.`);
      } else {
        setInviteMessage(
          data.demo
            ? `Digital W-9 invite created for ${data.masked_email}. This is a demo company, so the email goes out only to addresses listed in Demo access. Open the link from that inbox.`
            : `Digital W-9 invite sent to ${data.masked_email}.`,
        );
      }
      await load();
    } catch (err) {
      setInviteError(msg(err));
    } finally {
      setInviting(false);
    }
  }

  async function handleUpload() {
    if (!file) {
      setUploadError('Choose a PDF or image scan of the signed paper Form W-9.');
      return;
    }
    const validation = validateSignedFormFileClientSide(file);
    if (validation) {
      setUploadError(validation);
      return;
    }
    setUploading(true);
    setUploadError('');
    setUploadMessage('');
    try {
      await contractorW9Api.uploadPaper(companyId, employeeId, audience, {
        file,
        receivedOn,
        legibilityConfirmed: legible,
        notes,
      });
      setFile(null);
      setReceivedOn('');
      setNotes('');
      setLegible(false);
      if (fileRef.current) fileRef.current.value = '';
      const uploaded = audience === 'staff'
        ? 'Signed paper W-9 uploaded. It is waiting in the W-9 review queue.'
        : `Signed paper W-9 uploaded. ${sentenceStart(firm)} will review it.`;
      setUploadMessage(uploaded);
      // Also a toast: the reload below can move the page away from the inline note.
      notify({ tone: 'success', message: uploaded });
      await load();
    } catch (err) {
      setUploadError(msg(err));
    } finally {
      setUploading(false);
    }
  }

  async function handleDownload(uploadId: number, filename: string | null) {
    setDownloadingId(uploadId);
    setUploadError('');
    try {
      const download = await scans.download(employeeId, uploadId);
      if (download) saveBlob(download.blob, filename || download.filename || `signed-w9-${uploadId}.pdf`);
    } catch (err) {
      setUploadError(msg(err));
    } finally {
      setDownloadingId(null);
    }
  }

  // The send form shows only outside a support session, for an open intake.
  const sendFormShown = Boolean(overview) && !readOnly && !overview?.read_only_reason && !overview?.onboarding?.w9_intake?.closed_at;

  return (
    <div className="mt-6 space-y-4 border-t border-neutral-200 pt-5">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h3 className="text-base font-semibold text-neutral-900">Digital Form W-9 &amp; signed paper copies</h3>
          <p className="text-xs text-neutral-600">Request an electronically signed Form W-9 (Rev. March 2024) or upload a signed paper scan.</p>
        </div>
        {audience === 'staff' && (
          <Link className="text-sm font-medium text-primary-700 underline" to={w9ReviewsPath(companyId)}>
            Open W-9 review queue
          </Link>
        )}
      </div>

      {loadError && <Alert tone="error" role="alert">{loadError}</Alert>}
      {loading && !overview && <p role="status" className="text-sm text-neutral-600">Loading W-9 details…</p>}

      {overview && (
        <div className="space-y-4">
          {overview.onboarding && (
            <W9IntakePanel
              companyId={companyId}
              employeeId={employeeId}
              audience={audience}
              onboarding={overview.onboarding}
              readOnly={readOnly}
              // Only point at the send form below when it is actually there.
              canSendW9={sendFormShown && !overview.ceremony_gate_blocked}
              onChanged={async () => {
                await load();
                onEmployeeChanged?.();
              }}
            />
          )}
          {overview.read_only_reason && !readOnly && <Alert tone="info">{overview.read_only_reason}</Alert>}
          {sendFormShown && (
            <div className="rounded-xl border border-neutral-200 p-4 space-y-3">
              <div className="flex items-center gap-2">
                <Send className="h-4 w-4 text-primary-700" />
                <h4 className="text-sm font-semibold text-neutral-900">Send digital W-9 request</h4>
              </div>
              {overview.ceremony_gate_blocked ? (
                <Alert tone="info">
                  Electronic Form W-9 invites need approved signing wording and a recorded Guam DRT answer or in-house position. Paper W-9 uploads remain available when enabled.
                </Alert>
              ) : (
                <div className="space-y-3">
                  {overview.invites[0]?.revoke_reason === 'recipient_reported' && (
                    <Alert tone="warning">
                      The last W-9 link reached the wrong person, so it was stopped. Check the contractor&apos;s email with them before you send a new one.
                    </Alert>
                  )}
                  <Input
                    label="Contractor email"
                    name="w9_recipient_email"
                    type="email"
                    readOnly
                    value={recipientEmail}
                  />
                  <p className="text-xs text-neutral-600">To change the recipient, update the email in the contractor profile first.</p>
                  {overview.delivery_blocked && (
                    <Alert tone="error" role="alert">
                      {overview.delivery_blocked_status === 'complained'
                        ? 'A previous W-9 email to this address was marked as spam. Update the contractor\'s email address in their profile before sending another W-9 request.'
                        : 'A previous W-9 email to this address bounced. Update the contractor\'s email address in their profile before sending another W-9 request.'}
                    </Alert>
                  )}
                  <label className="flex items-start gap-2 text-xs leading-5 text-neutral-700">
                    <input
                      type="checkbox"
                      className="mt-0.5 h-4 w-4 rounded border-neutral-300"
                      disabled={Boolean(overview.delivery_blocked)}
                      checked={bindingConfirmed}
                      onChange={(e) => setBindingConfirmed(e.target.checked)}
                    />
                    <span>I confirmed out-of-band that this email address belongs to the contractor or their authorized signer.</span>
                  </label>
                  {inviteError && <Alert tone="error" role="alert">{inviteError}</Alert>}
                  {inviteMessage && <Alert tone="success" role="status">{inviteMessage}</Alert>}
                  <Button
                    type="button"
                    size="sm"
                    disabled={inviting || Boolean(overview.delivery_blocked) || !bindingConfirmed || !recipientEmail.trim()}
                    onClick={() => void handleInvite()}
                  >
                    {inviting ? 'Sending…' : 'Send digital W-9 request'}
                  </Button>
                </div>
              )}
            </div>
          )}

          {uploadFormShown && (
            <div className="rounded-xl border border-neutral-200 p-4 space-y-3">
              <div className="flex items-center gap-2">
                <FileUp className="h-4 w-4 text-primary-700" />
                <h4 className="text-sm font-semibold text-neutral-900">Upload signed paper W-9</h4>
              </div>
              <p className="text-xs text-neutral-600">{overview.paper_retention_notice}</p>
              <div className="space-y-3">
                <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
                  <div>
                    <label className="mb-1 block text-xs font-medium text-neutral-700" htmlFor={`w9-paper-file-${employeeId}`}>
                      Signed Form W-9 scan (PDF, PNG, JPEG, or WebP, max 10 MB)
                    </label>
                    <input
                      id={`w9-paper-file-${employeeId}`}
                      ref={fileRef}
                      type="file"
                      accept={SIGNED_FORM_ACCEPT}
                      className="block w-full text-sm text-neutral-700"
                      onChange={(e) => {
                        setFile(e.target.files?.[0] ?? null);
                        setUploadError('');
                      }}
                    />
                  </div>
                  <Input
                    label="Date received"
                    type="date"
                    value={receivedOn}
                    onChange={(e) => setReceivedOn(e.target.value)}
                  />
                </div>
                <Input
                  label="Notes (optional, do not enter a TIN)"
                  maxLength={500}
                  value={notes}
                  onChange={(e) => setNotes(e.target.value)}
                />
                <label className="flex items-start gap-2 text-xs leading-5 text-neutral-700">
                  <input
                    type="checkbox"
                    className="mt-0.5 h-4 w-4 rounded border-neutral-300"
                    checked={legible}
                    onChange={(e) => setLegible(e.target.checked)}
                  />
                  <span>All pages, entries, and signatures on this signed paper Form W-9 are complete and legible.</span>
                </label>
                {uploadError && <Alert tone="error" role="alert">{uploadError}</Alert>}
                {uploadMessage && <Alert tone="success" role="status">{uploadMessage}</Alert>}
                <Button
                  type="button"
                  size="sm"
                  variant="outline"
                  disabled={uploading || !file || !receivedOn || !legible}
                  onClick={() => void handleUpload()}
                >
                  {uploading ? 'Uploading…' : 'Upload signed paper W-9'}
                </Button>
              </div>
            </div>
          )}

          {overview.invites.length > 0 && (
            <div className="space-y-2">
              <h4 className="text-sm font-semibold text-neutral-900">Recent W-9 invites</h4>
              <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
                {overview.invites.map((invite) => {
                  const blocksCurrentEmail = Boolean(invite.blocks_current_email);
                  const sentLike = Boolean(
                    invite.delivery_status
                    && ['sent', 'delivered', 'delayed', 'bounced', 'complained'].includes(invite.delivery_status),
                  );
                  const hasProviderUpdate = Boolean(
                    invite.delivery_status_at
                    && invite.delivery_status
                    && ['delivered', 'delayed', 'bounced', 'complained', 'failed'].includes(invite.delivery_status),
                  );
                  return (
                    <li key={invite.id} className="space-y-1.5 p-3 text-sm">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="min-w-0 break-all font-medium text-neutral-900">{invite.masked_email}</span>
                        <Badge variant={inviteStatusBadgeVariant(invite.status)}>
                          {inviteStatusLabels[invite.status]}
                        </Badge>
                        <Badge variant={inviteDeliveryBadgeVariant(invite.delivery_status)} wrap>
                          {inviteDeliveryLabel(invite.delivery_status)}
                        </Badge>
                      </div>
                      <p className="text-xs text-neutral-600">
                        {sentLike ? 'Sent' : 'Created'} {formatGuamDate(invite.created_at)}
                        {invite.status === 'pending' ? ` · Expires ${formatGuamDate(invite.expires_at)}` : ''}
                        {invite.status === 'completed' && invite.completed_at ? ` · Signed ${formatGuamDate(invite.completed_at)}` : ''}
                        {invite.delivery_status === 'bounced' && invite.bounce_type ? ` · ${invite.bounce_type} bounce` : ''}
                        {hasProviderUpdate && invite.delivery_status_at ? ` · Updated ${formatGuamDate(invite.delivery_status_at)}` : ''}
                      </p>
                      {blocksCurrentEmail && (
                        <p className="text-xs font-medium text-danger-700">
                          Fix email address in contractor profile to resend.
                        </p>
                      )}
                    </li>
                  );
                })}
              </ul>
            </div>
          )}

          {overview.submissions.length > 0 && (
            <div className="space-y-2">
              <h4 className="text-sm font-semibold text-neutral-900">W-9 submission history</h4>
              <ul className="divide-y divide-neutral-200 rounded-xl border border-neutral-200">
                {overview.submissions.map((sub) => (
                  <li key={sub.id} className="flex flex-wrap items-center justify-between gap-3 p-3 text-sm">
                    <div className="min-w-0 space-y-1">
                      <div className="flex flex-wrap items-center gap-2">
                        <span className="font-medium text-neutral-900">
                          {sub.source === 'paper_upload' ? 'Signed paper W-9' : 'Electronically signed W-9'}
                        </span>
                        <Badge variant={sub.review_status === 'applied' ? 'success' : sub.review_status === 'rejected' ? 'danger' : 'warning'}>
                          {sub.review_status ? statusLabels[sub.review_status] : 'Submitted'}
                        </Badge>
                        {sub.backup_withholding_item2_struck && <Badge variant="warning">Item 2 struck</Badge>}
                        {sub.applied_for && <Badge variant="warning">Applied For</Badge>}
                      </div>
                      <p className="text-xs text-neutral-600">
                        Received {formatDate(sub.received_on)}
                        {sub.masked_tin ? ` · TIN ${sub.masked_tin}` : ''}
                        {sub.tin_follow_up_due_on ? ` · 60-day follow-up due ${formatDate(sub.tin_follow_up_due_on)}` : ''}
                      </p>
                    </div>
                    <div className="flex flex-wrap items-center gap-2">
                      {audience === 'staff' && sub.review_request_id && (
                        <Link className="text-xs font-medium text-primary-700 underline" to={w9ReviewsPath(companyId, sub.review_request_id)}>
                          Review
                        </Link>
                      )}
                      {sub.signed_form_upload_id && overview.can_download_paper && (
                        <Button
                          type="button"
                          size="sm"
                          variant="outline"
                          disabled={downloadingId !== null}
                          onClick={() => void handleDownload(sub.signed_form_upload_id!, sub.original_filename)}
                        >
                          <Download className="mr-1.5 h-3.5 w-3.5" />
                          {downloadingId === sub.signed_form_upload_id ? 'Downloading…' : 'Download scan'}
                        </Button>
                      )}
                    </div>
                  </li>
                ))}
              </ul>
              {scans.reasonPrompt}
            </div>
          )}
        </div>
      )}
    </div>
  );
}
