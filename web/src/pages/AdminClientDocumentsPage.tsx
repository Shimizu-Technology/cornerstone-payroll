import { formatGuamDateTime } from '@/lib/utils';
import { FilesStillNeeded } from '@/components/documents/FilesStillNeeded';
import { uploadDocumentBatches } from '@/lib/document-upload-batches';
import { Link, useSearchParams } from 'react-router';
import { InboxReturnLink } from '@/components/client-portal/InboxReturnLink';
import { LoadMoreFooter } from '@/components/ui/load-more';
import type { AdminClientDocumentListMeta } from '@/services/api';
import { clientSharing, clientVisibilityLabel, uploadSuccessMessage } from '@/lib/client-document-sharing';
import { appendUniqueById } from '@/lib/paged-list';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { Download, Eye, FileText, FolderOpen, MessageSquare, Plus, Trash2, X } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Card, CardContent } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { DocumentPreviewModal } from '@/components/documents/DocumentPreviewModal';
import { PortalMessagesPanel } from '@/components/client-portal/PortalMessagesPanel';
import { PortalAlertRecipientsPanel } from '@/components/client-portal/PortalAlertRecipientsPanel';
import { useCompany } from '@/contexts/CompanyContext';
import { useSelectedCompanyCapability } from '@/hooks/useSelectedCompanyCapability';
import { canWriteCompany } from '@/lib/company-write-access';
import { prepareDocumentPreview } from '@/lib/documentPreview';
import { adminClientDocumentsApi, adminPortalThreadsApi, employeesApi } from '@/services/api';
import { appScroller } from '@/lib/app-scroll';
import type { ClientDocument } from '@/services/api';
import type { Employee } from '@/types';

const documentCategories = [
  { value: '', label: 'All kinds of files' },
  { value: 'payroll_source', label: 'Payroll file or timesheet' },
  { value: 'payroll_review', label: 'Payroll sent for review' },
  { value: 'employee_onboarding', label: 'W-4, W-9 or new-hire form' },
  { value: 'tax_notice', label: 'Tax or agency notice' },
  { value: 'direct_deposit', label: 'Direct deposit form' },
  { value: 'identity', label: 'ID or work authorization' },
  { value: 'insurance', label: 'Insurance' },
  { value: 'misc', label: 'Other' },
];
const ACCEPTED_UPLOAD_TYPES = '.pdf,.png,.jpg,.jpeg,.webp,.txt,.csv,.doc,.docx,.xls,.xlsx';

type Sender = 'client' | 'firm';
type Audience = 'client' | 'staff';

// The first version needs no number: it only matters once there's a second.
function fileTitle(document: ClientDocument): string {
  return document.title.replace(/ · revision 1$/, '');
}

/** Delete, or why the file has to stay. The server refuses these files too. */
function RemoveFile({ document, onDelete, onUnarchive }: { document: ClientDocument; onDelete: () => void; onUnarchive: () => void }) {
  if (document.archived_at) return <Button variant="outline" size="sm" onClick={onUnarchive}>Unarchive</Button>;
  if (document.used_in_payroll) return <p className="text-sm text-neutral-600 sm:max-w-[11rem]">A payroll was built from this file, so it can’t be deleted.</p>;
  return <Button variant="ghost" size="sm" className="text-red-600 hover:text-red-700" onClick={onDelete}>
    <Trash2 className="mr-2 h-4 w-4" />
    Delete
  </Button>;
}

// The server names each batch "Pay period files · Jan 1 – Jan 14 · revision 2".
// A file kept through a resend is in several batches, so the payday shows once.
function paydayLine(document: ClientDocument): string | null {
  const labels = new Set((document.submission_groups ?? []).map(group => group.label.replace(/ · revision \d+$/, '').replace(/^Pay period files · /, '')));
  return labels.size ? `Sent for pay period ${[...labels].join(', ')}` : null;
}

function categoryLabel(value: string) {
  return documentCategories.find((option) => option.value === value)?.label || value;
}

function formatFileSize(bytes: number) {
  if (bytes < 1024 * 1024) return `${Math.max(1, Math.round(bytes / 1024))} KB`;
  return `${(bytes / 1024 / 1024).toFixed(2)} MB`;
}

