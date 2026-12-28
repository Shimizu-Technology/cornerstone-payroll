import { useFirmName } from '@/hooks/useFirmName';
import { useFeedbackState, ActionFeedback } from '@/components/ui/action-feedback';
import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import { AlertCircle, CheckCircle2, Download, Eye, FileText, ShieldCheck, UploadCloud, Trash2, X } from 'lucide-react';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Select } from '@/components/ui/select';
import { Textarea } from '@/components/ui/textarea';
import { DocumentPreviewModal } from '@/components/documents/DocumentPreviewModal';
import { LoadMoreFooter } from '@/components/ui/load-more';
import { appendUniqueById, hasMorePages } from '@/lib/paged-list';
import { prepareDocumentPreview } from '@/lib/documentPreview';
import { ClientVisibilityField } from '@/components/documents/ClientVisibilityField';
import { clientSharing, clientVisibilityLabel } from '@/lib/client-document-sharing';
import {
  isCurrentEmployeeDocumentRequest,
  isCurrentEmployeeDocumentScope,
  readinessUploadError,
  reconcileEmployeeDocumentLoads,
  selectReadinessItem,
} from '@/lib/employee-document-upload';
import { cn, formatGuamDateTime } from '@/lib/utils';
import { useAuth } from '@/contexts/AuthContext';
import {
  adminClientDocumentsApi,
  adminEmployeeDocumentRequirementsApi,
  clientDocumentsApi,
  clientEmployeeDocumentRequirementsApi,
} from '@/services/api';
import type {
  AdminClientDocumentListMeta,
  BoundedListMeta,
  ClientDocument,
  EmployeeDocumentReadinessResponse,
  EmployeeDocumentRequirement,
  EmployeeDocumentRequirementStatus,
} from '@/services/api';

const documentCategories = [
  { value: 'employee_onboarding', label: 'W-4 / W-9 / Onboarding' },
  { value: 'identity', label: 'Identity / I-9 Support' },
  { value: 'direct_deposit', label: 'Direct Deposit' },
  { value: 'insurance', label: 'Insurance / Benefits' },
  { value: 'tax_notice', label: 'Tax Notice' },
  { value: 'payroll_source', label: 'Payroll Source' },
  { value: 'payroll_review', label: 'Payroll Review Draft' },
  { value: 'misc', label: 'Miscellaneous' },
];

const ACCEPTED_UPLOAD_TYPES = '.pdf,.png,.jpg,.jpeg,.webp,.txt,.csv,.doc,.docx,.xls,.xlsx';

interface EmployeeDocumentsPanelProps {
  employeeId: number;
  isClient: boolean;
  canWrite: boolean;
  canReview?: boolean;
  className?: string;
  headerAction?: React.ReactNode;
  onReadinessChange?: (readiness: EmployeeDocumentReadinessResponse['readiness'] | undefined) => void;
}

interface RequirementReviewDraft {
  status: Exclude<EmployeeDocumentRequirementStatus, 'missing'>;
  clientDocumentId: string;
  reviewNote: string;
}

type ReadinessLoadStatus = 'loading' | 'available' | 'unavailable';
type EmployeeDocumentScope = { key: string };

function sameRequirementDraft(left: RequirementReviewDraft | undefined, right: RequirementReviewDraft | undefined): boolean {
  return Boolean(left && right && left.status === right.status
    && left.clientDocumentId === right.clientDocumentId && left.reviewNote === right.reviewNote);
}

function formatFileSize(bytes: number) {
  if (bytes < 1024 * 1024) return `${Math.max(1, Math.round(bytes / 1024))} KB`;
  return `${(bytes / 1024 / 1024).toFixed(2)} MB`;
}

function categoryLabel(value: string) {
  return documentCategories.find((category) => category.value === value)?.label || value;
}

function requirementStatusLabel(value: EmployeeDocumentRequirementStatus) {
  return {
    missing: 'Missing',
    received: 'Received — review needed',
    verified: 'Verified',
    rejected: 'Rejected — replacement needed',
    waived: 'Waived with reason',
  }[value];
}

const scanStatusLabels: Record<Exclude<ClientDocument['scan_status'], 'not_scanned' | undefined>, string> = {
  pending: 'Safety check in progress',
  clean: 'Safety check passed',
  infected: 'Safety check failed',
  error: 'Safety check unavailable',
};

function fileAccessBlocked(document: ClientDocument, isClient: boolean): boolean {
  return (isClient && Boolean(document.archived_at))
    || document.scan_status === 'pending' || document.scan_status === 'infected' || document.scan_status === 'error';
}

