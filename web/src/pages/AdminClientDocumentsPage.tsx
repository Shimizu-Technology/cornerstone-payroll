import { formatGuamDateTime } from '@/lib/utils';
import { SubmissionDocumentGroups } from '@/components/documents/SubmissionDocumentGroups';
import { uploadDocumentBatches } from '@/lib/document-upload-batches';
import { useSearchParams } from 'react-router';
import { InboxReturnLink } from '@/components/client-portal/InboxReturnLink';
import { LoadMoreFooter } from '@/components/ui/load-more';
import type { AdminClientDocumentListMeta } from '@/services/api';
import { ClientVisibilityField } from '@/components/documents/ClientVisibilityField';
import { clientSharing, clientVisibilityLabel, uploadSuccessMessage } from '@/lib/client-document-sharing';
import { appendUniqueById } from '@/lib/paged-list';
import { useFeedbackState, ActionFeedback, useFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { Download, Eye, FileText, FolderOpen, Send, ShieldCheck, Trash2, Users, X } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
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
  { value: '', label: 'All categories' },
  { value: 'payroll_source', label: 'Payroll Source' },
  { value: 'payroll_review', label: 'Payroll Review Draft' },
  { value: 'employee_onboarding', label: 'W-4 / W-9 / Onboarding' },
  { value: 'tax_notice', label: 'Tax Notice' },
  { value: 'direct_deposit', label: 'Direct Deposit' },
  { value: 'identity', label: 'Identity' },
  { value: 'insurance', label: 'Insurance' },
  { value: 'misc', label: 'Miscellaneous' },
];
const ACCEPTED_UPLOAD_TYPES = '.pdf,.png,.jpg,.jpeg,.webp,.txt,.csv,.doc,.docx,.xls,.xlsx';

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

