import { useEffect, useState } from 'react';
import { API_BASE_URL } from './config';
import { parseEmployeeTerms, type EmployeeTerms } from './contracts';

export type { EmployeeTerms };

export async function fetchEmployeeTerms(baseUrl: string, signal?: AbortSignal): Promise<EmployeeTerms | null> {
  const response = await fetch(`${baseUrl.replace(/\/+$/, '')}/public/employee_terms`, {
    signal, cache: 'no-store', credentials: 'omit', redirect: 'error',
  });
  if (!response.ok) return null;
  return parseEmployeeTerms(await response.json());
}

export type LegalDocumentKind = 'terms' | 'privacy';

export interface LegalDocument {
  kind: LegalDocumentKind;
  version: string;
  title: string;
  body: string;
  effectiveDate: string;
}

/** A published Terms or Privacy Notice version's wording (/legal/:kind/:version). */
export async function fetchLegalDocument(baseUrl: string, kind: LegalDocumentKind, versionNumber: string, signal?: AbortSignal): Promise<LegalDocument | null> {
  if (!/^[1-9]\d{0,5}$/.test(versionNumber)) return null;
  const response = await fetch(`${baseUrl.replace(/\/+$/, '')}/public/employee_terms/${kind}/${versionNumber}`, {
    signal, cache: 'no-store', credentials: 'omit', redirect: 'error',
  });
  if (response.status === 404) return null;
  if (!response.ok) throw new Error('legal_document_unavailable');
  const body = await response.json() as Record<string, unknown> | null;
  if (!body || typeof body.title !== 'string' || typeof body.body !== 'string' || typeof body.version !== 'string' ||
      typeof body.effective_date !== 'string') return null;
  return { kind, version: body.version, title: body.title, body: body.body, effectiveDate: body.effective_date };
}

export function useEmployeeTerms() {
  const [terms, setTerms] = useState<EmployeeTerms | null>();
  const [loadFailed, setLoadFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    void fetchEmployeeTerms(API_BASE_URL, controller.signal).then((value) => {
      if (!controller.signal.aborted) setTerms(value);
    }).catch(() => {
      if (!controller.signal.aborted) setLoadFailed(true);
    });
    return () => controller.abort();
  }, [attempt]);

  return { terms, loadFailed, reload: () => {
    setLoadFailed(false);
    setTerms(undefined);
    setAttempt((value) => value + 1);
  } };
}