export function EmployeeDocumentsPanel({ employeeId, isClient, canWrite, canReview = false, className, headerAction, onReadinessChange }: EmployeeDocumentsPanelProps) {
  const firm = useFirmName();
  const { user } = useAuth();
  const canReviewDocuments = !isClient && canWrite && canReview;
  const [documents, setDocuments] = useState<ClientDocument[]>([]);
  const [documentsMeta, setDocumentsMeta] = useState<BoundedListMeta | null>(null);
  const [sensitiveVisible, setSensitiveVisible] = useState<boolean | undefined>(undefined);
  const [documentListUnavailable, setDocumentListUnavailable] = useState(false);
  const [loadingMore, setLoadingMore] = useState(false);
  const [loadMoreError, setLoadMoreError] = useState<string | null>(null);
  const [requirements, setRequirements] = useState<EmployeeDocumentRequirement[]>([]);
  const [readyForPayroll, setReadyForPayroll] = useState<boolean | null>(null);
  const [readinessLoadStatus, setReadinessLoadStatus] = useState<ReadinessLoadStatus>('loading');
  const [requirementDrafts, setRequirementDrafts] = useState<Record<number, RequirementReviewDraft>>({});
  const [savingRequirementId, setSavingRequirementId] = useState<number | null>(null);
  const [loading, setLoading] = useState(true);
  const [uploading, setUploading] = useState(false);
  const [error, setError, errorFeedbackAttempt] = useFeedbackState<string | null>(null);
  const [success, setSuccess] = useState<string | null>(null);
  const [previewDocument, setPreviewDocument] = useState<ClientDocument | null>(null);
  const [previewOpen, setPreviewOpen] = useState(false);
  const [previewLoading, setPreviewLoading] = useState(false);
  const [previewPayload, setPreviewPayload] = useState<Awaited<ReturnType<typeof prepareDocumentPreview>> | null>(null);
  const [form, setForm] = useState({
    title: '',
    category: 'employee_onboarding',
    notes: '',
    visible_to_client: false,
    requirement_id: '',
    files: [] as File[],
  });
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const uploadHeadingRef = useRef<HTMLHeadingElement>(null);
  const loadSequenceRef = useRef(0);
  const loadedDocumentScopeRef = useRef<string | null>(null);
  const requirementBaselinesRef = useRef<Record<number, RequirementReviewDraft>>({});
  const documentScope = `${employeeId}:${isClient}:${user?.id ?? ''}:${user?.role ?? ''}:${canWrite}:${canReviewDocuments}`;
  const activeDocumentScopeRef = useRef<EmployeeDocumentScope | null>(null);
  const activeEmployeeIdRef = useRef(employeeId);
  useLayoutEffect(() => {
    if (loadedDocumentScopeRef.current !== documentScope) {
      loadedDocumentScopeRef.current = documentScope;
      requirementBaselinesRef.current = {};
      setDocuments([]);
      setDocumentsMeta(null);
      setSensitiveVisible(undefined);
      setDocumentListUnavailable(false);
      setLoadingMore(false);
      setLoadMoreError(null);
      setRequirements([]);
      setReadyForPayroll(null);
      setReadinessLoadStatus('loading');
      setRequirementDrafts({});
      setSavingRequirementId(null);
      setUploading(false);
      setError(null);
      setSuccess(null);
      setPreviewDocument(null);
      setPreviewOpen(false);
      setPreviewLoading(false);
      setPreviewPayload(null);
      setForm({ title: '', category: 'employee_onboarding', notes: '', visible_to_client: false, requirement_id: '', files: [] });
      if (fileInputRef.current) fileInputRef.current.value = '';
    }
    activeEmployeeIdRef.current = employeeId;
    activeDocumentScopeRef.current = { key: documentScope };
    return () => {
      activeDocumentScopeRef.current = null;
      loadSequenceRef.current += 1;
    };
  }, [documentScope, employeeId, setError]);

  const api = isClient ? clientDocumentsApi : adminClientDocumentsApi;
  const isCurrentScope = useCallback((requestScope: EmployeeDocumentScope | null, requestEmployeeId: number) => (
    requestScope !== null && requestScope === activeDocumentScopeRef.current
    && isCurrentEmployeeDocumentScope(requestEmployeeId, activeEmployeeIdRef.current)
  ), []);


  const reconcileReadiness = useCallback((
    response: EmployeeDocumentReadinessResponse,
    requestScope: EmployeeDocumentScope | null,
    saved?: { id: number; submitted: RequirementReviewDraft },
  ) => {
    const previousBaselines = requirementBaselinesRef.current;
    const nextBaselines = Object.fromEntries(response.data.map((requirement) => [requirement.id, {
      status: requirement.status === 'missing' || !canReviewDocuments ? 'received' as const : requirement.status,
      clientDocumentId: requirement.client_document_id ? String(requirement.client_document_id) : '',
      reviewNote: requirement.review_note || '',
    }]));
    requirementBaselinesRef.current = nextBaselines;
    setRequirements(response.data);
    setReadyForPayroll(response.readiness.ready_for_payroll);
    setReadinessLoadStatus('available');
    onReadinessChange?.(response.readiness);
    setRequirementDrafts((current) => {
      if (requestScope !== activeDocumentScopeRef.current) return current;
      return Object.fromEntries(response.data.map((requirement) => {
        const draft = current[requirement.id];
        const savedUnchanged = saved?.id === requirement.id && sameRequirementDraft(draft, saved.submitted);
        const dirty = draft && !sameRequirementDraft(draft, previousBaselines[requirement.id]);
        return [requirement.id, dirty && !savedUnchanged ? draft : nextBaselines[requirement.id]];
      }));
    });
  }, [canReviewDocuments, onReadinessChange]);

  const loadDocuments = useCallback(async () => {
    const requestEmployeeId = employeeId;
    const requestScope = activeDocumentScopeRef.current;
    if (requestScope?.key !== documentScope || !isCurrentScope(requestScope, requestEmployeeId)) return;

    const requestId = loadSequenceRef.current + 1;
    loadSequenceRef.current = requestId;

    try {
      setLoading(true);
      setLoadingMore(false);
      setReadinessLoadStatus('loading');
      setError(null);
      const [documentsResult, requirementsResult] = await Promise.allSettled([
        api.list({ employee_id: employeeId }),
        isClient
          ? clientEmployeeDocumentRequirementsApi.list(employeeId)
          : adminEmployeeDocumentRequirementsApi.list(employeeId),
      ]);
      if (
        !isCurrentEmployeeDocumentRequest(requestId, loadSequenceRef.current)
        || !isCurrentScope(requestScope, requestEmployeeId)
      ) return;

      const loaded = reconcileEmployeeDocumentLoads(documentsResult, requirementsResult);
      setDocumentListUnavailable(!loaded.documents);
      if (loaded.documents) {
        const listed: { data: ClientDocument[]; meta?: AdminClientDocumentListMeta } = loaded.documents;
        setDocuments(listed.data);
        setDocumentsMeta(listed.meta ?? null);
        setSensitiveVisible(listed.meta?.sensitive_documents_visible);
        setLoadMoreError(null);
      }
      if (loaded.readiness) {
        reconcileReadiness(loaded.readiness, requestScope);
      } else {
        setReadyForPayroll(null);
        setReadinessLoadStatus('unavailable');
        onReadinessChange?.(undefined);
      }
      setError(loaded.error);
    } finally {
      if (
        isCurrentEmployeeDocumentRequest(requestId, loadSequenceRef.current)
        && isCurrentScope(requestScope, requestEmployeeId)
      ) setLoading(false);
    }
  }, [api, employeeId, documentScope, isClient, isCurrentScope, reconcileReadiness, onReadinessChange, setError]);

  useEffect(() => {
    void loadDocuments();
    return () => {
      loadSequenceRef.current += 1;
    };
  }, [loadDocuments]);

  const loadMoreDocuments = async () => {
    if (!documentsMeta || loadingMore) return;
    const requestEmployeeId = employeeId;
    const requestScope = activeDocumentScopeRef.current;
    const requestId = loadSequenceRef.current;
    const isCurrent = () => requestId === loadSequenceRef.current && isCurrentScope(requestScope, requestEmployeeId);
    try {
      setLoadingMore(true);
      setLoadMoreError(null);
      const response = await api.list({ employee_id: employeeId, page: documentsMeta.current_page + 1 });
      if (!isCurrent()) return;
      setDocuments((current) => appendUniqueById(current, response.data));
      setDocumentsMeta(response.meta);
    } catch (err) {
      if (isCurrent()) setLoadMoreError(err instanceof Error ? err.message : 'Failed to load more employee documents');
    } finally {
      if (isCurrent()) setLoadingMore(false);
    }
  };

  const selectedFiles = form.files;
  const supportsSingleTitle = selectedFiles.length <= 1;

  const handleUpload = async (event: React.FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    const requestEmployeeId = employeeId;
    const requestScope = activeDocumentScopeRef.current;
    const uploadError = readinessUploadError(form.requirement_id, selectedFiles);
    if (uploadError) {
      setError(uploadError);
      return;
    }

    try {
      setUploading(true);
      setError(null);
      setSuccess(null);
      const payload = new FormData();
      selectedFiles.forEach((file) => payload.append('files[]', file));
      payload.append('employee_id', String(employeeId));
      payload.append('category', form.category);
      if (form.requirement_id) payload.append('requirement_id', form.requirement_id);
      if (!isClient) payload.append('visible_to_client', String(clientSharing(form.category, sensitiveVisible).canShare && form.visible_to_client));
      if (supportsSingleTitle && form.title.trim()) payload.append('title', form.title.trim());
      if (form.notes.trim()) payload.append('notes', form.notes.trim());

      const response = await api.upload(payload);
      if (!isCurrentScope(requestScope, requestEmployeeId)) return;

      setSuccess(response.message || 'Employee document uploaded');
      setForm({ title: '', category: 'employee_onboarding', notes: '', visible_to_client: false, requirement_id: '', files: [] });
      if (fileInputRef.current) fileInputRef.current.value = '';
      await loadDocuments();
    } catch (err) {
      if (isCurrentScope(requestScope, requestEmployeeId)) {
        setError(err instanceof Error ? err.message : 'Failed to upload employee document');
      }
    } finally {
      if (isCurrentScope(requestScope, requestEmployeeId)) setUploading(false);
    }
  };

  const saveRequirement = async (requirement: EmployeeDocumentRequirement) => {
    const requestEmployeeId = employeeId;
    const requestScope = activeDocumentScopeRef.current;
    const draft = requirementDrafts[requirement.id];
    if (!draft) return;

    try {
      setSavingRequirementId(requirement.id);
      setError(null);
      setSuccess(null);
      const response = await adminEmployeeDocumentRequirementsApi.update(employeeId, requirement.id, {
        status: draft.status,
        client_document_id: draft.clientDocumentId ? Number(draft.clientDocumentId) : undefined,
        review_note: draft.reviewNote.trim() || undefined,
        lock_version: requirement.lock_version,
      });
      if (!isCurrentScope(requestScope, requestEmployeeId)) return;

      reconcileReadiness(response, requestScope, { id: requirement.id, submitted: draft });
      setSuccess(`${requirement.label} readiness updated`);
      await loadDocuments();
    } catch (err) {
      if (isCurrentScope(requestScope, requestEmployeeId)) {
        setError(err instanceof Error ? err.message : 'Failed to update employee document readiness');
      }
    } finally {
      if (isCurrentScope(requestScope, requestEmployeeId)) setSavingRequirementId(null);
    }
  };

  const handleDownload = async (document: ClientDocument) => {
    const requestEmployeeId = employeeId;
    const requestScope = activeDocumentScopeRef.current;
    try {
      setError(null);
      const file = await api.download(document.id);
      if (!isCurrentScope(requestScope, requestEmployeeId)) return;
      const url = URL.createObjectURL(file.blob);
      const link = window.document.createElement('a');
      link.href = url;
      link.download = file.filename || document.file_name;
      window.document.body.appendChild(link);
      link.click();
      link.remove();
      URL.revokeObjectURL(url);
    } catch (err) {
      if (isCurrentScope(requestScope, requestEmployeeId)) {
        setError(err instanceof Error ? err.message : 'Failed to download employee document');
      }
    }
  };

  const handlePreview = async (document: ClientDocument) => {
    const requestEmployeeId = employeeId;
    const requestScope = activeDocumentScopeRef.current;
    try {
      setError(null);
      setPreviewDocument(document);
      setPreviewOpen(true);
      setPreviewLoading(true);
      setPreviewPayload(null);
      const file = await api.preview(document.id);
      const payload = await prepareDocumentPreview(document, file.blob);
      if (!isCurrentScope(requestScope, requestEmployeeId)) return;

      setPreviewPayload(payload);
    } catch (err) {
      if (isCurrentScope(requestScope, requestEmployeeId)) {
        setError(err instanceof Error ? err.message : 'Failed to preview employee document');
        setPreviewOpen(false);
        setPreviewDocument(null);
      }
    } finally {
      if (isCurrentScope(requestScope, requestEmployeeId)) setPreviewLoading(false);
    }
  };

  const handleDelete = async (document: ClientDocument) => {
    if (!window.confirm(`Delete "${document.title}"? Files used in messages or evidence will be archived.`)) return;
    const requestEmployeeId = employeeId;
    const requestScope = activeDocumentScopeRef.current;

    try {
      setError(null);
      const response = await api.delete(document.id);
      if (!isCurrentScope(requestScope, requestEmployeeId)) return;

      setSuccess(response?.message || 'Employee document deleted');
      await loadDocuments();
    } catch (err) {
      if (isCurrentScope(requestScope, requestEmployeeId)) {
        setError(err instanceof Error ? err.message : 'Failed to delete employee document');
      }
    }
  };

  return (
    <Card className={cn('mb-6 overflow-hidden border-neutral-200/80', className)}>
      <CardHeader className="border-b border-neutral-200/70 bg-gradient-to-r from-neutral-50 to-white">
        <div className="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <CardTitle className="flex items-center gap-2">
              <FileText className="h-5 w-5 text-primary-700" />
              Employee Documents
            </CardTitle>
            <CardDescription>{isClient ? 'Files shared with your company for this employee.' : 'W-4s, W-9s, direct deposit forms, and other files for this employee.'}</CardDescription>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {!loading && !documentListUnavailable && <div className="rounded-full border border-neutral-200 bg-white px-3 py-1 text-xs font-medium text-neutral-600 shadow-sm">
              {(documentsMeta?.total_count ?? documents.length).toLocaleString()} file{(documentsMeta?.total_count ?? documents.length) === 1 ? '' : 's'}
            </div>}
            {canWrite && <Button type="button" variant="outline" size="sm" className="min-h-11 sm:min-h-9"
              onClick={() => {
                uploadHeadingRef.current?.focus({ preventScroll: true });
                uploadHeadingRef.current?.scrollIntoView({ block: 'start' });
              }}>Go to upload</Button>}
            {headerAction}
          </div>
        </div>
      </CardHeader>
      <CardContent className="space-y-5 p-4 sm:p-5">
        {error && <ActionFeedback retryKey={errorFeedbackAttempt} tone="error" message={error} />}
        {success && <ActionFeedback tone="success" message={success} />}

        <section aria-labelledby="employee-document-readiness-heading" className="rounded-2xl border border-neutral-200 bg-white p-4">
          <div className="flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
            <div>
              <h3 id="employee-document-readiness-heading" className="flex items-center gap-2 font-semibold text-neutral-950">
                <ShieldCheck className="h-5 w-5 text-primary-700" aria-hidden="true" />
                Pay setup checklist
              </h3>
              <p className="mt-2 text-sm leading-6 text-neutral-600">
                Payroll staff at {firm} review documents submitted for these items. Required items must be verified or waived before payroll can be approved.
              </p>
            </div>
            {readinessLoadStatus === 'available' && readyForPayroll !== null && (requirements.length > 0 || !readyForPayroll) && (
              <span className={cn(
                'inline-flex shrink-0 items-center gap-2 rounded-full px-4 py-2 text-xs font-semibold',
                readyForPayroll ? 'bg-success-50 text-success-800' : 'bg-warning-50 text-warning-900',
              )}>
                {readyForPayroll ? <CheckCircle2 className="h-4 w-4" /> : <AlertCircle className="h-4 w-4" />}
                {readyForPayroll ? 'Ready for payroll' : 'Payroll approval blocked'}
              </span>
            )}
          </div>

          {readinessLoadStatus === 'loading' ? (
            <p className="mt-4 rounded-xl border border-dashed border-neutral-200 bg-neutral-50 px-4 py-4 text-sm text-neutral-600">
              Loading payroll readiness…
            </p>
          ) : readinessLoadStatus === 'unavailable' ? (
            <div className="mt-4 rounded-xl border border-warning-200 bg-warning-50 px-4 py-4 text-sm text-warning-900">
              <p>Payroll readiness is unavailable. Retry before approving or processing payroll for this employee.</p>
              <Button type="button" variant="outline" className="mt-3" onClick={() => void loadDocuments()}>Retry payroll readiness</Button>
            </div>
          ) : requirements.length === 0 ? (
            <p className="mt-4 rounded-xl border border-dashed border-neutral-200 bg-neutral-50 px-4 py-4 text-sm text-neutral-600">
              {readyForPayroll ? 'There are no document checklist items for this employee.' : `Checklist items are missing. Contact ${firm} to complete this employee’s checklist.`}
            </p>
          ) : (
            <div className="mt-4 grid gap-4">
              {requirements.map((requirement) => {
                const draft = requirementDrafts[requirement.id];
                return (
                  <div key={requirement.id} className="rounded-xl border border-neutral-200 bg-neutral-50 p-4">
                    <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
                      <div>
                        <p className="font-semibold text-neutral-950">{requirement.label}</p>
                        <p className="mt-2 break-words text-sm text-neutral-600">
                          {requirement.document_title || (requirement.document_attached ? 'A staff-only file is attached' : 'No document attached')}
                        </p>
                      </div>
                      <span className={cn(
                        'inline-flex w-fit rounded-full px-4 py-2 text-xs font-semibold',
                        requirement.status === 'verified' || requirement.status === 'waived'
                          ? 'bg-success-50 text-success-800'
                          : requirement.status === 'rejected'
                            ? 'bg-danger-50 text-danger-700'
                            : 'bg-warning-50 text-warning-900',
                      )}>
                        {requirementStatusLabel(requirement.status)}
                      </span>
                    </div>

                    {!isClient && canWrite && draft && (canReviewDocuments || ['missing', 'received'].includes(requirement.status)) && (
                      <>
                        <div className="mt-4 grid gap-4 lg:grid-cols-[minmax(0,0.8fr)_minmax(0,1fr)_minmax(0,1.4fr)_auto] lg:items-end">
                          <div>
                            <label htmlFor={`requirement-status-${requirement.id}`} className="mb-2 block text-xs font-semibold text-neutral-700">Readiness outcome</label>
                            <Select
                              id={`requirement-status-${requirement.id}`}
                              value={draft.status}
                              onChange={(event) => {
                                const status = event.target.value as RequirementReviewDraft['status'];
                                setRequirementDrafts((current) => ({
                                  ...current,
                                  [requirement.id]: {
                                    ...draft,
                                    status,
                                    reviewNote: status === 'received' ? '' : draft.reviewNote,
                                  },
                                }));
                              }}
                            >
                              <option value="received">Received — review needed</option>
                              {canReviewDocuments && <><option value="verified">Verified</option><option value="rejected">Rejected — replacement needed</option><option value="waived">Waived with reason</option></>}
                            </Select>
                          </div>
                          <div>
                            <label htmlFor={`requirement-document-${requirement.id}`} className="mb-2 block text-xs font-semibold text-neutral-700">Attached document</label>
                            <Select
                              id={`requirement-document-${requirement.id}`}
                              value={draft.clientDocumentId}
                              disabled={draft.status === 'waived'}
                              onChange={(event) => setRequirementDrafts((current) => ({
                                ...current,
                                [requirement.id]: { ...draft, clientDocumentId: event.target.value },
                              }))}
                            >
                              <option value="">Choose a document</option>
                              {draft.clientDocumentId && !documents.some((document) => String(document.id) === draft.clientDocumentId) && (
                                <option value={draft.clientDocumentId} disabled>Selected document is no longer available — choose another</option>
                              )}
                              {documents.map((document) => <option key={document.id} value={document.id}>{document.title}</option>)}
                            </Select>
                          </div>
                          <div>
                            <label htmlFor={`requirement-note-${requirement.id}`} className="mb-2 block text-xs font-semibold text-neutral-700">Review note</label>
                            <Input
                              id={`requirement-note-${requirement.id}`}
                              value={draft.reviewNote}
                              onChange={(event) => setRequirementDrafts((current) => ({
                                ...current,
                                [requirement.id]: { ...draft, reviewNote: event.target.value },
                              }))}
                              placeholder={draft.status === 'received' ? 'Optional until reviewed' : 'Required evidence or reason'}
                            />
                          </div>
                          <Button
                            type="button"
                            className="min-h-11 lg:min-h-9"
                            aria-label={`Save ${requirement.label} status`}
                            onClick={() => void saveRequirement(requirement)}
                            disabled={savingRequirementId !== null || (draft.status !== 'waived' && Boolean(draft.clientDocumentId)
                              && !documents.some((document) => String(document.id) === draft.clientDocumentId))}
                          >
                            {savingRequirementId === requirement.id ? 'Saving…' : 'Save status'}
                          </Button>
                        </div>
                      </>
                    )}
                    {!isClient && requirement.review_note && (
                      <div className="mt-4 text-sm text-neutral-700">
                        <p className="text-xs font-semibold">Latest review note{requirement.reviewed_by_name ? ` by ${requirement.reviewed_by_name}` : ''}</p>
                        <p className="mt-1 whitespace-pre-wrap break-words">{requirement.review_note}</p>
                      </div>
                    )}
                    {!isClient && Boolean(requirement.history?.length) && (
                      <details className="mt-4 border-t border-neutral-200 pt-4">
                        <summary className="cursor-pointer text-xs font-semibold text-neutral-700">View retained readiness history</summary>
                        <div className="mt-4 grid gap-2">
                          {requirement.history?.map((event) => (
                            <div key={event.id} className="rounded-lg bg-white px-4 py-2 text-xs leading-5 text-neutral-600">
                              <span className="font-semibold text-neutral-800">{requirementStatusLabel(event.to_status)}</span>
                              {event.actor_name ? ` by ${event.actor_name}` : ''} · {formatGuamDateTime(event.created_at)}
                              {event.document_title ? ` · ${event.document_title}` : ''}
                              {event.note && <p className="mt-2 whitespace-pre-wrap break-words">{event.note}</p>}
                            </div>
                          ))}
                        </div>
                      </details>
                    )}
                  </div>
                );
              })}
            </div>
          )}
        </section>

        {canWrite && <form onSubmit={handleUpload} aria-labelledby="employee-document-upload-heading" className="rounded-2xl border border-neutral-200 bg-neutral-50/70 p-4">
          <h3 ref={uploadHeadingRef} tabIndex={-1} id="employee-document-upload-heading" className="mb-4 scroll-mt-24 font-semibold text-neutral-950">Upload a document</h3>
          <fieldset disabled={uploading} className="grid min-w-0 gap-4 md:grid-cols-2">
            {readinessLoadStatus === 'available' && requirements.length > 0 && (
              <div className="md:col-span-2">
                <label htmlFor={`employee-document-requirement-${employeeId}`} className="mb-2 block text-sm font-medium text-neutral-700">Pay setup checklist item</label>
                <Select
                  id={`employee-document-requirement-${employeeId}`}
                  value={form.requirement_id}
                  onChange={(event) => {
                    const requirementId = event.target.value;
                    if (requirementId && selectedFiles.length > 1 && fileInputRef.current) fileInputRef.current.value = '';
                    setForm((current) => selectReadinessItem(current, requirementId));
                  }}
                >
                  <option value="">General employee file</option>
                  {requirements.map((requirement) => {
                    const closed = requirement.status === 'verified' || requirement.status === 'waived';
                    return <option key={requirement.id} value={requirement.id} disabled={closed}>
                      {requirement.label} · {requirementStatusLabel(requirement.status)}{closed ? ' (closed to uploads)' : ''}
                    </option>;
                  })}
                </Select>
                <p className="mt-2 text-xs leading-5 text-neutral-600">Choose a checklist item to submit one file for staff review.</p>
              </div>
            )}
            <div>
              <label htmlFor={`employee-document-title-${employeeId}`} className="mb-1 block text-sm font-medium text-neutral-700">Title</label>
              <Input
                id={`employee-document-title-${employeeId}`}
                value={form.title}
                onChange={(event) => setForm((current) => ({ ...current, title: event.target.value }))}
                placeholder={supportsSingleTitle ? 'Optional document title' : 'Each file keeps its filename'}
                disabled={!supportsSingleTitle}
              />
            </div>
            <div>
              <label htmlFor={`employee-document-category-${employeeId}`} className="mb-1 block text-sm font-medium text-neutral-700">Document type</label>
              <Select id={`employee-document-category-${employeeId}`} value={form.category} onChange={(event) => {
                const next = event.target.value;
                setForm((current) => ({ ...current, category: next, visible_to_client: clientSharing(next, sensitiveVisible).startsShared }));
              }}>
                {documentCategories.map((category) => (
                  <option key={category.value} value={category.value}>{category.label}</option>
                ))}
              </Select>
            </div>
            {!isClient && (
              <ClientVisibilityField label="Visible in client portal"
                category={form.category} sensitiveVisible={sensitiveVisible} checked={form.visible_to_client}
                onChange={(checked) => setForm((current) => ({ ...current, visible_to_client: checked }))} />
            )}
            <div className={cn('min-w-0', isClient && 'md:col-span-2')}>
              <label htmlFor={`employee-document-files-${employeeId}`} className="mb-1 block text-sm font-medium text-neutral-700">Files</label>
              <input
                id={`employee-document-files-${employeeId}`}
                ref={fileInputRef}
                type="file"
                multiple={!form.requirement_id}
                accept={ACCEPTED_UPLOAD_TYPES}
                aria-describedby={`employee-document-files-help-${employeeId}`}
                onChange={(event) => setForm((current) => ({ ...current, files: Array.from(event.target.files || []) }))}
                className="block w-full min-w-0 rounded-xl border border-neutral-300 bg-white p-1 text-base file:mr-2 file:min-h-11 file:cursor-pointer file:rounded-lg file:border-0 file:bg-neutral-100 file:px-3 file:text-sm file:font-semibold file:text-neutral-800 hover:file:bg-neutral-200 sm:text-sm"
              />
              <p id={`employee-document-files-help-${employeeId}`} className="mt-2 text-xs leading-5 text-neutral-600">
                Accepted: PDF, Office docs, spreadsheets, text files, and common images up to 25 MB each. Macros are not supported.
              </p>
            </div>
            <div className="md:col-span-2">
              <label htmlFor={`employee-document-notes-${employeeId}`} className="mb-1 block text-sm font-medium text-neutral-700">Notes</label>
              <Textarea
                id={`employee-document-notes-${employeeId}`}
                value={form.notes}
                onChange={(event) => setForm((current) => ({ ...current, notes: event.target.value }))}
                rows={2}
                placeholder="Optional note about this document"
              />
            </div>
          </fieldset>

          {selectedFiles.length > 0 && (
            <div className="mt-3 flex flex-wrap gap-2">
              {selectedFiles.map((file) => (
                <span key={`${file.name}-${file.size}-${file.lastModified}`} className="inline-flex min-w-0 items-center rounded-full border border-neutral-200 bg-white pl-3 text-xs text-neutral-700">
                  <span className="break-all">{file.name}</span>
                  <button
                    type="button"
                    disabled={uploading}
                    className="inline-flex size-11 shrink-0 items-center justify-center rounded-full hover:bg-neutral-100"
                    onClick={() => {
                      if (selectedFiles.length === 1 && fileInputRef.current) fileInputRef.current.value = '';
                      setForm((current) => ({ ...current, files: current.files.filter((candidate) => candidate !== file) }));
                    }}
                    aria-label={`Remove ${file.name}`}
                  >
                    <X className="h-3.5 w-3.5" />
                  </button>
                </span>
              ))}
            </div>
          )}

          <div className="mt-4 flex justify-end">
            <Button type="submit" className="min-h-11 w-full sm:w-auto" disabled={uploading}>
              <UploadCloud className="mr-2 h-4 w-4" />
              {uploading ? 'Uploading...' : 'Upload Employee Document'}
            </Button>
          </div>
        </form>}

        <section aria-labelledby="employee-document-list-heading" className="space-y-3">
          <h3 id="employee-document-list-heading" className="font-semibold text-neutral-950">Saved documents</h3>
          {loading ? (
            <div className="rounded-xl border border-dashed border-neutral-200 py-8 text-center text-sm text-neutral-500">Loading employee documents...</div>
          ) : documentListUnavailable && documents.length === 0 ? (
            <div className="rounded-xl border border-neutral-200 p-4 text-sm text-neutral-700">
              <p>Could not load saved documents.</p>
              <Button type="button" variant="outline" className="mt-3" onClick={() => void loadDocuments()}>Retry documents</Button>
            </div>
          ) : documents.length === 0 ? (
            <div className="rounded-xl border border-dashed border-neutral-300 bg-white px-4 py-8 text-center">
              <div className="mx-auto flex h-11 w-11 items-center justify-center rounded-2xl bg-neutral-50 text-neutral-500">
                <FileText className="h-5 w-5" />
              </div>
              <p className="mt-3 text-sm font-medium text-neutral-900">No employee documents saved yet</p>
              <p className="mt-1 text-sm text-neutral-600">{canWrite ? 'Upload a file above to save it to this employee’s profile.' : 'Files available to you will appear here.'}</p>
            </div>
          ) : (
            <ul className="divide-y rounded-xl border border-neutral-200 bg-white">
              {documents.map((document) => {
                const scanLabel = document.scan_status && document.scan_status !== 'not_scanned'
                  ? scanStatusLabels[document.scan_status] : undefined;
                return (
                  <li key={document.id} className="flex flex-col gap-3 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
                    <div className="min-w-0">
                      <p className="break-words text-sm font-medium text-neutral-900">{document.title}</p>
                      <p className="break-words text-xs text-neutral-600">
                        {categoryLabel(document.category)} · {document.file_name} · {formatFileSize(document.file_size)}
                      </p>
                      <p className="text-xs text-neutral-500">
                        Uploaded {formatGuamDateTime(document.created_at)} by {document.uploaded_by_name || '—'}
                        {!isClient && ` · ${clientVisibilityLabel(document)}`}
                      </p>
                      {(scanLabel || document.archived_at) && (
                        <p className="mt-1 text-xs font-medium text-neutral-700">
                          {scanLabel}{document.archived_at && (scanLabel ? ' · Archived' : 'Archived')}
                        </p>
                      )}
                      {document.notes && <p className="mt-1 whitespace-pre-wrap break-words text-xs text-neutral-600">{document.notes}</p>}
                    </div>
                    <div className="flex shrink-0 flex-wrap gap-2">
                      <Button type="button" variant="outline" size="sm" className="min-h-11 sm:min-h-9 sm:pointer-coarse:min-h-11"
                        disabled={fileAccessBlocked(document, isClient)} onClick={() => void handlePreview(document)}>
                        <Eye className="mr-1.5 h-4 w-4" /> Preview
                      </Button>
                      <Button type="button" variant="outline" size="sm" className="min-h-11 sm:min-h-9 sm:pointer-coarse:min-h-11"
                        disabled={fileAccessBlocked(document, isClient)} onClick={() => void handleDownload(document)}>
                        <Download className="mr-1.5 h-4 w-4" /> Download
                      </Button>
                      {canWrite && !document.archived_at && (!isClient || document.uploaded_by_id === user?.id) && (
                        <Button
                          type="button"
                          variant="ghost"
                          size="sm"
                          className="min-h-11 min-w-11 text-red-600 hover:text-red-700 sm:min-h-9 sm:min-w-9 sm:pointer-coarse:min-h-11 sm:pointer-coarse:min-w-11"
                          aria-label={`Delete ${document.title}`}
                          onClick={() => void handleDelete(document)}
                        >
                          <Trash2 className="h-4 w-4" />
                        </Button>
                      )}
                    </div>
                  </li>
                );
              })}
            </ul>
          )}
          {!loading && documents.length > 0 && (
            <LoadMoreFooter
              className="rounded-xl border"
              shown={documents.length}
              total={documentsMeta?.total_count ?? documents.length}
              noun="documents"
              hasMore={hasMorePages(documentsMeta)}
              loading={loadingMore}
              error={loadMoreError}
              onLoadMore={() => void loadMoreDocuments()}
            />
          )}
        </section>
      </CardContent>

      <DocumentPreviewModal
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
          if (previewDocument) void handleDownload(previewDocument);
        }}
      />
    </Card>
  );
}
