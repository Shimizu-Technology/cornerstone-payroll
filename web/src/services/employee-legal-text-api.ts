import api from './api';

export type LegalTextKind = 'terms' | 'privacy' | 'pay_statements' | 'w2gu';
export type ReviewStatus = 'pending' | 'approved';

/** One version of a document (api EmployeeLegalText). Drafts have no number yet. */
export interface LegalTextVersion {
  id: number;
  kind: LegalTextKind;
  status: 'draft' | 'published';
  version_number: number | null;
  label: string;
  title: string;
  body: string;
  review_status: ReviewStatus;
  review_notes: string | null;
  effective_at: string | null;
  published_at: string | null;
  updated_at: string;
  public_path: string | null;
  created_by: string | null;
  updated_by: string | null;
  published_by: string | null;
}

/** What employees see while nothing was published here: the static page, or the e-delivery disclosure. */
export type LegalTextFallback =
  | { source: 'static_page'; version: string | null; status: string | null; url: string }
  | { source: 'disclosure'; version: string; status: string; title: string; body: string };

export interface LegalTextDocument {
  kind: LegalTextKind;
  name: string;
  current_text_id: number | null;
  fallback: LegalTextFallback | null;
  versions: LegalTextVersion[];
}

export interface LegalTextIndex {
  documents: LegalTextDocument[];
  can_manage: boolean;
}

export interface LegalTextDraftChanges {
  title?: string;
  body?: string;
  review_notes?: string;
}

export interface LegalTextPublishInput {
  effective_on: string;
  review_status: ReviewStatus;
  review_notes: string;
}

const root = '/admin/employee_legal_texts';

export const employeeLegalTextApi = {
  index: () => api.get<LegalTextIndex>(root),
  createDraft: (kind: LegalTextKind) => api.post<{ text: LegalTextVersion }>(root, { kind }),
  updateDraft: (id: number, changes: LegalTextDraftChanges) => api.patch<{ text: LegalTextVersion }>(`${root}/${id}`, changes),
  deleteDraft: (id: number) => api.delete<void>(`${root}/${id}`),
  publish: (id: number, input: LegalTextPublishInput) => api.post<{ text: LegalTextVersion }>(`${root}/${id}/publish`, input),
};
