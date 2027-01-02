import { formatGuamDate, formatGuamDateTime } from '@/lib/utils';
import { Link } from 'react-router';
import { STAFF_W2_ANCHOR } from '@/lib/staffW2Due';
import { SubmissionDocumentGroups } from '@/components/documents/SubmissionDocumentGroups';
import { uploadDocumentBatches } from '@/lib/document-upload-batches';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useId, useMemo, useRef, useState } from 'react';
import { Download, Eye, FileText, FileUp, Trash2, UploadCloud, X } from 'lucide-react';
import { Header } from '@/components/layout/Header';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { MobileCardActions, MobileField, MobileRecordCard } from '@/components/ui/mobile-record';
import { LoadMoreFooter } from '@/components/ui/load-more';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { DocumentPreviewModal } from '@/components/documents/DocumentPreviewModal';
import { prepareDocumentPreview } from '@/lib/documentPreview';
import { appendUniqueById, hasMorePages } from '@/lib/paged-list';
import { clientDocumentsApi, clientEmployeesApi } from '@/services/api';
import type { ClientDocument, ClientDocumentListMeta } from '@/services/api';
import type { Employee } from '@/types';
import { ViewOnlyNotice } from '@/components/client-portal/ViewOnlyNotice';
import { useClientViewOnly } from '@/hooks/useClientViewOnly';
import { useFirmName } from '@/hooks/useFirmName';
import { useCompany } from '@/contexts/CompanyContext';
import { useOptionalEntitlements } from '@/hooks/useEntitlements';
import { CLIENT_PORTAL_MODULE, clientFileSending } from '@/lib/clientFileSending';

const documentCategories = [
  { value: 'payroll_source', label: 'Hours or pay for a payroll' },
  { value: 'payroll_review', label: 'Payroll draft' },
  { value: 'employee_onboarding', label: 'W-4, W-9 or new hire papers' },
  { value: 'tax_notice', label: 'Tax notice' },
  { value: 'direct_deposit', label: 'Direct deposit' },
  { value: 'identity', label: 'ID' },
  { value: 'insurance', label: 'Insurance' },
  { value: 'misc', label: 'Something else' },
];
const ACCEPTED_UPLOAD_TYPES = '.pdf,.png,.jpg,.jpeg,.webp,.txt,.csv,.doc,.docx,.xls,.xlsx';
const MAX_UPLOAD_NOTE = 'PDF, Word, Excel or photos, up to 25 MB each.';

function categoryLabel(value: string) {
  return documentCategories.find((category) => category.value === value)?.label || value;
}

function formatFileSize(bytes: number) {
  if (bytes < 1024 * 1024) return `${Math.max(1, Math.round(bytes / 1024))} KB`;
  return `${(bytes / 1024 / 1024).toFixed(2)} MB`;
}