export function AdminClientDocumentsPage() {
  const fieldId = useId();
  const [searchParams] = useSearchParams();
  const deepDocumentId = Number(searchParams.get('document_id')) || null;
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
  const [uploadForm, setUploadForm] = useState({
    title: '',
    category: 'misc',
    employee_id: '',
    notes: '',
    visible_to_client: true,
    files: [] as File[],
  });

  const load = useCallback(async (page = 1) => {
    if (page > 1 && !firstPageReady.current) return;
    if (page === 1) { firstPageReady.current = false; setDocumentMeta(null); }
    const version = ++loadVersion.current;
    try {
      if (page === 1) setLoading(true); else setLoadingMore(true);
      setError(null);
      const response = await adminClientDocumentsApi.list({ category, search, page, per_page: 50 });
      if (version !== loadVersion.current) return;
      setDocuments(current => page === 1 ? response.data : appendUniqueById(current, response.data));
      setMessageDocuments(current => page === 1 ? response.data.filter(canAttach) : appendUniqueById(current, response.data.filter(canAttach)));
      firstPageReady.current = true;
      setDocumentMeta(response.meta);
      setSensitiveVisible({ companyId: activeCompanyId, value: response.meta?.sensitive_documents_visible });
    } catch (err) {
      if (version === loadVersion.current) {
        if (page === 1) { setDocuments([]); setMessageDocuments([]); }
        setError(err instanceof Error ? err.message : 'Failed to load client documents');
      }
    } finally {
      if (version === loadVersion.current) { setLoading(false); setLoadingMore(false); }
    }
  }, [activeCompanyId, category, search, setError]);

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

  const totalFiles = documentMeta?.total_count ?? documents.length;
  const employeeLinkedFiles = useMemo(
    () => documentMeta?.employee_linked_count ?? documents.filter((document) => document.employee_id).length,
    [documents, documentMeta]
  );
  const uniqueUploaders = useMemo(
    () => documentMeta?.unique_uploaders_count ?? new Set(documents.map((document) => document.uploaded_by_id)).size,
    [documents, documentMeta]
  );
  const sensitiveSharing = sensitiveVisible.companyId === activeCompanyId ? sensitiveVisible.value : undefined;
  const shareWithClient = clientSharing(uploadForm.category, sensitiveSharing).canShare && uploadForm.visible_to_client;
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

  const handleUpload = async (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (selectedFiles.length === 0) {
      setError('Choose at least one file to share');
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
        : { title: '', category: 'misc', employee_id: '', notes: '', visible_to_client: true, files: [] });
      if (fileInputRef.current) fileInputRef.current.value = '';
      if (result.uploaded.length) {
        setSuccess(uploadSuccessMessage(result.uploaded.length, shareWithClient));
        await load();
      }
      if (result.failures.length) setError(result.failures.map((failure) => `${failure.file.name}: ${failure.message}`).join('\n'));
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to share document');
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

  const [openGroups, setOpenGroups] = useState<ReadonlySet<number>>(() => new Set());
  const toggleGroup = useCallback((id: number, open: boolean) => setOpenGroups(current => {
    if (current.has(id) === open) return current;
    const next = new Set(current);
    if (open) next.add(id); else next.delete(id);
    return next;
  }), []);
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
      <Header title="Documents" description="Review files uploaded through the client portal." />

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

        <div className="grid gap-4 md:grid-cols-4">
          <MiniStat title="Visible uploads" value={String(totalFiles)} detail="Current files in this company view" icon={<FolderOpen className="h-5 w-5" />} />
          <MiniStat title="Employee-linked" value={String(employeeLinkedFiles)} detail="Attached to employee records" icon={<Users className="h-5 w-5" />} />
          <MiniStat title="Portal contributors" value={String(uniqueUploaders)} detail="Distinct client and staff uploaders" icon={<ShieldCheck className="h-5 w-5" />} />
          <MiniStat title="Categories" value={String(documentCategories.length - 1)} detail="Available filing buckets" icon={<FileText className="h-5 w-5" />} />
        </div>

        <div className="w-full sm:max-w-xs">
          <Select value={category} onChange={(e) => { invalidateList(); setDocumentMeta(null); setCategory(e.target.value); }}>
            {documentCategories.map((option) => (
              <option key={option.value} value={option.value}>
                {option.label}
              </option>
            ))}
          </Select>
        </div>

        <Card>
          <CardHeader>
            <CardTitle>Share Document With Client</CardTitle>
            <CardDescription>Upload files from the payroll team into the client portal, with optional staff-only visibility.</CardDescription>
          </CardHeader>
          <CardContent>
            <form onSubmit={handleUpload} className="grid gap-4 md:grid-cols-2">
              <fieldset disabled={uploading} className="col-span-full grid min-w-0 gap-5 md:grid-cols-2">
              <div>
                <label htmlFor={`${fieldId}-title`} className="mb-1 block text-sm font-medium text-neutral-700">Title</label>
                <Input
                  id={`${fieldId}-title`}
                  value={uploadForm.title}
                  onChange={(event) => setUploadForm((current) => ({ ...current, title: event.target.value }))}
                  placeholder={supportsSingleTitle ? 'Optional document title' : 'Used for single-file uploads only'}
                  disabled={!supportsSingleTitle}
                />
              </div>
              <div>
                <label htmlFor={`${fieldId}-category`} className="mb-1 block text-sm font-medium text-neutral-700">Category</label>
                <Select id={`${fieldId}-category`} value={uploadForm.category} onChange={(event) => {
                  const next = event.target.value;
                  setUploadForm((current) => ({ ...current, category: next, visible_to_client: clientSharing(next, sensitiveSharing).startsShared }));
                }}>
                  {documentCategories.filter((option) => option.value).map((option) => (
                    <option key={option.value} value={option.value}>{option.label}</option>
                  ))}
                </Select>
              </div>
              <div>
                <label htmlFor={`${fieldId}-employee`} className="mb-1 block text-sm font-medium text-neutral-700">Employee</label>
                <Select id={`${fieldId}-employee`} value={uploadForm.employee_id} onChange={(event) => setUploadForm((current) => ({ ...current, employee_id: event.target.value }))}>
                  <option value="">General company document</option>
                  {employeeOptions.map((employee) => (
                    <option key={employee.value} value={employee.value}>{employee.label}</option>
                  ))}
                </Select>
              </div>
              <ClientVisibilityField label="Visible to client" className="md:pt-6"
                category={uploadForm.category} sensitiveVisible={sensitiveSharing} checked={uploadForm.visible_to_client}
                onChange={(checked) => setUploadForm((current) => ({ ...current, visible_to_client: checked }))} />
              <div className="md:col-span-2">
                <label htmlFor={`${fieldId}-notes`} className="mb-1 block text-sm font-medium text-neutral-700">Notes</label>
                <Textarea
                  id={`${fieldId}-notes`}
                  value={uploadForm.notes}
                  onChange={(event) => setUploadForm((current) => ({ ...current, notes: event.target.value }))}
                  rows={3}
                  placeholder="Optional note shown with the document"
                />
              </div>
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
                  className="block w-full rounded-lg border border-neutral-300 px-3 py-2 text-sm"
                />
                <p id={`${fieldId}-files-help`} className="mt-2 text-sm text-neutral-500">Up to 25 MB each. Larger selections upload in smaller groups. Macros are not supported.</p>
                {selectedFiles.length > 0 && (
                  <div className="mt-3 flex flex-wrap gap-2">
                    {selectedFiles.map((file) => (
                      <span key={fileKey(file)} className="inline-flex min-w-0 max-w-full items-center gap-2 rounded-xl bg-neutral-100 py-1 pl-3 pr-1 text-xs text-neutral-700">
                        <span className="min-w-0 break-all">{file.name}</span>
                        <button
                          type="button"
                          onClick={() => setUploadForm((current) => ({ ...current, files: current.files.filter((candidate) => candidate !== file) }))}
                          aria-label={`Remove ${file.name}`}
                          className="flex h-10 w-10 shrink-0 items-center justify-center rounded-lg focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-primary-300"
                        >
                          <X className="h-3.5 w-3.5" />
                        </button>
                      </span>
                    ))}
                  </div>
                )}
              </div>
              <div className="md:col-span-2">
                <Button type="submit" disabled={uploading}>
                  <Send className="mr-2 h-4 w-4" />
                  {uploading ? 'Sharing...' : 'Share Document'}
                </Button>
              </div>
              {uploading && <p role="status" aria-live="polite" className="text-sm text-neutral-600">{uploadProgress}</p>}
              </fieldset>
            </form>
          </CardContent>
        </Card>

        <PortalMessagesPanel
          initialThreadId={Number(searchParams.get('thread_id')) || null}
          api={adminPortalThreadsApi}
          documentsApi={adminClientDocumentsApi}
          audience="staff"
          documents={messageDocuments}
          audienceLabel="to the client"
          description="Coordinate corrections, follow-up notes, and updated payroll source files with the client."
          canResolve
        />

        <Card>
          <CardHeader>
            <CardTitle>Uploaded Files</CardTitle>
            <CardDescription>
              Intake view for files shared through the client portal, including supporting notes and employee associations.
            </CardDescription>
          </CardHeader>
          <CardContent>
            <Input label="Search files" value={search} onChange={e => { invalidateList(); setDocumentMeta(null); setSearch(e.target.value); }} placeholder="Find older files by title or filename" />
            {loading ? (
              <div className="py-12 text-center text-sm text-gray-500">Loading client documents...</div>
            ) : documents.length === 0 ? (
              <div className="rounded-2xl border border-dashed border-neutral-300 bg-neutral-50/70 px-6 py-14 text-center">
                <div className="mx-auto flex h-12 w-12 items-center justify-center rounded-2xl bg-white text-primary-700 shadow-sm">
                  <FolderOpen className="h-6 w-6" />
                </div>
                <p className="mt-4 text-sm font-medium text-neutral-900">No client uploads found</p>
                <p className="mt-1 text-sm text-neutral-500">Files shared through the portal will appear here as they come in.</p>
              </div>
            ) : (
              <>
                <SubmissionDocumentGroups allowArchived openGroups={openGroups} onToggleGroup={toggleGroup} documents={documents} onPreview={previewDocumentFile} onDownload={downloadDocument} extraActions={document => <>
                  {document.archived_at && <Button variant="outline" size="sm" onClick={() => void unarchiveDocument(document)}>Unarchive</Button>}
                  <Button variant="ghost" size="sm" className="text-red-600 hover:text-red-700" disabled={!!document.archived_at} onClick={() => void deleteDocument(document)} aria-label={`Delete ${document.file_name}`}>Delete</Button>
                </>} />
                <div className="space-y-3 sm:hidden">
                  {documents.filter(document => !document.submission_groups?.length).map((document) => (
                    <MobileRecordCard key={document.id}>
                      <div className="flex items-start gap-3">
                        <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
                          <FileText className="h-5 w-5" />
                        </div>
                        <div className="min-w-0 flex-1">
                          <p className="break-words font-semibold text-neutral-950">{document.title}</p>
                          {document.archived_at && <p className="text-sm font-medium text-neutral-600">File archived · kept as evidence</p>}
                          <p className="mt-1 break-all text-sm text-neutral-500">{document.file_name} · {formatFileSize(document.file_size)}</p>
                          <div className="mt-4 grid grid-cols-2 gap-3">
                            <MobileField label="Category" value={categoryLabel(document.category)} />
                            <MobileField label="Client access" value={clientVisibilityLabel(document)} />
                            <MobileField label="Employee" value={document.employee_name || 'General'} />
                            <MobileField label="Uploaded by" value={document.uploaded_by_name || '—'} />
                            <MobileField label="Uploaded" value={formatGuamDateTime(document.created_at)} />
                          </div>
                          {document.notes && (
                            <p className="mt-3 whitespace-pre-wrap rounded-xl bg-neutral-50 p-3 text-sm text-neutral-600">{document.notes}</p>
                          )}
                          <MobileCardActions>
                            <Button variant="outline" size="sm" onClick={() => void previewDocumentFile(document)}>
                              <Eye className="mr-2 h-4 w-4" />
                              Preview
                            </Button>
                            <Button variant="outline" size="sm" onClick={() => void downloadDocument(document)}>
                              <Download className="mr-2 h-4 w-4" />
                              Download
                            </Button>
                            {document.archived_at && <Button variant="outline" size="sm" onClick={() => void unarchiveDocument(document)}>Unarchive</Button>}
                            <Button variant="ghost" size="sm" className="text-red-600 hover:text-red-700" disabled={!!document.archived_at} onClick={() => void deleteDocument(document)}>
                              <Trash2 className="mr-2 h-4 w-4" />
                              Delete
                            </Button>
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
                    <TableHead>Title</TableHead>
                    <TableHead>Category</TableHead>
                    <TableHead>Employee</TableHead>
                    <TableHead>Uploaded By</TableHead>
                    <TableHead>Notes</TableHead>
                    <TableHead>Uploaded</TableHead>
                    <TableHead className="text-right">Actions</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody striped>
                  {documents.filter(document => !document.submission_groups?.length).map((document) => (
                    <TableRow key={document.id}>
                      {/* Preview and Download sit under the file name, so a wide row never hides them off to the right. */}
                      <TableCell className="min-w-[14rem] whitespace-normal!">
                        <div>
                          <p className="font-medium text-gray-900 [overflow-wrap:anywhere]">{document.title}</p>
                          {document.archived_at && <p className="text-sm font-medium text-neutral-600">File archived · kept as evidence</p>}
                          <p className="text-xs text-gray-500 [overflow-wrap:anywhere]">{document.file_name} · {formatFileSize(document.file_size)}</p>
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
                      <TableCell>
                        {categoryLabel(document.category)}
                        <p className="text-xs text-neutral-500">{clientVisibilityLabel(document)}</p>
                      </TableCell>
                      <TableCell>{document.employee_name || 'General company document'}</TableCell>
                      <TableCell>{document.uploaded_by_name || '—'}</TableCell>
                      <TableCell className="max-w-xs whitespace-pre-wrap text-sm text-neutral-600">{document.notes || '—'}</TableCell>
                      <TableCell>{formatGuamDateTime(document.created_at)}</TableCell>
                      <TableCell className="text-right">
                        <div className="flex justify-end gap-2">
                          {document.archived_at && <Button variant="outline" size="sm" onClick={() => void unarchiveDocument(document)}>Unarchive</Button>}
                            <Button variant="ghost" size="sm" className="text-red-600 hover:text-red-700" disabled={!!document.archived_at} onClick={() => void deleteDocument(document)}>
                            <Trash2 className="mr-2 h-4 w-4" />
                            Delete
                          </Button>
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
            key={activeCompanyId}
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

function MiniStat({
  title,
  value,
  detail,
  icon,
}: {
  title: string;
  value: string;
  detail: string;
  icon: React.ReactNode;
}) {
  return (
    <Card>
      <CardContent className="pt-6">
        <div className="flex items-start justify-between">
          <p className="text-sm font-medium text-neutral-500">{title}</p>
          <div className="rounded-xl bg-primary-50 p-2 text-primary-700">{icon}</div>
        </div>
        <p className="mt-3 text-3xl font-semibold tracking-tight text-neutral-900">{value}</p>
        <p className="mt-1.5 text-sm text-neutral-500">{detail}</p>
      </CardContent>
    </Card>
  );
}
