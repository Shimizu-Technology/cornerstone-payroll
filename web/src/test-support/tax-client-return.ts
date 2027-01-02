import type { TaxPortalDocument, TaxPortalDocumentRequest, TaxPortalReturn, TaxPortalStep } from '@/services/tax-portal';

// What the server sends a tax client about one return (TaxPortal::ReturnPresenter), for mocked pages. All of it is made up.

export const NOTHING_TO_DO = 'Nothing for you to do right now.';
export const BILL_BELOW = 'Your bill is below. Nothing else for you to do right now.';

/** The four steps with the line at `at`; 'signed' is past Signing with Done still to come. */
export function steps(at: TaxPortalStep['key'] | 'signed'): TaxPortalStep[] {
  const position = ['papers', 'preparing', 'signing', 'signed', 'done'].indexOf(at);
  return (['papers', 'preparing', 'signing', 'done'] as const).map((key, index) => ({
    key, state: at === 'done' || index < Math.min(position, 3) ? 'complete' : index === position && at !== 'signed' ? 'current' : 'upcoming',
  }));
}

export function clientReturn(overrides: Partial<TaxPortalReturn> = {}): TaxPortalReturn {
  return {
    id: 71, title: '2026 tax return', letter: false, headline: 'We need papers from you', line: 'Send what you have here, or bring it to our office. When we need a certain paper, its name shows here.',
    office_words: null, action_needed: true, finished: false, steps: steps('papers'), documents_enabled: true, papers_needed: 'any',
    document_requests: [], bill: null, fee_for: overrides.bill ? 'preparing your return' : null, letter_about: null, other_returns_count: 0, ...overrides,
  };
}

/** A return where nothing is left for the client. */
export function quietReturn(overrides: Partial<TaxPortalReturn> = {}): TaxPortalReturn {
  return clientReturn({ headline: 'We’re preparing your return', line: NOTHING_TO_DO, action_needed: false, papers_needed: null, steps: steps('preparing'), ...overrides });
}

export function paperRequest(overrides: Partial<TaxPortalDocumentRequest> = {}): TaxPortalDocumentRequest {
  return {
    id: 301, label: 'W-2', category: 'w2', note: null, needed_by: null, status: 'needed', ask_round: 1, ask_again_reason: null, file_problem: null,
    received_at: null, on_paper: false, document_id: null, ...overrides,
  };
}

/** A return with papers asked for by name, in the server's words. */
export function askedReturn(requests: TaxPortalDocumentRequest[], overrides: Partial<TaxPortalReturn> = {}): TaxPortalReturn {
  const waiting = requests.filter((request) => request.status === 'needed').length;
  const words = waiting > 0
    ? { headline: `We need ${waiting === 1 ? 'one paper' : `${waiting} papers`} from you`, line: `We can start once ${waiting === 1 ? 'it’s' : 'they’re'} here.`, action_needed: true }
    : { headline: 'We have your papers', line: `We’re looking them over. ${NOTHING_TO_DO}`, action_needed: false };
  return clientReturn({ ...words, papers_needed: waiting > 0 ? 'named' : null, document_requests: requests, ...overrides });
}

export function clientFile(overrides: Partial<TaxPortalDocument> = {}): TaxPortalDocument {
  return {
    id: 501, tax_return_id: 71, category: 'w2', filename: 'sample-w2.pdf', content_type: 'application/pdf', byte_size: 2048, scan_status: 'clean',
    downloadable: true, upload_source: 'staff', uploaded_by_you: false, created_at: '2026-12-02T00:00:00Z', ...overrides,
  };
}