export function ClientDocuments() {
  const fieldId = useId();
  const viewOnly = useClientViewOnly();
  const firm = useFirmName();
  const { activeCompany } = useCompany();
  const { permitsCompanyModule } = useOptionalEntitlements();
  const sendsPayrollFiles = clientFileSending(activeCompany, permitsCompanyModule(CLIENT_PORTAL_MODULE, activeCompany?.id)).on;
  const [documents, setDocuments] = useState<ClientDocument[]>([]);
  const [documentsMeta, setDocumentsMeta] = useState<ClientDocumentListMeta | null>(null);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loadMoreError, setLoadMoreError] = useState<string | null>(null);
  // Bumped on every fresh load so a slow "load more" from before an upload or delete is dropped.
  const listGeneration = useRef(0);
  const [employees, setEmployees] = useState<Employee[]>([]);
  const [loading, setLoading] = useState(true);
  const [uploading, setUploading] = useState(false);
  const [uploadProgress, setUploadProgress] = useState('');
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);
  const [isDragActive, setIsDragActive] = useState(false);
  const [previewDocument, setPreviewDocument] = useState<ClientDocument | null>(null);
  const [previewOpen, setPreviewOpen] = useState(false);
  const [previewLoading, setPreviewLoading] = useState(false);
  const [previewPayload, setPreviewPayload] = useState<Awaited<ReturnType<typeof prepareDocumentPreview>> | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const [form, setForm] = useState({
    title: '',
    category: 'misc',
    employee_id: '',
    notes: '',
    files: [] as File[],
  });

  const employeeOptions = useMemo(
    () => employees.map((employee) => ({ value: String(employee.id), label: `${employee.first_name} ${employee.last_name}` })),
    [employees]
  );

  // From the server, so it stays right when only the first page is loaded.
  const totalDocuments = documentsMeta?.total_count ?? documents.length;
  const selectedFiles = form.files;
  const selectedFileCount = selectedFiles.length;
  const totalSelectedFileSize = selectedFiles.reduce((sum, file) => sum + file.size, 0);
  const supportsSingleTitle = selectedFileCount <= 1;

  const load = useCallback(async () => {
    listGeneration.current += 1;
    try {
      setLoading(true);
      setError(null);
      const [documentsResponse, employeesResponse] = await Promise.all([
        clientDocumentsApi.list(),
        clientEmployeesApi.list({ per_page: 500, sort_by: 'name', sort_direction: 'asc' }),
      ]);
      setDocuments(documentsResponse.data);
      setDocumentsMeta(documentsResponse.meta);
      setLoadMoreError(null);
      setEmployees(employeesResponse.data);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load documents');
    } finally {
      setLoading(false);
    }
  }, [setError]);

  useEffect(() => { void load(); }, [load]);

  const loadMore = async () => {
    if (!documentsMeta) return;
    const generation = listGeneration.current;
    try {
      setLoadingMore(true);
      setLoadMoreError(null);
      const response = await clientDocumentsApi.list({ page: documentsMeta.current_page + 1 });
      if (generation !== listGeneration.current) return;
      setDocuments((current) => appendUniqueById(current, response.data));
      setDocumentsMeta(response.meta);
    } catch (err) {
      if (generation !== listGeneration.current) return;
      setLoadMoreError(err instanceof Error ? err.message : 'Failed to load more documents');
    } finally {
      setLoadingMore(false);
    }
  };

  const handleUpload = async (e: React.FormEvent<HTMLFormElement>) => {
    e.preventDefault();
    if (selectedFileCount === 0) {
      setError('Choose at least one file to upload');
      return;
    }

    try {
      setUploading(true);
      setError(null);
      setSuccess(null);
      const result = await uploadDocumentBatches(selectedFiles, {
        ...(supportsSingleTitle && form.title.trim() ? { title: form.title.trim() } : {}),
        category: form.category,
        ...(form.employee_id ? { employee_id: form.employee_id } : {}),
        ...(form.notes.trim() ? { notes: form.notes.trim() } : {}),
      }, clientDocumentsApi.upload,
        (completed, total) => setUploadProgress(`Uploading ${completed} of ${total} files…`));
      setForm((current) => result.failures.length
        ? { ...current, files: result.failures.map((failure) => failure.file) }
        : { title: '', category: 'misc', employee_id: '', notes: '', files: [] });
      if (fileInputRef.current) fileInputRef.current.value = '';
      if (result.uploaded.length) {
        setSuccess(result.uploaded.length === 1 ? 'Document uploaded successfully' : `${result.uploaded.length} documents uploaded successfully`);
        await load();
      }
      if (result.failures.length) setError(result.failures.map((failure) => `${failure.file.name}: ${failure.message}`).join('\n'));
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to upload document');
    } finally {
      setUploading(false);
      setUploadProgress('');
    }
  };

  const handleDownload = async (document: ClientDocument) => {
    try {
      setError(null);
      const file = await clientDocumentsApi.download(document.id);
      const url = URL.createObjectURL(file.blob);
      const link = window.document.createElement('a');
      link.href = url;
      link.download = file.filename || document.file_name;
      window.document.body.appendChild(link);
      link.click();
      link.remove();
      URL.revokeObjectURL(url);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to download document');
    }
  };

  const handlePreview = async (document: ClientDocument) => {
    try {
      setError(null);
      setPreviewDocument(document);
      setPreviewOpen(true);
      setPreviewLoading(true);
      setPreviewPayload(null);
      const file = await clientDocumentsApi.preview(document.id);
      setPreviewPayload(await prepareDocumentPreview(document, file.blob));
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to preview document');
      setPreviewOpen(false);
      setPreviewDocument(null);
    } finally {
      setPreviewLoading(false);
    }
  };

  const handleDelete = async (document: ClientDocument) => {
    if (!window.confirm(`Delete "${document.title}"? Files used in messages or evidence will be archived and kept.`)) return;

    try {
      setError(null);
      const result = await clientDocumentsApi.delete(document.id);
      setSuccess(result?.message || 'Document deleted');
      await load();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to delete document');
    }
  };

  const setSelectedFiles = (files: File[]) => {
    setForm((prev) => ({
      ...prev,
      files,
      title: files.length === 1 ? prev.title : '',
    }));
  };
  // After picking files, the list under the drop area pushes Upload below
  // the screen's edge, on a phone and on a laptop: bring it back into view.
  const uploadRowRef = useRef<HTMLDivElement | null>(null);
  const revealUpload = useRef(false);
  const pickFiles = (files: File[]) => {
    revealUpload.current = files.length > 0;
    setSelectedFiles(files);
  };
  useEffect(() => {
    if (!revealUpload.current || selectedFileCount === 0) return;
    revealUpload.current = false;
    const still = window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
    uploadRowRef.current?.scrollIntoView?.({ block: 'nearest', behavior: still ? 'auto' : 'smooth' });
  }, [selectedFiles, selectedFileCount]);

  const removeSelectedFile = (targetName: string) => {
    const nextFiles = selectedFiles.filter((file) => `${file.name}-${file.size}` !== targetName);
    setSelectedFiles(nextFiles);
  };

  return (
    <div>
      <Header title="Documents" description={viewOnly
        ? 'See company and employee files like W-4s, tax notices, and onboarding paperwork.'
        : 'Upload and store company or employee files like W-4s, tax notices, and onboarding paperwork.'} />

      <div className="space-y-8 p-4 sm:p-6 lg:p-8">
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        {success && <ActionFeedback tone="success" message={success} />}

        <Card>
          <CardHeader>
            <CardTitle>{viewOnly ? 'Sending files' : `Send a file to ${firm}`}</CardTitle>
            <CardDescription>
              For papers like a W-4 or a tax notice.{sendsPayrollFiles && <> Hours and tips go in <Link className="font-medium text-primary-800 underline underline-offset-2" to="/payroll-files">Pay period files</Link>.</>}
            </CardDescription>
          </CardHeader>
          <CardContent>
            {viewOnly ? <ViewOnlyNotice /> : (
            <form onSubmit={handleUpload} className="grid gap-5 md:grid-cols-2">
              <fieldset disabled={uploading} className="col-span-full grid min-w-0 gap-5 md:grid-cols-2">
              <div className="md:col-span-2">
                <p id={`${fieldId}-file`} className="mb-1 block text-sm font-medium text-gray-700">File</p>
                <input
                  ref={fileInputRef}
                  type="file"
                  accept={ACCEPTED_UPLOAD_TYPES}
                  multiple
                  className="hidden"
                  onChange={(e) => pickFiles(Array.from(e.target.files || []))}
                />
                <button
                  type="button"
                  aria-labelledby={`${fieldId}-file ${fieldId}-file-status`}
                  aria-describedby={`${fieldId}-file-note`}
                  onClick={() => fileInputRef.current?.click()}
                  onDragEnter={() => setIsDragActive(true)}
                  onDragLeave={() => setIsDragActive(false)}
                  onDragOver={(e) => {
                    e.preventDefault();
                    setIsDragActive(true);
                  }}
                  onDrop={(e) => {
                    e.preventDefault();
                    setIsDragActive(false);
                    pickFiles(Array.from(e.dataTransfer.files || []));
                  }}
                  className={`flex w-full flex-col items-center justify-center rounded-2xl border border-dashed px-5 py-6 text-center transition-all ${
                    isDragActive
                      ? 'border-primary-500 bg-primary-50 text-primary-800'
                      : 'border-neutral-300 bg-[radial-gradient(circle_at_top,rgba(59,130,246,0.08),transparent_55%),linear-gradient(to_bottom,#fafafa,#ffffff)] hover:border-primary-300 hover:bg-primary-50/60'
                  }`}
                >
                  <div className="rounded-2xl bg-white p-3 text-primary-700 shadow-sm">
                    <UploadCloud className="h-6 w-6" />
                  </div>
                  <p id={`${fieldId}-file-status`} className="mt-3 text-sm font-medium text-neutral-900">
                    {selectedFileCount > 0
                      ? `${selectedFileCount} file${selectedFileCount === 1 ? '' : 's'} selected`
                      : <><span className="sm:hidden">Choose files or take a photo</span><span className="hidden sm:inline">Choose files, or drag them here</span></>}
                  </p>
                  <p id={`${fieldId}-file-note`} className="mt-1 text-xs text-neutral-500">
                    {selectedFileCount > 0
                      ? `${formatFileSize(totalSelectedFileSize)} in all`
                      : MAX_UPLOAD_NOTE}
                  </p>
                  {selectedFileCount > 0 && (
                    <div className="mt-4 inline-flex items-center rounded-full border border-primary-200 bg-white px-3 py-1 text-xs font-medium text-primary-700 shadow-sm">
                      Ready to upload
                    </div>
                  )}
                </button>
                {selectedFileCount > 0 ? (
                  <div className="mt-4 grid w-full gap-2">
                    {selectedFiles.map((file) => {
                      const fileKey = `${file.name}-${file.size}`;
                      return (
                        <div key={fileKey} className="flex items-center justify-between rounded-xl border border-neutral-200 bg-white px-4 py-3 shadow-sm">
                          <div className="min-w-0">
                            <p className="break-all text-sm font-medium text-neutral-900">{file.name}</p>
                            <p className="text-xs text-neutral-500">{formatFileSize(file.size)}</p>
                          </div>
                          <button
                            type="button"
                            onClick={() => removeSelectedFile(fileKey)}
                            className="shrink-0 rounded-lg p-2 text-neutral-400 transition-colors hover:bg-neutral-100 hover:text-neutral-700"
                            aria-label={`Remove ${file.name}`}
                          >
                            <X className="h-4 w-4" />
                          </button>
                        </div>
                      );
                    })}
                  </div>
                ) : null}
              </div>

              <div className="md:col-span-2 grid gap-5 md:grid-cols-3 md:items-start">
                <div>
                  <label htmlFor={`${fieldId}-title`} className="mb-1 block text-sm font-medium text-gray-700">Title</label>
                  <Input
                    id={`${fieldId}-title`}
                    value={form.title}
                    onChange={(e) => setForm((prev) => ({ ...prev, title: e.target.value }))}
                    placeholder={supportsSingleTitle ? 'Optional' : 'Each file keeps its own name'}
                    disabled={!supportsSingleTitle}
                  />
                </div>
                <div>
                  <label htmlFor={`${fieldId}-category`} className="mb-1 block text-sm font-medium text-gray-700">Category</label>
                  <Select id={`${fieldId}-category`} value={form.category} onChange={(e) => setForm((prev) => ({ ...prev, category: e.target.value }))}>
                    {documentCategories.map((category) => (
                      <option key={category.value} value={category.value}>
                        {category.label}
                      </option>
                    ))}
                  </Select>
                </div>

                <div>
                  <label htmlFor={`${fieldId}-employee`} className="mb-1 block text-sm font-medium text-gray-700">Who it’s about</label>
                  <Select id={`${fieldId}-employee`} value={form.employee_id} onChange={(e) => setForm((prev) => ({ ...prev, employee_id: e.target.value }))}>
                    <option value="">The whole company</option>
                    {employeeOptions.map((employee) => (
                      <option key={employee.value} value={employee.value}>
                        {employee.label}
                      </option>
                    ))}
                  </Select>
                </div>
              </div>

              <div className="md:col-span-2">
                <label htmlFor={`${fieldId}-notes`} className="mb-1 block text-sm font-medium text-gray-700">Notes</label>
                <Textarea
                  id={`${fieldId}-notes`}
                  value={form.notes}
                  onChange={(e) => setForm((prev) => ({ ...prev, notes: e.target.value }))}
                  rows={3}
                  placeholder="Optional"
                />
              </div>

              <div ref={uploadRowRef} className="md:col-span-2 flex scroll-mb-4 flex-col gap-3 rounded-2xl border border-neutral-200 bg-neutral-50/70 px-4 py-4 sm:flex-row sm:items-center sm:justify-between">
                <p className="text-sm text-neutral-600">
                  You can open or download it again below at any time.
                </p>
                <Button type="submit" disabled={uploading}>
                  <FileUp className="mr-2 h-4 w-4" />
                  {uploading ? `Uploading ${selectedFileCount || ''} file${selectedFileCount === 1 ? '' : 's'}...` : 'Upload document'}
                </Button>
              </div>
              {uploading && <p role="status" aria-live="polite" className="text-sm text-neutral-600">{uploadProgress}</p>}
              </fieldset>
            </form>
            )}
          </CardContent>
        </Card>

        <Card>
          <CardHeader>
            <CardTitle>Uploaded documents</CardTitle>
            <CardDescription>
              Everything shared with {firm}, for the whole company or one person.
            </CardDescription>
            {/* People look for W-2s here; they're on Reports for every client login. */}
            <p className="text-sm text-neutral-700">
              Looking for your staff’s W-2s? See <Link className="font-semibold text-primary-700 underline" to={`/reports#${STAFF_W2_ANCHOR}`}>Your staff’s W-2s on Reports</Link>: who makes them, when they’re due, and where your staff see theirs.
            </p>
          </CardHeader>
          <CardContent>
            {loading ? (
              <div className="py-12 text-center text-sm text-gray-500">Loading documents...</div>
            ) : documents.length === 0 ? (
              <p className="py-4 text-sm text-neutral-600">No documents yet. Files you send show here.</p>
            ) : (
              <>
                <SubmissionDocumentGroups documents={documents} onPreview={handlePreview} onDownload={handleDownload} />
                <div className="space-y-3 lg:hidden">
                  {documents.filter(document => !document.submission_groups?.length).map((document) => (
                    <MobileRecordCard key={document.id}>
                      <div className="flex items-start gap-3">
                        <div className="flex h-11 w-11 shrink-0 items-center justify-center rounded-2xl bg-primary-50 text-primary-700">
                          <FileText className="h-5 w-5" />
                        </div>
                        <div className="min-w-0 flex-1">
                          <p className="truncate font-semibold text-neutral-950">{document.title}</p>
                          {document.archived_at && <p className="text-sm font-medium text-neutral-600">No longer in use, kept on record</p>}
                          <p className="mt-1 truncate text-sm text-neutral-500">{document.file_name} · {formatFileSize(document.file_size)}</p>
                          <div className="mt-4 grid grid-cols-2 gap-3">
                            <MobileField label="Category" value={categoryLabel(document.category)} />
                            <MobileField label="About" value={document.employee_name || 'The whole company'} />
                            <MobileField label="Uploaded by" value={document.uploaded_by_name || '—'} />
                            <MobileField label="Uploaded" value={formatGuamDate(document.created_at) || '—'} />
                          </div>
                          <MobileCardActions>
                            <Button variant="outline" size="sm" className="min-h-11 sm:min-h-0 sm:pointer-coarse:min-h-11" disabled={!!document.archived_at} onClick={() => void handlePreview(document)}>
                              <Eye className="mr-2 h-4 w-4" />
                              Preview
                            </Button>
                            <Button variant="outline" size="sm" className="min-h-11 sm:min-h-0 sm:pointer-coarse:min-h-11" disabled={!!document.archived_at} onClick={() => void handleDownload(document)}>
                              <Download className="mr-2 h-4 w-4" />
                              Download
                            </Button>
                            {!viewOnly && (
                              <Button variant="ghost" size="sm" className="min-h-11 text-red-600 hover:text-red-700 sm:min-h-0 sm:pointer-coarse:min-h-11" disabled={!!document.archived_at} onClick={() => void handleDelete(document)}>
                                <Trash2 className="mr-2 h-4 w-4" />
                                Delete
                              </Button>
                            )}
                          </MobileCardActions>
                        </div>
                      </div>
                    </MobileRecordCard>
                  ))}
                </div>
                <div className="hidden lg:block">
                  <Table stickyHeader>
                    <TableHeader>
                  <TableRow>
                    <TableHead>Title</TableHead>
                    <TableHead>Category</TableHead>
                    <TableHead>About</TableHead>
                    <TableHead>Uploaded by</TableHead>
                    <TableHead>Uploaded</TableHead>
                    <TableHead className="text-right">Actions</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody striped>
                  {documents.filter(document => !document.submission_groups?.length).map((document) => (
                    <TableRow key={document.id}>
                      <TableCell>
                        <div>
                          <p className="font-medium text-gray-900">{document.title}</p>
                          {document.archived_at && <p className="text-sm font-medium text-neutral-600">No longer in use, kept on record</p>}
                          <p className="text-xs text-gray-500">{document.file_name} · {formatFileSize(document.file_size)}</p>
                        </div>
                      </TableCell>
                      <TableCell>{categoryLabel(document.category)}</TableCell>
                      <TableCell>{document.employee_name || 'The whole company'}</TableCell>
                      <TableCell>{document.uploaded_by_name || '—'}</TableCell>
                      <TableCell>{formatGuamDateTime(document.created_at)}</TableCell>
                      <TableCell className="text-right">
                        <div className="flex justify-end gap-2">
                          <Button variant="outline" size="sm" disabled={!!document.archived_at} onClick={() => void handlePreview(document)}>
                            <Eye className="mr-2 h-4 w-4" />
                            Preview
                          </Button>
                          <Button variant="outline" size="sm" disabled={!!document.archived_at} onClick={() => void handleDownload(document)}>
                            <Download className="mr-2 h-4 w-4" />
                            Download
                          </Button>
                          {!viewOnly && (
                            <Button variant="ghost" size="sm" className="text-red-600 hover:text-red-700" disabled={!!document.archived_at} onClick={() => void handleDelete(document)}>
                              <Trash2 className="mr-2 h-4 w-4" />
                              Delete
                            </Button>
                          )}
                        </div>
                      </TableCell>
                    </TableRow>
                  ))}
                    </TableBody>
                  </Table>
                </div>
                <LoadMoreFooter
                  className="mt-4"
                  shown={documents.length}
                  total={totalDocuments}
                  noun="documents"
                  hasMore={hasMorePages(documentsMeta)}
                  loading={loadingMore}
                  error={loadMoreError}
                  onLoadMore={() => void loadMore()}
                />
              </>
            )}
          </CardContent>
        </Card>
      </div>

      <DocumentPreviewModal
          activityApi={clientDocumentsApi}
        open={previewOpen}
        onOpenChange={(open) => {
          setPreviewOpen(open);
          if (!open) {
            setPreviewDocument(null);
            setPreviewPayload(null);
          }
        }}
        document={previewDocument}
        payload={previewPayload}
        loading={previewLoading}
        onDownload={() => {
          if (previewDocument) {
            void handleDownload(previewDocument);
          }
        }}
      />
    </div>
  );
}