const canAttach = (document: ClientDocument): boolean => (
  document.client_visibility ? document.client_visibility === 'shared' : document.visible_to_client
);

async function loadAllEmployees() {
  const employees: Employee[] = [];
  let page = 1;
  let totalPages = 1;

  do {
    const response = await employeesApi.list({ per_page: 100, page, sort_by: 'name', sort_direction: 'asc' });
    employees.push(...response.data);
    totalPages = response.meta.total_pages;
    page += 1;
  } while (page <= totalPages);

  return employees.sort((a, b) => {
    const lastName = (a.last_name || '').localeCompare(b.last_name || '');
    if (lastName !== 0) return lastName;
    return (a.first_name || '').localeCompare(b.first_name || '');
  });
}

// Nobody is chosen for staff: a wrong guess would show the client a file meant for us.
const EMPTY_UPLOAD = { title: '', category: 'misc', employee_id: '', notes: '', audience: null as Audience | null, files: [] as File[] };

export function AdminClientDocumentsPage() {
  const fieldId = useId();
  const [searchParams] = useSearchParams();
  const deepDocumentId = Number(searchParams.get('document_id')) || null;
  const linkedThreadId = Number(searchParams.get('thread_id')) || null;
  const pageRef = useRef<HTMLDivElement>(null);
  const deepDocumentIdRef = useRef(deepDocumentId);
  useLayoutEffect(() => { deepDocumentIdRef.current = deepDocumentId; }, [deepDocumentId]);
  const [search, setSearch] = useState('');
  const [documentMeta, setDocumentMeta] = useState<AdminClientDocumentListMeta | null>(null);
  // Kept across list reloads, so the upload form doesn't flicker while searching.
  const [sensitiveVisible, setSensitiveVisible] = useState<{ companyId: number | null; value?: boolean }>({ companyId: null });
  const [loadingMore, setLoadingMore] = useState(false);
  const loadVersion = useRef(0);
  const firstPageReady = useRef(false);
  const invalidateList = useCallback(() => { ++loadVersion.current; firstPageReady.current = false; }, []);
  const previewVersion = useRef(0);
  const invalidatePreview = useCallback(() => { ++previewVersion.current; }, []);
  useEffect(() => invalidatePreview, [invalidatePreview]);
  const { activeCompany, activeCompanyId } = useCompany();
  const canAdministerClient = useSelectedCompanyCapability('manage_client_administration');
  const [alertRecipientCount, setAlertRecipientCount] = useState<number | null>(null);
  const [documents, setDocuments] = useState<ClientDocument[]>([]);
  const [messageDocuments, setMessageDocuments] = useState<ClientDocument[]>([]);
  const [employees, setEmployees] = useState<Employee[]>([]);
  const [loading, setLoading] = useState(true);
  const [uploading, setUploading] = useState(false);
  const [uploadProgress, setUploadProgress] = useState('');
  const [category, setCategory] = useState('');
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const { notify } = useFeedback();
  const [success, setSuccess] = useState<string | null>(null);
  const [inboxDocument, setInboxDocument] = useState<ClientDocument | null>(null);
  const [previewDocument, setPreviewDocument] = useState<ClientDocument | null>(null);
  const [previewOpen, setPreviewOpen] = useState(false);
  const [previewLoading, setPreviewLoading] = useState(false);
  const [previewPayload, setPreviewPayload] = useState<Awaited<ReturnType<typeof prepareDocumentPreview>> | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const fileKeysRef = useRef(new WeakMap<File, string>());
  const [uploadForm, setUploadForm] = useState(EMPTY_UPLOAD);
  // What the client sent is the first thing this page is opened for.
  const [sentBy, setSentBy] = useState<Sender>('client');
  const [adding, setAdding] = useState(false);
  const [listFailed, setListFailed] = useState(false);

  const load = useCallback(async (page = 1) => {
    if (page > 1 && !firstPageReady.current) return;
    if (page === 1) { firstPageReady.current = false; setDocumentMeta(null); }
    const version = ++loadVersion.current;
    try {
      if (page === 1) setLoading(true); else setLoadingMore(true);
      setError(null);
      setListFailed(false);
      const response = await adminClientDocumentsApi.list({ category, search, sent_by: sentBy, page, per_page: 50 });
      if (version !== loadVersion.current) return;
      setDocuments(current => page === 1 ? response.data : appendUniqueById(current, response.data));
      setMessageDocuments(current => page === 1 ? response.data.filter(canAttach) : appendUniqueById(current, response.data.filter(canAttach)));
      firstPageReady.current = true;
      setDocumentMeta(response.meta);
      setSensitiveVisible({ companyId: activeCompanyId, value: response.meta?.sensitive_documents_visible });
    } catch (err) {
      if (version === loadVersion.current) {
        if (page === 1) { setDocuments([]); setMessageDocuments([]); setListFailed(true); }
        setError(err instanceof Error ? err.message : 'Failed to load client documents');
      }
    } finally {
      if (version === loadVersion.current) { setLoading(false); setLoadingMore(false); }
    }
  }, [activeCompanyId, category, search, sentBy, setError]);

  useEffect(() => {
    setDocumentMeta(null);
    setLoading(true);
    const timer = setTimeout(() => void load(), 250);
    return () => { clearTimeout(timer); invalidateList(); };
  }, [load, invalidateList]);

  useEffect(() => {
    let active = true;
    loadAllEmployees()
      .then((allEmployees) => {
        if (active) setEmployees(allEmployees);
      })
      .catch((err) => {
        if (active) setError(err instanceof Error ? err.message : 'Failed to load employees');
      });

    return () => {
      active = false;
    };
  }, [setError]);

  const sensitiveSharing = sensitiveVisible.companyId === activeCompanyId ? sensitiveVisible.value : undefined;
  const sharing = clientSharing(uploadForm.category, sensitiveSharing);
  // A kind of file the client can't see has only one answer, so it is chosen.
  const audience: Audience | null = sharing.canShare ? uploadForm.audience : 'staff';
  const shareWithClient = audience === 'client';
  const clientName = activeCompany?.name || 'the client';
  const selectedFiles = uploadForm.files;
  const supportsSingleTitle = selectedFiles.length <= 1;
  const fileKey = (file: File) => {
    const existingKey = fileKeysRef.current.get(file);
    if (existingKey) return existingKey;

    const nextKey = `${file.name}-${file.size}-${file.lastModified}-${crypto.randomUUID()}`;
    fileKeysRef.current.set(file, nextKey);
    return nextKey;
  };
  const employeeOptions = useMemo(
    () => employees.map((employee) => ({ value: String(employee.id), label: `${employee.first_name} ${employee.last_name}` })),
    [employees]
  );

  const showSender = (next: Sender): void => {
    if (next === sentBy) return;
    invalidateList();
    setDocuments([]);
    setSentBy(next);
  };

  const handleUpload = async (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (selectedFiles.length === 0) {
      setError('Choose at least one file to add.');
      return;
    }
    if (!audience) {
      setError('Choose who can see this file.');
      return;
    }

    try {
      setUploading(true);
      setError(null);
      setSuccess(null);
      const result = await uploadDocumentBatches(selectedFiles, {
        ...(supportsSingleTitle && uploadForm.title.trim() ? { title: uploadForm.title.trim() } : {}),
        category: uploadForm.category,
        ...(uploadForm.employee_id ? { employee_id: uploadForm.employee_id } : {}),
        ...(uploadForm.notes.trim() ? { notes: uploadForm.notes.trim() } : {}),
        visible_to_client: String(shareWithClient),
      }, adminClientDocumentsApi.upload,
        (completed, total) => setUploadProgress(`Uploading ${completed} of ${total} files…`));
      setUploadForm((current) => result.failures.length
        ? { ...current, files: result.failures.map((failure) => failure.file) }
        : EMPTY_UPLOAD);
      if (fileInputRef.current) fileInputRef.current.value = '';
      if (result.uploaded.length) {
        setSuccess(uploadSuccessMessage(result.uploaded.length, shareWithClient));
        if (!result.failures.length) setAdding(false);
        // Show the new file: switching sides loads that list by itself.
        if (sentBy === 'firm') await load(); else showSender('firm');
      }
      if (result.failures.length) setError(result.failures.map((failure) => `${failure.file.name}: ${failure.message}`).join('\n'));
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not add the file');
    } finally {
      setUploading(false);
      setUploadProgress('');
    }
  };

  const downloadDocument = async (document: ClientDocument) => {
    const file = await adminClientDocumentsApi.download(document.id);
    const url = URL.createObjectURL(file.blob);
    const link = window.document.createElement('a');
    link.href = url;
    link.download = file.filename || document.file_name;
    window.document.body.appendChild(link);
    link.click();
    link.remove();
    URL.revokeObjectURL(url);
  };

  const previewDocumentFile = useCallback(async (document: ClientDocument): Promise<void> => {
    const request = ++previewVersion.current;
    try {
      setError(null);
      setPreviewDocument(document);
      setPreviewOpen(true);
      setPreviewLoading(true);
      setPreviewPayload(null);
      const file = await adminClientDocumentsApi.preview(document.id);
      if (request !== previewVersion.current) return;
      const payload = await prepareDocumentPreview(document, file.blob);
      if (request === previewVersion.current) setPreviewPayload(payload);
      else if (payload.objectUrl) URL.revokeObjectURL(payload.objectUrl);
    } catch (err) {
      if (request !== previewVersion.current) return;
      setError(err instanceof Error ? err.message : 'Failed to preview client document');
      setPreviewOpen(false);
      setPreviewDocument(null);
    } finally {
      if (request === previewVersion.current) setPreviewLoading(false);
    }
  }, [setError]);

  useEffect(() => {
    if (!deepDocumentId) return;
    appScroller(pageRef.current).scrollTo?.({ top: 0, behavior: 'instant' });
    let active = true;
    const lookup = ++previewVersion.current;
    void adminClientDocumentsApi.get(deepDocumentId).then(response => {
      if (!active) return;
      setInboxDocument(response.data);
      if (lookup === previewVersion.current) void previewDocumentFile(response.data);
    }).catch(error => { if (active) setError(error instanceof Error ? error.message : 'File is unavailable'); });
    return () => { active = false; invalidatePreview(); };
  }, [deepDocumentId, invalidatePreview, previewDocumentFile, setError]);

  const reviewInboxDocument = async (): Promise<void> => {
    if (!inboxDocument) return;
    const id = inboxDocument.id;
    try {
      const response = await adminClientDocumentsApi.review(id);
      setInboxDocument(current => current?.id === id && deepDocumentIdRef.current === id ? response.data : current);
      window.dispatchEvent(new Event('portal-work-changed'));
      notify({ tone: 'success', message: 'Document marked reviewed.' });
    } catch (error) {
      if (deepDocumentIdRef.current === id) setError(error instanceof Error ? error.message : 'Could not mark reviewed');
    }
  };

  const unarchiveDocument = async (document: ClientDocument): Promise<void> => {
    setError(null);
    try {
      const result = await adminClientDocumentsApi.unarchive(document.id);
      setSuccess(result.message);
      await load();
    } catch (error) {
      setError(error instanceof Error ? error.message : 'Failed to unarchive document');
    }
  };

  const deleteDocument = async (document: ClientDocument) => {
    if (!window.confirm(`Delete "${document.title}"? Files used in messages or evidence will be archived and kept.`)) return;
    setError(null);

    try {
      const result = await adminClientDocumentsApi.delete(document.id);
      setSuccess(result?.message || 'Document deleted');
      await load();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to delete document');
    }
  };

  return (
    <div ref={pageRef}>
      <Header title="Documents" description="What this client sent, what you still need, and what your team added." />

      <div className="space-y-6 p-4 sm:p-6 lg:p-8">
        <InboxReturnLink />
        {inboxDocument && inboxDocument.id === deepDocumentId && <Card><CardContent className="space-y-3 pt-5"><h2 className="break-words font-semibold">{inboxDocument.title}</h2><p className="text-sm text-neutral-600">{inboxDocument.reviewed_at ? 'Reviewed by staff' : 'Waiting on staff review'}</p><Button disabled={Boolean(inboxDocument.reviewed_at)} onClick={() => void reviewInboxDocument()}>Mark reviewed</Button></CardContent></Card>}
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        {success && <ActionFeedback tone="success" message={success} />}
        {canAdministerClient && alertRecipientCount === 0 && (
          <div role="status" className="rounded-xl border border-amber-300 bg-amber-50 px-4 py-3 text-sm leading-6 text-amber-950">
            <span className="font-semibold">No one receives portal alerts for this client.</span>{' '}
            <a className="font-semibold underline" href="#portal-alert-recipients">Choose alert recipients</a>
          </div>
        )}

        {/* Only a link to one conversation (an email, the inbox) opens messages here; they have their own page. */}
        {linkedThreadId ? (
          <PortalMessagesPanel
            initialThreadId={linkedThreadId}
            api={adminPortalThreadsApi}
            documentsApi={adminClientDocumentsApi}
            audience="staff"
            documents={messageDocuments}
            audienceLabel="to the client"
            description="Coordinate corrections, follow-up notes, and updated payroll source files with the client."
            canResolve
          />
        ) : activeCompanyId && (
          <Link to={`/companies/${activeCompanyId}/client-messages`} className="inline-flex min-h-11 items-center gap-2 rounded text-sm font-semibold text-primary-700 underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300">
            <MessageSquare className="h-4 w-4" aria-hidden />Messages with {clientName}
          </Link>
        )}

        {activeCompanyId && <FilesStillNeeded key={`needed-${activeCompanyId}`} companyId={activeCompanyId} />}

        <Card role="region" aria-labelledby={`${fieldId}-files-heading`}>
          <CardContent className="space-y-4 pt-5 sm:pt-6">
            <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
              <h2 id={`${fieldId}-files-heading`} className="text-lg font-semibold text-neutral-950">Files</h2>
              <Button type="button" variant={adding ? 'outline' : 'primary'} className="min-h-11" aria-expanded={adding} aria-controls={`${fieldId}-add`}
                disabled={uploading} onClick={() => setAdding(open => !open)}>
                {!adding && <Plus className="mr-2 h-4 w-4" aria-hidden />}{adding ? 'Close' : 'Add a file'}
              </Button>
            </div>

            {/* Kept in the page while closed, so closing it loses nothing already typed. */}
            <form id={`${fieldId}-add`} hidden={!adding} aria-label="Add a file" onSubmit={handleUpload} className="rounded-2xl border border-neutral-200 bg-neutral-50/60 p-4">
              <fieldset disabled={uploading} className="grid min-w-0 gap-5 md:grid-cols-2">
                <div className="md:col-span-2">
                  <label htmlFor={`${fieldId}-files`} className="mb-1 block text-sm font-medium text-neutral-700">Files</label>
                  <input
                    id={`${fieldId}-files`}
                    aria-describedby={`${fieldId}-files-help`}
                    ref={fileInputRef}
                    type="file"
                    multiple
                    accept={ACCEPTED_UPLOAD_TYPES}
                    onChange={(event) => setUploadForm((current) => ({ ...current, files: Array.from(event.target.files || []) }))}
                    className="block min-h-11 w-full rounded-xl border border-dashed border-neutral-300 bg-white p-2 text-sm text-neutral-600 file:mr-3 file:min-h-9 file:rounded-full file:border-0 file:bg-primary-50 file:px-4 file:text-sm file:font-semibold file:text-primary-800"
                  />
                  <p id={`${fieldId}-files-help`} className="mt-2 text-sm text-neutral-500">Up to 25 MB each. Spreadsheets with macros can’t be added.</p>
                  {selectedFiles.length > 0 && (
                    <div className="mt-3 flex flex-wrap gap-2">
                      {selectedFiles.map((file) => (
                        <span key={fileKey(file)} className="inline-flex min-w-0 max-w-full items-center gap-2 rounded-xl bg-neutral-100 py-1 pl-3 pr-1 text-xs text-neutral-700">
                          <span className="min-w-0 break-all">{file.name}</span>
                          <button
                            type="button"
                            onClick={() => setUploadForm((current) => ({ ...current, files: current.files.filter((candidate) => candidate !== file) }))}
                            aria-label={`Remove ${file.name}`}
                            className="flex h-11 w-11 shrink-0 items-center justify-center rounded-lg focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
                          >
                            <X className="h-3.5 w-3.5" />
                          </button>
                        </span>
                      ))}
                    </div>
                  )}
                </div>
                <div>
                  <label htmlFor={`${fieldId}-category`} className="mb-1 block text-sm font-medium text-neutral-700">Kind of file</label>
                  <Select id={`${fieldId}-category`} value={uploadForm.category} onChange={(event) => {
                    const next = event.target.value;
                    // A more private kind of file asks again who can see it.
                    setUploadForm((current) => ({ ...current, category: next, audience: clientSharing(next, sensitiveSharing).startsShared ? current.audience : null }));
                  }}>
                    {documentCategories.filter((option) => option.value).map((option) => (
                      <option key={option.value} value={option.value}>{option.label}</option>
                    ))}
                  </Select>
                </div>
                <div>
                  <label htmlFor={`${fieldId}-employee`} className="mb-1 block text-sm font-medium text-neutral-700">Employee</label>
                  <Select id={`${fieldId}-employee`} value={uploadForm.employee_id} onChange={(event) => setUploadForm((current) => ({ ...current, employee_id: event.target.value }))}>
                    <option value="">Not about one employee</option>
                    {employeeOptions.map((employee) => (
                      <option key={employee.value} value={employee.value}>{employee.label}</option>
                    ))}
                  </Select>
                </div>
                <div role="radiogroup" aria-labelledby={`${fieldId}-audience`} aria-describedby={sharing.reason ? `${fieldId}-audience-reason` : undefined} className="md:col-span-2">
                  <p id={`${fieldId}-audience`} className="mb-1 text-sm font-medium text-neutral-700">Who can see it?</p>
                  <div className="grid gap-2 sm:grid-cols-2">
                    {([['client', `${clientName} and our team`], ['staff', 'Only our team']] as const).map(([value, label]) => (
                      <label key={value} className={`flex min-h-11 items-center gap-2 rounded-xl border px-3 py-2 text-sm [overflow-wrap:anywhere] ${audience === value ? 'border-primary-500 bg-primary-50 text-neutral-950' : 'border-neutral-200 bg-white text-neutral-700'} ${value === 'client' && !sharing.canShare ? 'opacity-60' : ''}`}>
                        <input type="radio" name={`${fieldId}-audience`} value={value} checked={audience === value} disabled={value === 'client' && !sharing.canShare}
                          onChange={() => setUploadForm((current) => ({ ...current, audience: value }))}
                          className="h-4 w-4 shrink-0 border-neutral-300 text-primary-600 focus:ring-primary-500" />
                        {label}
                      </label>
                    ))}
                  </div>
                  {sharing.reason && <p id={`${fieldId}-audience-reason`} className="mt-1.5 text-sm text-neutral-600">{sharing.reason}</p>}
                </div>
                <div>
                  <label htmlFor={`${fieldId}-title`} className="mb-1 block text-sm font-medium text-neutral-700">Title (optional)</label>
                  <Input
                    id={`${fieldId}-title`}
                    value={uploadForm.title}
                    onChange={(event) => setUploadForm((current) => ({ ...current, title: event.target.value }))}
                    placeholder={supportsSingleTitle ? 'The file name is used if blank' : 'Each file keeps its own name'}
                    disabled={!supportsSingleTitle}
                  />
                </div>
                <div>
                  <label htmlFor={`${fieldId}-notes`} className="mb-1 block text-sm font-medium text-neutral-700">Note (optional)</label>
                  <Textarea
                    id={`${fieldId}-notes`}
                    value={uploadForm.notes}
                    onChange={(event) => setUploadForm((current) => ({ ...current, notes: event.target.value }))}
                    rows={2}
                    placeholder="Shown with the file, to everyone who can see it"
                  />
                </div>
                <div className="flex flex-wrap items-center gap-3 md:col-span-2">
                  <Button type="submit" className="min-h-11 max-w-full whitespace-normal! [overflow-wrap:anywhere]" disabled={uploading}>
                    {uploading ? 'Adding…' : audience === 'client' ? `Share with ${clientName}` : audience === 'staff' ? 'Save for our team only' : 'Add file'}
                  </Button>
                  {uploading && <p role="status" aria-live="polite" className="text-sm text-neutral-600">{uploadProgress}</p>}
                </div>
              </fieldset>
            </form>

            <div role="group" aria-label="Who the files came from" className="grid grid-cols-2 gap-1 rounded-2xl bg-neutral-100 p-1 sm:inline-grid">
              {([['client', 'From the client', documentMeta?.from_client_count], ['firm', 'From our team', documentMeta?.from_firm_count]] as const).map(([value, label, count]) => (
                <button key={value} type="button" aria-pressed={sentBy === value} onClick={() => showSender(value)}
                  className={`min-h-11 rounded-xl px-4 py-2 text-sm font-semibold focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300 ${sentBy === value ? 'bg-white text-neutral-950 shadow-sm' : 'text-neutral-600 hover:text-neutral-950'}`}>
                  {label}{count === undefined ? '' : ` (${count})`}
                </button>
              ))}
            </div>

            <div className="grid gap-3 sm:grid-cols-[minmax(0,2fr)_minmax(0,1fr)]">
              <Input label="Search files" value={search} onChange={e => { invalidateList(); setDocumentMeta(null); setSearch(e.target.value); }} placeholder="Title or file name" />
              <label className="block text-xs font-medium text-neutral-600">Kind of file
                <Select value={category} onChange={(e) => { invalidateList(); setDocumentMeta(null); setCategory(e.target.value); }}>
                  {documentCategories.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
                </Select>
              </label>
            </div>

            {loading ? (
              <div className="py-12 text-center text-sm text-gray-500">Loading files…</div>
            ) : listFailed ? (
              <div className="flex flex-col items-center gap-3 py-10 text-center text-sm text-neutral-700">
                <p>The files didn’t load, so this list may be missing some.</p>
                <Button type="button" variant="outline" className="min-h-11" onClick={() => void load()}>Try again</Button>
              </div>
            ) : documents.length === 0 ? (
              <div className="rounded-2xl border border-dashed border-neutral-300 bg-neutral-50/70 px-6 py-10 text-center">
                <FolderOpen className="mx-auto h-6 w-6 text-primary-700" aria-hidden />
                <p className="mt-3 text-sm font-medium text-neutral-900">{search.trim() || category ? 'No files match.' : sentBy === 'client' ? 'The client hasn’t sent any files yet.' : 'Our team hasn’t added any files for this client yet.'}</p>
                {(search.trim() || category) && <p className="mt-1 text-sm text-neutral-600">Clear the search or choose All kinds of files to see the rest.</p>}
              </div>
            ) : (
              <>
                <p className="text-sm text-neutral-600">Newest first.</p>
                <div className="space-y-3 sm:hidden">
                  {documents.map((document) => (
                    <MobileRecordCard key={document.id}>
                      <div className="flex items-start gap-3">
                        <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
                          <FileText className="h-5 w-5" />
                        </div>
                        <div className="min-w-0 flex-1">
                          <p className="break-words font-semibold text-neutral-950 [overflow-wrap:anywhere]">{fileTitle(document)}</p>
                          <FileFacts document={document} />
                          <div className="mt-4 grid grid-cols-2 gap-3">
                            <MobileField label="Kind of file" value={categoryLabel(document.category)} />
                            <MobileField label="Who can see it" value={clientVisibilityLabel(document)} />
                            {document.employee_name && <MobileField label="Employee" value={document.employee_name} />}
                            {document.uploaded_by_name && <MobileField label="Added by" value={document.uploaded_by_name} />}
                            <MobileField label="Added" value={formatGuamDateTime(document.created_at)} />
                          </div>
                          {document.notes && (
                            <p className="mt-3 whitespace-pre-wrap rounded-xl bg-neutral-50 p-3 text-sm text-neutral-600 [overflow-wrap:anywhere]">{document.notes}</p>
                          )}
                          <MobileCardActions>
                            <div className="grid grid-cols-2 gap-2">
                              <Button variant="outline" size="sm" onClick={() => void previewDocumentFile(document)}>
                                <Eye className="mr-2 h-4 w-4" />
                                Preview
                              </Button>
                              <Button variant="outline" size="sm" onClick={() => void downloadDocument(document)}>
                                <Download className="mr-2 h-4 w-4" />
                                Download
                              </Button>
                            </div>
                            <RemoveFile document={document} onDelete={() => void deleteDocument(document)} onUnarchive={() => void unarchiveDocument(document)} />
                          </MobileCardActions>
                        </div>
                      </div>
                    </MobileRecordCard>
                  ))}
                </div>
                <div className="hidden sm:block">
                  <Table stickyHeader>
                    <TableHeader>
                      <TableRow>
                        <TableHead>File</TableHead>
                        <TableHead>Added</TableHead>
                        <TableHead>Kind of file</TableHead>
                        <TableHead>Employee</TableHead>
                        <TableHead>Note</TableHead>
                        <TableHead className="text-right">Actions</TableHead>
                      </TableRow>
                    </TableHeader>
                    <TableBody striped>
                      {documents.map((document) => (
                        <TableRow key={document.id}>
                          {/* Preview and Download sit under the file name, so a wide row never hides them off to the right. */}
                          <TableCell className="min-w-[14rem] whitespace-normal!">
                            <div>
                              <p className="font-medium text-gray-900 [overflow-wrap:anywhere]">{fileTitle(document)}</p>
                              <FileFacts document={document} />
                              <div className="mt-2 flex flex-wrap gap-2">
                                <Button variant="outline" size="sm" onClick={() => void previewDocumentFile(document)}>
                                  <Eye className="mr-2 h-4 w-4" />
                                  Preview
                                </Button>
                                <Button variant="outline" size="sm" onClick={() => void downloadDocument(document)}>
                                  <Download className="mr-2 h-4 w-4" />
                                  Download
                                </Button>
                              </div>
                            </div>
                          </TableCell>
                          <TableCell className="whitespace-normal!">
                            {formatGuamDateTime(document.created_at)}
                            <p className="text-sm text-neutral-600">{document.uploaded_by_name || '—'}</p>
                          </TableCell>
                          <TableCell className="whitespace-normal!">
                            {categoryLabel(document.category)}
                            <p className="text-sm text-neutral-600">{clientVisibilityLabel(document)}</p>
                          </TableCell>
                          <TableCell className="whitespace-normal!">{document.employee_name || '—'}</TableCell>
                          <TableCell className="max-w-xs whitespace-pre-wrap! text-sm text-neutral-600 [overflow-wrap:anywhere]">{document.notes || '—'}</TableCell>
                          <TableCell className="whitespace-normal! text-right">
                            <div className="flex justify-end gap-2">
                              <RemoveFile document={document} onDelete={() => void deleteDocument(document)} onUnarchive={() => void unarchiveDocument(document)} />
                            </div>
                          </TableCell>
                        </TableRow>
                      ))}
                    </TableBody>
                  </Table>
                </div>
              </>
            )}
          </CardContent>
        </Card>

        {canAdministerClient && activeCompanyId && (
          <PortalAlertRecipientsPanel
            key={`alerts-${activeCompanyId}`}
            companyId={activeCompanyId}
            readOnly={!canWriteCompany(activeCompany, 'manage_client_administration')}
            onRecipientCountChange={setAlertRecipientCount}
          />
        )}
      </div>

      {!loading && documentMeta && documentMeta.current_page < documentMeta.total_pages && <div className="px-4 pb-6 sm:px-6"><LoadMoreFooter shown={documents.length} total={documentMeta.total_count} noun="files" hasMore loading={loadingMore || loading} onLoadMore={() => void load(documentMeta.current_page + 1)} /></div>}
      <DocumentPreviewModal
          activityApi={adminClientDocumentsApi}
        open={previewOpen}
        onOpenChange={(open) => {
          setPreviewOpen(open);
          if (!open) {
            invalidatePreview();
            setPreviewLoading(false);
            setPreviewDocument(null);
            setPreviewPayload(null);
          }
        }}
        document={previewDocument}
        payload={previewPayload}
        loading={previewLoading}
        onDownload={() => {
          if (previewDocument) {
            void downloadDocument(previewDocument);
          }
        }}
      />
    </div>
  );
}

/** File name and size, the payday it was sent for, and whether it is archived. */
function FileFacts({ document }: { document: ClientDocument }): React.ReactElement {
  const payday = paydayLine(document);
  return (
    <>
      <p className="mt-0.5 text-sm text-neutral-600 [overflow-wrap:anywhere]">{document.file_name} · {formatFileSize(document.file_size)}</p>
      {payday && <p className="text-sm text-neutral-600">{payday}</p>}
      {document.archived_at && <p className="text-sm font-medium text-neutral-600">File archived · kept as evidence</p>}
    </>
  );
}
